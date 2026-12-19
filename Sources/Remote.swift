import Darwin
import Foundation

extension Channel {
    var remoteCode: String? {
        switch self {
        case .codex: "codex"
        case .code: "code"
        case .cowork: "cowork"
        case .cli: "cli"
        case .gravity: "gravity"
        case .grok: "grok"
        default: nil
        }
    }

    func accepts(_ id: String) -> Bool {
        if self == .cli || self == .gravity || self == .cursor {
            return UUID(uuidString:id)?.uuidString.lowercased() == id.lowercased()
        }
        return remoteCode != nil && url(id) != nil
    }
}

struct RemoteSnapshot: Decodable, Sendable {
    struct Row: Decodable, Sendable {
        let kind, key, title, detail, request, status, folder: String
        let updated: Double
        let waitingSince: Double?
        let awaitingApproval: Bool?
        let awaitingAnswer: Bool?
        let completionAt: Double?
        let accountID: String?
        let accountName: String?
        let liveProcess: Bool?
        let codexCLI: Bool?
        let gravityCLI: Bool?
        var session: Session? {
            guard let channel = Channel.allCases.first(where:{ $0.remoteCode == kind }),
                  channel.accepts(key), let state = StateTag(rawValue:status),
                  updated.isFinite, updated >= 0, updated < 32503680000 else { return nil }
            return Session(channel:channel,key:key,title:title,detail:detail,
                           updated:Date(timeIntervalSince1970:updated),status:state,
                           folder:folder,request:request,remote:true,waitingSince:waitingSince,
                           awaitingApproval:awaitingApproval == true,awaitingAnswer:awaitingAnswer == true,
                           completionAt:completionAt.map { Date(timeIntervalSince1970:$0) },
                           accountID:accountID,accountName:accountName,liveProcess:liveProcess == true,
                           codexCLI:channel == .codex && codexCLI == true,
                           gravityCLI:channel == .gravity && (gravityCLI ?? true))
        }
    }
    let version: Int
    let revision: String
    let unchanged: Bool
    let issues: [String]
    let sessions: [Row]
}

enum RemoteError: LocalizedError {
    case offline, missing, launch, invalid, timedOut, pythonUnavailable, resourcesUnavailable

    var errorDescription: String? {
        switch self {
        case .offline:
            "SSH 接続に失敗しました。接続先、ホスト鍵の登録、鍵認証を確認してください。"
        case .missing:
            "SSH 接続先でこのセッションを見つけられません。"
        case .launch:
            "SSH 接続先でアプリを起動できません。Linux 側の GUI セッションとアプリを確認してください。"
        case .invalid:
            "SSH 接続先からの応答形式を確認してください。"
        case .timedOut:
            "SSH 接続先からの応答がタイムアウトしました。"
        case .pythonUnavailable:
            "SSH 接続先で python3 を実行できません。Python 3 のインストールと PATH を確認してください。"
        case .resourcesUnavailable:
            "Session Desk 同梱の Linux 用スクリプトを読み込めません。"
        }
    }
}

enum Remote {
    private static let runner = "python3 -I -B -X utf8 -"

    static func openCommand(_ item: Session) throws -> String {
        // SSH のリモートシェルには固定の種別と検証した ID だけを渡す。
        guard item.remote, let kind = item.channel.remoteCode, item.channel.accepts(item.key),
              item.key.utf8.allSatisfy({ $0 == 45 || $0 == 95 || (48...57).contains($0)
                  || (65...90).contains($0) || (97...122).contains($0) })
        else { throw RemoteError.invalid }
        return runner + " --open " + kind + " " + item.key
    }

    private static func validRevision(_ revision: String) -> Bool {
        revision.utf8.count == 64 && revision.utf8.allSatisfy {
            (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0)
        }
    }

    static func exportCommand(_ revision: String?) -> String {
        let command = runner + " --export"
        guard let revision, validRevision(revision) else { return command }
        return command + " --since " + revision
    }

    static func fetch(_ revision: String?, destination: SSHDestination) async throws -> RemoteSnapshot {
        let data = try await run(exportCommand(revision), destination: destination)
        guard let parsed = try? JSONDecoder().decode(RemoteSnapshot.self, from: data),
              parsed.version == 1, validRevision(parsed.revision),
              !parsed.unchanged || (parsed.revision == revision && parsed.sessions.isEmpty)
        else { throw RemoteError.invalid }
        return parsed
    }

    static func open(_ item: Session) async throws {
        let command = try openCommand(item)
        guard let destination = item.ssh, !item.codexCLI,
              item.channel != .cli, item.channel != .gravity else { throw RemoteError.invalid }
        _ = try await run(command, destination: destination)
    }

    // 開発用のコマンドラインバイナリも、同じソースファイルを実行する。
    static func pythonProgram() throws -> Data {
        let bundle = Bundle.main
        let directory: URL
        if bundle.bundleURL.pathExtension == "app" {
            guard let resourceURL = bundle.resourceURL else { throw RemoteError.resourcesUnavailable }
            directory = resourceURL.appendingPathComponent("Linux", isDirectory: true)
        } else {
            // Both test.sh and web.sh start in the repository root.
            let source = URL(fileURLWithPath:#filePath)
            directory = source.deletingLastPathComponent().deletingLastPathComponent()
                .appendingPathComponent("linux",isDirectory:true)
        }
        guard let usage = try? Data(contentsOf: directory.appendingPathComponent("usage.py")),
              let sessions = try? Data(contentsOf: directory.appendingPathComponent("sessions.py"))
        else { throw RemoteError.resourcesUnavailable }

        // Base64 でソースのバイト列を保ち、接続先にファイルを展開せずメモリ上で読み込む。
        let program = """
        import base64
        import sys
        import types

        def load(name, file, source):
            module = types.ModuleType(name)
            module.__file__ = file
            sys.modules[name] = module
            exec(compile(base64.b64decode(source), file, "exec"), module.__dict__)
            return module

        load("usage", "usage.py", b"\(usage.base64EncodedString())")
        source = b"\(sessions.base64EncodedString())"
        if sys.argv[1:2] != ["--open"]:
            load("__main__", "sessions.py", source)
        else:
            sessions = load("sessions", "sessions.py", source)
            kind, key = sys.argv[2:]
            if not sessions.valid(kind, key):
                sys.exit(2)
            item = next((row for row in sessions.scan()["sessions"]
                         if (row["kind"], row["key"]) == (kind, key)), None)
            if item is None:
                sys.exit(3)
            if kind in ("cli", "gravity") or item.get("codexCLI"):
                sys.exit(4)
            try:
                sessions.launch(item, sessions.desktop_env())
            except (OSError, ValueError, RuntimeError):
                sys.exit(4)
        """
        return Data(program.utf8)
    }

    private static func controlSocketPath(for destination: SSHDestination) -> String? {
        let directory = "/tmp/sessiondesk-ssh-\(getuid())"
        let endpoint = destination.host + "-" + String(destination.port ?? 0)
        let path = directory + "/" + endpoint + "-%C"
        // %C は 40 バイトに展開され、OpenSSH は作成時に一時的な接尾辞も付ける。
        guard path.utf8.count + 38 + 17 < 104 else { return nil }
        let url = URL(fileURLWithPath: directory, isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: false,
                                                 attributes: [.posixPermissions: 0o700])
        var info = stat()
        guard lstat(directory, &info) == 0, info.st_uid == getuid(),
              info.st_mode & S_IFMT == S_IFDIR, info.st_mode & 0o777 == 0o700
        else { return nil }
        return path
    }

    private static let sshOptions = [
        "-CT", "-o", "BatchMode=yes", "-o", "StrictHostKeyChecking=yes", "-o", "UpdateHostKeys=no",
        "-o", "ForwardAgent=no", "-o", "ForwardX11=no", "-o", "ClearAllForwardings=yes",
        "-o", "StdinNull=no", "-o", "ForkAfterAuthentication=no", "-o", "ConnectTimeout=7",
        "-o", "ServerAliveInterval=10", "-o", "ServerAliveCountMax=2"
    ]

    private static func sshEnvironment() -> [String:String] {
        var env = ProcessInfo.processInfo.environment
        env["SSH_ASKPASS_REQUIRE"] = "never"
        // Finder からの起動時など、環境に SSH エージェントがない場合に既存の WezTerm のリンクを使う。
        let fm = FileManager.default
        if !fm.fileExists(atPath:env["SSH_AUTH_SOCK"] ?? "") {
            let dir = fm.homeDirectoryForCurrentUser.appendingPathComponent(".local/share/wezterm")
            let files = (try? fm.contentsOfDirectory(at:dir,includingPropertiesForKeys:[.contentModificationDateKey])) ?? []
            let live = files.filter { file in
                guard file.lastPathComponent.hasPrefix("agent."),
                      let dest = try? fm.destinationOfSymbolicLink(atPath:file.path),
                      dest.hasPrefix("/var/run/com.apple.launchd."),dest.hasSuffix("/Listeners") else { return false }
                return fm.fileExists(atPath:file.path)
            }
            env["SSH_AUTH_SOCK"] = live.max(by: { a,b in
                let first = try? a.resourceValues(forKeys:[.contentModificationDateKey]).contentModificationDate
                let second = try? b.resourceValues(forKeys:[.contentModificationDateKey]).contentModificationDate
                return (first ?? .distantPast) < (second ?? .distantPast)
            })?.path
        }
        return env
    }

    static func sshArguments(_ command: String, destination: SSHDestination) -> [String] {
        var args = sshOptions
        if let socket = controlSocketPath(for: destination) {
            args += ["-o", "ControlMaster=auto", "-o", "ControlPersist=90s", "-o", "ControlPath=" + socket]
        } else {
            args += ["-o", "ControlMaster=no", "-o", "ControlPath=none"]
        }
        return args + destination.arguments.dropLast() + ["--", destination.host, command]
    }

    private static func run(_ command: String, destination: SSHDestination) async throws -> Data {
        let worker = Task.detached(priority: .utility) { () throws -> Data in
            try Task.checkCancellation()
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
            process.arguments = sshArguments(command, destination: destination)
            process.environment = sshEnvironment()
            let (status, data) = try execute(process, input: pythonProgram())
            switch status {
            case 0: return data
            case 3: throw RemoteError.missing
            case 4: throw RemoteError.launch
            case 126, 127: throw RemoteError.pythonUnavailable
            case 255: throw RemoteError.offline
            default: throw RemoteError.invalid
            }
        }
        return try await withTaskCancellationHandler {
            try await worker.value
        } onCancel: {
            worker.cancel()
        }
    }

    // 非ブロッキング I/O で入力と出力を並行に処理し、SSH が終了しても
    // パイプを継承した子プロセスからの EOF を無期限に待たない。
    static func execute(_ process: Process, input: Data, timeout: DispatchTimeInterval = .seconds(20)) throws -> (Int32, Data) {
        let stdin = Pipe()
        let stdout = Pipe()
        let stderr = Pipe()
        let writer = stdin.fileHandleForWriting
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = stderr
        var streams = [
            pollfd(fd: writer.fileDescriptor, events: Int16(POLLOUT), revents: 0),
            pollfd(fd: stdout.fileHandleForReading.fileDescriptor, events: Int16(POLLIN), revents: 0),
            pollfd(fd: stderr.fileHandleForReading.fileDescriptor, events: Int16(POLLIN), revents: 0)
        ]
        for stream in streams {
            let flags = fcntl(stream.fd, F_GETFL)
            guard flags != -1, fcntl(stream.fd, F_SETFL, flags | O_NONBLOCK) != -1 else {
                throw RemoteError.offline
            }
        }
        guard fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1) != -1 else { throw RemoteError.offline }
        do {
            try process.run()
        } catch {
            throw RemoteError.offline
        }
        defer {
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
            process.waitUntilExit()
        }

        let deadline = DispatchTime.now() + timeout
        let streamCount = nfds_t(streams.count)
        let outputLimit = 128 * 1024 * 1024
        var output = Data()
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        var sent = 0
        while process.isRunning || streams[1].fd != -1 || streams[2].fd != -1 {
            try Task.checkCancellation()
            if DispatchTime.now() >= deadline { throw RemoteError.timedOut }
            if streams[0].fd != -1, sent == input.count {
                try? writer.close()
                streams[0].fd = -1
            }
            let ready = poll(&streams, streamCount, 100)
            if ready == -1 && errno == EINTR { continue }
            guard ready >= 0 else { throw RemoteError.offline }
            if streams[0].revents != 0 {
                let fd = streams[0].fd
                let count = input.withUnsafeBytes { bytes in
                    Darwin.write(fd, bytes.baseAddress?.advanced(by: sent), bytes.count - sent)
                }
                if count > 0 {
                    sent += count
                } else if count == -1 && errno != EAGAIN && errno != EINTR {
                    try? writer.close()
                    streams[0].fd = -1
                }
            }
            for index in 1...2 where streams[index].revents != 0 {
                let fd = streams[index].fd
                let count = buffer.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
                if count == 0 {
                    streams[index].fd = -1
                } else if count == -1 && errno != EAGAIN && errno != EINTR {
                    throw RemoteError.offline
                } else if index == 1 && count > 0 {
                    guard output.count + count <= outputLimit else { throw RemoteError.invalid }
                    output.append(contentsOf: buffer.prefix(count))
                }
            }
        }
        process.waitUntilExit()
        if process.terminationStatus == 0 && sent != input.count { throw RemoteError.invalid }
        return (process.terminationStatus, output)
    }
}
