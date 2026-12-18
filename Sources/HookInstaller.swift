import Foundation

/// ユーザーが確認した CLI フックだけを設定に追加・解除する。
struct HookInstaller {
    static let claudeEvents = ["SessionStart","UserPromptSubmit","Notification","PermissionRequest","Stop","SubagentStop","SessionEnd"]
    static let codexEvents = ["SessionStart","UserPromptSubmit","PermissionRequest","Stop","SubagentStop","SessionEnd"]
    private static let managedArgument = "--session-desk-managed"

    struct Change {
        let setting: URL
        let file: URL
        let original: Data?
        let updated: Data
        let entries: [String]
    }

    enum Failure: LocalizedError {
        case invalid(URL), changed(URL), apply(Error,[URL])

        var errorDescription: String? {
            switch self {
            case .invalid(let file):
                return "\(file.path) のフック設定の形式を確認してください。"
            case .changed(let file):
                return "\(file.path) が確認中に変わりました。内容を取り直してください。"
            case .apply(let error, let backups):
                let paths = backups.map(\.path).joined(separator:"\n")
                return paths.isEmpty ? error.localizedDescription : error.localizedDescription + "\n\nバックアップ\n" + paths
            }
        }
    }

    let home: URL
    let receiver: String

    private var targets: [(source: String, setting: URL, events: [String])] {
        [("claude",home.appendingPathComponent(".claude/settings.json"),Self.claudeEvents),
         ("codex",home.appendingPathComponent(".codex/hooks.json"),Self.codexEvents)]
    }

    private func command(_ source: String) -> String {
        "'" + receiver.replacingOccurrences(of:"'",with:"'\\''") + "' " + source
    }

    private func managedCommand(_ source: String) -> String {
        command(source) + " " + Self.managedArgument
    }

    private func owns(_ handler: [String:Any], source: String) -> Bool {
        guard handler["type"] as? String == "command", let value = handler["command"] as? String else { return false }
        return value.hasPrefix("'") && value.hasSuffix("/" + HookEvents.marker + "' " + source + " " + Self.managedArgument)
    }

    private func configured(_ groups: [[String:Any]], source: String) -> Bool {
        groups.contains { group in
            guard group["matcher"] == nil || group["matcher"] as? String == "" || group["matcher"] as? String == "*" else { return false }
            let handlers = group["hooks"] as? [[String:Any]] ?? []
            return handlers.contains { handler in
                guard handler["type"] as? String == "command", handler["if"] == nil else { return false }
                let value = handler["command"] as? String
                return value == command(source) || value == managedCommand(source)
            }
        }
    }

    func statusLabel() -> String {
        targets.map { target in
            let label = target.source == "claude" ? "Claude" : "Codex"
            do {
                let file = try Self.resolved(target.setting)
                let root = try Self.object(try Self.read(file),file:file)
                let hooks = try Self.hooks(root,file:file)
                let count = target.events.filter { configured(hooks[$0] as? [[String:Any]] ?? [],source:target.source) }.count
                return "\(label) \(count)/\(target.events.count)"
            } catch { return "\(label) 要確認" }
        }.joined(separator:"・")
    }

    func plan(install: Bool) throws -> [Change] {
        var changes: [Change] = []
        for target in targets {
            let file = try Self.resolved(target.setting)
            let original = try Self.read(file)
            var root = try Self.object(original,file:file)
            var hooks = try Self.hooks(root,file:file)
            var entries: [String] = []
            for event in target.events {
                let existing = try Self.groups(hooks[event],file:file)
                var groups: [[String:Any]] = []
                let source = target.source
                for var group in existing {
                    let handlers = try Self.groups(group["hooks"],file:file)
                    let kept = handlers.filter { handler in
                        guard owns(handler,source:source) else { return true }
                        return install && handler["command"] as? String == managedCommand(source)
                    }
                    if kept.count != handlers.count {
                        entries.append("− \(event) · Session Desk")
                        if kept.isEmpty && group.count == 1 { continue }
                        group["hooks"] = kept
                    }
                    groups.append(group)
                }
                if install && !configured(groups,source:source) {
                    groups.append(["hooks":[["type":"command","command":managedCommand(source),"timeout":3]]])
                    entries.append("+ \(event) · " + managedCommand(source))
                }
                // 未変更のイベントを再構成しない。
                if !NSDictionary(dictionary:["groups":existing]).isEqual(to:["groups":groups]) {
                    hooks[event] = groups.isEmpty ? nil : groups
                }
            }
            guard !entries.isEmpty else { continue }
            root["hooks"] = hooks.isEmpty ? nil : hooks
            var updated = try JSONSerialization.data(withJSONObject:root,options:[.prettyPrinted,.sortedKeys,.withoutEscapingSlashes])
            updated.append(10)
            guard NSDictionary(dictionary:try Self.object(updated,file:file)).isEqual(to:root) else { throw Failure.invalid(file) }
            changes.append(Change(setting:target.setting,file:file,original:original,updated:updated,entries:entries))
        }
        guard Set(changes.map(\.file)).count == changes.count else { throw Failure.invalid(changes[0].file) }
        return changes
    }

    func apply(_ changes: [Change]) throws -> [URL] {
        for change in changes { try Self.check(change) }
        var backups: [URL] = []
        var written: [Change] = []
        do {
            for change in changes {
                try Self.check(change)
                guard let original = change.original else { continue }
                let suffix = ".sessiondesk-backup-\(Int(Date().timeIntervalSince1970))-\(UUID().uuidString.prefix(8))"
                let backup = URL(fileURLWithPath:change.file.path + suffix)
                try Self.write(original,to:backup,replace:false)
                backups.append(backup)
            }
            for change in changes {
                try Self.check(change)
                try Self.write(change.updated,to:change.file,replace:change.original != nil)
                written.append(change)
            }
        } catch {
            for change in written.reversed() {
                guard (try? Self.resolved(change.setting)) == change.file,
                      (try? Self.read(change.file)) == change.updated else { continue }
                if let original = change.original {
                    try? Self.write(original,to:change.file,replace:true)
                } else {
                    try? FileManager.default.removeItem(at:change.file)
                }
            }
            throw Failure.apply(error,backups)
        }
        return backups
    }

    private static func check(_ change: Change) throws {
        guard try resolved(change.setting) == change.file, try read(change.file) == change.original else {
            throw Failure.changed(change.setting)
        }
    }

    private static func read(_ file: URL) throws -> Data? {
        do { return try Data(contentsOf:file) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { return nil }
    }

    private static func write(_ data: Data, to file: URL, replace: Bool) throws {
        let manager = FileManager.default
        let folder = file.deletingLastPathComponent()
        try manager.createDirectory(at:folder,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
        let temporary = folder.appendingPathComponent(".sessiondesk-" + UUID().uuidString)
        guard manager.createFile(atPath:temporary.path,contents:data,attributes:[.posixPermissions:0o600]) else {
            throw CocoaError(.fileWriteUnknown,userInfo:[NSURLErrorKey:file])
        }
        defer { try? manager.removeItem(at:temporary) }
        if replace {
            if let mode = try manager.attributesOfItem(atPath:file.path)[.posixPermissions] {
                try manager.setAttributes([.posixPermissions:mode],ofItemAtPath:temporary.path)
            }
            guard rename(temporary.path,file.path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue:errno) ?? .EIO) }
        } else {
            // 既存ファイルを置き換えず、完全な内容だけを公開する。
            try manager.linkItem(at:temporary,to:file)
        }
    }

    private static func resolved(_ setting: URL) throws -> URL {
        var file = setting
        for _ in 0..<16 {
            guard let target = try? FileManager.default.destinationOfSymbolicLink(atPath:file.path) else { return file.standardizedFileURL }
            file = URL(fileURLWithPath:target,relativeTo:file.deletingLastPathComponent()).standardizedFileURL
        }
        throw Failure.invalid(setting)
    }

    private static func object(_ data: Data?, file: URL) throws -> [String:Any] {
        guard let data, !data.allSatisfy({ [9,10,13,32].contains($0) }) else { return [:] }
        guard let root = (try? JSONSerialization.jsonObject(with:data)) as? [String:Any] else { throw Failure.invalid(file) }
        return root
    }

    private static func hooks(_ root: [String:Any], file: URL) throws -> [String:Any] {
        guard let value = root["hooks"] else { return [:] }
        guard let hooks = value as? [String:Any] else { throw Failure.invalid(file) }
        return hooks
    }

    private static func groups(_ value: Any?, file: URL) throws -> [[String:Any]] {
        guard let value else { return [] }
        guard let groups = value as? [[String:Any]] else { throw Failure.invalid(file) }
        return groups
    }
}
