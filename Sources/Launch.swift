import AppKit
import ApplicationServices

enum OpenError: LocalizedError {
    case sshAliasRequired
    case usageChanged
    case invalid, missing(String), directory, profile, historyMissing, historyLoginRequired, workspaceConfirmation, terminalUnavailable
    var errorDescription: String? {
        switch self {
        case .sshAliasRequired: "Codex のデスクトップ版には SSH の Host 別名が必要です。ユーザー名やポートを SSH 設定にまとめ、Codex と Session Desk に同じ別名を登録してください。"
        case .usageChanged: "上限が解除されたか、切り替え候補が変わりました。使用量を再確認してください。"
        case .invalid: "セッションIDを確認できません。"
        case .missing(let name): "\(name) が見つかりません。"
        case .profile: "ログイン先が変わりました。アカウント一覧を更新して、もう一度選んでください。"
        case .historyMissing: "保存先でセッションを確認できません。⌘R で履歴を更新してください。"
        case .workspaceConfirmation: "別のワークスペースで開くには、Mac版のSession Deskで確認してください。"
        case .historyLoginRequired: "履歴は残っています。保存先の Codex でログインしてから、もう一度開いてください。"
        case .directory: "元の作業フォルダが見つかりません。"
        case .terminalUnavailable: "このセッションは起動中です。元のターミナルで開いてください。"
        }
    }
}

struct CodexResume: Equatable {
    let directory: URL
    let profile: AccountProfile?
    let creator: String?

    var needsConfirmation: Bool {
        guard let creator, let profile else { return false }
        return creator != profile.account
    }

    private struct Entry {
        let creator: String?

        init?(_ key: String, in directory: URL) {
            guard let db = try? Database(directory.appendingPathComponent("state_5.sqlite")) else { return nil }
            let rows = (try? db.rows("SELECT creator_account_id FROM threads WHERE id=? AND archived=0 LIMIT 1",id:key))
                ?? (try? db.rows("SELECT NULL FROM threads WHERE id=? AND archived=0 LIMIT 1",id:key))
            guard let id = rows?.first?.first else { return nil }
            creator = UUID(uuidString:id) == nil ? nil : id
        }
    }

    init(_ session: Session, home: URL) throws {
        guard session.channel == .codex, !session.remote, UUID(uuidString:session.key) != nil else { throw OpenError.invalid }
        let standard = home.appendingPathComponent(".codex")
        let sources = [standard] + AccountProfile.extraCodexHomes(home)
        let path = session.codexProfileDirectory ?? standard.path
        let original = sources.first { $0.path == path }
        let entry = original.flatMap { Entry(session.key,in:$0) }
        let owner = entry?.creator ?? session.accountID.flatMap { UUID(uuidString:$0) == nil ? nil : $0 }
        let originalProfile = original.flatMap(AccountProfile.codexProfile(directory:))
        if let owner {
            if let original, entry != nil, originalProfile?.account == owner {
                directory = original
                profile = originalProfile
                creator = owner
                return
            }
            for candidate in sources where candidate != original {
                guard let profile = AccountProfile.codexProfile(directory:candidate), profile.account == owner,
                      let entry = Entry(session.key,in:candidate), entry.creator == nil || entry.creator == owner else { continue }
                directory = candidate
                self.profile = profile
                creator = owner
                return
            }
        }
        guard let original, entry != nil else { throw OpenError.historyMissing }
        guard original == standard || originalProfile != nil else { throw OpenError.historyLoginRequired }
        directory = original
        profile = originalProfile
        creator = owner
    }
}

extension Session {
    var resumeCommand: String? {
        guard let command = resumeInvocation else { return nil }
        guard remote else { return command }
        guard let ssh else { return nil }
        return (["ssh","-t"] + ssh.arguments + [Self.shellQuote(command)]).joined(separator:" ")
    }

    fileprivate var resumeInvocation: String? {
        let invocation: String
        let id: String
        switch channel {
        case .codex: (invocation,id) = ("codex resume",key)
        case .cli: (invocation,id) = ("claude --resume",key)
        case .code where !remote:
            guard let url = channel.url(key) else { return nil }
            guard hasLocalClaudeTranscript, let cliSessionID, UUID(uuidString:cliSessionID) != nil else {
                return "open " + Self.shellQuote(url.absoluteString)
            }
            (invocation,id) = ("claude --resume",cliSessionID)
        case .gravity where gravityCLI: (invocation,id) = ("agy --conversation",key)
        case .gravity where !remote:
            guard let url = AntigravityDesktop.resumeURL(key) else { return nil }
            return "open " + Self.shellQuote(url.absoluteString)
        case .cursor: (invocation,id) = ("agent --resume",key)
        default: return nil
        }

        guard UUID(uuidString:id) != nil else { return nil }
        var command = invocation + " " + id
        if remote {
            command = #"env "PATH=$HOME/.local/bin:$PATH" "# + command
        } else if channel == .codex, let directory = codexProfileDirectory,
                  directory != NSHomeDirectory() + "/.codex" {
            guard let path = Self.quotedResumePath(directory) else { return nil }
            command = "env -u CODEX_SQLITE_HOME CODEX_HOME=" + path + " " + command
        }
        if !folder.isEmpty {
            guard let path = Self.quotedResumePath(folder) else { return nil }
            command = "cd " + path + " && " + command
        }
        return command
    }

    private static func quotedResumePath(_ path: String) -> String? {
        guard path.hasPrefix("/"), path.rangeOfCharacter(from:.controlCharacters) == nil else { return nil }
        return shellQuote(path)
    }

    private static func shellQuote(_ value: String) -> String {
        value.split(separator:"\\",omittingEmptySubsequences:false)
            .map { "'" + $0.replacingOccurrences(of:"'",with:#"'"'"'"#) + "'" }
            .joined(separator:#""\\""#)
    }
}

struct TerminalLaunch {
    static let wezterm = "/Applications/WezTerm.app/Contents/MacOS/wezterm"
    let executable: String
    let arguments: [String]

    init(session: Session?, channel: Channel = .gravity, folder: String? = nil, home: String = NSHomeDirectory(),
         exists: (String) -> Bool = FileManager.default.isExecutableFile(atPath:)) throws {
        let terminal = Self.wezterm
        guard exists(terminal) else { throw OpenError.missing("WezTerm") }
        if let session, session.remote {
            guard let destination = session.ssh, session.codexCLI || session.channel == .cli || session.gravityCLI,
                  let command = session.resumeInvocation else { throw OpenError.invalid }
            executable = terminal
            arguments = ["start","--new-tab","--cwd",home,"--","/usr/bin/ssh","-t",
                         "-o","StrictHostKeyChecking=yes","-o","ForwardAgent=no","-o","ClearAllForwardings=yes"]
                + destination.arguments + [command]
            return
        }
        let launchChannel = session?.channel ?? channel
        let name: String
        switch launchChannel {
        case .codex where session?.codexCLI == true: name = "codex"
        case .cli: name = "claude"
        case .cursor: name = "cursor-agent"
        case .gravity where session == nil || session?.gravityCLI == true: name = "agy"
        default: throw OpenError.invalid
        }
        let roots = ["\(home)/.local/bin", "/opt/homebrew/bin","/usr/local/bin"]
        guard let tool = roots.map({ $0 + "/" + name }).first(where:exists) else { throw OpenError.missing(name) }
        var directory = home
        if let path = session?.folder ?? folder, !path.isEmpty {
            guard path.hasPrefix("/"), exists(path) else { throw OpenError.directory }
            directory = path
        }
        var args = ["start","--new-tab","--cwd",directory,"--"]
        if let session {
            guard UUID(uuidString:session.key) != nil else { throw OpenError.invalid }
            if session.codexCLI {
                let codexHome = session.codexProfileDirectory ?? home + "/.codex"
                args += ["/usr/bin/env","-u","CODEX_SQLITE_HOME",
                         "CODEX_HOME=" + codexHome,tool,"resume",session.key]
            } else {
                args += [tool,launchChannel == .gravity ? "--conversation" : "--resume",session.key]
            }
        } else {
            args.append(tool)
        }
        executable = terminal
        arguments = args
    }

    init(profile: AccountProfile, folder: String? = nil, resume: String? = nil, home: String,
         exists: (String) -> Bool = FileManager.default.isExecutableFile(atPath:)) throws {
        let terminal = Self.wezterm
        guard exists(terminal) else { throw OpenError.missing("WezTerm") }
        let cwd = folder ?? home
        guard cwd.hasPrefix("/"), exists(cwd) else { throw OpenError.directory }
        guard UUID(uuidString:profile.account) != nil else { throw OpenError.invalid }
        let isCodex = profile.provider == .codex
        let name = isCodex ? "codex" : "claude"
        let roots = [home + "/.local/bin","/opt/homebrew/bin","/usr/local/bin"]
        guard let tool = roots.map({ $0 + "/" + name }).first(where:exists) else { throw OpenError.missing(name) }
        var args = ["start","--new-tab","--cwd",cwd,"--","/usr/bin/env"]
        if isCodex {
            for key in ["OPENAI_API_KEY","CODEX_API_KEY","CODEX_ACCESS_TOKEN","CODEX_REMOTE","CODEX_SQLITE_HOME"] {
                args += ["-u",key]
            }
            args += ["CODEX_HOME=" + profile.directory.path,tool,"--no-daemon",
                     "-c","cli_auth_credentials_store=\"file\"",
                     "-c","forced_chatgpt_workspace_id=\"" + profile.account + "\""]
            if !profile.ready { args.append("login") }
        } else {
            for key in ["ANTHROPIC_API_KEY","ANTHROPIC_AUTH_TOKEN","CLAUDE_CODE_OAUTH_TOKEN","CLAUDE_CONFIG_DIR"] {
                args += ["-u",key]
            }
            if profile.directory.path != home + "/.claude" { args.append("CLAUDE_CONFIG_DIR=" + profile.directory.path) }
            args += [tool]
            if !profile.ready { args += ["auth","login","--claudeai"] }
        }
        if let resume {
            guard isCodex, profile.ready, UUID(uuidString:resume) != nil else { throw OpenError.invalid }
            args += ["resume",resume]
        }
        executable = terminal
        arguments = args
    }

    func run() throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath:executable)
        process.arguments = arguments
        var env = ProcessInfo.processInfo.environment
        // A collector or app launched from a terminal may inherit an old pane or mux socket.
        env.removeValue(forKey:"WEZTERM_PANE")
        env.removeValue(forKey:"WEZTERM_UNIX_SOCKET")
        env["PATH"] = NSHomeDirectory() + "/.local/bin:/opt/homebrew/bin:/usr/local/bin:" + (env["PATH"] ?? "/usr/bin:/bin")
        process.environment = env
        try process.run()
        Self.activateWezTerm()
    }

    private static func activateWezTerm() {
        Task { @MainActor in
            @MainActor func bringToFront() -> Bool {
                guard let app = NSRunningApplication.runningApplications(withBundleIdentifier:"com.github.wez.wezterm")
                    .first(where:{ !$0.isTerminated }) else { return false }
                NSApp?.yieldActivation(to:app)
                app.activate()
                return true
            }
            let existed = bringToFront()
            let delays: [Int] = existed ? [150] : [250,350,600]
            for ms in delays {
                try? await Task.sleep(for:.milliseconds(ms))
                _ = bringToFront()
            }
        }
    }
}

enum RunningTerminal {
    struct Pane: Decodable, Sendable {
        let pane_id: UInt64
        let is_focused: Bool?
        let tty_name: String?
        let title: String?
        let cwd: URL?
    }

    static func pane(for session: Session, requireTTY: Bool = false, home: String = NSHomeDirectory(),
                     exists: (String) -> Bool = FileManager.default.fileExists(atPath:),
                     output: (String, [String]) throws -> Data = read) throws -> Pane? {
        guard !session.remote, session.codexCLI || session.gravityCLI || session.channel == .cli || session.channel == .cursor else { return nil }
        guard let id = UUID(uuidString:session.key) else { throw OpenError.invalid }

        let owners: [pid_t]
        if session.channel == .cursor {
            let stores = CursorHistory.chatDirectories(home:URL(fileURLWithPath:home))
                .filter { UUID(uuidString:$0.lastPathComponent) == id }
                .map { $0.appendingPathComponent("store.db").path }.filter(exists)
            if stores.isEmpty {
                if session.status.active { throw OpenError.terminalUnavailable }
                return nil
            }
            owners = try Self.owners(of:stores,output:output)
        } else if session.codexCLI {
            let directory = session.codexProfileDirectory ?? home + "/.codex"
            let lock = directory + "/thread-writer-locks/" + id.uuidString.lowercased() + ".lock"
            guard exists(lock) else { return nil }
            // The lock file remains on disk after exit. Only a live file descriptor counts.
            owners = try Self.owners(of:[lock],output:output)
        } else if session.gravityCLI {
            let lock = home + "/.gemini/antigravity-cli/presence/" + id.uuidString.lowercased() + ".lock"
            guard exists(lock) else { return nil }
            // The lock file remains on disk after exit. Only a live file descriptor counts.
            owners = try Self.owners(of:[lock],output:output)
        } else {
            let root = URL(fileURLWithPath:home).appendingPathComponent(".claude/sessions")
            let files = (try? FileManager.default.contentsOfDirectory(at:root,includingPropertiesForKeys:nil)) ?? []
            owners = files.compactMap { file in
                guard file.pathExtension == "json",
                      let pid = pid_t(file.deletingPathExtension().lastPathComponent), pid > 0,
                      let data = try? Data(contentsOf:file),
                      let entry = try? JSONDecoder().decode(ClaudeProcess.self,from:data),
                      entry.pid == pid, entry.sessionId == id else { return nil }
                return pid
            }
        }
        guard !owners.isEmpty else { return nil }

        var terminals = Set<String>()
        var stillOpen = false
        for pid in owners {
            if requireTTY {
                // 停止・バックグラウンド中の CLI と同じ TTY にあるシェルへ入力を送らない。
                let args = ["-p",String(pid),"-o","pgid=","-o","tpgid="]
                let groupInfo = String(decoding:try output("/bin/ps",args),as:UTF8.self)
                let groups = groupInfo.split(whereSeparator:\.isWhitespace)
                guard groups.count == 2, let group = pid_t(groups[0]), group > 0,
                      group == pid_t(groups[1]) else { continue }
            }
            if session.channel == .cursor {
                let args = ["-nP","-a","-p",String(pid),"-d","0","-Fn"]
                let info = String(decoding:try output("/usr/sbin/lsof",args),as:UTF8.self)
                let names = info.split(whereSeparator:\.isNewline).filter { $0.hasPrefix("n/dev/tty") }
                terminals.formUnion(names.map { String($0.dropFirst()) })
                continue
            }
            let needComm = !session.codexCLI && !session.gravityCLI
            let args = ["-p",String(pid),"-o","tty="] + (needComm ? ["-o","comm="] : [])
            let info = String(decoding:try output("/bin/ps",args),as:UTF8.self)
            let parts = info.split(maxSplits:1,whereSeparator:\.isWhitespace)
            guard let tty = parts.first else { continue }
            if needComm {
                guard parts.count == 2,
                      (String(parts[1]).trimmingCharacters(in:.whitespacesAndNewlines) as NSString)
                          .lastPathComponent == "claude" else { continue }
            }
            stillOpen = true
            if tty != "??", tty != "?" { terminals.insert("/dev/" + tty) }
        }
        guard stillOpen || (session.channel == .cursor && !terminals.isEmpty) else { return nil }
        let panes = try? JSONDecoder().decode([Pane].self,
            from:output(TerminalLaunch.wezterm,["cli","--no-auto-start","list","--format","json"]))
        var matches = (panes ?? []).filter { $0.tty_name.map(terminals.contains) == true }
        if !requireTTY, matches.isEmpty, terminals.isEmpty, session.codexCLI {
            // A shared app server has no TTY. Prefer the session ID when the pane exposes it.
            matches = (panes ?? []).filter { pane in
                pane.title?.split(separator:"|").contains { field in
                    UUID(uuidString:field.trimmingCharacters(in:.whitespaces)) == id
                } == true
            }
            if matches.isEmpty, !session.title.isEmpty, session.title != session.sourceLabel, !session.folder.isEmpty {
                let directory = URL(fileURLWithPath:session.folder).standardizedFileURL.path
                matches = (panes ?? []).filter { pane in
                    guard let title = pane.title, let cwd = pane.cwd, cwd.isFileURL,
                          cwd.standardizedFileURL.path == directory else { return false }
                    let normalized = windowTitle(title)
                    return normalized == session.title || normalized.split(separator:"|").contains {
                        $0.trimmingCharacters(in:.whitespaces) == session.title
                    }
                }
            }
        }
        // Opening a chat only brings a pane forward. Sending input still requires one exact target.
        if session.channel == .cursor, !requireTTY, matches.count > 1 {
            return preferredCursorPane(matches,session:session,output:output)
        }
        guard matches.count == 1 else { throw OpenError.terminalUnavailable }
        return matches[0]
    }

    private static func preferredCursorPane(_ panes: [Pane], session: Session,
                                            output: (String, [String]) throws -> Data) -> Pane? {
        var candidates = panes
        if session.awaitingAnswer, let line = session.detail.split(whereSeparator:\.isNewline).first {
            // Compare the first question locally, ignoring whitespace introduced by terminal wrapping.
            let question = String(line.filter { !$0.isWhitespace }.prefix(64))
            if !question.isEmpty {
                let showingQuestion = panes.filter { pane in
                    let arguments = ["cli","--no-auto-start","get-text","--pane-id",String(pane.pane_id)]
                    guard let screen = try? output(TerminalLaunch.wezterm,arguments) else { return false }
                    return String(decoding:screen,as:UTF8.self).filter { !$0.isWhitespace }.contains(question)
                }
                if showingQuestion.count == 1 { return showingQuestion[0] }
                if !showingQuestion.isEmpty { candidates = showingQuestion }
            }
        }
        let focused = focusedPanes(output:output)
        return candidates.filter { focused.contains($0.pane_id) }.max { $0.pane_id < $1.pane_id }
            ?? candidates.max { $0.pane_id < $1.pane_id }
    }

    private struct Client: Decodable {
        let pid: pid_t
        let focused_pane_id: UInt64?
    }

    static func focusedPanes(pid: pid_t? = nil, output: (String, [String]) throws -> Data = read) -> Set<UInt64> {
        let arguments = ["cli","--no-auto-start","list-clients","--format","json"]
        guard let data = try? output(TerminalLaunch.wezterm,arguments),
              let clients = try? JSONDecoder().decode([Client].self,from:data) else { return [] }
        return Set(clients.filter { pid == nil || $0.pid == pid }.compactMap(\.focused_pane_id))
    }

    private static func owners(of paths: [String],
                               output: (String, [String]) throws -> Data) throws -> [pid_t] {
        let files = String(decoding:try output("/usr/sbin/lsof",["-nP","-Fp","--"] + paths),as:UTF8.self)
        return files.split(whereSeparator:\.isNewline).compactMap { line in
            guard line.first == "p", let pid = pid_t(line.dropFirst()), pid > 0 else { return nil }
            return pid
        }
    }

    private struct ClaudeProcess: Decodable {
        let pid: pid_t
        let sessionId: UUID
    }

    @MainActor
    static func focus(_ session: Session) async throws -> Bool {
        let target = try await Task.detached(priority:.userInitiated) { () -> Pane? in
            guard let pane = try pane(for:session) else { return nil }
            do {
                _ = try read(TerminalLaunch.wezterm,["cli","--no-auto-start","activate-pane","--pane-id",String(pane.pane_id)])
            }
            catch { throw OpenError.terminalUnavailable }
            return pane
        }.value
        guard let target else { return false }
        if let app = NSRunningApplication.runningApplications(withBundleIdentifier:"com.github.wez.wezterm").first {
            NSApp?.yieldActivation(to:app)
            app.activate()
            // activate-pane selects the pane in its mux window. Raise that window in macOS too.
            if let title = target.title, !title.isEmpty, AXIsProcessTrusted() {
                // タブ切り替え直後は、ウィンドウのタイトルにまだ前のタブ名が残ることがある。
                for delay in [0,80,160] {
                    if delay > 0 { try await Task.sleep(for:.milliseconds(delay)) }
                    if raiseWindow(titled:title,pid:app.processIdentifier) { break }
                }
            }
        }
        return true
    }

    private static func raiseWindow(titled title: String, pid: pid_t) -> Bool {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app,0.15)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app,kAXWindowsAttribute as CFString,&value) == .success,
              let windows = value as? [AXUIElement] else { return false }
        let target = windowTitle(title)
        let matches = windows.filter { window in
            var name: CFTypeRef?
            guard AXUIElementCopyAttributeValue(window,kAXTitleAttribute as CFString,&name) == .success,
                  let name = name as? String else { return false }
            return windowTitle(name) == target
        }
        guard matches.count == 1 else { return false }
        let raised = AXUIElementPerformAction(matches[0],kAXRaiseAction as CFString)
        AXUIElementSetAttributeValue(matches[0],kAXMainAttribute as CFString,kCFBooleanTrue)
        return raised == .success
    }

    private static func windowTitle(_ title: String) -> String {
        title.replacingOccurrences(of:#"^(?:\[\d+/\d+\]\s+)?[⠀-⣿]*\s*"#,with:"",options:.regularExpression)
    }

    /// 応答しない WezTerm や lsof の子プロセスを溜めないよう、短い時間で打ち切る。
    static func readTimeout(for executable: String) -> TimeInterval {
        executable == TerminalLaunch.wezterm ? 3 : 8
    }

    static func read(_ executable: String, _ arguments: [String]) throws -> Data {
        let process = Process()
        let pipe = Pipe()
        process.executableURL = URL(fileURLWithPath:executable)
        process.arguments = arguments
        if executable == TerminalLaunch.wezterm {
            var environment = ProcessInfo.processInfo.environment
            // A collector launched in a terminal may inherit an old pane or mux socket.
            environment.removeValue(forKey:"WEZTERM_PANE")
            environment.removeValue(forKey:"WEZTERM_UNIX_SOCKET")
            process.environment = environment
        }
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        try process.run()
        let pid = process.processIdentifier
        let stop = DispatchWorkItem {
            guard process.isRunning else { return }
            process.terminate()
            DispatchQueue.global().asyncAfter(deadline:.now()+1) {
                if process.isRunning { kill(pid,SIGKILL) }
            }
        }
        DispatchQueue.global(qos:.utility).asyncAfter(deadline:.now()+readTimeout(for:executable),execute:stop)
        defer { stop.cancel() }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        if process.terminationReason == .uncaughtSignal { throw OpenError.terminalUnavailable }
        // These tools return 1 with no results when the process has already closed.
        let canBeEmpty = executable == "/usr/sbin/lsof" || executable == "/bin/ps"
        guard process.terminationStatus == 0 || (canBeEmpty && process.terminationStatus == 1 && data.isEmpty) else {
            throw OpenError.terminalUnavailable
        }
        return data
    }
}

/// Session Desk が別アカウント用に起動・管理している ChatGPT.app インスタンス。
struct ManagedCodexInstance: Identifiable, Equatable, Sendable {
    let id: String
    let pid: pid_t
    let accountID: String
    let storage: String
    let userData: URL
}

/// ElectronのウィンドウとCodexの履歴・認証を同じワークスペースに結び付ける。
struct CodexDesktop {
    let accountID: String?
    let directory: URL
    let userData: URL
    let standard: Bool

    static func desktopRoot(_ home: URL) -> URL {
        home.appendingPathComponent("Library/Application Support/Session Desk/Desktop/Codex")
    }

    init(profile: AccountProfile?, home: URL) throws {
        let support = home.appendingPathComponent("Library/Application Support")
        let normal = home.appendingPathComponent(".codex")
        accountID = profile?.account
        directory = profile?.directory ?? normal
        standard = directory.path == normal.path
        if let profile {
            guard profile.provider == .codex, UUID(uuidString:profile.account) != nil else { throw OpenError.profile }
        }
        if let profile, !standard {
            let root = Self.desktopRoot(home)
            let own = AccountProfile.support(home).appendingPathComponent("Codex").appendingPathComponent(profile.account)
            let storage = directory.path == own.path ? "local" : directory.lastPathComponent
            userData = root.appendingPathComponent(profile.account).appendingPathComponent(storage)
        } else { userData = support.appendingPathComponent("Codex") }
    }

    func prepare(_ profile: AccountProfile?, home: URL) throws {
        guard !standard else { return }
        let files = FileManager.default
        let permissions: [FileAttributeKey:Any] = [.posixPermissions:0o700]
        try files.createDirectory(at:userData,withIntermediateDirectories:true,attributes:permissions)
        guard let profile, !profile.ready else { return }
        let own = AccountProfile.support(home).appendingPathComponent("Codex").appendingPathComponent(profile.account)
        guard own.path == directory.path else { throw OpenError.profile }
        try files.createDirectory(at:own,withIntermediateDirectories:true,attributes:permissions)
        // 初回ログインのワークスペース制約は、Session Desk自身が用意する保存先にだけ置く。
        let config = own.appendingPathComponent("config.toml")
        let constraint = "forced_chatgpt_workspace_id = \"" + profile.account + "\""
        if !files.fileExists(atPath:config.path) {
            do { try Data((constraint + "\n").utf8).write(to:config,options:.withoutOverwriting) }
            catch let error as CocoaError where error.code == .fileWriteFileExists { }
        }
        let lines = try String(contentsOf:config,encoding:.utf8).components(separatedBy:.newlines)
        guard lines.contains(constraint) else { throw OpenError.profile }
    }

    static func ownerPID(in userData: URL) -> pid_t? {
        let path = userData.appendingPathComponent("SingletonLock").path
        guard let lock = try? FileManager.default.destinationOfSymbolicLink(atPath:path),
              let suffix = lock.split(separator:"-").last, let pid = pid_t(suffix), pid > 0 else { return nil }
        return pid
    }

    func ownerPID() -> pid_t? {
        Self.ownerPID(in:userData)
    }

    static func runningInstances(home: URL = FileManager.default.homeDirectoryForCurrentUser,
                                 app: URL? = nil,
                                 isRunning: ((pid_t) -> Bool)? = nil) -> [ManagedCodexInstance] {
        let files = FileManager.default
        let root = desktopRoot(home)
        guard let accounts = try? files.contentsOfDirectory(at:root,includingPropertiesForKeys:[.isDirectoryKey],
                                                            options:.skipsHiddenFiles) else { return [] }
        let checkRunning: (pid_t) -> Bool = isRunning ?? { pid in
            guard let running = NSRunningApplication(processIdentifier:pid), !running.isTerminated else { return false }
            if let app {
                return running.bundleURL?.standardizedFileURL.path == app.standardizedFileURL.path
            }
            return running.bundleIdentifier == Provider.codex.bundle
        }
        var found: [ManagedCodexInstance] = []
        for accountDir in accounts.sorted(by:{ $0.lastPathComponent < $1.lastPathComponent }) {
            let accountID = accountDir.lastPathComponent
            if let pid = ownerPID(in:accountDir), checkRunning(pid) {
                found.append(ManagedCodexInstance(id:accountDir.path,pid:pid,accountID:accountID,
                                                  storage:"default",userData:accountDir))
            }
            guard let storages = try? files.contentsOfDirectory(at:accountDir,includingPropertiesForKeys:[.isDirectoryKey],
                                                                options:.skipsHiddenFiles) else { continue }
            for storageDir in storages.sorted(by:{ $0.lastPathComponent < $1.lastPathComponent }) {
                if let pid = ownerPID(in:storageDir), checkRunning(pid) {
                    found.append(ManagedCodexInstance(id:storageDir.path,pid:pid,accountID:accountID,
                                                      storage:storageDir.lastPathComponent,userData:storageDir))
                }
            }
        }
        return found.sorted { $0.pid < $1.pid }
    }

    static func instancesToRecycle(running: [ManagedCodexInstance], target: CodexDesktop,
                                   maxExtra: Int, activeAccountIDs: Set<String>) -> [ManagedCodexInstance] {
        guard !target.standard else { return [] }
        let others = running.filter { $0.userData.standardizedFileURL.path != target.userData.standardizedFileURL.path }
        var victims: [ManagedCodexInstance] = []
        var kept: [ManagedCodexInstance] = []

        for item in others {
            if let accountID = target.accountID, item.accountID == accountID, !activeAccountIDs.contains(item.accountID) {
                victims.append(item)
            } else {
                kept.append(item)
            }
        }

        if maxExtra > 0 {
            let overflow = (kept.count + 1) - maxExtra
            if overflow > 0 {
                let idle = kept.filter { !activeAccountIDs.contains($0.accountID) }.sorted { $0.pid < $1.pid }
                victims.append(contentsOf:idle.prefix(overflow))
            }
        }
        return victims
    }

    @MainActor
    static func terminate(_ instances: [ManagedCodexInstance]) {
        for item in instances {
            _ = NSRunningApplication(processIdentifier:item.pid)?.terminate()
        }
    }

    @MainActor
    func open(app: URL, route: URL?, maxExtraInstances: Int = 1, activeAccountIDs: Set<String> = [],
              home: URL = FileManager.default.homeDirectoryForCurrentUser) async throws {
        // 同じbundle IDを持つ別アカウントへURLが渡らないよう、既存のウィンドウはPIDで指定する。
        if let pid = ownerPID(), let running = NSRunningApplication(processIdentifier:pid),
           running.bundleURL?.standardizedFileURL.path == app.standardizedFileURL.path {
            NSApp?.yieldActivation(to:running)
            guard let route else { running.activate(); return }
            let target = NSAppleEventDescriptor(processIdentifier:pid)
            let event = NSAppleEventDescriptor(eventClass:AEEventClass(kInternetEventClass),eventID:AEEventID(kAEGetURL),
                                               targetDescriptor:target,returnID:AEReturnID(kAutoGenerateReturnID),
                                               transactionID:AETransactionID(kAnyTransactionID))
            event.setParam(NSAppleEventDescriptor(string:route.absoluteString),forKeyword:AEKeyword(keyDirectObject))
            _ = try event.sendEvent(options:[.noReply,.neverInteract],timeout:3)
            running.activate()
            return
        }

        if !standard {
            let running = Self.runningInstances(home:home,app:app)
            let victims = Self.instancesToRecycle(running:running,target:self,
                                                  maxExtra:maxExtraInstances,activeAccountIDs:activeAccountIDs)
            if !victims.isEmpty {
                Self.terminate(victims)
                try? await Task.sleep(for:.milliseconds(350))
            }
        }

        let config = NSWorkspace.OpenConfiguration()
        config.createsNewApplicationInstance = true
        config.activates = true
        if !standard {
            config.environment = ["CODEX_HOME":directory.path,"CODEX_ELECTRON_USER_DATA_PATH":userData.path]
            config.arguments = ["--user-data-dir=" + userData.path]
        }
        if let route { config.arguments.append(route.absoluteString) }
        try await NSWorkspace.shared.openApplication(at:app,configuration:config)
    }
}

/// Antigravity デスクトップアプリは既存会話を開く公開 URL スキームを持たないため、
/// アクセシビリティツリー上のサイドバーリンク（`/c/<UUID>`）から対象の会話へ遷移する。
enum AntigravityDesktop {
    private static let resumePrefix = "sessiondesk://antigravity/"

    static func resumeURL(_ key: String) -> URL? {
        guard UUID(uuidString:key) != nil else { return nil }
        return URL(string:resumePrefix + key)
    }

    static func resumeTarget(_ url: URL) -> NotificationTarget? {
        let route = url.absoluteString
        guard route.hasPrefix(resumePrefix) else { return nil }
        let key = String(route.dropFirst(resumePrefix.count))
        return NotificationTarget(["channel":Channel.gravity.rawValue,"key":key,"remote":false,"gravityCLI":false])
    }

    static func conversationID(from url: URL) -> UUID? {
        let parts = url.path.split(separator:"/",omittingEmptySubsequences:true)
        guard parts.count == 2, parts[0] == "c" else { return nil }
        return UUID(uuidString:String(parts[1]))
    }

    @discardableResult
    static func focus(_ session: Session, pid: pid_t, justLaunched: Bool) async -> Bool {
        guard session.channel == .gravity, !session.gravityCLI, !session.remote,
              let targetID = UUID(uuidString:session.key),
              AXIsProcessTrusted() else { return false }
        let resolvedPID: pid_t
        if pid > 0 {
            resolvedPID = pid
        } else if let bundle = Provider.gravity.bundle,
                  let running = NSRunningApplication.runningApplications(withBundleIdentifier:bundle).first {
            resolvedPID = running.processIdentifier
        } else {
            return false
        }
        return await Task.detached(priority:.userInitiated) {
            focusSync(targetID:targetID,pid:resolvedPID,justLaunched:justLaunched)
        }.value
    }

    private struct ScanResult {
        var match: (window: AXUIElement, link: AXUIElement)?
        var sawSidebar = false
        var sawConversationLink = false
        var toggleSidebar: AXUIElement?
    }

    private static func focusSync(targetID: UUID, pid: pid_t, justLaunched: Bool) -> Bool {
        let axApp = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(axApp,0.25)
        AXUIElementSetAttributeValue(axApp,"AXManualAccessibility" as CFString,kCFBooleanTrue)

        let deadline = Date().addingTimeInterval(justLaunched ? 5.0 : 1.5)
        var toggledSidebar = false
        var fallbackWindow: AXUIElement?

        while Date() < deadline {
            let windows: [AXUIElement] = attribute(axApp,kAXWindowsAttribute) ?? []
            if windows.isEmpty {
                Thread.sleep(forTimeInterval:0.15)
                continue
            }
            if fallbackWindow == nil { fallbackWindow = windows.first }

            let scan = scanWindows(windows,targetID:targetID,passDeadline:Date().addingTimeInterval(0.35))
            if let match = scan.match {
                AXUIElementPerformAction(match.window,kAXRaiseAction as CFString)
                AXUIElementSetAttributeValue(match.window,kAXMainAttribute as CFString,kCFBooleanTrue)
                _ = AXUIElementPerformAction(match.link,"AXScrollToVisible" as CFString)
                if AXUIElementPerformAction(match.link,kAXPressAction as CFString) == .success {
                    return true
                }
            }

            if !scan.sawSidebar, !toggledSidebar, let toggle = scan.toggleSidebar {
                toggledSidebar = true
                _ = AXUIElementPerformAction(toggle,kAXPressAction as CFString)
                Thread.sleep(forTimeInterval:0.2)
                continue
            }

            if scan.sawSidebar, scan.sawConversationLink, !justLaunched {
                if let fallbackWindow {
                    AXUIElementPerformAction(fallbackWindow,kAXRaiseAction as CFString)
                    AXUIElementSetAttributeValue(fallbackWindow,kAXMainAttribute as CFString,kCFBooleanTrue)
                }
                return false
            }

            AXUIElementSetAttributeValue(axApp,"AXManualAccessibility" as CFString,kCFBooleanTrue)
            Thread.sleep(forTimeInterval:0.15)
        }
        if let fallbackWindow {
            AXUIElementPerformAction(fallbackWindow,kAXRaiseAction as CFString)
            AXUIElementSetAttributeValue(fallbackWindow,kAXMainAttribute as CFString,kCFBooleanTrue)
        }
        return false
    }

    private static func scanWindows(_ windows: [AXUIElement], targetID: UUID, passDeadline: Date) -> ScanResult {
        var result = ScanResult()
        for window in windows {
            var stack: [AXUIElement] = [window]
            var visited = 0
            while let node = stack.popLast(), visited < 2500, Date() < passDeadline {
                visited += 1
                let role: String = attribute(node,kAXRoleAttribute) ?? ""
                if role == "AXLink" {
                    if let url: URL = attribute(node,kAXURLAttribute),
                       let id = conversationID(from:url) {
                        result.sawConversationLink = true
                        if id == targetID {
                            result.match = (window,node)
                            return result
                        }
                    }
                    continue
                }
                if role == kAXGroupRole,
                   let subrole: String = attribute(node,kAXSubroleAttribute),
                   subrole == "AXLandmarkNavigation",
                   labels(node).contains("Sidebar") {
                    result.sawSidebar = true
                } else if role == kAXButtonRole, result.toggleSidebar == nil,
                          labels(node).contains("Toggle Sidebar") {
                    result.toggleSidebar = node
                }
                let kids: [AXUIElement] = attribute(node,kAXChildrenAttribute) ?? []
                for kid in kids.reversed() { stack.append(kid) }
            }
        }
        return result
    }

    private static func labels(_ node: AXUIElement) -> [String] {
        [kAXTitleAttribute,kAXDescriptionAttribute].compactMap { attribute(node,$0) }
    }

    private static func attribute<T>(_ node: AXUIElement, _ name: String) -> T? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(node,name as CFString,&value) == .success else { return nil }
        return value as? T
    }
}

@MainActor
enum Launcher {
    static func application(_ app: Provider) -> URL? {
        guard let id = app.bundle else { return nil }
        return NSWorkspace.shared.urlForApplication(withBundleIdentifier:id)
    }

    static func sessionURL(_ session: Session) -> URL? {
        guard !session.codexCLI, let url = session.channel.url(session.key) else { return nil }
        guard session.remote, session.channel == .codex else { return url }
        guard let destination = session.ssh, destination.port == nil, !destination.host.contains("@") else { return nil }
        var route = URLComponents(url:url,resolvingAgainstBaseURL:false)
        route?.queryItems = [URLQueryItem(name:"hostId",value:"remote-ssh-discovered:\(destination.host)")]
        return route?.url
    }

    static func codexDesktop(_ profile: AccountProfile?, session: Session? = nil,
                             maxExtraInstances: Int = 1, activeAccountIDs: Set<String> = []) async throws {
        let home = FileManager.default.homeDirectoryForCurrentUser
        try profile?.validate(resume:session?.key,home:home)
        guard let app = application(.codex) else { throw OpenError.missing("Codex") }
        let route: URL
        if let session {
            guard session.channel == .codex, let link = sessionURL(session) else { throw OpenError.invalid }
            route = link
        } else { route = URL(string:"codex://threads/new")! }
        let desktop = try CodexDesktop(profile:profile,home:home)
        try desktop.prepare(profile,home:home)
        try await desktop.open(app:app,route:route,maxExtraInstances:maxExtraInstances,
                               activeAccountIDs:activeAccountIDs,home:home)
    }

    static func open(_ app: Provider, session: Session? = nil) async throws {
        try await open(app,session:session,maxExtraInstances:1,activeAccountIDs:[])
    }

    static func open(_ app: Provider, session: Session?, maxExtraInstances: Int,
                     activeAccountIDs: Set<String>) async throws {
        if let session, session.remote {
            if session.codexCLI || session.channel == .cli || session.gravityCLI {
                try TerminalLaunch(session:session).run()
                return
            }
            if session.channel != .codex {
                try await Remote.open(session)
                return
            }
            guard sessionURL(session) != nil else { throw OpenError.sshAliasRequired }
        }
        if let session, try await RunningTerminal.focus(session) { return }
        if let session, session.channel == .codex, !session.remote {
            let home = FileManager.default.homeDirectoryForCurrentUser
            let destination = try CodexResume(session,home:home)
            if destination.needsConfirmation, let profile = destination.profile {
                guard let app = NSApp else { throw OpenError.workspaceConfirmation }
                let alert = NSAlert()
                alert.messageText = "現在のログインで過去のセッションを開きますか？"
                let account = profile.label.isEmpty ? "ID …" + profile.account.suffix(6) : profile.label
                let login = profile.workspace.isEmpty ? account : account + " · " + profile.workspace
                alert.informativeText = "作成時とは別のワークスペース（\(login)）で開きます。続きを送信すると、このログインが使われます。"
                alert.addButton(withTitle:"キャンセル").keyEquivalent = "\r"
                alert.addButton(withTitle:"現在のログインで開く").keyEquivalent = ""
                app.activate()
                guard alert.runModal() == .alertSecondButtonReturn else { throw CancellationError() }
                guard try CodexResume(session,home:home) == destination else { throw OpenError.profile }
            }
            if session.codexCLI {
                if let profile = destination.profile, destination.directory.path != home.appendingPathComponent(".codex").path {
                    try profile.launch(folder:session.folder.isEmpty ? nil : session.folder,resume:session.key,home:home)
                } else {
                    var restored = session
                    restored.codexProfileDirectory = destination.directory.path
                    try TerminalLaunch(session:restored,home:home.path).run()
                }
            } else {
                try await codexDesktop(destination.profile,session:session,maxExtraInstances:maxExtraInstances,
                                       activeAccountIDs:activeAccountIDs)
            }
            return
        }
        if app == .codex {
            if let session {
                try await codexDesktop(nil,session:session,maxExtraInstances:maxExtraInstances,activeAccountIDs:activeAccountIDs)
            } else {
                guard let target = application(.codex) else { throw OpenError.missing("Codex") }
                let desktop = try CodexDesktop(profile:nil,home:FileManager.default.homeDirectoryForCurrentUser)
                try await desktop.open(app:target,route:nil,maxExtraInstances:maxExtraInstances,activeAccountIDs:activeAccountIDs)
            }
            return
        }
        if session?.channel == .cli || session?.gravityCLI == true {
            try TerminalLaunch(session:session).run()
            return
        }
        if app == .cursor {
            try TerminalLaunch(session:session,channel:.cursor).run()
            return
        }
        if app == .gravity {
            let runningApps = NSRunningApplication.runningApplications(
                withBundleIdentifier:Provider.gravity.bundle ?? ""
            )
            if let existing = runningApps.first(where:{ !$0.isTerminated }) {
                NSApp?.yieldActivation(to:existing)
                existing.activate()
                if let target = existing.bundleURL ?? application(.gravity) {
                    let config = NSWorkspace.OpenConfiguration()
                    config.activates = true
                    let running = try await NSWorkspace.shared.openApplication(at:target,configuration:config)
                    NSApp?.yieldActivation(to:running)
                    running.activate()
                    if let session {
                        await AntigravityDesktop.focus(session,pid:running.processIdentifier,justLaunched:false)
                    }
                } else if let session {
                    await AntigravityDesktop.focus(session,pid:existing.processIdentifier,justLaunched:false)
                }
            } else if let target = application(.gravity) {
                let config = NSWorkspace.OpenConfiguration()
                config.activates = true
                let running = try await NSWorkspace.shared.openApplication(at:target,configuration:config)
                NSApp?.yieldActivation(to:running)
                running.activate()
                if let session {
                    await AntigravityDesktop.focus(session,pid:running.processIdentifier,justLaunched:true)
                }
            } else {
                try TerminalLaunch(session:session).run()
            }
            return
        }
        let workspace = NSWorkspace.shared
        if app == .chat {
            let web = session.flatMap { $0.channel.url($0.key) } ?? URL(string:"https://chatgpt.com/")!
            guard workspace.open(web) else { throw OpenError.missing("ブラウザ") }
            return
        }
        guard let target = application(app) else { throw OpenError.missing(app.rawValue) }
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        if let s = session {
            guard let url = sessionURL(s) else { throw OpenError.invalid }
            try await workspace.open([url],withApplicationAt:target,configuration:config)
        } else {
            try await workspace.openApplication(at:target,configuration:config)
        }
    }
}

enum ResultVisibility {
    static func receiptTarget(_ item: Session, home: URL) -> Session {
        var target = item
        if item.channel == .codex, item.codexProfileDirectory == nil {
            target.codexProfileDirectory = home.appendingPathComponent(".codex").path
        }
        return target
    }

    static func unreadReceipt(_ item: Session) -> Bool? {
        guard item.channel == .codex, !item.codexCLI, !item.remote,
              let path = item.codexProfileDirectory else { return nil }
        let url = URL(fileURLWithPath:path).appendingPathComponent("state_5.sqlite")
        guard let row = try? Database(url).rows(
            "SELECT first_unread_turn FROM thread_read_receipts WHERE thread_id=?",
            id:item.key).first else { return nil }
        return !row[0].isEmpty
    }

    static func matches(_ item: Session, title: String?, document: String?, unique: Bool, receiptCleared: Bool = false) -> Bool {
        if let document, let url = URLComponents(string:document) {
            let parts = url.path.split(separator:"/").map(String.init) +
                (url.queryItems ?? []).filter { $0.name == "id" }.compactMap(\.value)
            if parts.contains(item.key) { return true }
            if parts.contains(where:{ UUID(uuidString:$0) != nil || $0.hasPrefix("local_") }) { return false }
        }
        if receiptCleared && [nil,"","Codex","ChatGPT"].contains(title) { return true }
        guard unique, let title, !item.title.isEmpty, item.title != item.sourceLabel,
              item.title != item.app.rawValue else { return false }
        if title == item.title || [" — "," - "," – "].contains(where:{
            title == item.title + $0 + item.app.rawValue || title == item.app.rawValue + $0 + item.title
        }) { return true }
        for suffix in ["...","…"] where title.hasSuffix(suffix) {
            let prefix = String(title.dropLast(suffix.count))
            if prefix.count >= 8, item.title.count > prefix.count, item.title.hasPrefix(prefix) { return true }
        }
        return false
    }

    private static func visible(_ item: Session, pid: pid_t, terminal: Bool, wasUnread: Bool, unique: Bool) -> Bool {
        guard let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly,.excludeDesktopElements],kCGNullWindowID)
                as? [[String:Any]],
              let window = windows.first(where:{ $0[kCGWindowLayer as String] as? Int == 0 &&
                  ($0[kCGWindowAlpha as String] as? Double ?? 0) > 0 }),
              window[kCGWindowOwnerPID as String] as? pid_t == pid else { return false }
        if terminal {
            guard let pane = try? RunningTerminal.pane(for:item) else { return false }
            return pane.is_focused ?? RunningTerminal.focusedPanes(pid:pid).contains(pane.pane_id)
        }
        var title = window[kCGWindowName as String] as? String
        var document: String?
        if AXIsProcessTrusted() {
            let app = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(app,0.15)
            func value(_ node: AXUIElement, _ key: String) -> CFTypeRef? {
                var result: CFTypeRef?
                guard AXUIElementCopyAttributeValue(node,key as CFString,&result) == .success else { return nil }
                return result
            }
            guard let focused = value(app,kAXFocusedWindowAttribute),
                  CFGetTypeID(focused) == AXUIElementGetTypeID() else { return false }
            let target = focused as! AXUIElement
            guard value(target,kAXMinimizedAttribute) as? Bool != true,
                  value(target,"AXLoading") as? Bool != true else { return false }
            title = value(target,kAXTitleAttribute) as? String ?? title
            document = value(target,kAXDocumentAttribute) as? String
        }
        let cleared = wasUnread && unreadReceipt(item) == false
        guard !wasUnread || cleared else { return false }
        return matches(item,title:title,document:document,unique:unique,receiptCleared:cleared)
    }

    @MainActor
    static func wait(for item: Session, wasUnread: Bool, unique: Bool) async throws -> Bool {
        let terminal = item.codexCLI || item.gravityCLI || item.channel == .cli || item.channel == .cursor
        guard let bundle = terminal ? "com.github.wez.wezterm" : item.app.bundle,
              !item.remote || (item.channel == .codex && !terminal) else { return false }
        let deadline = ContinuousClock.now + .seconds(5)
        var previous: pid_t?
        while ContinuousClock.now < deadline {
            try await Task.sleep(for:.milliseconds(200))
            guard let front = NSWorkspace.shared.frontmostApplication, front.bundleIdentifier == bundle else {
                previous = nil
                continue
            }
            let pid = front.processIdentifier
            let confirmed = await Task.detached {
                visible(item,pid:pid,terminal:terminal,wasUnread:wasUnread,unique:unique)
            }.value
            try Task.checkCancellation()
            guard confirmed, front.isActive else { previous = nil; continue }
            if previous == pid { return true }
            previous = pid
        }
        return false
    }
}
