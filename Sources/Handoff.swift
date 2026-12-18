import Foundation
import Darwin

enum Handoff {
    enum Failure: LocalizedError {
        case session, empty, expired, hidden

        var errorDescription: String? {
            switch self {
            case .session: "作業フォルダのある Mac のセッションを選んでください。"
            case .empty: "引き継ぎメモを入力してください。48 KB まで保存できます。"
            case .hidden: "引き継ぎメモを作成するには「プレビューを隠す」をオフにしてください。"
            case .expired: "この引き継ぎメモの確認をもう一度開いてください。"
            }
        }
    }

    struct Choice: Encodable, Identifiable {
        let id, title: String

        init(_ item: Session) {
            id = item.id
            title = item.title + " · " + item.origin
        }
    }

    struct Selection: Identifiable {
        let id = UUID()
        var sessionID: String? = nil
        var usageSource: String? = nil
    }

    struct Route: Equatable {
        let sourceID, targetID: String
        let requiresLimit: Bool
    }

    struct Draft: Identifiable {
        let id = UUID()
        let item: Session
        let usageSource: String?
        let route: Route?
        let target: String?
        let targetService: String?
        let memo: String
        var folder: String { item.folder }
    }

    struct Message: Equatable {
        let role, text: String
    }

    struct Excerpt {
        var request = ""
        var messages: [Message] = []
        var files: [String] = []
    }

    static func supports(_ item: Session) -> Bool {
        !item.remote && !item.isLink && item.app != .grok && item.folder.hasPrefix("/") &&
            UUID(uuidString:item.key.hasPrefix("local_") ? String(item.key.dropFirst(6)) : item.key) != nil
    }

    private static func quotaAccount(_ item: Session) -> String? {
        guard let account = item.accountID, !account.isEmpty, !account.contains("/") else { return nil }
        return account
    }

    static func matches(_ item: Session, source: Quota) -> Bool {
        guard supports(item), item.app.rawValue == source.name else { return false }
        guard item.app == .codex || item.app == .claude, !source.account.isEmpty else { return true }
        return quotaAccount(item) == source.account
    }

    static func manualSource(_ item: Session, in rows: [Quota], now: Double) -> Quota {
        let account = quotaAccount(item)
        let matching = rows.filter { matches(item,source:$0) }
        if let limit = matching.first(where:{ $0.exhausted(at:now) }) { return limit }
        if let current = matching.first(where:{ $0.account == account }) { return current }
        // ログイン先が不明な行では、同じサービスのアカウントを推測しない。
        return Quota(name:item.app.rawValue,meters:[],observed:now,account:account ?? "")
    }

    static func markdown(_ item: Session, excerpt: Excerpt) -> String {
        let unknown = "記録からは確認できません。"
        let replies = excerpt.messages.filter { $0.role == "assistant" }.suffix(3).map(\.text)
        let progress = replies.isEmpty && item.status != .waiting ? item.detail : replies.joined(separator:"\n\n")
        let notes = replies.reversed().flatMap { $0.components(separatedBy:.newlines) }
            .map { $0.trimmingCharacters(in:CharacterSet(charactersIn:"#-*> \t")) }
        let pending = item.status == .waiting && !item.detail.isEmpty ? item.detail :
            notes.first { $0.hasPrefix("未完了:") || $0.hasPrefix("未完了：") || $0.hasPrefix("残りの作業:") } ?? unknown
        let next = item.status == .waiting ? "対応待ちの内容を確認してから作業を再開する。" :
            notes.first { $0.hasPrefix("次の作業:") || $0.hasPrefix("次の作業：") || $0.hasPrefix("次にやること:") } ??
            "元の依頼と直近の記録を照合し、残っている作業を確認する。"
        var request = excerpt.request
        if let latest = excerpt.messages.last(where:{ $0.role == "user" })?.text, latest != request {
            request += "\n\n### 直近の追加依頼\n\n" + latest
        }
        var seen = Set<String>()
        let files = excerpt.files.filter { !$0.isEmpty && seen.insert($0).inserted }
        func section(_ title: String, _ value: String) -> String {
            let text = cleaned(value,2500,preserveLines:true)
            return "## \(title)\n\n" + (text.isEmpty ? unknown : text)
        }
        return [
            "# 引き継ぎメモ",
            "- 元のセッション: \(item.sourceLabel) · \(item.key)\n- 作業フォルダ: \(item.folder)",
            section("元の依頼",request),
            section("ここまでにやったこと",progress),
            section("未完了のこと",pending),
            section("変更したファイル",files.prefix(24).map { "- " + String($0.prefix(240)) }.joined(separator:"\n")),
            section("次にやること",next)
        ].joined(separator:"\n\n") + "\n"
    }

    // JSONL の先頭から元の依頼、末尾から直近のやり取りと編集結果を読む。
    static func excerpt(from file: URL, under root: URL, channel: Channel) -> Excerpt {
        let url = file.resolvingSymlinksInPath().standardizedFileURL
        let base = root.resolvingSymlinksInPath().standardizedFileURL
        guard url.path.hasPrefix(base.path + "/"), url.pathExtension == "jsonl",
              (try? url.resourceValues(forKeys:[.isRegularFileKey]).isRegularFile) == true,
              let handle = try? FileHandle(forReadingFrom:url) else { return Excerpt() }
        defer { try? handle.close() }
        func rows(offset: UInt64, count: Int) -> [Object] {
            guard (try? handle.seek(toOffset:offset)) != nil,
                  let data = try? handle.read(upToCount:count) else { return [] }
            let lines = data.split(separator:10,omittingEmptySubsequences:false)
            return lines.dropFirst(offset > 0 ? 1 : 0).compactMap { line in
                try? JSONSerialization.jsonObject(with:line) as? Object
            }
        }
        let end = (try? handle.seekToEnd()) ?? 0
        let firstRequest = rows(offset:0,count:32_768).lazy.compactMap { message($0,channel:channel) }.first { $0.role == "user" }?.text
        let tail = rows(offset:end > 131_072 ? end - 131_072 : 0,count:131_072)
        var messages: [Message] = []
        for row in tail {
            guard let entry = message(row,channel:channel), !messages.suffix(2).contains(entry) else { continue }
            messages.append(entry)
        }
        return Excerpt(request:firstRequest ?? "",messages:Array(messages.suffix(8)),files:changedFiles(tail,channel:channel))
    }

    private static func message(_ row: Object, channel: Channel) -> Message? {
        let role: String
        let body: Any?
        if channel == .codex {
            guard let payload = row["payload"] as? Object else { return nil }
            if row["type"] as? String == "response_item", payload["type"] as? String == "message" {
                role = payload["role"] as? String ?? ""
                body = payload["content"]
            } else if row["type"] as? String == "event_msg", let type = payload["type"] as? String,
                      type == "user_message" || type == "agent_message" {
                role = type == "user_message" ? "user" : "assistant"
                body = payload["message"]
            } else { return nil }
        } else {
            guard row["isSidechain"] as? Bool != true, row["isMeta"] as? Bool != true else { return nil }
            role = (row["role"] ?? row["type"]) as? String ?? ""
            body = (row["message"] as? Object)?["content"]
        }
        guard role == "user" || role == "assistant" else { return nil }
        let blocks = body as? [Object] ?? []
        let text = body as? String ?? blocks.compactMap { block -> String? in
            guard let type = block["type"] as? String, ["text","input_text","output_text"].contains(type) else { return nil }
            return block["text"] as? String
        }.joined(separator:"\n")
        let clean = text.trimmingCharacters(in:.whitespacesAndNewlines)
        guard !clean.isEmpty, role != "user" || !clean.hasPrefix("<") && !clean.hasPrefix("# AGENTS.md") else { return nil }
        return Message(role:role,text:String(clean.prefix(1400)))
    }

    private static func changedFiles(_ rows: [Object], channel: Channel) -> [String] {
        var edits: [String:String] = [:]
        var files: [String] = []
        for row in rows {
            if channel == .codex, let payload = row["payload"] as? Object,
               payload["type"] as? String == "custom_tool_call_output", let output = payload["output"] as? String,
               output.hasPrefix("Success. Updated the following files:") {
                files += output.split(separator:"\n").compactMap { line in
                    guard ["A ","M ","D "].contains(where:{ line.hasPrefix($0) }) else { return nil }
                    return String(line.dropFirst(2))
                }
            }
            for block in (row["message"] as? Object)?["content"] as? [Object] ?? [] {
                if block["type"] as? String == "tool_use", let name = block["name"] as? String,
                   ["Edit","Write","MultiEdit"].contains(name), let id = block["id"] as? String,
                   let input = block["input"] as? Object, let path = input["file_path"] as? String {
                    edits[id] = path
                } else if block["type"] as? String == "tool_result", let id = block["tool_use_id"] as? String,
                          let path = edits.removeValue(forKey:id), block["is_error"] as? Bool != true {
                    files.append(path)
                }
            }
        }
        var seen = Set<String>()
        return files.reversed().filter { seen.insert($0).inserted }.prefix(24).map { String($0.prefix(240)) }
    }

    static func save(_ memo: String, for item: Session, home: URL, now: Date = Date()) throws -> URL {
        guard supports(item) else { throw Failure.session }
        guard !memo.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty, memo.utf8.count <= 48_000 else {
            throw Failure.empty
        }
        let directory = home.appendingPathComponent("Library/Application Support/Session Desk/Handoffs",isDirectory:true)
        let fm = FileManager.default
        try fm.createDirectory(at:directory,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
        guard (try directory.resourceValues(forKeys:[.fileResourceTypeKey])).fileResourceType == .directory else {
            throw CocoaError(.fileWriteInvalidFileName)
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier:"en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT:0)
        formatter.dateFormat = "yyyyMMdd-HHmmss-SSS"
        let stamp = formatter.string(from:now)
        for index in 0..<100 {
            let serial = index == 0 ? "" : "-\(index + 1)"
            let file = directory.appendingPathComponent("\(stamp)\(serial)-\(item.key).md")
            let descriptor = Darwin.open(file.path,O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW,0o600)
            if descriptor == -1 {
                if errno == EEXIST { continue }
                throw POSIXError(POSIXErrorCode(rawValue:errno) ?? .EIO)
            }
            let handle = FileHandle(fileDescriptor:descriptor,closeOnDealloc:true)
            do {
                try handle.write(contentsOf:Data(memo.utf8))
                try handle.close()
                return file
            } catch {
                try? handle.close()
                try? fm.removeItem(at:file)
                throw error
            }
        }
        throw CocoaError(.fileWriteFileExists)
    }

    static func terminal(for target: Quota, folder: String, home: URL,
                         exists: (String) -> Bool = FileManager.default.isExecutableFile(atPath:)) throws -> TerminalLaunch {
        switch target.name {
        case "Codex","Claude":
            guard let profile = target.profile, profile.ready, profile.provider.rawValue == target.name else { throw OpenError.profile }
            return try TerminalLaunch(profile:profile,folder:folder,home:home.path,exists:exists)
        case "Antigravity","Cursor":
            return try TerminalLaunch(session:nil,channel:target.name == "Cursor" ? .cursor : .gravity,
                                      folder:folder,home:home.path,exists:exists)
        default: throw OpenError.invalid
        }
    }
}

extension Desk {
    func handoffChoices(usageSource: String) throws -> [Handoff.Choice] {
        let now = Date().timeIntervalSince1970
        let rows = allUsage
        guard let source = rows.first(where:{ $0.id == usageSource }), source.exhausted(at:now) else {
            throw OpenError.usageChanged
        }
        let choices = snapshot.sessions.filter { isCurrentSource($0) && Handoff.matches($0,source:source) }.sorted { lhs,rhs in
            lhs.status.active == rhs.status.active ? lhs.updated > rhs.updated : lhs.status.active
        }
        return choices.map(Handoff.Choice.init)
    }

    private func handoffRoute(_ item: Session, usageSource: String?) throws -> (Handoff.Route,Quota)? {
        let now = Date().timeIntervalSince1970
        let rows = allUsage
        let source: Quota
        if let usageSource {
            guard let quota = rows.first(where:{ $0.id == usageSource }), quota.exhausted(at:now),
                  Handoff.matches(item,source:quota) else {
                throw OpenError.usageChanged
            }
            source = quota
        } else {
            source = Handoff.manualSource(item,in:rows,now:now)
        }
        let requiresLimit = usageSource != nil || source.exhausted(at:now)
        let hasAccount = item.accountID.map { !$0.isEmpty && !$0.contains("/") } ?? false
        let candidates = hasAccount && requiresLimit ? rows : rows.filter { $0.name != source.name }
        guard let target = Usage.alternative(for:source,in:candidates,now:now,requiresLimit:requiresLimit) else { return nil }
        return (Handoff.Route(sourceID:source.id,targetID:target.id,requiresLimit:requiresLimit),target)
    }

    func prepareHandoff(sessionID: String, usageSource: String?) async throws -> Handoff.Draft {
        guard !privateView else { throw Handoff.Failure.hidden }
        guard let item = snapshot.sessions.first(where:{ $0.id == sessionID }),
              isCurrentSource(item), Handoff.supports(item) else { throw Handoff.Failure.session }
        let proposal = try handoffRoute(item,usageSource:usageSource)
        let excerpt = await scanner.handoffExcerpt(item)
        try Task.checkCancellation()
        guard !privateView else { throw Handoff.Failure.hidden }
        let memo = Handoff.markdown(item,excerpt:excerpt)
        let target = proposal.map { Usage.recommendationName($0.1,names:usageNames) }
        return Handoff.Draft(item:item,usageSource:usageSource,route:proposal?.0,target:target,
                             targetService:proposal?.1.name,memo:memo)
    }

    func saveHandoff(_ draft: Handoff.Draft, memo: String) throws -> URL {
        guard !privateView else { throw Handoff.Failure.hidden }
        return try Handoff.save(memo,for:draft.item,home:scanner.home)
    }

    func openHandoff(_ draft: Handoff.Draft) throws {
        guard !privateView else { throw Handoff.Failure.hidden }
        guard let item = snapshot.sessions.first(where:{ $0.id == draft.item.id }),
              isCurrentSource(item), Handoff.supports(item), item.folder == draft.folder,
              item.accountID == draft.item.accountID else { throw Handoff.Failure.session }
        var isDirectory: ObjCBool = false
        guard !item.folder.utf8.contains(0), FileManager.default.fileExists(atPath:item.folder,isDirectory:&isDirectory),
              isDirectory.boolValue else { throw OpenError.directory }
        guard let (route,target) = try handoffRoute(item,usageSource:draft.usageSource), route == draft.route else {
            throw OpenError.usageChanged
        }
        let home = scanner.home
        if let profile = target.profile { try profile.validate(resume:nil,home:home) }
        try Handoff.terminal(for:target,folder:item.folder,home:home).run()
    }
}
