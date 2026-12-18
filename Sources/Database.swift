import Foundation
import SQLite3

enum ReadError: Error { case missing, database, format }

/// SELECT だけを許し、ライターがいる DB の WAL は無視しない。
final class Database {
    private var handle: OpaquePointer?
    init(_ url: URL) throws {
        let files = FileManager.default
        guard files.fileExists(atPath: url.path) else { throw ReadError.missing }
        let flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_URI | SQLITE_OPEN_NOMUTEX
        // WAL モードで正常に閉じた DB に -shm を新規作成させない
        let frozen = !files.fileExists(atPath: url.path + "-wal")
        let path = url.absoluteString + (frozen ? "?immutable=1" : "?mode=ro")
        guard sqlite3_open_v2(path, &handle, flags, nil) == SQLITE_OK else { throw ReadError.database }
        sqlite3_busy_timeout(handle, 200)
    }
    deinit { sqlite3_close_v2(handle) }

    final class Statement {
        private let owner: Database
        private var handle: OpaquePointer?
        init(_ owner: Database, _ query: String) throws {
            self.owner = owner
            guard sqlite3_prepare_v2(owner.handle,query,-1,&handle,nil) == SQLITE_OK else { throw ReadError.database }
            guard sqlite3_stmt_readonly(handle) != 0 else {
                sqlite3_finalize(handle)
                handle = nil
                throw ReadError.database
            }
        }
        deinit { sqlite3_finalize(handle) }

        func firstRow(_ bindings: String...) throws -> [String]? {
            sqlite3_reset(handle)
            sqlite3_clear_bindings(handle)
            for (index, value) in bindings.enumerated() {
                sqlite3_bind_text(handle,Int32(index + 1),value,-1,unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            }
            switch sqlite3_step(handle) {
            case SQLITE_DONE: return nil
            case SQLITE_ROW:
                return (0..<sqlite3_column_count(handle)).map { col in
                    sqlite3_column_text(handle,col).map { String(cString:$0) } ?? ""
                }
            default: throw ReadError.database
            }
        }
    }

    func prepare(_ query: String) throws -> Statement {
        try Statement(self,query)
    }

    func rows(_ query: String, id: String? = nil) throws -> [[String]] {
        var result = [[String]]()
        try forEachRow(query,id:id) { result.append($0) }
        return result
    }

    func forEachRow(_ query: String, id: String? = nil, _ visit: ([String]) throws -> Void) throws {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(handle,query,-1,&statement,nil) == SQLITE_OK else { throw ReadError.database }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_stmt_readonly(statement) != 0 else { throw ReadError.database }
        if let id {
            sqlite3_bind_text(statement,1,id,-1,unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        }
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_DONE: return
            case SQLITE_ROW:
                try visit((0..<sqlite3_column_count(statement)).map { col in
                    sqlite3_column_text(statement,col).map { String(cString:$0) } ?? ""
                })
            default: throw ReadError.database
            }
        }
    }
}

func codexState(_ status: String) -> StateTag {
    switch status {
    case "inProgress": .working
    case "completed": .replied
    case "interrupted": .interrupted
    case "failed": .failed
    default: .history
    }
}

struct CodexInputRequest: Sendable {
    let since: Double
    let approval: Bool
    let detail: String
}

struct CodexRolloutTurn: Sendable {
    let id: String
    let status: StateTag
    let time: Double
    var startedAt: Double?
    var response: String? = nil
    var wait: CodexInputRequest? = nil

    func supersedes(id: String, status: StateTag, projectedAt: Double, threadUpdatedAt: Double) -> Bool {
        if self.id == id { return status == .working && self.status != .working }
        if status == .working && startedAt == nil { return false }
        if let startedAt, projectedAt == 0 {
            // 古い DB の更新時刻には、新しいプロンプト自体の更新も含まれる。
            return startedAt > 0 && floor(startedAt) >= floor(threadUpdatedAt)
        }
        return (startedAt ?? time) > (projectedAt > 0 ? projectedAt : threadUpdatedAt)
    }
}

struct CodexTurnCache: Sendable {
    let turnID: String
    let status: StateTag
    let completedAt: Double
    let startedAt: Double
    let detail: String
    let request: String
}

struct CodexBaseRow: Sendable {
    let item: Session
    let rawPreview: String
    let rolloutPath: String
    let nativeUnread: Bool
    let includeTurn: Bool
    let stamp: Double
    let turn: String
    let completion: Double
    let projectedAt: Double
}

struct CodexDirectoryCache: Sendable {
    let stateStamp: SQLiteStamp
    let historyStamp: SQLiteStamp?
    let rows: [CodexBaseRow]
    let turns: [String:CodexTurnCache]
    let subagents: [String:[CodexSubagentBaseRow]]
}

struct CodexRolloutCacheEntry: Sendable {
    let stamp: FileStamp
    let turn: CodexRolloutTurn?
    let modified: Date
    let extended: Bool
}

struct GravityRow: Sendable {
    let session: Session
    let authoritative: Bool
}

struct GravityCacheEntry: Sendable {
    let stamp: SQLiteStamp
    let rows: [GravityRow]
}

private let codexAsyncInput = "request_user_input_async"
private let codexQuestionReply = "send_user_message_question_reply"

private func codexToolObject(_ value: Any?) -> Object? {
    if let object = value as? Object { return object }
    guard let text = value as? String else { return nil }
    return (try? JSONSerialization.jsonObject(with:Data(text.utf8))) as? Object
}

private func codexQuestionReplies(_ payload: Object) -> [(call: String, index: Int)] {
    guard payload["role"] as? String == "user", let content = payload["content"] as? [Object] else { return [] }
    let opening = "<\(codexQuestionReply)>"
    let closing = "</\(codexQuestionReply)>"
    return content.flatMap { block -> [(String,Int)] in
        guard block["type"] as? String == "input_text",
              let text = (block["text"] as? String)?.trimmingCharacters(in:.whitespacesAndNewlines),
              text.hasPrefix(opening), text.hasSuffix(closing),
              let answers = (try? JSONSerialization.jsonObject(
                with:Data(text.dropFirst(opening.count).dropLast(closing.count).utf8))) as? [Object] else { return [] }
        return answers.compactMap { reply in
            guard let id = reply["questionItemId"] as? String,
                  let key = (try? JSONSerialization.jsonObject(with:Data(id.utf8))) as? [Any],
                  key.count == 3, key[0] as? String == codexAsyncInput,
                  let call = key[1] as? String, let index = key[2] as? Int else { return nil }
            return (call,index)
        }
    }
}

private func parseCodexRollout(_ url: URL, extended: Bool) -> CodexRolloutTurn? {
    // 最後に開始したターンを選ぶ。古いターンの終了が遅れて追記されることがある。
    let turnMarker = Data("\"turn_id\"".utf8)
    let callMarker = Data("\"call_id\"".utf8)
    let replyMarker = Data(codexQuestionReply.utf8)
    let acceptedMarker = Data("accepted".utf8)
    let asyncMarker = Data(codexAsyncInput.utf8)
    var endings: [String:CodexRolloutTurn] = [:]
    var latestEnd: CodexRolloutTurn?
    var answered = Set<String>()
    var asyncAnswers: [String:Set<Int>] = [:]
    var wait: CodexInputRequest?
    var asyncWait: CodexInputRequest?
    let shortTail = Usage.tail(url)
    let turnEvents = ["task_started","task_complete","turn_aborted"]
    let eventMarker = Data("\"event_msg\"".utf8)
    let startMarker = Data("task_started".utf8)
    let hasStart = shortTail.contains { $0.range(of:turnMarker) != nil && $0.range(of:eventMarker) != nil &&
        $0.range(of:startMarker) != nil }
    let hasAsyncInput = shortTail.contains { $0.range(of:callMarker) != nil && $0.range(of:asyncMarker) != nil }
    // 質問より前のターン開始や、大きな出力に埋もれたターン終了を探す。
    let lines = !hasStart && (hasAsyncInput || extended) ? Usage.tail(url,size:4 * 1024 * 1024) : shortTail
    for line in lines.reversed() where line.range(of:turnMarker) != nil || line.range(of:callMarker) != nil ||
        line.range(of:replyMarker) != nil {
        guard let event = (try? JSONSerialization.jsonObject(with:line)) as? Object,
              let payload = event["payload"] as? Object, let kind = payload["type"] as? String else { continue }
        let timestamp = Usage.epoch(event["timestamp"])
        let time = timestamp.isFinite ? max(0,timestamp) : 0
        if event["type"] as? String == "response_item" {
            if kind == "message", line.range(of:replyMarker) != nil {
                for reply in codexQuestionReplies(payload) { asyncAnswers[reply.call,default:[]].insert(reply.index) }
            }
            guard let callID = payload["call_id"] as? String, !callID.isEmpty else { continue }
            if kind == "function_call_output" {
                // 非同期ツールの accepted は質問を表示したという受付結果。
                if line.range(of:acceptedMarker) == nil || codexToolObject(payload["output"])?["accepted"] as? Bool != true {
                    answered.insert(callID)
                }
            } else if kind == "function_call", !answered.contains(callID), let name = payload["name"] as? String {
                if name == codexAsyncInput, asyncWait == nil {
                    let questions = codexToolObject(payload["arguments"])?["questions"] as? [Object] ?? []
                    let pending = questions.enumerated().filter { asyncAnswers[callID]?.contains($0.offset) != true }
                    if !pending.isEmpty {
                        let detail = pending.compactMap { $0.element["title"] as? String }.joined(separator:"\n")
                        asyncWait = CodexInputRequest(since:time,approval:false,detail:sessionExcerpt(detail))
                        if wait == nil { wait = asyncWait }
                    }
                } else if wait == nil, name == "request_user_input" || name == "request_permissions" {
                    let args = codexToolObject(payload["arguments"])
                    let questions = args?["questions"] as? [Object] ?? []
                    let detail = name == "request_permissions"
                        ? (args?["reason"] as? String ?? args?["justification"] as? String ?? "")
                        : questions.compactMap { $0["question"] as? String }.joined(separator:"\n")
                    wait = CodexInputRequest(since:time,approval:name == "request_permissions",detail:sessionExcerpt(detail))
                }
            }
            continue
        }
        guard event["type"] as? String == "event_msg", let id = payload["turn_id"] as? String, !id.isEmpty,
              turnEvents.contains(kind) else { continue }
        if kind == "task_started" {
            var turn = endings[id] ?? CodexRolloutTurn(id:id,status:.working,time:time)
            turn.startedAt = time
            if turn.status == .working { turn.wait = wait }
            if turn.status == .replied { turn.wait = asyncWait }
            return turn
        }
        if endings[id] == nil {
            let turn = CodexRolloutTurn(id:id,status:kind == "turn_aborted" ? .interrupted : .replied,time:time,
                                        response:payload["last_agent_message"] as? String)
            endings[id] = turn
            if latestEnd == nil { latestEnd = turn }
        }
    }
    return latestEnd
}

extension Scanner {
    private func codexRollout(_ path: String, under root: URL, recentOnly: Bool, now: Date) -> (turn: CodexRolloutTurn?, modified: Date)? {
        guard path.hasPrefix("/"), path.hasSuffix(".jsonl") else { return nil }
        let url = URL(fileURLWithPath:path).resolvingSymlinksInPath().standardizedFileURL
        guard url.path.hasPrefix(root.path + "/") else { return nil }
        var info = stat()
        guard stat(url.path,&info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { return nil }
        let stamp = FileStamp(sec:info.st_mtimespec.tv_sec,nsec:info.st_mtimespec.tv_nsec,
                              size:info.st_size,inode:info.st_ino)
        let modified = stamp.date
        guard !recentOnly || now.timeIntervalSince(modified) <= 1800 else { return nil }
        if let cached = codexRolloutCache[url.path], cached.stamp == stamp, recentOnly || cached.extended {
            return (cached.turn,cached.modified)
        }
        let extended = !recentOnly || codexRolloutCache[url.path]?.turn?.wait != nil
        let turn = parseCodexRollout(url,extended:extended)
        codexRolloutCache[url.path] = CodexRolloutCacheEntry(stamp:stamp,turn:turn,modified:modified,extended:extended)
        return (turn,modified)
    }

    func codex() throws -> [Session] {
        let standard = home.appendingPathComponent(".codex")
        var sessions = [Session]()
        var readSource = false
        var failure: Error = ReadError.missing
        do {
            sessions = try codex(directory:standard)
            readSource = true
        } catch { failure = error }
        var seen = Set(sessions.map(\.key))
        for directory in AccountProfile.extraCodexHomes(home) {
            guard let rows = try? codex(directory:directory) else { continue }
            let identity = Usage.codexIdentity(directory:directory)
            readSource = true
            for var item in rows where seen.insert(item.key).inserted {
                item.codexProfileDirectory = directory.path
                if item.accountID == nil { item.accountID = identity?.0 }
                if let email = identity?.1.email, !email.isEmpty, identity?.0 == item.accountID { item.accountName = email }
                sessions.append(item)
            }
        }
        if codexRolloutCache.count > 400 { codexRolloutCache.removeAll(keepingCapacity:true) }
        guard readSource else { throw failure }
        return sessions
    }

    private func codex(directory dir: URL) throws -> [Session] {
        let stateURL = dir.appendingPathComponent("state_5.sqlite")
        guard let stateStamp = SQLiteStamp.read(stateURL) else {
            codexCache[dir] = nil
            throw ReadError.missing
        }
        let historyURL = dir.appendingPathComponent("thread_history_1.sqlite")
        let historyStamp = SQLiteStamp.read(historyURL)
        let rollouts = dir.appendingPathComponent("sessions").resolvingSymlinksInPath().standardizedFileURL
        let now = Date()

        let baseRows: [CodexBaseRow]
        let subagentBaseRows: [String:[CodexSubagentBaseRow]]
        if let cached = codexCache[dir], cached.stateStamp == stateStamp, cached.historyStamp == historyStamp {
            baseRows = cached.rows
            subagentBaseRows = cached.subagents
        } else {
            let db = try Database(stateURL)
            let log = historyStamp != nil ? (try? Database(historyURL)) : nil
            let unread = Set(((try? db.rows(
                "SELECT thread_id FROM thread_read_receipts WHERE first_unread_turn <> ''"
            )) ?? []).map { $0[0] })
            let turnColumns = (try? log?.rows("PRAGMA table_info(thread_turns)")) ?? []
            let completionColumn = turnColumns.contains { $0[1] == "completed_at" } ? "t.completed_at" : "NULL"
            let startColumn = turnColumns.contains { $0[1] == "started_at" } ? "t.started_at" : "NULL"
            let columns = try db.rows("PRAGMA table_info(threads)")
            let accountColumn = columns.contains { $0[1] == "creator_account_id" } ? "creator_account_id" : "NULL"
            let rolloutColumn = columns.contains { $0[1] == "rollout_path" } ? "rollout_path" : "NULL"
            let nameColumn = columns.contains { $0[1] == "name" } ? "name" : "NULL"
            let previewColumn = columns.contains { $0[1] == "preview" } ? "preview" : "title"
            let attachedFilter = columns.contains { $0[1] == "attached_thread_parent_id" } ? "AND attached_thread_parent_id IS NULL" : ""
            let originColumn = columns.contains { $0[1] == "originator" } ? "originator" : "NULL"
            // The shared app server can record terminal sessions with source = 'vscode'.
            let origin = "lower(coalesce(\(originColumn),''))"
            let cliThread = """
                (\(origin) IN ('codex-tui','codex_exec')
                 OR (source IN ('cli','exec') AND \(origin) NOT LIKE '%desktop%'))
                """
            let rows = try db.rows("""
                SELECT id,substr(coalesce(nullif(\(nameColumn),''),nullif(title,''),\(previewColumn)),1,180),
                       substr(\(previewColumn),1,600),updated_at,cwd,\(accountColumn),\(rolloutColumn),\(cliThread)
                FROM threads WHERE archived=0 \(attachedFilter)
                AND source NOT LIKE '%subagent%'
                AND (\(previewColumn)<>'' OR coalesce(\(nameColumn),'')<>'' OR \(cliThread))
                ORDER BY updated_at DESC
                """)

            let previousCache = codexCache[dir]
            let historyUnchanged = previousCache != nil && previousCache?.historyStamp == historyStamp
            let oldTurns = previousCache?.turns ?? [:]
            var nextTurns = [String:CodexTurnCache]()
            let turnMetaStmt = try? log?.prepare("""
                SELECT status, \(completionColumn), t.turn_id, \(startColumn)
                FROM thread_turns t WHERE thread_id=? ORDER BY rollout_ordinal DESC LIMIT 1
                """)
            let turnItemsStmt = try? log?.prepare("""
                SELECT
                 (SELECT substr(json_extract(item_json,'$.text'),1,2500) FROM thread_items i
                  WHERE i.thread_id=? AND i.turn_id=? AND i.item_type='agentMessage'
                  ORDER BY i.rollout_ordinal DESC LIMIT 1),
                 (SELECT substr(json_extract(item_json,'$.content[0].text'),1,2500) FROM thread_items i
                  WHERE i.thread_id=? AND i.turn_id=? AND i.item_type='userMessage'
                  ORDER BY i.rollout_ordinal DESC LIMIT 1)
                """)

            var built: [CodexBaseRow] = []
            built.reserveCapacity(rows.count)
            let cutoff = now.timeIntervalSince1970 - 604800
            for (i,r) in rows.enumerated() {
                guard UUID(uuidString:r[0]) != nil, let stamp = Double(r[3]) else { continue }
                let nativeUnread = unread.contains(r[0])
                let cli = r[7] == "1"
                let includeTurn = nativeUnread || i < 120 || stamp > cutoff
                var item = Session(channel:.codex,key:r[0],title:cleaned(r[1],100),detail:"",
                                   updated:Date(timeIntervalSince1970:stamp),status:.history,folder:r[4],request:sessionExcerpt(r[2]),
                                   accountID:r[5].isEmpty ? nil : r[5],codexCLI:cli)
                var turn = ""
                var completion = 0.0
                var projectedAt = 0.0
                if includeTurn, let turnMetaStmt {
                    if historyUnchanged, let cachedTurn = oldTurns[r[0]] {
                        item.status = cachedTurn.status
                        item.detail = cachedTurn.detail
                        if !cachedTurn.request.isEmpty { item.request = cachedTurn.request }
                        completion = cachedTurn.completedAt
                        turn = cachedTurn.turnID
                        projectedAt = max(cachedTurn.completedAt,cachedTurn.startedAt)
                        nextTurns[r[0]] = cachedTurn
                    } else if let meta = try? turnMetaStmt.firstRow(r[0]) {
                        let state = codexState(meta[0])
                        let comp = Usage.epoch(Double(meta[1]))
                        let turnID = meta[2]
                        let started = Usage.epoch(Double(meta[3]))
                        if let cachedTurn = oldTurns[r[0]],
                           cachedTurn.turnID == turnID,
                           cachedTurn.status == state,
                           cachedTurn.completedAt == comp,
                           cachedTurn.startedAt == started,
                           state != .working,
                           !cachedTurn.detail.isEmpty {
                            item.status = state
                            item.detail = cachedTurn.detail
                            if !cachedTurn.request.isEmpty { item.request = cachedTurn.request }
                            completion = comp
                            turn = turnID
                            projectedAt = max(comp,started)
                            nextTurns[r[0]] = cachedTurn
                        } else {
                            let texts = (try? turnItemsStmt?.firstRow(r[0],turnID,r[0],turnID)) ?? ["",""]
                            let detail = sessionExcerpt(texts[0])
                            let req = texts[1].isEmpty ? "" : sessionExcerpt(texts[1])
                            item.status = state
                            item.detail = detail
                            if !req.isEmpty { item.request = req }
                            completion = comp
                            turn = turnID
                            projectedAt = max(comp,started)
                            nextTurns[r[0]] = CodexTurnCache(turnID:turnID,status:state,completedAt:comp,
                                                             startedAt:started,detail:detail,request:req)
                        }
                    }
                }
                if r[6].hasPrefix("/"), r[6].hasSuffix(".jsonl") {
                    let file = URL(fileURLWithPath:r[6]).resolvingSymlinksInPath().standardizedFileURL
                    if file.path.hasPrefix(rollouts.path + "/") { item.bodySources = [file] }
                }
                built.append(CodexBaseRow(item:item,rawPreview:(includeTurn || cli) ? r[2] : "",
                                          rolloutPath:r[6],nativeUnread:nativeUnread,includeTurn:includeTurn,
                                          stamp:stamp,turn:turn,completion:completion,projectedAt:projectedAt))
            }
            let parentKeys = Set(built.map(\.item.key))
            let loadedSubagents = CodexSubagents.loadBaseRows(
                db:db,log:log,columns:columns,completionColumn:completionColumn,
                startColumn:startColumn,parentKeys:parentKeys,now:now
            )
            codexCache[dir] = CodexDirectoryCache(stateStamp:stateStamp,historyStamp:historyStamp,
                                                  rows:built,turns:nextTurns,subagents:loadedSubagents)
            baseRows = built
            subagentBaseRows = loadedSubagents
        }

        var result: [Session] = []
        result.reserveCapacity(baseRows.count)
        for base in baseRows {
            var item = base.item
            if base.rolloutPath.hasSuffix(".jsonl"), base.rolloutPath.hasPrefix(rollouts.path + "/") {
                let url = URL(fileURLWithPath:base.rolloutPath).resolvingSymlinksInPath().standardizedFileURL
                if url.path.hasPrefix(rollouts.path + "/") { item.transcript = url }
            }
            var turn = base.turn
            var completion = base.completion
            if base.includeTurn || item.codexCLI,
               let rollout = codexRollout(base.rolloutPath,under:rollouts,recentOnly:item.status != .working,now:now) {
                if let event = rollout.turn, turn.isEmpty ||
                    event.supersedes(id:turn,status:item.status,projectedAt:base.projectedAt,threadUpdatedAt:base.stamp) {
                    item.status = event.status
                    item.updated = Date(timeIntervalSince1970:max(base.stamp,event.time))
                    completion = event.time
                    let response = sessionExcerpt(event.response)
                    if turn != event.id {
                        item.detail = response
                        item.request = sessionExcerpt(base.rawPreview)
                        turn = event.id
                    } else if !response.isEmpty {
                        item.detail = response
                    }
                } else if let event = rollout.turn, event.id == turn, event.status == .replied,
                          item.status == .replied, item.detail.isEmpty {
                    item.detail = sessionExcerpt(event.response)
                }
                // ログへの追記は、スレッド索引が変わらなくても実行が続いている手掛かりになる。
                if item.status == .working,
                   rollout.turn == nil || rollout.turn?.id == turn && rollout.turn?.status == .working {
                    item.updated = max(item.updated,rollout.modified)
                }
                if let event = rollout.turn, event.id == turn, item.status == event.status, let wait = event.wait {
                    item.status = .waiting
                    item.waitingSince = wait.since > 0 ? wait.since : nil
                    item.awaitingApproval = wait.approval
                    item.awaitingAnswer = !wait.approval
                    if !wait.detail.isEmpty { item.detail = wait.detail }
                }
            }
            if item.status == .replied {
                item.completionAt = Date(timeIntervalSince1970:completion > 0 ? completion : base.stamp)
                if base.nativeUnread { item.status = .unread }
            }
            if let childBases = subagentBaseRows[item.key], !childBases.isEmpty {
                item.subagents = CodexSubagents.resolve(childBases,rollout:{ path, recentOnly in
                    codexRollout(path,under:rollouts,recentOnly:recentOnly,now:now)
                },now:now)
            }
            if item.codexCLI && item.title.isEmpty {
                guard item.status != .history else { continue }
                item.title = item.sourceLabel
            }
            result.append(item)
        }
        return result
    }

    func gravity() throws -> [Session] {
        let sources: [(String, Bool)] = [
            (".gemini/antigravity/conversation_summaries.db", false),
            (".gemini/antigravity-cli/conversation_summaries.db", true),
        ]
        var items: [String:GravityRow] = [:]
        var readSource = false
        var failure: Error = ReadError.missing
        for (relative, cli) in sources {
            do {
                let rows = try gravity(url:home.appendingPathComponent(relative),cli:cli)
                readSource = true
                for row in rows {
                    if let existing = items[row.session.key] {
                        items[row.session.key] = Self.mergeGravityRow(existing,row)
                    } else {
                        items[row.session.key] = row
                    }
                }
            } catch ReadError.missing {
                continue
            } catch {
                failure = error
            }
        }
        guard readSource else { throw failure }
        return items.values.map(\.session)
    }

    private static func mergeGravityRow(_ existing: GravityRow, _ candidate: GravityRow) -> GravityRow {
        let preferred: GravityRow
        let fallback: GravityRow
        if existing.authoritative != candidate.authoritative {
            preferred = existing.authoritative ? existing : candidate
            fallback = existing.authoritative ? candidate : existing
        } else if existing.session.status.active != candidate.session.status.active {
            preferred = existing.session.status.active ? existing : candidate
            fallback = existing.session.status.active ? candidate : existing
        } else if existing.session.updated >= candidate.session.updated {
            preferred = existing
            fallback = candidate
        } else {
            preferred = candidate
            fallback = existing
        }
        var merged = preferred.session
        if (merged.title.isEmpty || merged.title == "Antigravity"), !fallback.session.title.isEmpty {
            merged.title = fallback.session.title
        }
        if merged.detail.isEmpty, !fallback.session.detail.isEmpty {
            merged.detail = fallback.session.detail
        }
        if merged.request.isEmpty, !fallback.session.request.isEmpty {
            merged.request = fallback.session.request
        }
        if merged.folder.isEmpty, !fallback.session.folder.isEmpty {
            merged.folder = fallback.session.folder
        }
        merged.bodySources += fallback.session.bodySources.filter { !merged.bodySources.contains($0) }
        return GravityRow(session:merged,authoritative:preferred.authoritative)
    }

    private func gravity(url: URL, cli: Bool) throws -> [GravityRow] {
        guard let stamp = SQLiteStamp.read(url) else {
            gravityCache[url] = nil
            throw ReadError.missing
        }
        if let cached = gravityCache[url], cached.stamp == stamp {
            return cached.rows
        }
        let db = try Database(url)
        let columns = Set((try db.rows("PRAGMA table_info(conversation_summaries)")).compactMap { $0.count > 1 ? $0[1] : nil })
        let stepColumn = columns.contains("step_count") ? "step_count" : "0"
        let sourceColumn = columns.contains("source") ? "coalesce(source,'')" : "''"
        let projectColumn = columns.contains("project_id") ? "coalesce(project_id,'')" : "''"
        let appDirColumn = columns.contains("app_data_dir") ? "coalesce(app_data_dir,'')" : "''"
        let hasFTS = !(((try? db.rows(
            "SELECT 1 FROM sqlite_master WHERE type='table' AND name='conversations_fts'"
        )) ?? []).isEmpty)
        var archived = Set<String>()
        var bodies: [String:(user: String, agent: String)] = [:]
        if hasFTS {
            archived = Set(((try? db.rows(
                "SELECT conversation_id FROM conversations_fts WHERE chunk_index=-1 AND archived=1"
            )) ?? []).map { $0[0] })
            for row in (try? db.rows("""
                SELECT conversation_id,
                       substr(trim(user_body, char(10, 13, 32, 9)), 1, 2500),
                       substr(trim(agent_body, char(10, 13, 32, 9)), 1, 2500)
                FROM conversations_fts WHERE chunk_index>=0
                ORDER BY conversation_id, chunk_index ASC
                """)) ?? [] {
                var current = bodies[row[0]] ?? ("","")
                if !row[1].isEmpty { current.user = row[1] }
                if !row[2].isEmpty { current.agent = row[2] }
                bodies[row[0]] = current
            }
        }
        let rows = try db.rows("""
            SELECT conversation_id,title,substr(preview,1,550),
              coalesce(strftime('%s',last_modified_time),strftime('%s',substr(last_modified_time,1,19)),last_modified_time),
              workspace_uris,status,not_fully_idle,killed,\(stepColumn),
              \(sourceColumn),\(projectColumn),\(appDirColumn)
            FROM conversation_summaries WHERE coalesce(parent_conversation_id,'')=''
            ORDER BY last_modified_time DESC
            """)
        let gravityRows = rows.compactMap { r -> GravityRow? in
            guard UUID(uuidString:r[0]) != nil, !archived.contains(r[0]), let stamp = Double(r[3]) else { return nil }
            let paths = try? JSONDecoder().decode([String].self,from:Data(r[4].utf8))
            let uri = URL(string:paths?.first ?? r[4])
            let updated = Date(timeIntervalSince1970:stamp > 1e11 ? stamp/1000 : stamp)
            let upper = r[5].uppercased()
            let running = r[6] == "1" || upper.hasSuffix("RUNNING")
            let stepCount = Int(r[8]) ?? 0
            let source = r[9].uppercased()
            let projectID = r[10].lowercased()
            let appDir = r[11].lowercased()
            let isCLI: Bool
            if appDir == "antigravity-cli" || source.contains("CLI") || projectID == "default-cli-project" {
                isCLI = true
            } else if appDir == "antigravity" {
                isCLI = false
            } else {
                isCLI = cli
            }
            let authoritative = (isCLI == cli) && (!upper.isEmpty || r[6] == "1" || r[7] == "1")
            let body = bodies[r[0]]
            let requestText = sessionExcerpt(body?.user)
            let agentText = sessionExcerpt(body?.agent)
            let rawTitle = !r[1].isEmpty ? r[1] : (body?.user.isEmpty == false ? body!.user : "Antigravity")
            let title = cleaned(rawTitle,100)
            let preview = sessionExcerpt(r[2])
            let detail: String
            if !agentText.isEmpty {
                detail = agentText
            } else if !preview.isEmpty && cleaned(r[2],100) != title {
                detail = preview
            } else {
                detail = ""
            }
            let status: StateTag
            let completionAt: Date?
            if upper.contains("WAITING") {
                status = .waiting
                completionAt = nil
            } else if upper.contains("ERROR") || upper.contains("FAILED") {
                status = .failed
                completionAt = nil
            } else if r[7] == "1" || upper.contains("CANCEL") {
                status = .interrupted
                completionAt = nil
            } else if running {
                status = .working
                completionAt = nil
            } else if !upper.isEmpty && (stepCount > 0 || !agentText.isEmpty) {
                status = .replied
                completionAt = updated
            } else {
                status = .history
                completionAt = nil
            }
            let session = Session(channel:.gravity,key:r[0],title:title.isEmpty ? "Antigravity" : title,
                                  detail:detail,updated:updated,status:status,
                                  folder:uri?.isFileURL == true ? uri!.path : "",
                                  request:requestText,completionAt:completionAt,gravityCLI:isCLI,bodySources:hasFTS ? [url] : [])
            return GravityRow(session:session,authoritative:authoritative)
        }
        gravityCache[url] = GravityCacheEntry(stamp:stamp,rows:gravityRows)
        return gravityRows
    }
}
