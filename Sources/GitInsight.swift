import Foundation
import Darwin

struct GitInsight: Equatable, Sendable {
    var branch = ""
    var delta = ""
    var upstream = ""
    var files: [String] = []
    var pr = ""
    var failed = false

    static func parse(_ data: Data) -> GitInsight {
        var result = GitInsight()
        var count = 0, added = 0, removed = 0
        var records = data.split(separator:0,omittingEmptySubsequences:false).makeIterator()
        while let raw = records.next() {
            let fields = String(decoding:raw,as:UTF8.self).split(separator:"\t",maxSplits:2,omittingEmptySubsequences:false)
            guard fields.count == 3 else { continue }
            var path = String(fields[2])
            if path.isEmpty {
                // リネーム時は旧名、新名の順。
                guard records.next() != nil, let name = records.next() else { break }
                path = String(decoding:name,as:UTF8.self)
            }
            count += 1
            added += Int(fields[0]) ?? 0
            removed += Int(fields[1]) ?? 0
            if count <= 10 { result.files.append(path) }
        }
        result.delta = "\(count)件 +\(added)/-\(removed)"
        return result
    }

    mutating func applyPR(_ data: Data) {
        guard let object = try? JSONSerialization.jsonObject(with:data) as? Object,
              let number = object["number"] as? Int, let state = object["state"] as? String else { return }
        pr = "#\(number) " + (object["isDraft"] as? Bool == true && state == "OPEN" ? "draft" : state.lowercased())
        let checks = (object["statusCheckRollup"] as? [Object] ?? []).map {
            $0["conclusion"] as? String ?? $0["state"] as? String ?? ""
        }
        failed = checks.contains { ["FAILURE","ERROR","TIMED_OUT","ACTION_REQUIRED"].contains($0) }
        if failed { pr += " CI fail" }
        else if checks.contains("SUCCESS") && checks.allSatisfy({ ["SUCCESS","SKIPPED","NEUTRAL"].contains($0) }) {
            pr += " CI pass"
        }
    }

    static func run(_ cwd: String, _ args: [String], executable: String = "/usr/bin/git") -> Data? {
        let process = Process(), pipe = Pipe()
        process.executableURL = URL(fileURLWithPath:executable)
        process.currentDirectoryURL = URL(fileURLWithPath:cwd,isDirectory:true)
        process.arguments = args
        var env = ProcessInfo.processInfo.environment
        env["GIT_OPTIONAL_LOCKS"] = "0"
        env["GIT_NO_LAZY_FETCH"] = "1"
        env["GH_PROMPT_DISABLED"] = "1"
        env["GH_NO_UPDATE_NOTIFIER"] = "1"
        process.environment = env
        process.standardInput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        process.standardOutput = pipe
        do { try process.run() } catch { return nil }
        DispatchQueue.global().asyncAfter(deadline:.now() + 2) {
            if process.isRunning { kill(process.processIdentifier,SIGKILL) }
        }
        var output = Data()
        while let chunk = try? pipe.fileHandleForReading.read(upToCount:65536), !chunk.isEmpty {
            output.append(chunk)
            if output.count > 4_194_304 {
                if process.isRunning { process.terminate() }
                return nil
            }
        }
        process.waitUntilExit()
        return process.terminationStatus == 0 ? output : nil
    }

    static func inspect(_ cwd: String) -> GitInsight {
        func git(_ args: String...) -> String? {
            run(cwd,args).map { String(decoding:$0,as:UTF8.self).trimmingCharacters(in:.whitespacesAndNewlines) }
        }
        guard let head = git("rev-parse","--abbrev-ref","HEAD") ?? git("symbolic-ref","--short","HEAD") else { return GitInsight() }
        var value = run(cwd,["-c","core.fsmonitor=false","diff","--no-ext-diff","--no-textconv","--numstat","-z","HEAD","--"]).map(parse) ?? GitInsight()
        value.branch = head
        if let counts = git("rev-list","--left-right","--count","HEAD...@{upstream}")?.split(whereSeparator:{$0.isWhitespace}), counts.count == 2 {
            value.upstream = "↑\(counts[0]) ↓\(counts[1])"
        }
        return value
    }
}

// 取得は直列で進め、スキャンには前回の結果を返す。
actor GitCache {
    private var values: [String:(Date,GitInsight)] = [:]
    private var pulls: [String:(Date,GitInsight)] = [:]
    private var busy = false

    func snapshot(_ folders: [String]) -> [String:GitInsight] {
        let now = Date()
        let active = Set(folders)
        values = values.filter { active.contains($0.key) }
        pulls = pulls.filter { now.timeIntervalSince($0.value.0) < 300 }
        if !busy {
            let due = folders.filter { now.timeIntervalSince(values[$0]?.0 ?? .distantPast) >= 45 }
            if !due.isEmpty {
                busy = true
                Task(priority:.utility) { await refresh(Array(due.prefix(6))) }
            }
        }
        return values.mapValues { $0.1 }
    }

    private func refresh(_ folders: [String]) async {
        for cwd in folders {
            var value = await Task.detached(priority:.utility) { GitInsight.inspect(cwd) }.value
            let branch = value.branch
            let key = cwd + "\0" + branch
            if UserDefaults.standard.bool(forKey:"pullRequestChecks"), !branch.isEmpty && branch != "HEAD" {
                if pulls[key] == nil {
                    let result = await Task.detached(priority:.utility) {
                        var pr = GitInsight()
                        if let gh = ["/opt/homebrew/bin/gh","/usr/local/bin/gh","/opt/local/bin/gh"].first(where:FileManager.default.isExecutableFile),
                           let data = GitInsight.run(cwd,["pr","view",branch,"--json","number,state,isDraft,statusCheckRollup"],executable:gh) {
                            pr.applyPR(data)
                        }
                        return pr
                    }.value
                    pulls[key] = (Date(),result)
                }
                value.pr = pulls[key]?.1.pr ?? ""
                value.failed = pulls[key]?.1.failed ?? false
            }
            values[cwd] = (Date(),value)
        }
        busy = false
    }
}
