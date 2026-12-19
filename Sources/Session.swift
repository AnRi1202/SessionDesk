import Foundation
import Darwin

struct FileStamp: Equatable, Sendable {
    let sec: Int
    let nsec: Int
    let size: Int64
    let inode: UInt64

    var date: Date { Date(timeIntervalSince1970:Double(sec) + Double(nsec) / 1_000_000_000) }

    static func read(_ path: String) -> FileStamp? {
        var info = stat()
        guard stat(path,&info) == 0 else { return nil }
        return FileStamp(sec:info.st_mtimespec.tv_sec,nsec:info.st_mtimespec.tv_nsec,
                         size:info.st_size,inode:info.st_ino)
    }

    static func read(_ url: URL) -> FileStamp? { read(url.path) }
}

struct SQLiteStamp: Equatable, Sendable {
    let main: FileStamp
    let wal: FileStamp?
    let shm: FileStamp?
    let changeCounter: UInt32

    static func read(_ url: URL) -> SQLiteStamp? {
        let path = url.path
        guard let main = FileStamp.read(path) else { return nil }
        var counter: UInt32 = 0
        let fd = open(path,O_RDONLY)
        if fd >= 0 {
            var buf = [UInt8](repeating:0,count:4)
            if pread(fd,&buf,4,24) == 4 {
                counter = (UInt32(buf[0]) << 24) | (UInt32(buf[1]) << 16) | (UInt32(buf[2]) << 8) | UInt32(buf[3])
            }
            close(fd)
        }
        return SQLiteStamp(main:main,wal:FileStamp.read(path + "-wal"),shm:FileStamp.read(path + "-shm"),
                           changeCounter:counter)
    }
}

enum Provider: String, CaseIterable, Codable, Sendable {
    case codex = "Codex", claude = "Claude", grok = "Grok Bot", gravity = "Antigravity", cursor = "Cursor", chat = "ChatGPT"

    var bundle: String? {
        switch self {
        case .codex: "com.openai.codex"
        case .claude: "com.anthropic.claudefordesktop"
        case .grok: "com.anysphere.sand"
        case .gravity: "com.google.antigravity"
        default: nil
        }
    }
}

enum Channel: String, CaseIterable, Codable, Sendable {
    case codex = "Codex", code = "Claude Code", cowork = "Cowork", cli = "Claude CLI"
    case grok = "Grok Bot", gravity = "Antigravity", cursor = "Cursor CLI", claudeChat = "Claude Chat", chat = "ChatGPT"

    var app: Provider {
        switch self {
        case .codex: .codex
        case .code, .cowork, .cli, .claudeChat: .claude
        case .grok: .grok
        case .gravity: .gravity
        case .cursor: .cursor
        case .chat: .chat
        }
    }

    func url(_ key: String) -> URL? {
        let local = self == .code || self == .cowork
        if local && !key.hasPrefix("local_") { return nil }
        guard UUID(uuidString: local ? String(key.dropFirst(6)) : key) != nil else { return nil }
        let route: String
        switch self {
        case .codex: route = "codex://threads/\(key)"
        case .code: route = "claude://claude.ai/epitaxy/\(key)"
        case .cowork: route = "claude://claude.ai/cowork/\(key)"
        case .claudeChat: route = "claude://claude.ai/chat/\(key)"
        case .chat: route = "https://chatgpt.com/c/\(key)"
        case .grok: route = "grokbot://app/v1/agent?id=\(key)"
        case .gravity, .cli, .cursor: return nil
        }
        return URL(string: route)
    }
}

enum StateTag: String, Sendable, CaseIterable {
    case working = "実行中", check = "要確認", unread = "未読", replied = "応答済み"
    case waiting = "操作待ち"
    case interrupted = "中断", failed = "エラー", history = "履歴", saved = "リンク"
    var active: Bool { self == .working || self == .waiting }
    var attention: Bool { self == .waiting || canAcknowledge }
    var canAcknowledge: Bool { self == .check || self == .unread || self == .failed }
}

struct Session: Identifiable, Sendable, Equatable {
    let channel: Channel
    let key: String
    var title: String
    var detail: String
    var updated: Date
    var status: StateTag
    var folder = ""
    var request = ""
    var remote = false
    var ssh: SSHDestination?
    var waitingSince: Double?
    var awaitingApproval = false
    var awaitingAnswer = false
    var completionAt: Date?
    var accountID: String?
    var accountName: String?
    var codexProfileDirectory: String?
    var liveProcess = false
    var codexCLI = false
    var gravityCLI = false
    var bodySources: [URL] = []
    var transcript: URL?
    var git = GitInsight()
    var tokens: TokenUsage?
    var testFailed = false
    var loopLevel = 0
    var openedResult = false
    /// Claude Desktop の会話が使っている CLI のセッションID（フックの照合用）
    var cliSessionID: String?
    var hasLocalClaudeTranscript = false
    /// フックのイベントで状態を決めた時刻。nil は従来の推定
    var hookAt: Date?
    var subagents: [Subagent] = []
    var canArchive: Bool { status == .unread || openedResult }
    var resultKey: String { (completionAt == nil ? "update/" : "completion/") + id }
    var resultStamp: Double { (completionAt ?? updated).timeIntervalSince1970 }
    var sourceLabel: String { codexCLI ? "Codex CLI" : gravityCLI ? "Antigravity CLI" : channel.rawValue }
    var machine: String { remote ? ssh?.label ?? "SSH" : "Mac" }
    var waitingLabel: String { awaitingApproval ? "承認待ち" : awaitingAnswer ? "回答待ち" : StateTag.waiting.rawValue }
    var statusLabel: String {
        guard status == .waiting else { return status.rawValue }
        return awaitingApproval ? "承認を待ってる" : waitingLabel
    }
    var accountLabel: String {
        guard let accountID else { return app == .codex || app == .claude && !isLink ? "アカウント不明" : "" }
        let code = accountID.split(separator:"/").map { $0.suffix(6) }.joined(separator:"/")
        return accountName.map { $0 + " · " + code } ?? "ID …" + code
    }
    var origin: String { [sourceLabel, accountLabel, machine].filter { !$0.isEmpty }.joined(separator:" · ") }
    var id: String { (remote ? (ssh?.id ?? "SSH") + "/" : "") + channel.rawValue + "/" + key }
    var app: Provider { channel.app }
    var project: String { (folder as NSString).lastPathComponent }
    var isLink: Bool { channel == .chat || channel == .claudeChat }
    var searchable: String { [title,detail,folder,request,origin,key].joined(separator:" ") }

    func isRecentUnread(at now: Date, hours: Int) -> Bool {
        status == .unread && isRecentResult(at:now,hours:hours)
    }

    func isRecentResult(at now: Date, hours: Int) -> Bool {
        now.timeIntervalSince(completionAt ?? updated) < TimeInterval(hours * 3600)
    }

    func current(at now: Date) -> Session {
        var copy = self
        // 強制終了したプロセスの inProgress が何日も残ることがある
        if status == .working && !liveProcess && now.timeIntervalSince(updated) > 1800 { copy.status = .history }
        if !copy.subagents.isEmpty { copy.subagents = copy.subagents.map { $0.current(at:now) } }
        return copy
    }
}

enum AgentSection: String, CaseIterable {
    case waiting = "操作待ち", working = "実行中", review = "要確認・エラー", attention = "最近の結果"

    init?(_ item: Session, at now: Date, unreadHours: Int = 24) {
        switch item.status {
        case .waiting: self = .waiting
        case .working: self = .working
        case .check, .failed:
            guard now.timeIntervalSince(item.completionAt ?? item.updated) <= 86400 else { return nil }
            self = .review
        case .unread, .replied:
            guard item.canArchive, item.isRecentResult(at:now,hours:unreadHours) else { return nil }
            self = .attention
        default: return nil
        }
    }
}

struct Bookmark: Codable, Sendable {
    let title: String
    let key: String
    let channel: Channel
    let date: Date
    init?(title: String, link: String) {
        guard let url = URL(string: link.trimmingCharacters(in: .whitespacesAndNewlines)),
              url.scheme == "https", url.user == nil, url.password == nil, url.port == nil else { return nil }
        let path = url.pathComponents
        guard path.count == 3, UUID(uuidString: path[2]) != nil else { return nil }
        switch (url.host, path[1]) {
        case ("claude.ai","chat"): channel = .claudeChat
        case ("chatgpt.com","c"): channel = .chat
        default: return nil
        }
        self.key = path[2]
        self.title = cleaned(title, 120)
        guard !self.title.isEmpty else { return nil }
        self.date = Date()
    }
    var session: Session {
        Session(channel: channel, key: key, title: title, detail: "手動で追加した会話", updated: date, status: .saved)
    }
}

private let markdownLinkRegex = try! NSRegularExpression(pattern:#"\[([^\]]+)\]\([^)]+\)"#)
private let secretRedactRegex = try! NSRegularExpression(pattern:secretRedactPattern)

func maskedBody(_ text: String) -> String {
    secretRedactRegex.stringByReplacingMatches(in:text,range:NSRange(text.startIndex...,in:text),withTemplate:"•••")
}
private let multiNewlineRegex = try! NSRegularExpression(pattern:#"\n{3,}"#)

func cleaned(_ value: String?, _ limit: Int = 420, preserveLines: Bool = false) -> String {
    guard let value, !value.isEmpty else { return "" }
    var text = value.count > 2500 ? String(value.prefix(2500)) : value
    if let cut = text.range(of: "<oai-mem-citation>") { text = String(text[..<cut.lowerBound]) }
    if text.contains("[") && text.contains("](") {
        let ns = text as NSString
        text = markdownLinkRegex.stringByReplacingMatches(in:text,range:NSRange(location:0,length:ns.length),withTemplate:"$1")
    }
    if text.contains("-") || text.contains("_") || text.contains(":") || text.contains("=") || text.contains(" ") {
        text = maskedBody(text)
    }
    if text.contains("**") { text = text.replacingOccurrences(of: "**", with: "") }
    if text.contains("`") { text = text.replacingOccurrences(of: "`", with: "") }
    if preserveLines {
        text = text.split(omittingEmptySubsequences:false,whereSeparator: { $0.isNewline })
            .map { $0.trimmingCharacters(in:.whitespaces) }.joined(separator:"\n")
        if text.contains("\n\n\n") {
            let ns = text as NSString
            text = multiNewlineRegex.stringByReplacingMatches(in:text,range:NSRange(location:0,length:ns.length),withTemplate:"\n\n")
        }
        text = text.trimmingCharacters(in:.newlines)
    } else {
        text = text.split(whereSeparator: { $0.isWhitespace }).joined(separator:" ")
    }
    return text.count > limit ? String(text.prefix(limit)) + "…" : text
}

func sessionExcerpt(_ value: String?) -> String { cleaned(value,1600,preserveLines:true) }

enum Filter: Hashable {
    case agents, all, attention, pinned, links, app(Provider)
    var name: String {
        switch self {
        case .agents: "エージェントの稼働状況"
        case .all: "セッション履歴"
        case .attention: "要確認・未読"
        case .pinned: "ピン留め"
        case .links: "保存したリンク"
        case .app(let p): p.rawValue
        }
    }
    var showsAgents: Bool {
        switch self {
        case .agents, .app: true
        default: false
        }
    }
    func includes(_ s: Session, pins: Set<String>, now: Date = Date(), unreadHours: Int = 24) -> Bool {
        switch self {
        case .agents: AgentSection(s,at:now,unreadHours:unreadHours) != nil
        case .all: true
        case .attention: s.status == .unread ? s.isRecentUnread(at:now,hours:unreadHours) : s.status.attention
        case .pinned: pins.contains(s.id)
        case .links: s.isLink
        case .app(let p): s.app == p && AgentSection(s,at:now,unreadHours:unreadHours) != nil
        }
    }
}

struct Snapshot: Equatable, Sendable {
    var sessions: [Session] = []
    var issues: [Provider:String] = [:]
    var grokAccess: GrokSidebar.Access?
    var counts: [Provider:Int] { Dictionary(grouping: sessions, by: \.app).mapValues(\.count) }
    var pendingRequests: [Session] { sessions.filter { $0.status == .waiting } }
}
