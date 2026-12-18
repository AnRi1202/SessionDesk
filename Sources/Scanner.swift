import Foundation
import Darwin

typealias Object = [String: Any]

private func number(_ value: Any?) -> Double { (value as? NSNumber)?.doubleValue ?? 0 }

private struct Record {
    let stamp: FileStamp
    let session: Session?
    let cliID: String?
    /// Desktopの会話がCLI側で使った過去のID。同じ会話をClaude CLIの行として重ねない。
    var priorIDs: [String] = []
    var turnStartedAt = 0.0
    var allowsDesktopTranscript = false
}

private struct GrokRosterCache {
    let stamp: FileStamp
    let sessions: [Session]
}

private struct ClaudeProcess {
    enum Mode: String { case idle, busy, waiting }
    let mode: Mode
    let since: Double
    static let idle = ClaudeProcess(mode:.idle,since:0)
}

/// 監視の間だけメモリに保持する。定期更新で変更のない会話本文を読み直さない。
actor Scanner {
    let home: URL
    private let readGrokSidebar: @Sendable () -> GrokSidebar
    private let gitCache = GitCache()
    private var loops = [URL:LoopDetector]()
    private var records = [URL:Record]()
    private var claudeTranscripts = [String:URL]()
    private var cliHistory: [String:(String,String)] = [:]
    private var historyStamp: FileStamp?
    var codexCache = [URL:CodexDirectoryCache]()
    var codexRolloutCache = [String:CodexRolloutCacheEntry]()
    var gravityCache = [URL:GravityCacheEntry]()
    private var claudeSubagentCache = [URL:ClaudeSubagentCacheEntry]()
    private var cursorHistory = CursorHistory()
    private var grokCache = [URL:GrokRosterCache]()
    private var hookLog: HookLog
    private var support: URL { home.appendingPathComponent("Library/Application Support") }

    init(home: URL = FileManager.default.homeDirectoryForCurrentUser,
         readGrokSidebar: @escaping @Sendable () -> GrokSidebar = GrokSidebar.read) {
        self.home = home
        self.readGrokSidebar = readGrokSidebar
        hookLog = HookLog(home:home)
    }

    func resetCache() {
        loops.removeAll()
        records.removeAll()
        claudeTranscripts.removeAll()
        cliHistory.removeAll()
        historyStamp = nil
        codexCache.removeAll()
        codexRolloutCache.removeAll()
        gravityCache.removeAll()
        claudeSubagentCache.removeAll()
        grokCache.removeAll()
        cursorHistory = CursorHistory()
        hookLog.reset()
        Usage.resetCache()
    }

    func scan(now: Date = Date()) async -> Snapshot {
        var out = Snapshot()
        for (app,read) in [(Provider.codex,codex),(.claude,claude),(.grok,grok),(.gravity,gravity)] {
            do {
                var sessions = try read().map { $0.current(at:now) }
                if app == .grok, !sessions.isEmpty {
                    let sidebar = readGrokSidebar()
                    out.grokAccess = sidebar.access
                    let statuses = sidebar.statuses(for:sessions.map(\.title))
                    for index in sessions.indices {
                        if sessions[index].status != .waiting, let state = statuses[sessions[index].title] {
                            sessions[index].status = state
                        }
                    }
                }
                out.sessions += sessions
            }
            catch ReadError.missing { out.issues[app] = "セッションの保存先がありません" }
            catch { out.issues[app] = "履歴を読み込めません。次の更新で再試行します" }
        }
        out.sessions += cursorHistory.scan(home:home,now:now).map { $0.current(at:now) }
        // フックのイベントがあるセッションはそれを優先する
        hookLog.read(now:now)
        out.sessions = hookLog.apply(to:out.sessions,now:now)
        out.sessions.sort { $0.updated > $1.updated }
        var seen = Set<String>()
        let folders = out.sessions.map(\.folder).filter { $0.hasPrefix("/") && seen.insert($0).inserted }
        let git = await gitCache.snapshot(home == FileManager.default.homeDirectoryForCurrentUser && UserDefaults.standard.bool(forKey:"gitInsights") ? folders : [])
        let paths = Set(out.sessions.compactMap(\.transcript))
        loops = loops.filter { paths.contains($0.key) }
        var budget = 8
        for i in out.sessions.indices {
            let item = out.sessions[i]
            if let value = git[item.folder] { out.sessions[i].git = value }
            guard let url = item.transcript else { continue }
            if loops[url] == nil {
                guard budget > 0 || item.status.active else { continue }
                budget -= 1
            }
            if item.status.active || i < 60 || loops[url] == nil {
                loops[url,default:LoopDetector()].update(url)
            }
            out.sessions[i].tokens = loops[url]?.usage
            out.sessions[i].testFailed = loops[url]?.testFailed ?? false
            if item.status == .working {
                out.sessions[i].loopLevel = loops[url]?.observe(out.sessions[i].git) ?? 0
            }
        }
        return out
    }

    private func files(_ root: URL) -> [URL] {
        (try? FileManager.default.contentsOfDirectory(at:root,includingPropertiesForKeys:[.isSymbolicLinkKey],options:.skipsHiddenFiles))?.filter {
            (try? $0.resourceValues(forKeys:[.isSymbolicLinkKey]).isSymbolicLink) == false
        } ?? []
    }

    private func fileStamp(_ file: URL) -> FileStamp {
        FileStamp.read(file) ?? FileStamp(sec:0,nsec:0,size:0,inode:0)
    }

    private func changed(_ file: URL) -> Date {
        FileStamp.read(file)?.date ?? .distantPast
    }

    private func claude() throws -> [Session] {
        var found = [URL:Record]()
        var associated = Set<String>()
        var ids = Set<String>()
        var items = [Session]()
        let root = support.appendingPathComponent("Claude")
        let projects = home.appendingPathComponent(".claude/projects")
        let processes = claudeProcesses()
        if !FileManager.default.fileExists(atPath:root.path) && !FileManager.default.fileExists(atPath:projects.path) {
            throw ReadError.missing
        }
        loadHistory()
        let projectEntries = ClaudeSubagents.projectEntries(projects)
        let transcripts = projectEntries.flatMap(\.entries).filter { $0.pathExtension == "jsonl" }
        var transcriptStamps = [URL:FileStamp]()
        transcriptStamps.reserveCapacity(transcripts.count)
        for t in transcripts { transcriptStamps[t] = fileStamp(t) }
        let byID = Dictionary(transcripts.map { ($0.deletingPathExtension().lastPathComponent,$0) },
                              uniquingKeysWith:{
                                  let a = transcriptStamps[$0]!, b = transcriptStamps[$1]!
                                  return (a.sec,a.nsec) >= (b.sec,b.nsec) ? $0 : $1
                              })
        claudeTranscripts = byID
        let now = Date()
        let claudeSubagents = ClaudeSubagents.scan(projectEntries:projectEntries,cache:&claudeSubagentCache,now:now)
        for (name,channel) in [("claude-code-sessions",Channel.code),("local-agent-mode-sessions",.cowork)] {
            let dirs = files(root.appendingPathComponent(name)).flatMap(files)
            for file in dirs.flatMap(files) where file.lastPathComponent.hasPrefix("local_") && file.pathExtension == "json" {
                let stamp = fileStamp(file)
                let record: Record
                if let old = records[file], old.stamp == stamp { record = old }
                else {
                    guard let data = try? Data(contentsOf:file),
                          let json = try? JSONSerialization.jsonObject(with:data) as? Object else { continue }
                    let cliID = json["cliSessionId"] as? String
                    let account = file.deletingLastPathComponent()
                    let accountID = account.deletingLastPathComponent().lastPathComponent + "/" + account.lastPathComponent
                    let prior = ["priorCliSessionIds","priorRemoteCliSessionIds"].flatMap { json[$0] as? [String] ?? [] }
                    record = Record(stamp:stamp,session:desktop(json,channel,stamp.date,accountID:accountID),
                                    cliID:cliID,priorIDs:prior,turnStartedAt:number(json["latestUserFrameAt"]) / 1000)
                }
                found[file] = record
                if let cliID = record.cliID { associated.insert(cliID) }
                associated.formUnion(record.priorIDs)
                if var item = record.session, ids.insert(item.id).inserted {
                    item.cliSessionID = record.cliID
                    if channel == .code, let cliID = record.cliID, UUID(uuidString:cliID) != nil,
                       let transcript = byID[cliID], let stamp = transcriptStamps[transcript], stamp.size > 0 {
                        item.hasLocalClaudeTranscript = true
                    }
                    item.transcript = record.cliID.flatMap { byID[$0] }
                    if (item.status == .history || item.status == .working), let cliID = record.cliID,
                       let transcript = byID[cliID] {
                        let tStamp = transcriptStamps[transcript] ?? fileStamp(transcript)
                        if now.timeIntervalSince(tStamp.date) <= 7 * 86400 {
                            let stored = terminalRecord(transcript,cliID,tStamp,allowDesktop:true)
                            found[transcript] = stored
                            if let reply = stored.session, let completion = reply.completionAt,
                               completion.timeIntervalSince1970 >= record.turnStartedAt {
                                item.status = .replied
                                item.completionAt = completion
                                item.updated = max(item.updated,completion)
                                item.detail = reply.detail
                            }
                        }
                    }
                    item.bodySources = Set(record.priorIDs + [record.cliID].compactMap { $0 }).compactMap { byID[$0] }.sorted { $0.path < $1.path }
                    let linkedIDs = [record.cliID].compactMap { $0 } + record.priorIDs
                    if !linkedIDs.isEmpty {
                        var seenSubagents = Set<String>()
                        let children = linkedIDs.flatMap { claudeSubagents[$0] ?? [] }.filter { seenSubagents.insert($0.id).inserted }
                        if !children.isEmpty { item.subagents = Subagents.sort(children) }
                    }
                    items.append(applyingClaudeProcess(to:item,status:record.cliID.flatMap { processes?[$0] }))
                }
            }
        }
        for file in transcripts {
            let key = file.deletingPathExtension().lastPathComponent
            guard UUID(uuidString:key) != nil, !associated.contains(key) else { continue }
            let stamp = transcriptStamps[file] ?? fileStamp(file)
            let record = terminalRecord(file,key,stamp,allowDesktop:false)
            found[file] = record
            if var item = record.session, ids.insert(item.id).inserted {
                item.bodySources = [file]
                if let children = claudeSubagents[key], !children.isEmpty {
                    item.subagents = children
                }
                item.transcript = file
                let status = processes.map { $0[key] ?? .idle }
                items.append(applyingClaudeProcess(to:item,status:status,turnStartedAt:record.turnStartedAt))
            }
        }
        records = found
        var names: [String:String] = [:]
        for item in items {
            if let id = item.accountID, let name = item.accountName { names[id] = name }
        }
        for index in items.indices where items[index].accountName == nil {
            items[index].accountName = items[index].accountID.flatMap { names[$0] }
        }
        return items
    }

    func handoffExcerpt(_ item: Session) -> Handoff.Excerpt {
        var excerpt = Handoff.Excerpt()
        switch item.channel {
        case .codex:
            let directory = item.codexProfileDirectory.map { URL(fileURLWithPath:$0) } ?? home.appendingPathComponent(".codex")
            if let row = codexCache[directory]?.rows.first(where:{ $0.item.id == item.id }) {
                let root = directory.appendingPathComponent("sessions")
                excerpt = Handoff.excerpt(from:URL(fileURLWithPath:row.rolloutPath),under:root,channel:item.channel)
            }
        case .cli, .code, .cowork:
            let id = item.channel == .cli ? item.key : records.values.first { $0.session?.id == item.id }?.cliID
            if let file = id.flatMap({ claudeTranscripts[$0] }) {
                excerpt = Handoff.excerpt(from:file,under:home.appendingPathComponent(".claude/projects"),channel:item.channel)
            }
        case .cursor:
            if let file = cursorHistory.transcript(for:item.key) {
                excerpt = Handoff.excerpt(from:file,under:home.appendingPathComponent(".cursor/projects"),channel:item.channel)
            }
        default: break
        }
        if excerpt.request.isEmpty { excerpt.request = item.request }
        return excerpt
    }

    private func claudeProcesses() -> [String:ClaudeProcess]? {
        let root = home.appendingPathComponent(".claude/sessions")
        guard FileManager.default.fileExists(atPath:root.path) else { return nil }
        var statuses: [String:ClaudeProcess] = [:]
        for file in files(root) where file.pathExtension == "json" {
            guard let pid = pid_t(file.deletingPathExtension().lastPathComponent), pid > 0, kill(pid,0) == 0,
                  let data = try? Data(contentsOf:file),
                  let json = try? JSONSerialization.jsonObject(with:data) as? Object,
                  number(json["pid"]) == Double(pid), let id = json["sessionId"] as? String,
                  let status = json["status"] as? String, let mode = ClaudeProcess.Mode(rawValue:status) else { continue }
            let since = Usage.epoch(json["statusUpdatedAt"])
            let current = ClaudeProcess(mode:mode,since:since.isFinite ? since : 0)
            if let previous = statuses[id] {
                if current.since > 0 && previous.since > 0 && current.since != previous.since {
                    if current.since < previous.since { continue }
                } else if previous.mode == .waiting || previous.mode == .busy && mode == .idle { continue }
            }
            statuses[id] = current
        }
        return statuses
    }

    private func applyingClaudeProcess(to item: Session, status: ClaudeProcess?, turnStartedAt: Double = 0) -> Session {
        guard item.status != .waiting, let status else { return item }
        if item.status == .working && status.since > 0 && turnStartedAt > status.since { return item }
        var updated = item
        if status.mode != .idle {
            if item.status == .replied || item.status == .interrupted, status.since > 0,
               status.since <= (item.completionAt ?? item.updated).timeIntervalSince1970 { return item }
            updated.status = status.mode == .busy ? .working : .waiting
            if status.mode == .waiting && status.since > 0 { updated.waitingSince = status.since }
            updated.completionAt = nil
            updated.liveProcess = true
        } else if item.status == .working {
            updated.status = .history
        }
        return updated
    }

    private func desktop(_ json: Object, _ channel: Channel, _ stamp: Date, accountID: String) -> Session? {
        guard json["isArchived"] as? Bool != true, let key = json["sessionId"] as? String,
              channel.url(key) != nil else { return nil }
        let summary = json["postTurnSummary"] as? Object
        let title = cleaned(json["title"] as? String,100)
        let timestamp = number(json["lastActivityAt"] ?? json["createdAt"])
        let time = timestamp > 0 ? Date(timeIntervalSince1970:timestamp / 1000) : stamp
        let requestTime = number(json["latestUserFrameAt"])
        let edge = number(json["lastTurnEdgeAt"])
        let pending = requestTime > edge && requestTime > 0
        var state: StateTag = .history
        var detail = sessionExcerpt(summary?["status_detail"] as? String)
        let action = sessionExcerpt(summary?["needs_action"] as? String)
        let category = summary?["status_category"] as? String
        if json["interruptedAwaitingPerson"] as? Bool == true {
            state = .waiting
            if !action.isEmpty { detail = detail.isEmpty ? action : sessionExcerpt(action + "\n\n" + detail) }
        } else if pending {
            state = .working
            detail = ""
        } else if !action.isEmpty || category == "blocked" || category == "review_ready" {
            state = .check
            if !action.isEmpty { detail = detail.isEmpty ? action : sessionExcerpt(action + "\n\n" + detail) }
        } else if channel == .code && json["lastTurnCutShort"] as? Bool == true {
            state = .interrupted
        } else if category == "completed" || (channel == .code && edge > 0 && number(json["completedTurns"]) > 0) {
            state = .replied
        }
        let completion = (channel == .code || channel == .cowork) && state == .replied
            ? (edge > 0 ? Date(timeIntervalSince1970:edge / 1000) : time) : nil
        let accountName = cleaned(json["accountName"] as? String,40)
        return Session(channel:channel,key:key,title:title.isEmpty ? channel.rawValue : title,detail:detail,
                       updated:time,status:state,folder:json["cwd"] as? String ?? "",
                       request:sessionExcerpt(json["initialMessage"] as? String),completionAt:completion,accountID:accountID,
                       accountName:accountName.isEmpty ? nil : accountName)
    }

    private func loadHistory() {
        let file = home.appendingPathComponent(".claude/history.jsonl")
        guard let stamp = FileStamp.read(file), stamp != historyStamp,
              let data = try? Data(contentsOf:file) else { return }
        var history: [String:(String,String)] = [:]
        for line in data.split(separator:10) where line.count < 500_000 {
            guard let j = try? JSONSerialization.jsonObject(with:line) as? Object,
                  let key = j["sessionId"] as? String, let display = j["display"] as? String,
                  !display.hasPrefix("/"), !display.isEmpty else { continue }
            history[key] = (String(display.prefix(500)),j["project"] as? String ?? "")
        }
        cliHistory = history
        historyStamp = stamp
    }

    private func terminalRecord(_ file: URL, _ key: String, _ stamp: FileStamp, allowDesktop: Bool) -> Record {
        if let old = records[file], old.stamp == stamp, old.allowsDesktopTranscript == allowDesktop { return old }
        let turn = terminal(file,key,stamp.date,allowDesktop:allowDesktop)
        return Record(stamp:stamp,session:turn?.session,cliID:key,turnStartedAt:turn?.startedAt ?? 0,
                      allowsDesktopTranscript:allowDesktop)
    }

    private func terminal(_ file: URL, _ key: String, _ stamp: Date, allowDesktop: Bool) -> (session: Session, startedAt: Double)? {
        guard let handle = try? FileHandle(forReadingFrom:file) else { return nil }
        defer { try? handle.close() }
        let end = (try? handle.seekToEnd()) ?? 0
        try? handle.seek(toOffset:end > 64000 ? end - 64000 : 0)
        guard let tail = try? handle.read(upToCount:64000) else { return nil }
        var (prompt,cwd) = cliHistory[key] ?? ("","")
        var title = "", response = ""
        var tag: StateTag = .history
        var completion: Date?
        var startedAt = 0.0
        for line in tail.split(separator:10) {
            guard let j = try? JSONSerialization.jsonObject(with:line) as? Object,
                  let type = j["type"] as? String, j["isSidechain"] as? Bool != true else { continue }
            // Desktopの記録はDesktopの行で扱う。ここに残すとクリックでターミナルが開く。
            if !allowDesktop && j["entrypoint"] as? String == "claude-desktop" { return nil }
            if let path = j["cwd"] as? String { cwd = path }
            if let name = j["customTitle"] as? String ?? j["aiTitle"] as? String { title = name }
            guard let message = j["message"] as? Object else { continue }
            if type == "user", j["isMeta"] as? Bool != true {
                let content = message["content"]
                let blocks = content as? [Object] ?? []
                guard !blocks.contains(where:{ $0["type"] as? String == "tool_result" }) else { continue }
                let text = content as? String ?? blocks.compactMap {
                    $0["type"] as? String == "text" ? $0["text"] as? String : nil
                }.joined(separator:"\n")
                guard !text.hasPrefix("<"), !text.isEmpty else { continue }
                prompt = text
                startedAt = Usage.epoch(j["timestamp"])
                tag = text.hasPrefix("[Request interrupted") ? .interrupted : .working
                response = ""
            } else if type == "assistant" {
                switch message["stop_reason"] as? String {
                case "end_turn", "stop_sequence":
                    tag = .replied
                    let time = Usage.epoch(j["timestamp"])
                    completion = time > 0 ? Date(timeIntervalSince1970:time) : stamp
                case "tool_use": tag = .working
                default: break
                }
                if let text = (message["content"] as? [Object])?.last(where: { $0["type"] as? String == "text" })?["text"] as? String {
                    response = text
                }
            }
        }
        guard allowDesktop || !prompt.isEmpty || !title.isEmpty else { return nil }
        let session = Session(channel:.cli,key:key,title:cleaned(title.isEmpty ? prompt : title,96),detail:sessionExcerpt(response),
                              updated:stamp,status:tag,folder:cwd,request:sessionExcerpt(prompt),
                              completionAt:tag == .replied ? completion : nil)
        return (session,startedAt)
    }

    private func grok() throws -> [Session] {
        let dir = support.appendingPathComponent("Grok Bot/sand-client-persistence")
        let rosters = files(dir).filter {
            $0.pathExtension == "blob" && decodeKey($0.deletingPathExtension().lastPathComponent).hasSuffix(".roster.last-roster")
        }
        guard !rosters.isEmpty else {
            grokCache.removeAll()
            throw ReadError.missing
        }
        var items: [String:Session] = [:]
        var nextCache: [URL:GrokRosterCache] = [:]
        for file in rosters {
            let stamp = fileStamp(file)
            let parsed: [Session]
            if let cached = grokCache[file], cached.stamp == stamp {
                parsed = cached.sessions
            } else {
                let data = try Data(contentsOf:file)
                guard let obj = try JSONSerialization.jsonObject(with:data) as? Object,
                      let rows = (obj["value"] as? Object)?["rows"] as? [Object] else { throw ReadError.format }
                var list = [Session]()
                list.reserveCapacity(rows.count)
                for r in rows {
                    guard let id = r["id"] as? String, Channel.grok.url(id) != nil,
                          r["isRemovedFromSidebar"] as? Bool != true, r["isHiddenFromSidebar"] as? Bool != true else { continue }
                    let waiting = r["awaitingUserResponse"] as? Object
                    let waitingSince = number(waiting?["since"])
                    let timestamp = max(number(r["lastActivityAt"] ?? r["updatedAt"]),waitingSince)
                    let date = Date(timeIntervalSince1970:timestamp / 1000)
                    let entry = r["lastEntry"] as? Object
                    let name = cleaned(r["name"] as? String,90)
                    let state: StateTag = waiting != nil || r["awaitingUserResponse"] as? Bool == true ? .waiting :
                        r["hasUnread"] as? Bool == true ? .unread : .history
                    list.append(Session(channel:.grok,key:id,title:name.isEmpty ? "Grok Bot" : name,
                                        detail:sessionExcerpt(entry?["text"] as? String),updated:date,status:state,
                                        waitingSince:waitingSince > 0 ? waitingSince : nil,
                                        awaitingApproval:waiting?["reason"] as? String == "approval"))
                }
                parsed = list
            }
            nextCache[file] = GrokRosterCache(stamp:stamp,sessions:parsed)
            for item in parsed {
                if (items[item.key]?.updated ?? .distantPast) < item.updated { items[item.key] = item }
            }
        }
        grokCache = nextCache
        return Array(items.values)
    }
}

// ファイル名だけを Base32 で復号し、会話一覧のファイルだけを選ぶ
func decodeKey(_ name:String) -> String {
    var buffer: UInt16 = 0, bits = 0
    var bytes = [UInt8]()
    for c in name.lowercased().utf8 {
        let n: UInt8
        switch c {
        case 97...122: n = c - 97
        case 50...55: n = c - 24
        default: return ""
        }
        buffer = (buffer << 5) | UInt16(n)
        bits += 5
        if bits >= 8 {
            bits -= 8
            bytes.append(UInt8(truncatingIfNeeded:buffer >> bits))
        }
    }
    return String(decoding:bytes,as:UTF8.self)
}

struct CursorHistory {
    private struct Metadata: Decodable {
        let title: String?
        let cwd: String?
        let hasConversation: Bool?
        let updatedAtMs: Double?
        let createdAtMs: Double?
    }

    private struct Transcript {
        let url: URL
        let stamp: FileStamp
        var firstRequest = ""
        var request = ""
        var response = ""
        var status = StateTag.history
        var completionAt: Date?
    }

    private struct StoreSnapshot {
        let stamp: SQLiteStamp
        let question: CursorConversationStore.Question?
    }

    private var transcripts: [URL:Transcript] = [:]
    private var stores: [URL:StoreSnapshot] = [:]

    func transcript(for id: String) -> URL? {
        transcripts.filter { $0.key.deletingPathExtension().lastPathComponent.lowercased() == id.lowercased() }
            .max { $0.value.stamp.date < $1.value.stamp.date }?.key
    }

    static func chatDirectories(home: URL) -> [URL] {
        entries(home.appendingPathComponent(".cursor/chats"),kind:.directory)
            .flatMap { entries($0,kind:.directory) }
            .filter { UUID(uuidString:$0.lastPathComponent) != nil }
    }

    private static func entries(_ root: URL, kind: URLFileResourceType) -> [URL] {
        let keys: Set<URLResourceKey> = [.fileResourceTypeKey]
        let contents = try? FileManager.default.contentsOfDirectory(at:root,includingPropertiesForKeys:Array(keys),
                                                                     options:.skipsHiddenFiles)
        return (contents ?? []).filter { (try? $0.resourceValues(forKeys:keys).fileResourceType) == kind }
    }

    mutating func scan(home: URL, now: Date) -> [Session] {
        let projects = home.appendingPathComponent(".cursor/projects")
        let files = Self.entries(projects,kind:.directory).flatMap { project in
            let root = project.appendingPathComponent("agent-transcripts")
            // Cursor CLI has used both <id>.jsonl and <id>/<id>.jsonl.
            let folders = Self.entries(root,kind:.directory).filter { UUID(uuidString:$0.lastPathComponent) != nil }
            return ([root] + folders).flatMap { Self.entries($0,kind:.regular) }
                .filter { $0.pathExtension == "jsonl" && UUID(uuidString:$0.deletingPathExtension().lastPathComponent) != nil }
        }
        var latest: [String:Transcript] = [:]
        var cache: [URL:Transcript] = [:]
        for file in files {
            guard let stamp = FileStamp.read(file), stamp.size > 0 else { continue }
            let key = file.deletingPathExtension().lastPathComponent.lowercased()
            let entry: Transcript
            if let previous = transcripts[file], previous.stamp == stamp {
                entry = previous
            } else if var parsed = Self.readTranscript(file,stamp:stamp) {
                if parsed.status == .replied && parsed.completionAt == nil {
                    if let previous = transcripts[file], previous.status == .replied,
                       previous.request == parsed.request, previous.response == parsed.response,
                       let previousCompletion = previous.completionAt {
                        parsed.completionAt = previousCompletion
                    } else {
                        parsed.completionAt = stamp.date
                    }
                }
                entry = parsed
            } else {
                if let previous = transcripts[file] {
                    cache[file] = previous
                    latest[key] = Self.newer(latest[key],previous)
                }
                continue
            }
            cache[file] = entry
            latest[key] = Self.newer(latest[key],entry)
        }
        transcripts = cache

        var metadata: [String:(value:Metadata, updated:Date)] = [:]
        var questions: [String:CursorConversationStore.Question] = [:]
        var nextStores: [URL:StoreSnapshot] = [:]
        for directory in Self.chatDirectories(home:home) {
            let file = directory.appendingPathComponent("meta.json")
            guard (try? file.resourceValues(forKeys:[.fileResourceTypeKey]).fileResourceType) == .regular,
                  let data = try? Data(contentsOf:file),
                  let value = try? JSONDecoder().decode(Metadata.self,from:data) else { continue }
            let key = directory.lastPathComponent.lowercased()
            let date = (value.updatedAtMs ?? value.createdAtMs)
                .map { Date(timeIntervalSince1970:$0 / 1000) } ?? FileStamp.read(file)?.date ?? .distantPast
            if date > (metadata[key]?.updated ?? .distantPast) { metadata[key] = (value,date) }
            let store = directory.appendingPathComponent("store.db")
            guard let stamp = SQLiteStamp.read(store) else { continue }
            let modified = max(stamp.main.date,stamp.wal?.date ?? .distantPast)
            guard now.timeIntervalSince(modified) <= 1800 || stores[store]?.question != nil else { continue }
            let snapshot: StoreSnapshot
            if let previous = stores[store], previous.stamp == stamp {
                snapshot = previous
            } else {
                snapshot = StoreSnapshot(stamp:stamp,question:CursorConversationStore.question(in:store,id:key))
            }
            nextStores[store] = snapshot
            if let question = snapshot.question, question.since > (questions[key]?.since ?? 0) {
                questions[key] = question
            }
        }
        stores = nextStores

        return Set(latest.keys).union(metadata.keys).compactMap { key in
            let entry = latest[key]
            let meta = metadata[key]
            guard entry != nil || meta?.value.hasConversation == true else { return nil }
            let savedTitle = cleaned(meta?.value.title,120)
            let promptTitle = entry?.firstRequest ?? ""
            let title = savedTitle.isEmpty ? (promptTitle.isEmpty ? "Cursor CLI" : promptTitle) : savedTitle
            let question = questions[key]
            let status = question == nil ? entry?.status ?? .history : .waiting
            let updated = max(meta?.updated ?? .distantPast,entry?.stamp.date ?? .distantPast,
                              question.map { Date(timeIntervalSince1970:$0.since) } ?? .distantPast)
            return Session(channel:.cursor,key:key,title:title,detail:question?.detail ?? entry?.response ?? "",
                           updated:updated,status:status,folder:meta?.value.cwd ?? "",
                           request:entry?.request ?? "",waitingSince:question?.since,awaitingAnswer:question != nil,
                           completionAt:status == .replied ? (entry?.completionAt ?? entry?.stamp.date) : nil,bodySources:entry.map { [$0.url] } ?? [])
        }
    }

    private static func newer(_ old: Transcript?, _ next: Transcript) -> Transcript {
        if let old, old.stamp.date > next.stamp.date { return old }
        return next
    }

    private static func readTranscript(_ url: URL, stamp: FileStamp) -> Transcript? {
        guard let data = try? Data(contentsOf:url) else { return nil }
        var result = Transcript(url:url,stamp:stamp)
        var hasPrompt = false
        for line in data.split(separator:0x0A) {
            guard let row = (try? JSONSerialization.jsonObject(with:line)) as? Object else { continue }
            if row["type"] as? String == "turn_ended", hasPrompt {
                switch row["status"] as? String {
                case "success":
                    result.status = .replied
                    let time = Usage.epoch(row["timestamp"] ?? row["endedAt"] ?? row["ts"])
                    result.completionAt = time > 0 ? Date(timeIntervalSince1970:time) : nil
                case "aborted", "cancelled", "interrupted":
                    result.status = .interrupted
                    result.completionAt = nil
                case "error", "failed":
                    result.status = .failed
                    result.completionAt = nil
                default:
                    result.status = .history
                    result.completionAt = nil
                }
                continue
            }
            guard let role = row["role"] as? String, let message = row["message"] as? Object,
                  let blocks = message["content"] as? [Object] else { continue }
            let text = blocks.compactMap { $0["type"] as? String == "text" ? $0["text"] as? String : nil }
                .joined(separator:"\n")
            if role == "user" {
                if result.firstRequest.isEmpty { result.firstRequest = cleaned(text,120) }
                hasPrompt = true
                result.request = sessionExcerpt(text)
                result.response = ""
                result.status = .working
                result.completionAt = nil
            } else if role == "assistant", hasPrompt, result.status == .working, !text.isEmpty {
                result.response = sessionExcerpt(text)
            }
        }
        return hasPrompt ? result : nil
    }
}

private enum CursorConversationStore {
    struct Question {
        let since: Double
        let detail: String
    }

    private struct Roster: Decodable {
        let agentId: String
        let latestRootBlobId: String
    }

    static func question(in url: URL, id: String) -> Question? {
        guard let db = try? Database(url),
              let metadata = try? db.rows("SELECT value FROM meta WHERE key = '0'").first?.first,
              let metadataBytes = decodeHex(metadata),
              let roster = try? JSONDecoder().decode(Roster.self,from:Data(metadataBytes)),
              roster.agentId.lowercased() == id,
              let blob = try? db.prepare("SELECT hex(data) FROM blobs WHERE id = ?") else { return nil }

        func readBlob(_ id: String) -> [Field] {
            guard id.utf8.count == 64, let hex = try? blob.firstRow(id)?.first,
                  let binary = decodeHex(hex) else { return [] }
            return fields(binary[...])
        }

        // The current root references a turn, whose step list includes unsent tool results.
        let root = readBlob(roster.latestRootBlobId)
        guard let turnID = root.last(where:{ $0.number == 8 })?.reference,
              let turnBytes = readBlob(turnID).first(where:{ $0.number == 1 })?.bytes else { return nil }
        for step in fields(turnBytes).reversed() where step.number == 2 {
            guard let stepID = step.reference,
                  let callBytes = readBlob(stepID).first(where:{ $0.number == 2 })?.bytes else { continue }
            let call = fields(callBytes)
            guard let questionBytes = call.first(where:{ $0.number == 23 })?.bytes,
                  let started = call.first(where:{ $0.number == 59 })?.integer, started > 0,
                  !call.contains(where:{ $0.number == 60 }) else { continue }
            let question = fields(questionBytes)
            guard !question.contains(where:{ $0.number == 2 }),
                  let input = question.first(where:{ $0.number == 1 })?.bytes else { continue }
            let arguments = fields(input)
            let prompts = arguments.filter { $0.number == 2 }.compactMap { field in
                field.bytes.flatMap { fields($0).first(where:{ $0.number == 2 })?.string }
            }
            let detail = prompts.isEmpty ? arguments.first(where:{ $0.number == 1 })?.string : prompts.joined(separator:"\n")
            return Question(since:Double(started) / 1000,detail:sessionExcerpt(detail))
        }
        return nil
    }

    private struct Field {
        let number: UInt64
        var bytes: ArraySlice<UInt8>?
        var integer: UInt64?
        var string: String? { bytes.flatMap { String(bytes:$0,encoding:.utf8) } }
        var reference: String? {
            guard let bytes, bytes.count == 32 else { return nil }
            return bytes.map { String(format:"%02x",$0) }.joined()
        }
    }

    // Cursor's store uses protobuf wire fields. Only varints and byte fields carry data we use.
    private static func fields(_ bytes: ArraySlice<UInt8>) -> [Field] {
        var index = bytes.startIndex
        func varint() -> UInt64? {
            var value: UInt64 = 0
            for shift in stride(from:0,through:63,by:7) where index < bytes.endIndex {
                let byte = bytes[index]
                index += 1
                if shift == 63 && byte > 1 { return nil }
                value |= UInt64(byte & 0x7F) << shift
                if byte < 128 { return value }
            }
            return nil
        }

        var result: [Field] = []
        while index < bytes.endIndex {
            guard let tag = varint(), tag >> 3 > 0 else { return [] }
            switch tag & 7 {
            case 0:
                guard let value = varint() else { return [] }
                result.append(Field(number:tag >> 3,integer:value))
            case 2:
                guard let length = varint(), length <= UInt64(bytes.endIndex - index) else { return [] }
                let end = index + Int(length)
                result.append(Field(number:tag >> 3,bytes:bytes[index..<end]))
                index = end
            case 1, 5:
                index += tag & 7 == 1 ? 8 : 4
                if index > bytes.endIndex { return [] }
            default:
                return []
            }
        }
        return result
    }

    private static func decodeHex(_ text: String) -> [UInt8]? {
        let digits = Array(text.utf8)
        guard digits.count.isMultiple(of:2) else { return nil }
        func nibble(_ digit: UInt8) -> UInt8? {
            switch digit {
            case 48...57: digit - 48
            case 65...70: digit - 55
            case 97...102: digit - 87
            default: nil
            }
        }
        var result: [UInt8] = []
        result.reserveCapacity(digits.count / 2)
        for index in stride(from:0,to:digits.count,by:2) {
            guard let high = nibble(digits[index]), let low = nibble(digits[index+1]) else { return nil }
            result.append((high << 4) | low)
        }
        return result
    }
}
