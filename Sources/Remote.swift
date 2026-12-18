import AppKit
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
    case offline, missing, launch, invalid, vnc
    var errorDescription: String? {
        switch self {
        case .offline: "myDesktop に SSH 接続できません。"
        case .missing: "myDesktop でこのセッションを見つけられません。"
        case .launch: "myDesktop の XFCE でアプリを起動できません。"
        case .vnc: "myDesktop の TigerVNC 接続を開けません。TigerVNC と myDesktop の接続設定を確認してください。"
        case .invalid: "myDesktop からのデータ形式を確認してください。"
        }
    }
}

enum Remote {
    static let host = "myDesktop"
    static let runner = "/usr/bin/python3 -B ~/dev/personal/SessionDesk/linux/sessions.py"

    static func openCommand(_ item:Session) throws -> String {
        // SSH のリモートシェルには固定の種別と UUID だけを渡す
        guard item.remote, let kind = item.channel.remoteCode, item.channel.accepts(item.key),
              item.key.range(of:"^[a-fA-F0-9_-]+$|^local_[a-fA-F0-9-]+$",options:.regularExpression) != nil
        else { throw RemoteError.invalid }
        return runner + " --open " + kind + " " + item.key
    }

    static func fetch(_ revision:String?) async throws -> RemoteSnapshot {
        var command = runner + " --export"
        if let rev = revision, rev.count == 64, rev.allSatisfy({ $0.isHexDigit }) { command += " --since " + rev }
        let data = try await run(command)
        let parsed = try JSONDecoder().decode(RemoteSnapshot.self,from:data)
        guard parsed.version == 1, parsed.revision.count == 64,
              !parsed.unchanged || parsed.revision == revision else { throw RemoteError.invalid }
        return parsed
    }

    static func open(_ item: Session) async throws {
        let command = try openCommand(item)
        if item.codexCLI || item.channel == .cli || item.gravityCLI {
            try await openVNC()
        }
        _ = try await run(command)
    }

    private static func openVNC() async throws {
        let profile = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".vnc/myDesktop.tigervnc")
        guard FileManager.default.fileExists(atPath:profile.path) else { throw RemoteError.vnc }

        do {
            _ = try await run("/usr/bin/systemctl --user start vnc-display1.service")
            try await Task.detached(priority:.utility) {
                if !vncResponds() {
                    let args = ["-fNT","-o","ExitOnForwardFailure=yes","-o","ControlMaster=no",
                                "-o","ControlPath=none",host]
                    // If an existing tunnel is starting, the port may already be bound.
                    _ = try? execute("/usr/bin/ssh",sshOptions + args,environment:sshEnvironment(),captureOutput:false)
                    var ready = false
                    for _ in 0..<10 {
                        ready = vncResponds()
                        if ready { break }
                        try await Task.sleep(for:.milliseconds(250))
                    }
                    guard ready else { throw RemoteError.vnc }
                }
                try showViewer(profile)
            }.value
        } catch {
            throw RemoteError.vnc
        }
    }

    private static func showViewer(_ profile: URL) throws {
        // Reuse the viewer connected to this tunnel so repeated clicks do not open more viewers.
        let lookup = ["-a","-c","vncviewer","-iTCP:5901","-sTCP:ESTABLISHED","-t"]
        if let (status, data) = try? execute("/usr/sbin/lsof",lookup), status == 0,
           let line = String(decoding:data,as:UTF8.self).split(whereSeparator:\.isNewline).first,
           let pid = pid_t(line) {
            NSRunningApplication(processIdentifier:pid)?.activate()
            return
        }

        let viewer = Process()
        viewer.executableURL = URL(fileURLWithPath:"/Applications/TigerVNC.app/Contents/MacOS/vncviewer")
        viewer.arguments = [profile.path]
        viewer.standardInput = FileHandle.nullDevice
        viewer.standardOutput = FileHandle.nullDevice
        viewer.standardError = FileHandle.nullDevice
        try viewer.run()
    }

    private static func vncResponds() -> Bool {
        guard let (_, data) = try? execute("/usr/bin/nc",["-d","-G","1","-w","1","127.0.0.1","5901"],
                                           outputLimit:12) else { return false }
        return data.starts(with:Data("RFB ".utf8))
    }

    private static func controlSocketPath() -> String? {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("sessiondesk-ssh-\(getuid())",isDirectory:true)
        do {
            try fm.createDirectory(at:dir,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
        } catch { return nil }
        let path = dir.appendingPathComponent("myDesktop.sock").path
        // Unix domain socket paths on macOS are limited to 104 bytes.
        return path.utf8.count < 100 ? path : nil
    }

    private static let sshOptions = ["-C","-o","BatchMode=yes","-o","StrictHostKeyChecking=yes",
                                     "-o","UpdateHostKeys=no","-o","ForwardAgent=no","-o","ForwardX11=no",
                                     "-o","ConnectTimeout=7","-o","ServerAliveInterval=10","-o","ServerAliveCountMax=2"]

    private static func sshEnvironment() -> [String:String] {
        var env = ProcessInfo.processInfo.environment
        env["SSH_ASKPASS_REQUIRE"] = "never"
        // Finder からの起動時など、環境に SSH エージェントがない場合に既存の WezTerm のリンクを使う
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

    private static func execute(_ executable: String, _ args: [String], environment: [String:String]? = nil,
                                outputLimit: Int? = nil, captureOutput: Bool = true) throws -> (Int32, Data) {
        let process = Process()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath:executable)
        process.arguments = args
        process.environment = environment
        process.standardOutput = captureOutput ? output : FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        let timeout = DispatchWorkItem { if process.isRunning { process.terminate() } }
        DispatchQueue.global().asyncAfter(deadline:.now()+18,execute:timeout)
        let data: Data
        if !captureOutput {
            data = Data()
        } else if let outputLimit {
            data = output.fileHandleForReading.readData(ofLength:outputLimit)
            if process.isRunning { process.terminate() }
        } else {
            data = output.fileHandleForReading.readDataToEndOfFile()
        }
        process.waitUntilExit()
        timeout.cancel()
        return (process.terminationStatus,data)
    }

    private static func run(_ command: String) async throws -> Data {
        try await Task.detached(priority:.utility) {
            var args = ["-nT","-o","ClearAllForwardings=yes"] + sshOptions
            let socket = controlSocketPath()
            if let socket {
                args += ["-o","ControlMaster=auto","-o","ControlPersist=90s","-o","ControlPath=" + socket]
            }
            args += [host,command]
            let (status,data) = try execute("/usr/bin/ssh",args,environment:sshEnvironment())
            switch status {
            case 0: return data
            case 3: throw RemoteError.missing
            case 4: throw RemoteError.launch
            default:
                if let socket, FileManager.default.fileExists(atPath:socket) {
                    try? FileManager.default.removeItem(atPath:socket)
                }
                throw RemoteError.offline
            }
        }.value
    }
}
