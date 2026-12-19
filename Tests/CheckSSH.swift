import Foundation

extension Check {
    @MainActor
    static func sshChecks(root: URL, now: Date, id: String) async throws {
        let alias = SSHDestination(host:"lab-box")!
        let server = SSHDestination(host:"dev@compute.example",port:"2222")!
        check(SSHDestination(id:server.id) == server && server.arguments == ["-p","2222","dev@compute.example"] &&
              SSHDestination(host:"  lab-box ") == alias && SSHDestination(host:"Mac")?.label != "Mac",
              "SSH aliases, user names, optional ports and the local Mac filter stay distinct")
        let invalid = ["","-Ffile","-oProxyCommand=x","u@-o","a@@b","ab c","x;exit","a\n","$(x)","*","x:22","../x"]
        check(invalid.allSatisfy { SSHDestination(host:$0) == nil } &&
              ["0","65536","-1","22x","+22"].allSatisfy { SSHDestination(host:"box",port:$0) == nil },
              "SSH registration rejects options, invalid ports and shell syntax")
        let command = Remote.exportCommand(String(repeating:"a",count:64))
        let arguments = Remote.sshArguments(command,destination:server)
        check(Array(arguments.suffix(5)) == ["-p","2222","--",server.host,command] &&
              arguments.contains("StrictHostKeyChecking=yes") && arguments.contains("BatchMode=yes") &&
              arguments.contains("ClearAllForwardings=yes") && !Remote.exportCommand("a ; true").contains("--since"),
              "SSH runs a fixed command with strict host checking and validated revisions")
        let home = root.appendingPathComponent("ssh-test")
        let transcript = home.appendingPathComponent(".claude/projects/demo/\(id).jsonl")
        try FileManager.default.createDirectory(at:transcript.deletingLastPathComponent(),withIntermediateDirectories:true)
        let message = Data(#"{"type":"user","message":{"content":"公開テスト"},"cwd":"/srv/demo app"}"#.utf8)
        try message.write(to:transcript)
        func scan(_ revision: String?) throws -> RemoteSnapshot {
            let process = Process()
            process.executableURL = URL(fileURLWithPath:"/usr/bin/python3")
            process.arguments = Remote.exportCommand(revision).split(separator:" ").dropFirst().map(String.init)
            process.environment = ["HOME":home.path,"PATH":"/usr/bin:/bin"]
            let (status,data) = try Remote.execute(process,input:Remote.pythonProgram())
            check(status == 0,"the bundled scanner runs via stdin with no installed helper")
            return try JSONDecoder().decode(RemoteSnapshot.self,from:data)
        }
        let full = try scan(nil)
        let delta = try scan(full.revision)
        check(full.issues.isEmpty && full.sessions.count == 1 && full.sessions.first?.key == id && full.sessions.first?.title == "公開テスト" &&
              delta.unchanged && delta.sessions.isEmpty && delta.revision == full.revision &&
              (try? Data(contentsOf:transcript)) == message,"SSH full and conditional fetch preserve the remote transcript")
        let exited = Process()
        exited.executableURL = URL(fileURLWithPath:"/usr/bin/false")
        let failure = try Remote.execute(exited,input:Data(repeating:0,count:512*1024))
        check(failure.0 != 0,"an early SSH exit while writing the scanner does not crash the app")
        let delayed = Process()
        delayed.executableURL = URL(fileURLWithPath:"/bin/sleep")
        delayed.arguments = ["5"]
        do {
            _ = try Remote.execute(delayed,input:Data(),timeout:.milliseconds(100))
            fatalError("SSH timeout did not fire")
        } catch RemoteError.timedOut {
            check(!delayed.isRunning,"SSH timeout stops the child process")
        }

        let suite = "SessionDesk.Tests.SSH." + UUID().uuidString
        let prefs = UserDefaults(suiteName:suite)!
        defer { prefs.removePersistentDomain(forName:suite) }
        var calls: [SSHDestination] = []
        var requests: [CheckedContinuation<RemoteSnapshot,any Error>] = []
        var launched = false
        let desk = Desk(scanner:Scanner(home:home),restoreSSH:true,stateDefaults:prefs,
                        launchSession:{ _,_ in launched = true; return true },clock:{ now },
                        fetchRemoteSnapshot:{ revision, destination in
            check(revision == nil,"switching SSH hosts always starts with a full snapshot")
            calls.append(destination)
            return try await withCheckedThrowingContinuation { requests.append($0) }
        })
        func waitUntil(_ condition: () -> Bool) async throws {
            for _ in 0..<150 {
                if condition() { return }
                try await Task.sleep(for:.milliseconds(10))
            }
            preconditionFailure("timed out waiting for SSH switch")
        }
        desk.fetchRemote()
        await Task.yield()
        check(!desk.remoteEnabled && desk.sshDestinations.isEmpty && calls.isEmpty,"first launch never contacts an SSH host")
        desk.saveSSH(alias)
        try await waitUntil { requests.count == 1 }
        requests[0].resume(returning:full)
        try await waitUntil { desk.remoteCount == 1 }
        let first = desk.snapshot.sessions.first { $0.remote }!
        desk.pin(first)
        let target = NotificationTarget(NotificationTarget(first).userInfo)!
        check(first.ssh == alias && first.machine == alias.host && desk.pins.contains(first.id),
              "remote rows and notifications carry the original destination")
        desk.fetchRemote(full:true)
        try await waitUntil { requests.count == 2 }
        desk.machine = alias.label
        desk.saveSSH(server)
        check(desk.machine == "両方" && desk.remoteCount == 0 && desk.remoteTime == nil &&
              !desk.snapshot.sessions.contains { $0.remote },"changing SSH hosts clears rows, selections and the old revision")
        try await waitUntil { requests.count == 3 }
        requests[2].resume(returning:full)
        try await waitUntil { desk.remoteCount == 1 }
        requests[1].resume(returning:full)
        try await Task.sleep(for:.milliseconds(40))
        let second = desk.snapshot.sessions.first { $0.remote }!
        check(second.ssh == server && first.id != second.id && !desk.pins.contains(second.id) &&
              target.match(in:[second]) == nil && calls == [alias,alias,server],
              "identical session IDs on different SSH hosts have independent state and reject stale replies")
        do {
            try await desk.openNotification(target)
            fatalError("notification crossed SSH hosts")
        } catch RemoteError.offline {
            check(!launched,"an old notification cannot open a different SSH host")
        }
        let cli = try TerminalLaunch(session:second,home:"/tmp",exists:{ $0 == TerminalLaunch.wezterm })
        check(cli.arguments.contains("/usr/bin/ssh") &&
              Array(cli.arguments.suffix(4).prefix(3)) == server.arguments &&
              cli.arguments.last?.contains("cd '/srv/demo app' && ") == true &&
              cli.arguments.last?.hasSuffix("claude --resume " + id) == true &&
              second.resumeCommand?.hasPrefix("ssh -t -p 2222 dev@compute.example ") == true,
              "Mac WezTerm and copied CLI commands use the session's SSH user, port and remote directory")
        let restored = Desk(restoreSSH:true,stateDefaults:prefs)
        check(restored.activeSSH == server && restored.sshDestinations == [alias,server],
              "SSH hosts and the selected destination survive restart")
        desk.selectSSH(nil)
        let stopped = Desk(restoreSSH:true,stateDefaults:prefs)
        check(!stopped.remoteEnabled && stopped.sshDestinations.count == 2 && desk.remoteCount == 0,
              "stopping SSH is persistent and keeps the saved hosts")
        desk.saveSSH(server,replacing:alias)
        desk.removeSSH(server)
        desk.selectSSH(alias)
        check(desk.sshDestinations.isEmpty && !desk.remoteEnabled && SSHRegistry(defaults:prefs).destinations.isEmpty,
              "editing, deduplicating and deleting SSH hosts never reconnects a deleted host")
        desk.stop()
        prefs.removeObject(forKey:SSHRegistry.key)
        prefs.set(true,forKey:"myDesktop")
        let migrated = Desk(restoreSSH:true,stateDefaults:prefs)
        check(migrated.activeSSH?.host == "myDesktop","only a previously enabled integration restores the legacy SSH alias")
        migrated.removeSSH(migrated.activeSSH!)
        check(SSHRegistry(defaults:prefs).active == nil,"a removed legacy host stays removed")
        prefs.set(["hosts":["-oBad","ok","ok"],"selected":"-oBad"],forKey:SSHRegistry.key)
        let malformed = SSHRegistry(defaults:prefs)
        check(malformed.active == nil && malformed.destinations.map(\.id) == ["ok"],
              "invalid stored SSH destinations cannot be used or silently replaced")
    }
}
