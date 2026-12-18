import Combine
import Foundation
import OSLog
import Security

// Slack の Socket Mode で、自分との DM から操作待ちの確認と返信・承認を行う。
// 受信は外向きの WebSocket だけを使い、ポートを開けない。トークンはキーチェーンにだけ置く。

// MARK: - 受信イベントの解析

struct SlackMessageEvent: Equatable {
    let user: String
    let channel: String
    let channelType: String
    let text: String
    let ts: String
    let threadTS: String?
    /// ボット自身の投稿や編集・削除などのサブタイプ付きイベント。
    let automated: Bool
}

struct SlackAction: Equatable {
    let user: String
    let channel: String
    let messageTS: String
    let threadTS: String?
    let actionID: String
    let value: String
    let triggerID: String
}

struct SlackSubmission: Equatable {
    let user: String
    let callbackID: String
    let metadata: String
    let text: String
}

enum SlackInbound: Equatable {
    case hello
    case disconnect(String)
    case message(envelope: String, SlackMessageEvent)
    case action(envelope: String, SlackAction)
    case submission(envelope: String, SlackSubmission)
    /// 受け取りの確認だけを返すイベント。
    case other(envelope: String?)

    var envelopeID: String? {
        switch self {
        case .hello, .disconnect: nil
        case .message(let id,_), .action(let id,_), .submission(let id,_): id
        case .other(let id): id
        }
    }

    static func parse(_ data: Data) -> SlackInbound? {
        guard let root = (try? JSONSerialization.jsonObject(with:data)) as? [String:Any],
              let type = root["type"] as? String else { return nil }
        switch type {
        case "hello": return .hello
        case "disconnect": return .disconnect(root["reason"] as? String ?? "")
        default: break
        }
        let envelope = root["envelope_id"] as? String
        guard let envelope, let payload = root["payload"] as? [String:Any] else { return .other(envelope:envelope) }
        switch type {
        case "events_api":
            guard let event = payload["event"] as? [String:Any], event["type"] as? String == "message",
                  let channel = event["channel"] as? String, let ts = event["ts"] as? String else {
                return .other(envelope:envelope)
            }
            let automated = event["bot_id"] != nil || event["subtype"] != nil || event["user"] == nil
            return .message(envelope:envelope,SlackMessageEvent(
                user:event["user"] as? String ?? "",channel:channel,channelType:event["channel_type"] as? String ?? "",
                text:event["text"] as? String ?? "",ts:ts,threadTS:event["thread_ts"] as? String,automated:automated))
        case "interactive":
            let user = (payload["user"] as? [String:Any])?["id"] as? String ?? ""
            switch payload["type"] as? String {
            case "block_actions":
                let container = payload["container"] as? [String:Any]
                let message = payload["message"] as? [String:Any]
                guard let action = (payload["actions"] as? [[String:Any]])?.first,
                      let actionID = action["action_id"] as? String,
                      let channel = (payload["channel"] as? [String:Any])?["id"] as? String ?? container?["channel_id"] as? String,
                      let ts = message?["ts"] as? String ?? container?["message_ts"] as? String else {
                    return .other(envelope:envelope)
                }
                return .action(envelope:envelope,SlackAction(
                    user:user,channel:channel,messageTS:ts,threadTS:message?["thread_ts"] as? String,actionID:actionID,
                    value:action["value"] as? String ?? "",triggerID:payload["trigger_id"] as? String ?? ""))
            case "view_submission":
                guard let view = payload["view"] as? [String:Any], let callback = view["callback_id"] as? String else {
                    return .other(envelope:envelope)
                }
                let values = (view["state"] as? [String:Any])?["values"] as? [String:Any]
                let input = (values?[SlackMessages.replyBlock] as? [String:Any])?[SlackMessages.replyInput] as? [String:Any]
                return .submission(envelope:envelope,SlackSubmission(
                    user:user,callbackID:callback,metadata:view["private_metadata"] as? String ?? "",
                    text:input?["value"] as? String ?? ""))
            default: return .other(envelope:envelope)
            }
        default: return .other(envelope:envelope)
        }
    }

    /// Socket Mode の受け取り確認。応答の中身は付けない（モーダルはこれで閉じる）。
    static func acknowledgement(_ envelope: String) -> String {
        let data = (try? JSONSerialization.data(withJSONObject:["envelope_id":envelope])) ?? Data()
        return String(decoding:data,as:UTF8.self)
    }
}

/// 設定したユーザーの、ボットとの DM からのイベントだけを受け付ける。
enum SlackGate {
    static func validUserID(_ value: String) -> Bool {
        value.range(of:#"^[UW][A-Z0-9]{2,30}$"#,options:.regularExpression) != nil
    }

    static func accepts(_ event: SlackMessageEvent, userID: String) -> Bool {
        validUserID(userID) && !event.automated && event.user == userID && event.channelType == "im" && event.channel.hasPrefix("D")
    }

    static func accepts(_ action: SlackAction, userID: String, dmChannel: String?) -> Bool {
        validUserID(userID) && action.user == userID && action.channel.hasPrefix("D") &&
            dmChannel == action.channel
    }

    static func accepts(_ submission: SlackSubmission, userID: String) -> Bool {
        validUserID(userID) && submission.user == userID && submission.callbackID == SlackMessages.replyCallback
    }
}

// MARK: - リモート操作の可否と送信内容

enum SlackRemote {
    enum Kind: String, Codable {
        case approve, deny, reply
    }

    struct Capability: Equatable {
        let approve: Bool
        let reply: Bool
        let reason: String
    }

    static let openOnMac = "Slack からは送れません。Mac で開いて対応してください。"

    /// 待ちの種類と更新時刻。送る直前にこれが変わっていたら送らない。
    /// 結果の既読・未読は区別しない。Mac で結果を開いても返信はできる。
    static func stamp(_ item: Session) -> String {
        switch item.status {
        case .waiting:
            let time = item.waitingSince ?? item.updated.timeIntervalSince1970
            return "waiting" + (item.awaitingApproval ? "/approval/" : "/") + String(format:"%.3f",time)
        case .working:
            return "working/" + String(format:"%.3f",item.updated.timeIntervalSince1970)
        default:
            return "result/" + String(format:"%.3f",item.resultStamp)
        }
    }

    static func capability(_ item: Session) -> Capability {
        if item.remote {
            return Capability(approve:false,reply:false,reason:"myDesktop のセッションには " + openOnMac)
        }
        guard item.codexCLI || item.channel == .cli || item.channel == .cursor else {
            return Capability(approve:false,reply:false,reason:"デスクトップアプリのセッションには " + openOnMac)
        }
        switch item.status {
        case .waiting:
            // Codex CLI の権限要求は先頭の選択肢が「許可」、Esc が拒否。それ以外の待ちは選択式の画面になり得る。
            if item.codexCLI && item.awaitingApproval {
                return Capability(approve:true,reply:false,reason:"")
            }
            return Capability(approve:false,reply:false,reason:"この待ちの画面は選択式の可能性があり、" + openOnMac)
        case .working:
            return Capability(approve:false,reply:false,reason:"実行中のため送りません。")
        case .unread, .replied:
            return Capability(approve:false,reply:item.completionAt != nil,reason:item.completionAt == nil ? openOnMac : "")
        default:
            return Capability(approve:false,reply:false,reason:openOnMac)
        }
    }

    /// 承認・拒否で送るキー。Enter は先頭の選択肢（許可）、Esc は取り消し（拒否）。
    static func keys(_ kind: Kind, for item: Session) -> String? {
        guard capability(item).approve else { return nil }
        switch kind {
        case .approve: return "\r"
        case .deny: return "\u{1b}"
        case .reply: return nil
        }
    }

    /// 制御文字を落とし、改行は空白にする。途中の改行で送信されないようにする。
    static func sanitize(_ text: String, limit: Int = 2000) -> String {
        var out = ""
        for scalar in text.unicodeScalars {
            if scalar == "\n" || scalar == "\r" || scalar == "\t" { out.unicodeScalars.append(" "); continue }
            if scalar.value < 0x20 || scalar.value == 0x7f || (0x80...0x9f).contains(scalar.value) { continue }
            out.unicodeScalars.append(scalar)
        }
        let trimmed = out.split(separator:" ",omittingEmptySubsequences:true).joined(separator:" ")
        return String(trimmed.prefix(limit))
    }

    static func sendTextArguments(pane: UInt64, text: String) -> [String] {
        ["cli","--no-auto-start","send-text","--pane-id",String(pane),"--no-paste","--",text]
    }

    /// 送る直前の再確認。送れないときは理由を返す。
    static func refusal(_ current: Session?, kind: Kind, stamp expected: String) -> String? {
        guard let current else { return "セッションが一覧から消えたため送りませんでした。" }
        guard stamp(current) == expected else {
            return "状態が変わったため送りませんでした（現在: \(current.statusLabel)）。"
        }
        let capability = capability(current)
        switch kind {
        case .approve, .deny:
            if !capability.approve { return capability.reason.isEmpty ? openOnMac : capability.reason }
        case .reply:
            if !capability.reply { return capability.reason.isEmpty ? openOnMac : capability.reason }
        }
        return nil
    }

    static func buttonValue(_ item: Session) -> String { item.id + "\n" + stamp(item) }

    static func parseValue(_ value: String) -> (id: String, stamp: String)? {
        let parts = value.split(separator:"\n",maxSplits:1,omittingEmptySubsequences:false)
        guard parts.count == 2, !parts[0].isEmpty, !parts[1].isEmpty else { return nil }
        return (String(parts[0]),String(parts[1]))
    }
}

// MARK: - メッセージの組み立て

struct SlackPost {
    let text: String
    let blocks: [[String:Any]]
}

enum SlackMessages {
    static let replyCallback = "sd_reply_modal"
    static let replyBlock = "reply"
    static let replyInput = "text"

    static func escape(_ text: String) -> String {
        text.replacingOccurrences(of:"&",with:"&amp;").replacingOccurrences(of:"<",with:"&lt;")
            .replacingOccurrences(of:">",with:"&gt;")
    }

    private static func plain(_ text: String) -> [String:Any] { ["type":"plain_text","text":text] }
    private static func section(_ text: String) -> [String:Any] {
        ["type":"section","text":["type":"mrkdwn","text":String(text.prefix(2900))]]
    }
    private static func context(_ text: String) -> [String:Any] {
        ["type":"context","elements":[["type":"mrkdwn","text":String(text.prefix(1900))]]]
    }

    static func shortID(_ item: Session) -> String { "…" + String(item.key.suffix(6)) }

    /// 見出し行。プレビュー非表示なら会話名を出さず ID の末尾で区別する。
    static func headline(_ item: Session, event: String, redact: Bool) -> String {
        let source = item.sourceLabel + " · " + item.machine
        if redact { return "*\(escape(event))* · \(escape(source)) · \(shortID(item))" }
        let name = cleaned(item.title,60)
        return "*\(escape(event))* · \(escape(source))" + (name.isEmpty ? " · " + shortID(item) : "\n" + escape(name))
    }

    static func body(_ item: Session, redact: Bool) -> String {
        guard !redact else { return "プレビューは非表示です" }
        var lines: [String] = []
        let project = cleaned(item.project,40)
        if !project.isEmpty { lines.append("フォルダ　" + escape(project)) }
        let detail = cleaned(item.detail,400)
        let request = cleaned(item.request,200)
        if !detail.isEmpty {
            lines.append("> " + escape(detail))
        } else if !request.isEmpty {
            lines.append("元の依頼　" + escape(request))
        }
        return lines.joined(separator:"\n")
    }

    private static func button(_ title: String, _ action: String, _ value: String, style: String? = nil,
                               confirm: String? = nil) -> [String:Any] {
        var item: [String:Any] = ["type":"button","text":plain(title),"action_id":action,"value":String(value.prefix(2000))]
        if let style { item["style"] = style }
        if let confirm {
            item["confirm"] = ["title":plain(title + "しますか？"),"text":plain(confirm),
                               "confirm":plain(title),"deny":plain("やめる")]
        }
        return item
    }

    static func buttons(_ item: Session, capability: SlackRemote.Capability) -> [[String:Any]] {
        let value = SlackRemote.buttonValue(item)
        var elements: [[String:Any]] = []
        if capability.approve {
            elements.append(button("承認","sd_approve",value,style:"primary",confirm:"Mac の端末に Enter を送り、先頭の選択肢を選びます。"))
            elements.append(button("拒否","sd_deny",value,style:"danger",confirm:"Mac の端末に Esc を送ります。"))
        }
        if capability.reply { elements.append(button("返信…","sd_reply",value)) }
        elements.append(button("状況","sd_status","status"))
        return elements
    }

    static func waiting(_ item: Session, redact: Bool) -> SlackPost {
        let capability = SlackRemote.capability(item)
        let head = headline(item,event:item.waitingLabel,redact:redact)
        var blocks = [section(head)]
        let text = body(item,redact:redact)
        if !text.isEmpty { blocks.append(section(text)) }
        if !capability.reason.isEmpty { blocks.append(context(escape(capability.reason))) }
        blocks.append(["type":"actions","elements":buttons(item,capability:capability)])
        return SlackPost(text:item.waitingLabel + " · " + item.sourceLabel + " · " + item.machine,blocks:blocks)
    }

    static func resolved(_ headline: String, note: String = "解消済み") -> SlackPost {
        SlackPost(text:note,blocks:[section("~" + headline.replacingOccurrences(of:"\n",with:" · ") + "~"),context(escape(note))])
    }

    static func completion(_ item: Session, redact: Bool) -> SlackPost {
        let capability = SlackRemote.capability(item)
        var blocks = [section(headline(item,event:"完了",redact:redact))]
        let text = body(item,redact:redact)
        if !text.isEmpty { blocks.append(section(text)) }
        blocks.append(["type":"actions","elements":buttons(item,capability:capability)])
        return SlackPost(text:"完了 · " + item.sourceLabel + " · " + item.machine,blocks:blocks)
    }

    /// 操作待ち・実行中・未読の一覧。
    static func status(_ sessions: [Session], redact: Bool, limit: Int = 8) -> SlackPost {
        let groups: [(String,[Session])] = [
            ("操作待ち",sessions.filter { $0.status == .waiting }),
            ("実行中",sessions.filter { $0.status == .working }),
            ("未読",sessions.filter { $0.status == .unread })
        ]
        var lines: [String] = []
        for (name,items) in groups {
            lines.append("*\(name)* \(items.count) 件")
            for item in items.prefix(limit) {
                let label = redact ? shortID(item) : cleaned(item.title,50)
                let state = item.status == .waiting ? item.waitingLabel + " · " : ""
                lines.append("• " + escape(state + item.sourceLabel + " · " + item.machine + " · " + (label.isEmpty ? shortID(item) : label)))
            }
            if items.count > limit { lines.append("• ほか \(items.count - limit) 件") }
        }
        let summary = groups.map { "\($0.0) \($0.1.count)" }.joined(separator:" · ")
        return SlackPost(text:summary,blocks:[section(lines.joined(separator:"\n"))])
    }

    static func notice(_ text: String) -> SlackPost {
        SlackPost(text:text,blocks:[section(escape(text))])
    }

    /// 返信用のモーダル。送り先は private_metadata に入れる。
    static func replyModal(_ item: Session, metadata: String, redact: Bool) -> [String:Any] {
        let target = redact ? item.sourceLabel + " · " + shortID(item) : item.sourceLabel + " · " + cleaned(item.title,80)
        return [
            "type":"modal","callback_id":replyCallback,"private_metadata":metadata,
            "title":plain("Session Desk に返信"),"submit":plain("送信"),"close":plain("やめる"),
            "blocks":[
                context(escape("送り先　" + target + "（Mac の端末に入力して Enter を送ります）")),
                ["type":"input","block_id":replyBlock,"label":plain("返信"),
                 "element":["type":"plain_text_input","action_id":replyInput,"multiline":true,"max_length":2000]]
            ]
        ]
    }

    static func json(_ object: Any) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject:object,options:[.sortedKeys]) else { return "" }
        return String(decoding:data,as:UTF8.self)
    }
}

// MARK: - 投稿対象の追跡

/// 操作待ちを 1 セッション 1 スレッドにまとめ、解消したら元の投稿を更新する。
struct SlackTracker {
    struct Entry: Equatable {
        var parentTS: String
        var activeTS: String
        var channel: String
        var stamp: String
        var headline: String
        var resolved: Bool
        var at: Date
    }

    enum Job: Equatable {
        case waiting(id: String, thread: String?)
        case resolve(id: String)
        case completion(id: String, thread: String?)
    }

    static let startupWindow: TimeInterval = 600
    static let retention: TimeInterval = 86400

    private(set) var entries: [String:Entry] = [:]
    private var seenWaiting: [String:String] = [:]
    private var seenCompletion: [String:Double] = [:]
    private var primed = false

    /// 投稿が必要な処理を返す。投稿に成功したら mark 系で記録する。
    mutating func jobs(_ sessions: [Session], completions: Bool, now: Date) -> [Job] {
        entries = entries.filter { now.timeIntervalSince($0.value.at) < Self.retention }
        let byID = Dictionary(sessions.map { ($0.id,$0) },uniquingKeysWith:{ first,_ in first })
        var jobs: [Job] = []
        for (id,entry) in entries.sorted(by:{ $0.key < $1.key }) where !entry.resolved {
            guard let item = byID[id], item.status == .waiting, SlackRemote.stamp(item) == entry.stamp else {
                jobs.append(.resolve(id:id))
                continue
            }
        }
        for item in sessions where item.status == .waiting && !item.isLink {
            let stamp = SlackRemote.stamp(item)
            guard seenWaiting[item.id] != stamp else { continue }
            let since = item.waitingSince ?? item.updated.timeIntervalSince1970
            if !primed && now.timeIntervalSince1970 - since > Self.startupWindow {
                seenWaiting[item.id] = stamp
                continue
            }
            jobs.append(.waiting(id:item.id,thread:entries[item.id]?.parentTS))
        }
        for item in sessions where item.status == .unread && item.completionAt != nil {
            guard seenCompletion[item.id] != item.resultStamp else { continue }
            if !primed || !completions {
                seenCompletion[item.id] = item.resultStamp
                continue
            }
            jobs.append(.completion(id:item.id,thread:entries[item.id]?.parentTS))
        }
        primed = true
        return jobs
    }

    mutating func markWaiting(_ item: Session, ts: String, channel: String, headline: String, now: Date) {
        let parent = entries[item.id]?.parentTS ?? ts
        entries[item.id] = Entry(parentTS:parent,activeTS:ts,channel:channel,stamp:SlackRemote.stamp(item),
                                 headline:headline,resolved:false,at:now)
        seenWaiting[item.id] = SlackRemote.stamp(item)
    }

    mutating func markResolved(_ id: String) { entries[id]?.resolved = true }

    mutating func markCompletion(_ item: Session) { seenCompletion[item.id] = item.resultStamp }

    func thread(for id: String) -> String? { entries[id]?.parentTS }
}

// MARK: - 連投の制限

/// Slack の投稿は同じチャンネルで毎秒 1 件程度が目安。新しい投稿はさらに 1 分あたりの件数を絞る。
struct SlackRateLimiter {
    var spacing: TimeInterval = 1.1
    var burst = 6
    var window: TimeInterval = 60
    private var last: Date?
    private var topLevel: [Date] = []

    /// 今送れるなら 0、待つ必要があれば秒数を返す。
    func delay(at now: Date, topLevel isTop: Bool) -> TimeInterval {
        var wait = last.map { max(0,spacing - now.timeIntervalSince($0)) } ?? 0
        if isTop {
            let recent = topLevel.filter { now.timeIntervalSince($0) < window }
            if recent.count >= burst, let oldest = recent.min() {
                wait = max(wait,window - now.timeIntervalSince(oldest))
            }
        }
        return wait
    }

    mutating func record(at now: Date, topLevel isTop: Bool) {
        last = now
        if isTop {
            topLevel = topLevel.filter { now.timeIntervalSince($0) < window } + [now]
        }
    }
}

// MARK: - 記録とトークンの保存

struct RemoteActionRecord: Codable, Equatable {
    let at: String
    let session: String
    let source: String
    let machine: String
    let action: String
    let sent: String
    let result: String
}

/// いつ・どのセッションに・何を送ったかを JSON Lines で残す。トークンは含めない。
struct RemoteActionLog {
    let url: URL

    static var standard: RemoteActionLog {
        RemoteActionLog(url:FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Session Desk/remote-actions.jsonl"))
    }

    static func describe(_ keys: String) -> String {
        switch keys {
        case "\r": "Enter"
        case "\u{1b}": "Esc"
        default: keys
        }
    }

    func append(_ record: RemoteActionRecord) {
        guard var line = try? JSONEncoder().encode(record) else { return }
        line.append(10)
        let manager = FileManager.default
        try? manager.createDirectory(at:url.deletingLastPathComponent(),withIntermediateDirectories:true)
        if !manager.fileExists(atPath:url.path) {
            manager.createFile(atPath:url.path,contents:nil,attributes:[.posixPermissions:0o600])
        }
        guard let handle = try? FileHandle(forWritingTo:url) else { return }
        defer { try? handle.close() }
        _ = try? handle.seekToEnd()
        try? handle.write(contentsOf:line)
    }
}

enum SlackTokenKind: String, CaseIterable {
    case app, bot

    var prefix: String { self == .app ? "xapp-" : "xoxb-" }

    func valid(_ value: String) -> Bool {
        value.hasPrefix(prefix) && value.count > prefix.count + 10 && !value.contains(where:{ $0.isWhitespace })
    }
}

protocol SlackSecrets {
    func contains(_ kind: SlackTokenKind) -> Bool
    func read(_ kind: SlackTokenKind) -> String?
    func write(_ value: String, kind: SlackTokenKind) throws
    func remove(_ kind: SlackTokenKind)
}

/// macOS のキーチェーン（ログインキーチェーンの汎用パスワード）に保存する。
struct KeychainSecrets: SlackSecrets {
    var service = "io.github.AnRi1202.SessionDesk.slack"

    private func query(_ kind: SlackTokenKind) -> [String:Any] {
        [kSecClass as String:kSecClassGenericPassword,kSecAttrService as String:service,kSecAttrAccount as String:kind.rawValue]
    }

    func contains(_ kind: SlackTokenKind) -> Bool {
        var request = query(kind)
        request[kSecReturnAttributes as String] = true
        return SecItemCopyMatching(request as CFDictionary,nil) == errSecSuccess
    }

    func read(_ kind: SlackTokenKind) -> String? {
        var request = query(kind)
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        guard SecItemCopyMatching(request as CFDictionary,&result) == errSecSuccess, let data = result as? Data else { return nil }
        return String(data:data,encoding:.utf8)
    }

    func write(_ value: String, kind: SlackTokenKind) throws {
        let data = Data(value.utf8)
        let status = SecItemUpdate(query(kind) as CFDictionary,[kSecValueData as String:data] as CFDictionary)
        if status == errSecItemNotFound {
            var item = query(kind)
            item[kSecValueData as String] = data
            item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlocked
            let added = SecItemAdd(item as CFDictionary,nil)
            guard added == errSecSuccess else { throw SlackError.keychain(added) }
        } else if status != errSecSuccess {
            throw SlackError.keychain(status)
        }
    }

    func remove(_ kind: SlackTokenKind) {
        _ = SecItemDelete(query(kind) as CFDictionary)
    }
}

enum SlackError: LocalizedError {
    case keychain(OSStatus), api(String), http(Int), rateLimited(Double), invalidResponse, terminal

    var errorDescription: String? {
        switch self {
        case .keychain(let status): "キーチェーンに保存できませんでした（\(status)）"
        case .api(let code): "Slack API エラー: " + code
        case .http(let code): "Slack への接続に失敗しました（HTTP \(code)）"
        case .rateLimited(let seconds): "Slack の送信制限中です（\(Int(seconds)) 秒後に再試行）"
        case .invalidResponse: "Slack から想定外の応答がありました"
        case .terminal: "WezTerm に送れませんでした"
        }
    }
}

// MARK: - Slack Web API

@MainActor
struct SlackAPI {
    let session: URLSession

    static let shared = SlackAPI(session:URLSession(configuration:.ephemeral))

    func call(_ method: String, token: String, body: [String:Any]? = nil) async throws -> [String:Any] {
        var request = URLRequest(url:URL(string:"https://slack.com/api/" + method)!)
        request.httpMethod = "POST"
        request.timeoutInterval = 15
        request.setValue("Bearer " + token,forHTTPHeaderField:"Authorization")
        if let body {
            request.setValue("application/json; charset=utf-8",forHTTPHeaderField:"Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject:body)
        } else {
            request.setValue("application/x-www-form-urlencoded",forHTTPHeaderField:"Content-Type")
        }
        let (data,response) = try await session.data(for:request)
        guard let http = response as? HTTPURLResponse else { throw SlackError.invalidResponse }
        if http.statusCode == 429 {
            throw SlackError.rateLimited(Double(http.value(forHTTPHeaderField:"Retry-After") ?? "") ?? 30)
        }
        guard http.statusCode == 200 else { throw SlackError.http(http.statusCode) }
        guard let json = (try? JSONSerialization.jsonObject(with:data)) as? [String:Any] else { throw SlackError.invalidResponse }
        guard json["ok"] as? Bool == true else { throw SlackError.api(json["error"] as? String ?? "unknown") }
        return json
    }

    func post(_ post: SlackPost, channel: String, thread: String?, token: String) async throws -> (channel: String, ts: String) {
        var body: [String:Any] = ["channel":channel,"text":post.text,"blocks":post.blocks,"unfurl_links":false,"unfurl_media":false]
        if let thread { body["thread_ts"] = thread }
        let json = try await call("chat.postMessage",token:token,body:body)
        guard let channel = json["channel"] as? String, let ts = json["ts"] as? String else { throw SlackError.invalidResponse }
        return (channel,ts)
    }

    func update(_ post: SlackPost, channel: String, ts: String, token: String) async throws {
        _ = try await call("chat.update",token:token,body:["channel":channel,"ts":ts,"text":post.text,"blocks":post.blocks])
    }
}

// MARK: - 接続と操作

@MainActor
final class SlackBridge: ObservableObject {
    enum LinkState: Equatable {
        case off, unconfigured, connecting, connected, failed(String)

        var label: String {
            switch self {
            case .off: "オフ"
            case .unconfigured: "未設定（2つのトークンとユーザーIDが必要）"
            case .connecting: "接続中…"
            case .connected: "接続済み"
            case .failed(let message): "エラー: " + message
            }
        }

    }

    @Published var enabled: Bool {
        didSet { defaults.set(enabled,forKey:"slackEnabled"); restart() }
    }
    @Published var userID: String {
        didSet {
            let trimmed = userID.trimmingCharacters(in:.whitespacesAndNewlines).uppercased()
            if trimmed != userID { userID = trimmed }
            defaults.set(trimmed,forKey:"slackUserID")
            if oldValue != trimmed { resetChannel(); restart() }
        }
    }
    @Published var sendCompletions: Bool {
        didSet { defaults.set(sendCompletions,forKey:"slackCompletions") }
    }
    @Published var hideWithPrivateView: Bool {
        didSet { defaults.set(hideWithPrivateView,forKey:"slackHideWithPrivate") }
    }
    @Published private(set) var state: LinkState = .off
    @Published private(set) var storedTokens: Set<SlackTokenKind> = []
    @Published var feedback: String?

    private let defaults: UserDefaults
    private let secrets: SlackSecrets
    private let log: RemoteActionLog
    private let logger = Logger(subsystem:"io.github.AnRi1202.SessionDesk",category:"Slack")
    private weak var desk: Desk?
    private var snapshotWatch: AnyCancellable?
    private var connection: Task<Void,Never>?
    private var socket: URLSessionWebSocketTask?
    private var pumpTask: Task<Void,Never>?
    private var heartbeat: Task<Void,Never>?
    private var tracker = SlackTracker()
    private var limiter = SlackRateLimiter()
    private var connectionGeneration = UUID()
    private var performing = false
    private var performed: [String:String] = [:]
    private var dmChannel: String? {
        didSet { defaults.set(dmChannel,forKey:"slackDMChannel") }
    }

    init(defaults: UserDefaults = .standard, secrets: SlackSecrets = KeychainSecrets(), log: RemoteActionLog = .standard) {
        self.defaults = defaults
        self.secrets = secrets
        self.log = log
        enabled = defaults.bool(forKey:"slackEnabled")
        userID = defaults.string(forKey:"slackUserID") ?? ""
        sendCompletions = defaults.bool(forKey:"slackCompletions")
        hideWithPrivateView = defaults.object(forKey:"slackHideWithPrivate") as? Bool ?? true
        dmChannel = defaults.string(forKey:"slackDMChannel")
        storedTokens = Set(SlackTokenKind.allCases.filter(secrets.contains))
    }

    var configured: Bool { storedTokens.count == SlackTokenKind.allCases.count && SlackGate.validUserID(userID) }
    private var redact: Bool { hideWithPrivateView && desk?.privateView == true }

    func attach(_ desk: Desk) {
        self.desk = desk
        snapshotWatch = desk.$snapshot.receive(on:DispatchQueue.main).sink { [weak self] _ in self?.schedulePump() }
        restart()
    }

    // MARK: 設定

    func save(_ value: String, kind: SlackTokenKind) -> Bool {
        let token = value.trimmingCharacters(in:.whitespacesAndNewlines)
        guard kind.valid(token) else {
            feedback = kind == .app ? "アプリレベルトークンは xapp- で始まります。" : "ボットトークンは xoxb- で始まります。"
            return false
        }
        do {
            try secrets.write(token,kind:kind)
            storedTokens.insert(kind)
            resetChannel()
            feedback = (kind == .app ? "アプリレベルトークン" : "ボットトークン") + "をキーチェーンに保存しました。"
            restart()
            return true
        } catch {
            feedback = error.localizedDescription
            return false
        }
    }

    func removeTokens() {
        for kind in SlackTokenKind.allCases { secrets.remove(kind) }
        storedTokens = []
        resetChannel()
        feedback = "キーチェーンからトークンを削除しました。"
        restart()
    }

    func sendTest() async {
        let generation = connectionGeneration
        guard configured, let token = secrets.read(.bot) else {
            feedback = "トークンとユーザーIDを設定してください。"
            return
        }
        do {
            let result = try await SlackAPI.shared.post(SlackMessages.notice("Session Desk からのテスト送信です。操作待ちになるとこの DM に届きます。「状況」と送ると一覧を返します。"),
                                                       channel:userID,thread:nil,token:token)
            guard connectionGeneration == generation else { return }
            dmChannel = result.channel
            feedback = "テストメッセージを送りました。"
        } catch {
            guard connectionGeneration == generation else { return }
            feedback = "テスト送信に失敗しました。" + error.localizedDescription
        }
    }

    // MARK: 接続

    private func setState(_ next: LinkState) {
        state = next
    }

    private func resetChannel() {
        dmChannel = nil
        tracker = SlackTracker()
        performed = [:]
    }

    func restart() {
        connectionGeneration = UUID()
        pumpTask?.cancel()
        pumpTask = nil
        connection?.cancel()
        connection = nil
        socket?.cancel(with:.goingAway,reason:nil)
        socket = nil
        heartbeat?.cancel()
        heartbeat = nil
        guard enabled else { setState(.off); return }
        guard configured else { setState(.unconfigured); return }
        guard desk != nil else { return }
        setState(.connecting)
        connection = Task { [weak self] in await self?.run() }
        heartbeat = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for:.seconds(60))
                guard let self, !Task.isCancelled else { return }
                self.schedulePump()
            }
        }
        schedulePump()
    }

    private func run() async {
        var backoff: Double = 2
        while !Task.isCancelled && enabled {
            do {
                guard let token = secrets.read(.app) else { throw SlackError.api("not_authed") }
                if state != .connecting { setState(.connecting) }
                let json = try await SlackAPI.shared.call("apps.connections.open",token:token)
                guard let link = (json["url"] as? String).flatMap(URL.init(string:)), link.scheme == "wss" else {
                    throw SlackError.invalidResponse
                }
                try Task.checkCancellation()
                try await listen(link)
                backoff = 2
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                logger.error("Slack connection failed: \(error.localizedDescription,privacy:.public)")
                setState(.failed(error.localizedDescription))
                if case SlackError.api(let code) = error, ["invalid_auth","not_authed","token_revoked","account_inactive"].contains(code) {
                    return
                }
                try? await Task.sleep(for:.seconds(backoff))
                backoff = min(backoff * 2,120)
            }
        }
    }

    private func listen(_ url: URL) async throws {
        let generation = connectionGeneration
        let task = SlackAPI.shared.session.webSocketTask(with:url)
        socket = task
        task.resume()
        defer {
            task.cancel(with:.goingAway,reason:nil)
            if socket === task { socket = nil }
        }
        let pinger = Task {
            while !Task.isCancelled {
                try? await Task.sleep(for:.seconds(30))
                guard !Task.isCancelled else { return }
                task.sendPing { error in if error != nil { task.cancel(with:.abnormalClosure,reason:nil) } }
            }
        }
        defer { pinger.cancel() }
        while !Task.isCancelled {
            let message = try await task.receive()
            let data: Data
            switch message {
            case .string(let text): data = Data(text.utf8)
            case .data(let bytes): data = bytes
            @unknown default: continue
            }
            guard let inbound = SlackInbound.parse(data) else { continue }
            if let envelope = inbound.envelopeID {
                // Slack は確認がないと再送するので、処理より先に返す。
                try await task.send(.string(SlackInbound.acknowledgement(envelope)))
            }
            guard canHandle(generation) else { return }
            switch inbound {
            case .hello: setState(.connected)
            case .disconnect(let reason):
                logger.info("Slack asked to reconnect: \(reason,privacy:.public)")
                return
            // 端末への送信は数秒かかることがあるため、受信を止めずに別の処理で行う。
            case .message(_,let event):
                Task { if self.canHandle(generation) { await self.handle(event) } }
            case .action(_,let action):
                Task { if self.canHandle(generation) { await self.handle(action) } }
            case .submission(_,let submission):
                Task { if self.canHandle(generation) { await self.handle(submission) } }
            case .other: break
            }
        }
    }

    // MARK: 受信の処理

    private func canHandle(_ generation: UUID) -> Bool {
        enabled && connectionGeneration == generation && !Task.isCancelled
    }

    private func handle(_ event: SlackMessageEvent) async {
        guard SlackGate.accepts(event,userID:userID) else {
            if !event.automated { logger.notice("Ignored a Slack message from an unexpected user or channel") }
            return
        }
        dmChannel = event.channel
        let text = event.text.trimmingCharacters(in:.whitespacesAndNewlines)
        if ["状況","じょうきょう","status"].contains(text.lowercased()) {
            await sendStatus(channel:event.channel,thread:event.threadTS)
        } else {
            await say("「状況」と送ると操作待ち・実行中・未読の一覧を返します。返信は各メッセージの「返信…」から送れます。",
                      channel:event.channel,thread:event.threadTS ?? event.ts)
        }
    }

    private func handle(_ action: SlackAction) async {
        guard SlackGate.accepts(action,userID:userID,dmChannel:dmChannel) else {
            logger.notice("Ignored a Slack action from an unexpected user or channel")
            return
        }
        let thread = action.threadTS ?? action.messageTS
        switch action.actionID {
        case "sd_status":
            await sendStatus(channel:action.channel,thread:thread)
        case "sd_approve","sd_deny":
            guard let target = SlackRemote.parseValue(action.value) else { return }
            await perform(action.actionID == "sd_approve" ? .approve : .deny,id:target.id,stamp:target.stamp,
                          text:nil,channel:action.channel,thread:thread)
        case "sd_reply":
            guard let target = SlackRemote.parseValue(action.value) else { return }
            await openReply(target,trigger:action.triggerID,channel:action.channel,thread:thread)
        default:
            logger.notice("Ignored an unknown Slack action")
        }
    }

    private func handle(_ submission: SlackSubmission) async {
        guard SlackGate.accepts(submission,userID:userID) else {
            logger.notice("Ignored a Slack form from an unexpected user")
            return
        }
        guard let data = submission.metadata.data(using:.utf8),
              let meta = (try? JSONSerialization.jsonObject(with:data)) as? [String:String],
              let id = meta["id"], let stamp = meta["stamp"], let channel = meta["channel"],
              dmChannel == channel else { return }
        let thread = meta["thread"].flatMap { $0.isEmpty ? nil : $0 }
        await perform(.reply,id:id,stamp:stamp,text:submission.text,channel:channel,thread:thread)
    }

    private func openReply(_ target: (id: String, stamp: String), trigger: String, channel: String, thread: String) async {
        guard let token = secrets.read(.bot), let item = desk?.snapshot.sessions.first(where:{ $0.id == target.id }) else {
            await say("セッションが見つかりません。",channel:channel,thread:thread)
            return
        }
        if let reason = SlackRemote.refusal(item,kind:.reply,stamp:target.stamp) {
            await say(reason,channel:channel,thread:thread)
            return
        }
        let meta = SlackMessages.json(["id":target.id,"stamp":target.stamp,"channel":channel,"thread":thread])
        do {
            _ = try await SlackAPI.shared.call("views.open",token:token,
                body:["trigger_id":trigger,"view":SlackMessages.replyModal(item,metadata:meta,redact:redact)])
        } catch {
            await say("返信欄を開けませんでした。" + error.localizedDescription,channel:channel,thread:thread)
        }
    }

    private func sendStatus(channel: String, thread: String?) async {
        let sessions = desk?.snapshot.sessions ?? []
        await send(SlackMessages.status(sessions,redact:redact),channel:channel,thread:thread)
    }

    private func say(_ text: String, channel: String, thread: String?) async {
        await send(SlackMessages.notice(text),channel:channel,thread:thread)
    }

    @discardableResult
    private func send(_ post: SlackPost, channel: String, thread: String?) async -> (channel: String, ts: String)? {
        guard let token = secrets.read(.bot) else { return nil }
        let generation = connectionGeneration
        while canHandle(generation) {
            let wait = limiter.delay(at:Date(),topLevel:thread == nil)
            if wait == 0 { break }
            try? await Task.sleep(for:.seconds(min(wait,60)))
        }
        guard canHandle(generation), dmChannel == channel else { return nil }
        limiter.record(at:Date(),topLevel:thread == nil)
        do {
            return try await SlackAPI.shared.post(post,channel:channel,thread:thread,token:token)
        } catch {
            logger.error("Slack post failed: \(error.localizedDescription,privacy:.public)")
            return nil
        }
    }

    // MARK: 端末への送信

    private func perform(_ kind: SlackRemote.Kind, id: String, stamp: String, text: String?,
                         channel: String, thread: String?) async {
        guard let desk else { return }
        let generation = connectionGeneration
        guard enabled, dmChannel == channel else { return }
        guard !performing else {
            await say("別の操作を送信中です。少し待ってからもう一度押してください。",channel:channel,thread:thread)
            return
        }
        performing = true
        defer { performing = false }
        if performed[id] == stamp {
            await say("この待ちには既に送信済みです。",channel:channel,thread:thread)
            return
        }
        // 送る直前に最新の状態を取り直す。
        let previousRefresh = desk.updated
        await desk.refresh(manual:false)
        guard canHandle(generation), dmChannel == channel else { return }
        guard desk.updated != previousRefresh else {
            await say("Mac の状態を更新できなかったため送りませんでした。",channel:channel,thread:thread)
            return
        }
        let current = desk.snapshot.sessions.first { $0.id == id }
        let reply = kind == .reply ? SlackRemote.sanitize(text ?? "") : ""
        func record(_ sent: String, _ result: String) {
            log.append(RemoteActionRecord(at:ISO8601DateFormatter().string(from:Date()),session:id,
                                          source:current?.sourceLabel ?? "",machine:current?.machine ?? "",
                                          action:kind.rawValue,sent:sent,result:result))
        }
        if kind == .reply && reply.isEmpty {
            await say("返信が空のため送りませんでした。",channel:channel,thread:thread)
            return
        }
        if let reason = SlackRemote.refusal(current,kind:kind,stamp:stamp) {
            record("","refused: " + reason)
            await say(reason,channel:channel,thread:thread)
            return
        }
        guard let target = current else { return }
        guard desk.snapshot.issues[target.app] == nil else {
            record("","refused: scan unavailable")
            await say("Mac の状態を確認できなかったため送りませんでした。",channel:channel,thread:thread)
            return
        }
        let keys: [String]
        if kind == .reply {
            keys = [reply,"\r"]
        } else if let key = SlackRemote.keys(kind,for:target) {
            keys = [key]
        } else {
            return
        }
        var sent: [String] = []
        do {
            guard let pane = try await Task.detached(priority:.userInitiated, operation: {
                try RunningTerminal.pane(for:target,requireTTY:true)
            }).value else { throw SlackError.terminal }
            for (index,key) in keys.enumerated() {
                // 入力直後の Enter を貼り付けの続きと見なす CLI があるため、少し待ってから送る。
                if index > 0 {
                    try await Task.sleep(for:.milliseconds(500))
                    let currentPane = try await Task.detached(priority:.userInitiated) {
                        try RunningTerminal.pane(for:target,requireTTY:true)
                    }.value
                    guard currentPane?.pane_id == pane.pane_id else { throw SlackError.terminal }
                }
                let latest = desk.snapshot.sessions.first { $0.id == id }
                guard canHandle(generation), dmChannel == channel,
                      desk.snapshot.issues[target.app] == nil,
                      SlackRemote.refusal(latest,kind:kind,stamp:stamp) == nil else { throw SlackError.terminal }
                try await Task.detached(priority:.userInitiated) {
                    try SlackBridge.sendText(pane:pane.pane_id,key)
                }.value
                sent.append(RemoteActionLog.describe(key))
                if canHandle(generation) { performed[id] = stamp }
            }
        } catch {
            record(sent.joined(separator:" + "),sent.isEmpty ? "failed" : "partially sent")
            guard canHandle(generation), dmChannel == channel else { return }
            let message = sent.isEmpty ? "Mac の端末に送れませんでした。" : "返信の入力後、Enter を送れませんでした。"
            await say(message + SlackRemote.openOnMac,channel:channel,thread:thread)
            return
        }
        record(sent.joined(separator:" + "),"sent")
        guard canHandle(generation), dmChannel == channel else { return }
        let label = kind == .approve ? "承認（Enter）" : kind == .deny ? "拒否（Esc）" : "返信と Enter"
        await say(label + "を Mac の端末に送りました。",channel:channel,thread:thread)
    }

    nonisolated static func sendText(pane: UInt64, _ text: String) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath:TerminalLaunch.wezterm)
        process.arguments = SlackRemote.sendTextArguments(pane:pane,text:text)
        var environment = ProcessInfo.processInfo.environment
        environment.removeValue(forKey:"WEZTERM_PANE")
        environment.removeValue(forKey:"WEZTERM_UNIX_SOCKET")
        process.environment = environment
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        try process.run()
        let pid = process.processIdentifier
        let stop = DispatchWorkItem {
            guard process.isRunning else { return }
            process.terminate()
            DispatchQueue.global().asyncAfter(deadline:.now()+1) { if process.isRunning { kill(pid,SIGKILL) } }
        }
        DispatchQueue.global(qos:.utility).asyncAfter(deadline:.now()+3,execute:stop)
        process.waitUntilExit()
        stop.cancel()
        guard process.terminationReason == .exit, process.terminationStatus == 0 else { throw SlackError.terminal }
    }

    // MARK: 操作待ちの投稿

    private func schedulePump() {
        guard pumpTask == nil, enabled, configured, desk != nil else { return }
        let generation = connectionGeneration
        pumpTask = Task { [weak self] in
            await self?.pump(generation)
            if self?.connectionGeneration == generation { self?.pumpTask = nil }
        }
    }

    private func pump(_ generation: UUID) async {
        guard let desk, let token = secrets.read(.bot) else { return }
        let sessions = desk.snapshot.sessions
        let byID = Dictionary(sessions.map { ($0.id,$0) },uniquingKeysWith:{ first,_ in first })
        let channel = dmChannel ?? userID
        for job in tracker.jobs(sessions,completions:sendCompletions,now:Date()) {
            guard canHandle(generation) else { return }
            let topLevel: Bool
            switch job {
            case .waiting(_,let thread), .completion(_,let thread): topLevel = thread == nil
            case .resolve: topLevel = false
            }
            while canHandle(generation) {
                let wait = limiter.delay(at:Date(),topLevel:topLevel)
                // 新規投稿の枠を使い切ったら次の更新で再開する。
                if wait > 5 { return }
                if wait == 0 { break }
                try? await Task.sleep(for:.seconds(wait))
            }
            guard canHandle(generation) else { return }
            limiter.record(at:Date(),topLevel:topLevel)
            do {
                switch job {
                case .waiting(let id,let thread):
                    guard let item = byID[id] else { continue }
                    let post = SlackMessages.waiting(item,redact:redact)
                    let sent = try await SlackAPI.shared.post(post,channel:channel,thread:thread,token:token)
                    guard canHandle(generation) else { return }
                    dmChannel = sent.channel
                    tracker.markWaiting(item,ts:sent.ts,channel:sent.channel,
                                        headline:SlackMessages.headline(item,event:item.waitingLabel,redact:redact),now:Date())
                case .resolve(let id):
                    guard let entry = tracker.entries[id] else { continue }
                    try await SlackAPI.shared.update(SlackMessages.resolved(entry.headline),channel:entry.channel,
                                                    ts:entry.activeTS,token:token)
                    guard canHandle(generation) else { return }
                    tracker.markResolved(id)
                case .completion(let id,let thread):
                    guard let item = byID[id] else { continue }
                    let sent = try await SlackAPI.shared.post(SlackMessages.completion(item,redact:redact),
                                                             channel:channel,thread:thread,token:token)
                    guard canHandle(generation) else { return }
                    dmChannel = sent.channel
                    tracker.markCompletion(item)
                }
            } catch SlackError.api(let code) where ["message_not_found","cant_update_message","channel_not_found"].contains(code) {
                if canHandle(generation), case .resolve(let id) = job { tracker.markResolved(id) }
            } catch {
                logger.error("Slack post failed: \(error.localizedDescription,privacy:.public)")
                if case SlackError.rateLimited(let seconds) = error {
                    try? await Task.sleep(for:.seconds(min(seconds,60)))
                }
                return
            }
        }
    }
}
