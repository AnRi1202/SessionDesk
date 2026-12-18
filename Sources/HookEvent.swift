import Foundation
import Darwin

/// 秘密情報を伏せる正規表現。一覧の抜粋とフックの受け口で共通に使う。
let secretRedactPattern = #"(?i)\b(?:sk-[\w-]{15,}|gh[pousr]_[\w]{15,}|bearer\s+\S+|(?:api[_-]?key|password|token)\s*[:=]\s*\S+)"#

/// フックの受け口が1行ずつ追記するイベント。本文は短く切り、秘密情報を伏せてから保存する。
struct HookEvent: Codable, Sendable, Equatable {
    /// "claude" か "codex"
    var source: String
    /// hook_event_name。Codex の notify は "agent-turn-complete"
    var event: String
    var session: String
    /// 受け取った時刻（UNIX 秒）
    var at: Double
    var cwd: String?
    var transcript: String?
    var message: String?
    var tool: String?
    /// Notification の notification_type、SessionEnd の reason
    var kind: String?

    var date: Date { Date(timeIntervalSince1970:at) }

    /// 照合に使うID。transcript のファイル名がUUIDで終わるときはそれも使う。
    var sessionKeys: [String] {
        var keys = [source + "/" + session]
        if let transcript {
            let name = ((transcript as NSString).lastPathComponent as NSString).deletingPathExtension
            let tail = String(name.suffix(36))
            if UUID(uuidString:tail) != nil, tail.lowercased() != session.lowercased() { keys.append(source + "/" + tail.lowercased()) }
        }
        return keys
    }
}

enum HookEvents {
    /// 導入したフックを見分ける目印。受け口の実行ファイル名でもある。
    static let marker = "sessiondesk-hook"
    static let retentionDays = 7
    static let textLimit = 300
    static let inputLimit = 8 << 20
    private static let redactor = try! NSRegularExpression(pattern:secretRedactPattern)

    static func directory(home: URL) -> URL {
        home.appendingPathComponent("Library/Application Support/Session Desk/hook-events",isDirectory:true)
    }

    /// 1日1ファイル（UTC）。古いファイルは日付で掃除する。
    static func fileName(for date: Date) -> String {
        var calendar = Calendar(identifier:.gregorian)
        calendar.timeZone = TimeZone(identifier:"UTC")!
        let parts = calendar.dateComponents([.year,.month,.day],from:date)
        return String(format:"events-%04d-%02d-%02d.jsonl",parts.year ?? 0,parts.month ?? 0,parts.day ?? 0)
    }

    /// 本文を短く切り、秘密情報を伏せる。
    static func redact(_ value: String?, limit: Int = textLimit) -> String? {
        guard let value else { return nil }
        var text = value.count > limit * 4 ? String(value.prefix(limit * 4)) : value
        let ns = text as NSString
        text = redactor.stringByReplacingMatches(in:text,range:NSRange(location:0,length:ns.length),withTemplate:"•••")
        text = text.split(whereSeparator:{ $0.isWhitespace }).joined(separator:" ")
        guard !text.isEmpty else { return nil }
        return text.count > limit ? String(text.prefix(limit)) + "…" : text
    }

    /// フック（stdin の JSON）または Codex の notify（最後の引数の JSON）から必要な項目だけを抜き出す。
    static func parse(arguments: [String], input: Data, now: Date = Date()) -> HookEvent? {
        var payload: [String:Any]?
        if !input.isEmpty, input.count <= inputLimit {
            payload = (try? JSONSerialization.jsonObject(with:input)) as? [String:Any]
        }
        if payload == nil, let last = arguments.last, last.hasPrefix("{") {
            payload = (try? JSONSerialization.jsonObject(with:Data(last.utf8))) as? [String:Any]
        }
        guard let payload else { return nil }
        func text(_ key: String) -> String? {
            guard let value = payload[key] as? String, !value.isEmpty else { return nil }
            return value
        }
        let hint = arguments.first ?? ""
        var source = hint.hasPrefix("codex") ? "codex" : "claude"
        let event: String
        let session: String?
        var message: String?
        if text("type") == "agent-turn-complete" {
            source = "codex"
            event = "agent-turn-complete"
            session = text("thread-id")
            message = text("last-assistant-message")
        } else {
            guard let name = text("hook_event_name") else { return nil }
            event = name
            session = text("session_id")
            message = text("message") ?? text("last_assistant_message")
        }
        guard let session, session.count <= 200 else { return nil }
        let transcript = text("transcript_path")
        // Codex が Claude の設定を取り込んだ場合も、記録の場所で取得元を判断する
        if let transcript {
            if transcript.contains("/.codex/") { source = "codex" } else if transcript.contains("/.claude/") { source = "claude" }
        }
        return HookEvent(source:source,event:String(event.prefix(60)),session:session,at:now.timeIntervalSince1970,
                         cwd:text("cwd").map { String($0.prefix(1000)) },
                         transcript:transcript.map { String($0.prefix(1000)) },
                         message:redact(message),tool:redact(text("tool_name"),limit:80),
                         kind:redact(text("notification_type") ?? text("reason"),limit:60))
    }

    /// ファイルをロックして1行追記する。失敗しても呼び出し元を止めない。
    @discardableResult
    static func append(_ event: HookEvent, to directory: URL) -> Bool {
        guard var line = try? JSONEncoder().encode(event) else { return false }
        line.append(10)
        try? FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true,
                                                 attributes:[.posixPermissions:0o700])
        let path = directory.appendingPathComponent(fileName(for:event.date)).path
        let fd = open(path,O_RDWR | O_APPEND | O_CREAT | O_CLOEXEC | O_NOFOLLOW,0o600)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        guard flock(fd,LOCK_EX) == 0 else { return false }
        defer { flock(fd,LOCK_UN) }
        // 途中で終わった行があれば、次の行と混ざらないよう改行を足す
        var info = stat()
        if fstat(fd,&info) == 0, info.st_size > 0 {
            var last: UInt8 = 0
            if pread(fd,&last,1,info.st_size - 1) == 1, last != 10 { line.insert(10,at:0) }
        }
        return line.withUnsafeBytes { buffer in
            var offset = 0
            while offset < buffer.count {
                let written = write(fd,buffer.baseAddress! + offset,buffer.count - offset)
                if written <= 0 { return false }
                offset += written
            }
            return true
        }
    }

    /// 保存期間を過ぎた日のファイルを消す。対象はこの形式のファイルだけ。
    static func prune(_ directory: URL, now: Date = Date()) {
        let keep = Set((0..<retentionDays).map { fileName(for:now.addingTimeInterval(-Double($0) * 86400)) })
        let names = (try? FileManager.default.contentsOfDirectory(atPath:directory.path)) ?? []
        for name in names where name.range(of:#"^events-[0-9]{4}-[0-9]{2}-[0-9]{2}\.jsonl$"#,options:.regularExpression) != nil && !keep.contains(name) {
            // 時計が戻った場合に未来の日付を消さない
            if name > fileName(for:now) { continue }
            try? FileManager.default.removeItem(at:directory.appendingPathComponent(name))
        }
    }
}
