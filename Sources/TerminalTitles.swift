import Foundation

/// WezTerm のタブに Session Desk の会話名を出す。
/// Codex CLI は自分で「会話名 | フォルダ」を出すので、同じ形を Claude CLI・Antigravity CLI・Cursor CLI のペインに渡す。
/// 名前はペインの user var `desk_title` に書き、タブ名への反映は wezterm.lua が行う（CLI を抜けたペインでは使わない）。
enum TerminalTitles {
    static let userVar = "desk_title"
    static let defaultsKey = "terminalTitles"

    /// 名前を書くペイン。
    struct Target: Hashable, Sendable {
        let pane: UInt64
        let tty: String
    }

    enum Kind: Equatable, Sendable { case claude, gravity, cursor }

    struct CLIProcess: Equatable, Sendable {
        let pid: pid_t
        let tty: String
        let args: [String]
    }

    /// 端末で動いている CLI と、分かれば会話 ID。
    struct Owner: Equatable, Sendable {
        let kind: Kind
        let id: String?
    }

    static func kind(of args: [String]) -> Kind? {
        guard let first = args.first else { return nil }
        let name = (first as NSString).lastPathComponent
        if name == "claude" { return .claude }
        if name == "agy" || (name == "antigravity" && first.contains("antigravity-cli")) { return .gravity }
        if name == "cursor-agent" || args.contains(where:{ $0.contains("/cursor-agent/") }) { return .cursor }
        return nil
    }

    /// `ps -axww -o pid=,tty=,args=` の出力から、端末を持つ CLI だけを取り出す。
    static func processes(_ output: String) -> [CLIProcess] {
        output.split(whereSeparator:\.isNewline).compactMap { line in
            let fields = line.split(maxSplits:2,whereSeparator:\.isWhitespace)
            guard fields.count == 3, let pid = pid_t(fields[0]), fields[1] != "??", fields[1] != "?" else { return nil }
            let args = fields[2].split(whereSeparator:\.isWhitespace).map(String.init)
            guard kind(of:args) != nil else { return nil }
            return CLIProcess(pid:pid,tty:"/dev/" + fields[1],args:args)
        }
    }

    /// `lsof -Fpn` の出力から、各プロセスが開いている会話 ID を取り出す。
    static func openConversations(_ output: String, kind: Kind) -> [pid_t:String] {
        var result: [pid_t:String] = [:]
        var current: pid_t?
        for line in output.split(whereSeparator:\.isNewline) {
            if line.first == "p" {
                current = pid_t(line.dropFirst())
                continue
            }
            guard line.first == "n", let pid = current, result[pid] == nil else { continue }
            let url = URL(fileURLWithPath:String(line.dropFirst()))
            let id: String
            switch kind {
            case .gravity:
                // agy は開いている会話の presence/<ID>.lock を持ち続ける。
                guard url.pathExtension == "lock", url.deletingLastPathComponent().lastPathComponent == "presence" else { continue }
                id = url.deletingPathExtension().lastPathComponent
            case .cursor:
                guard url.lastPathComponent == "store.db" else { continue }
                id = url.deletingLastPathComponent().lastPathComponent
            case .claude:
                continue
            }
            if UUID(uuidString:id) != nil { result[pid] = id.lowercased() }
        }
        return result
    }

    static func argument(after flag: String, in args: [String]) -> String? {
        let prefix = flag + "="
        for (index, arg) in args.enumerated() {
            if arg == flag, args.indices.contains(index + 1), UUID(uuidString:args[index + 1]) != nil {
                return args[index + 1].lowercased()
            }
            if arg.hasPrefix(prefix) {
                let value = String(arg.dropFirst(prefix.count))
                if UUID(uuidString:value) != nil { return value.lowercased() }
            }
        }
        return nil
    }

    /// 端末ごとに CLI と会話 ID を決める。
    static func owners(_ processes: [CLIProcess], claude: [pid_t:String], open: [pid_t:String]) -> [String:Owner] {
        var result: [String:Owner] = [:]
        for process in processes {
            guard let kind = kind(of:process.args) else { continue }
            let id: String? = switch kind {
            case .claude: claude[process.pid]
            case .gravity: open[process.pid] ?? argument(after:"--conversation",in:process.args)
            case .cursor: open[process.pid] ?? argument(after:"--resume",in:process.args)
            }
            // 同じ端末に親子の CLI があるときは、会話 ID の分かる方を使う。
            if let existing = result[process.tty], existing.id != nil, id == nil { continue }
            result[process.tty] = Owner(kind:kind,id:id)
        }
        return result
    }

    static func title(for session: Session) -> String {
        let name = cleaned(session.title,96)
        let folder = session.folder.isEmpty ? "" : (session.folder as NSString).lastPathComponent
        return folder.isEmpty || folder == "/" ? name : "\(name) | \(folder)"
    }

    private static func matches(_ session: Session, _ kind: Kind) -> Bool {
        guard !session.remote else { return false }
        return switch kind {
        case .claude: session.channel == .cli || session.channel == .code
        case .gravity: session.channel == .gravity && session.gravityCLI
        case .cursor: session.channel == .cursor
        }
    }

    /// ペインごとに出す名前。
    static func plan(panes: [RunningTerminal.Pane], owners: [String:Owner], sessions: [Session]) -> [Target:String] {
        var result: [Target:String] = [:]
        for pane in panes {
            guard let tty = pane.tty_name, let owner = owners[tty] else { continue }
            let candidates = sessions.filter { matches($0,owner.kind) }
            let session: Session?
            if let id = owner.id {
                session = candidates.first { $0.key.lowercased() == id }
            } else if owner.kind == .cursor, let title = pane.title?.trimmingCharacters(in:.whitespaces), !title.isEmpty {
                // Cursor CLI は待機中に会話の DB を閉じる。自分で出す会話名とフォルダから一意に決める。
                let directory = pane.cwd.flatMap { $0.isFileURL ? $0.standardizedFileURL.path : nil }
                let found = candidates.filter { candidate in
                    candidate.title == title && (directory == nil ||
                        URL(fileURLWithPath:candidate.folder).standardizedFileURL.path == directory)
                }
                session = found.count == 1 ? found[0] : nil
            } else {
                session = nil
            }
            if let session, !session.title.isEmpty { result[Target(pane:pane.pane_id,tty:tty)] = title(for:session) }
        }
        return result
    }

    /// OSC 1337 SetUserVar。WezTerm は値を base64 で受け取る。
    static func sequence(_ value: String) -> Data {
        Data("\u{1b}]1337;SetUserVar=\(userVar)=\(Data(value.utf8).base64EncodedString())\u{07}".utf8)
    }

    /// 端末に直接書く。制御端末にはせず、詰まっていれば諦める。
    static func send(_ data: Data, to tty: String) -> Bool {
        guard tty.hasPrefix("/dev/tty") else { return false }
        let fd = open(tty,O_WRONLY | O_NOCTTY | O_NONBLOCK)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        return data.withUnsafeBytes { write(fd,$0.baseAddress,$0.count) } == data.count
    }
}

/// 一覧の更新に合わせて WezTerm のタブ名を同期する。
actor TerminalTitleSync {
    static let shared = TerminalTitleSync()

    typealias Run = @Sendable (String, [String]) throws -> Data
    typealias Send = @Sendable (Data, String) -> Bool
    private let run: Run
    private let send: Send
    private let home: URL
    private let enabled: @Sendable () -> Bool
    private var applied: [TerminalTitles.Target:String] = [:]
    private var last = Date.distantPast

    init(home: URL = FileManager.default.homeDirectoryForCurrentUser,
         enabled: @escaping @Sendable () -> Bool = {
             UserDefaults.standard.bool(forKey:TerminalTitles.defaultsKey)
         },
         run: @escaping Run = RunningTerminal.read,
         send: @escaping Send = TerminalTitles.send) {
        self.home = home
        self.enabled = enabled
        self.run = run
        self.send = send
    }

    func sync(_ sessions: [Session], now: Date = Date()) {
        // 更新が続けて来ても、外部コマンドを短い間隔で何度も起動しない。
        guard now.timeIntervalSince(last) >= 2 else { return }
        last = now
        guard enabled() else {
            clear(Set(applied.keys))
            return
        }
        guard FileManager.default.isExecutableFile(atPath:TerminalLaunch.wezterm),
              let list = try? run(TerminalLaunch.wezterm,["cli","--no-auto-start","list","--format","json"]),
              let panes = try? JSONDecoder().decode([RunningTerminal.Pane].self,from:list) else { return }
        let ttys = Set(panes.compactMap(\.tty_name))
        let table = (try? run("/bin/ps",["-axww","-o","pid=,tty=,args="])).map { String(decoding:$0,as:UTF8.self) } ?? ""
        let processes = TerminalTitles.processes(table).filter { ttys.contains($0.tty) }

        var open: [pid_t:String] = [:]
        for kind in [TerminalTitles.Kind.gravity,.cursor] {
            let pids = processes.filter { TerminalTitles.kind(of:$0.args) == kind }.map { String($0.pid) }
            guard !pids.isEmpty,
                  let data = try? run("/usr/sbin/lsof",["-nP","-Fpn","-p",pids.joined(separator:",")]) else { continue }
            open.merge(TerminalTitles.openConversations(String(decoding:data,as:UTF8.self),kind:kind)) { old, _ in old }
        }
        let claude = processes.contains { TerminalTitles.kind(of:$0.args) == .claude } ? claudeSessions() : [:]
        let owners = TerminalTitles.owners(processes,claude:claude,open:open)
        let wanted = TerminalTitles.plan(panes:panes,owners:owners,sessions:sessions)

        for (target, title) in wanted where applied[target] != title {
            if send(TerminalTitles.sequence(title),target.tty) { applied[target] = title }
        }
        // 閉じたペインには書かずに忘れる。
        let alive = Set(panes.compactMap { pane in pane.tty_name.map { TerminalTitles.Target(pane:pane.pane_id,tty:$0) } })
        for target in Set(applied.keys).subtracting(alive) { applied[target] = nil }
        clear(Set(applied.keys).subtracting(wanted.keys))
    }

    /// CLI を抜けたペインの名前を消す。
    private func clear(_ targets: Set<TerminalTitles.Target>) {
        for target in targets {
            _ = send(TerminalTitles.sequence(""),target.tty)
            applied[target] = nil
        }
    }

    /// Claude Code が ~/.claude/sessions/<pid>.json に書くプロセスと会話の対応。
    private func claudeSessions() -> [pid_t:String] {
        struct Record: Decodable {
            let pid: pid_t
            let sessionId: String
        }
        let root = home.appendingPathComponent(".claude/sessions")
        let files = (try? FileManager.default.contentsOfDirectory(at:root,includingPropertiesForKeys:nil)) ?? []
        var result: [pid_t:String] = [:]
        for file in files where file.pathExtension == "json" {
            guard let data = try? Data(contentsOf:file),
                  let record = try? JSONDecoder().decode(Record.self,from:data),
                  String(record.pid) == file.deletingPathExtension().lastPathComponent else { continue }
            result[record.pid] = record.sessionId.lowercased()
        }
        return result
    }
}
