import Darwin
import Foundation

enum ExtraUsage {
    static func cursor() -> Quota { fetch("Cursor") }

    static func fetch(_ name: String) -> Quota {
        if name == "Cursor", UserDefaults.standard.bool(forKey:"cursorCLIUsage"), let quota = cursorCLIQuota() { return quota }
        return codexBarQuota(name)
            ?? Quota(name:name,meters:[],observed:0,note:"使用率を取得できません")
    }

    private static func cursorCLIQuota() -> Quota? {
        let files = FileManager.default
        let local = files.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin/cursor-agent").path
        let paths = [local,"/opt/homebrew/bin/cursor-agent","/usr/local/bin/cursor-agent"]
        guard let path = paths.first(where:files.isExecutableFile(atPath:)) else { return nil }
        return cliQuota(URL(fileURLWithPath:path))
    }

    // /usage は対話専用。候補に組み込みコマンドが出たことを確認してから実行する。
    private static func cliQuota(_ executable: URL) -> Quota? {
        let files = FileManager.default
        let workspace = files.temporaryDirectory.appendingPathComponent("sessiondesk-cursor-" + UUID().uuidString)
        do { try files.createDirectory(at:workspace,withIntermediateDirectories:false,attributes:[.posixPermissions:0o700]) }
        catch { return nil }
        defer { try? files.removeItem(at:workspace) }

        var master: Int32 = -1, slave: Int32 = -1
        var size = winsize(ws_row:48,ws_col:126,ws_xpixel:0,ws_ypixel:0)
        guard openpty(&master,&slave,nil,nil,&size) == 0 else { return nil }
        let terminal = FileHandle(fileDescriptor:master,closeOnDealloc:true)
        let child = FileHandle(fileDescriptor:slave,closeOnDealloc:true)
        guard fcntl(master,F_SETFD,FD_CLOEXEC) != -1 else { return nil }
        defer { try? terminal.close() }
        // 起動直後に入力しても端末の行バッファに留めない。
        var settings = termios()
        guard tcgetattr(slave,&settings) == 0 else { return nil }
        cfmakeraw(&settings)
        guard tcsetattr(slave,TCSANOW,&settings) == 0 else { return nil }

        let process = Process()
        process.executableURL = executable
        process.currentDirectoryURL = workspace
        process.arguments = ["--mode","ask","--sandbox","enabled","--trust"]
        var environment = ProcessInfo.processInfo.environment
        environment["TERM"] = "xterm-256color"
        environment["NO_COLOR"] = "1"
        process.environment = environment
        process.standardInput = child
        process.standardOutput = child
        process.standardError = child
        do { try process.run() } catch { return nil }
        try? child.close()
        defer {
            if process.isRunning {
                process.terminate()
                DispatchQueue.global().asyncAfter(deadline:.now()+1) {
                    if process.isRunning { kill(process.processIdentifier,SIGKILL) }
                }
            }
        }

        let deadline = ProcessInfo.processInfo.systemUptime + 12
        var pollFD = pollfd(fd:master,events:Int16(POLLIN),revents:0)
        var buffer = [UInt8](repeating:0,count:4096)
        var output = Data()
        var commandTyped = false
        var commandSubmitted = false
        while output.count < 64 * 1024 {
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            guard remaining > 0, poll(&pollFD,1,Int32(ceil(remaining * 1000))) > 0 else { break }
            let length = buffer.withUnsafeMutableBytes { read(master,$0.baseAddress,$0.count) }
            guard length > 0 else { break }
            output.append(contentsOf:buffer.prefix(length))
            if commandSubmitted {
                if let quota = cliUsage(output,now:Date().timeIntervalSince1970) { return quota }
                if output.range(of:Data("Esc to close".utf8)) != nil { break }
                continue
            }
            let screen = plainText(output)
            if commandTyped {
                guard screen.contains("/usage"), screen.contains("Show plan and on-demand usage") else { continue }
                do { try terminal.write(contentsOf:Data("\r".utf8)) } catch { break }
                commandSubmitted = true
            } else {
                guard screen.contains("shift+tab to cycle") else { continue }
                do { try terminal.write(contentsOf:Data("/usage".utf8)) } catch { break }
                commandTyped = true
            }
            output.removeAll(keepingCapacity:true)
        }
        return nil
    }

    private static func plainText(_ data: Data) -> String {
        String(decoding:data,as:UTF8.self).replacingOccurrences(
            of:#"\x1B\][^\x07\x1B]*(?:\x07|\x1B\\)|\x1B\[[0-?]*[ -/]*[@-~]|\x1B[=>]"#,with:"",options:.regularExpression)
    }

    static func cliUsage(_ data: Data, now: Double) -> Quota? {
        let text = plainText(data)
        guard text.contains("Monthly plan and on-demand usage") else { return nil }
        let cycle = cursorCycle(text,now:now)
        for line in text.split(whereSeparator:\.isNewline) {
            let fields = line.split(whereSeparator:\.isWhitespace)
            guard fields.count >= 3, fields[0] == "Included", fields[1].hasSuffix("%"), fields[2] == "used",
                  let used = Double(fields[1].dropLast()), used.isFinite, used >= 0 else { continue }
            return Quota(name:"Cursor",meters:[Meter(name:"プラン",used:min(used,100),resets:cycle?.resets ?? 0,
                                                     window:cycle?.window ?? 0)],observed:now)
        }
        return nil
    }

    // 「Resets Jan 1」の日付（時刻は出ないので現地の 0 時とみなす）と、1か月前からの枠の長さ（分）。
    static func cursorCycle(_ text: String, now: Double) -> (resets: Double, window: Double)? {
        guard let match = text.range(of:#"Resets\s+[A-Z][a-z]{2}\s+\d{1,2}"#,options:.regularExpression) else { return nil }
        let words = text[match].split(whereSeparator:\.isWhitespace)
        let months = ["Jan","Feb","Mar","Apr","May","Jun","Jul","Aug","Sep","Oct","Nov","Dec"]
        guard words.count == 3, let month = months.firstIndex(of:String(words[1])), let day = Int(words[2]) else { return nil }
        let calendar = Calendar.current
        let today = Date(timeIntervalSince1970:now)
        var parts = DateComponents(month:month+1,day:day)
        parts.year = calendar.component(.year,from:today)
        guard var reset = calendar.date(from:parts) else { return nil }
        if reset.timeIntervalSince1970 <= now {
            parts.year! += 1
            guard let next = calendar.date(from:parts) else { return nil }
            reset = next
        }
        guard let start = calendar.date(byAdding:.month,value:-1,to:reset) else { return nil }
        return (reset.timeIntervalSince1970,reset.timeIntervalSince(start)/60)
    }

    private static func codexBarQuota(_ name: String) -> Quota? {
        guard let path = ["/opt/homebrew/bin/codexbar","/usr/local/bin/codexbar"].first(where:{
            FileManager.default.isExecutableFile(atPath:$0)
        }) else { return nil }
        let process = Process(), output = Pipe()
        process.executableURL = URL(fileURLWithPath:path)
        process.arguments = ["usage","--provider",name.lowercased(),"--format","json","--json-only","--web-timeout","10"]
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        do { try process.run() } catch { return nil }
        DispatchQueue.global().asyncAfter(deadline:.now()+25) {
            if process.isRunning { kill(process.processIdentifier,SIGKILL) }
        }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { return nil }
        return Usage.externalQuota(data,name:name,now:Date().timeIntervalSince1970)
    }
}

enum AntigravityUsage {
    private struct Response: Decodable {
        let status: String
        let response: String
    }

    static func quotas(_ data: Data, now: Double = Date().timeIntervalSince1970) -> [Quota] {
        guard let response = try? JSONDecoder().decode(Response.self,from:data), response.status == "SUCCESS" else { return [] }
        var groups: [Quota] = []
        for line in response.response.split(whereSeparator:\.isNewline) {
            let fields = line.split(separator:"\t",omittingEmptySubsequences:false).map {
                $0.trimmingCharacters(in:.whitespaces)
            }
            guard fields.count >= 3, !fields[0].isEmpty, fields[2].hasSuffix("%"),
                  let remaining = Double(fields[2].dropLast()), (0...100).contains(remaining) else { continue }
            let name: String
            switch fields[1] {
            case "Five Hour Limit Remaining": name = "5時間"
            case "Weekly Limit Remaining": name = "週"
            default: continue
            }
            let meter = Usage.meter(name,100 - remaining,fields.count > 3 ? fields[3] : nil,now:now)
            if let index = groups.firstIndex(where:{ $0.label == fields[0] }) {
                if !groups[index].meters.contains(where:{ $0.name == name }) { groups[index].meters.append(meter) }
            } else {
                groups.append(Quota(name:"Antigravity",meters:[meter],observed:now,account:fields[0],label:fields[0]))
            }
        }
        for index in groups.indices {
            groups[index].meters = Usage.orderedMeters(groups[index].meters)
        }
        return groups
    }

    static func load() async -> [Quota] {
        await Task.detached(priority:.utility) {
            let files = FileManager.default
            let candidates = [files.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin/agy").path,
                              "/opt/homebrew/bin/agy","/usr/local/bin/agy"]
            guard let executable = candidates.first(where:files.isExecutableFile(atPath:)) else { return [] }
            let process = Process()
            let output = Pipe()
            process.executableURL = URL(fileURLWithPath:executable)
            process.arguments = ["usage","--json"]
            process.standardInput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            process.standardOutput = output
            do { try process.run() } catch { return [] }
            DispatchQueue.global().asyncAfter(deadline:.now() + 15) {
                if process.isRunning { process.terminate() }
            }
            let data = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return process.terminationStatus == 0 ? quotas(data) : []
        }.value
    }
}
