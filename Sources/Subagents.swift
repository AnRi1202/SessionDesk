import Foundation
import Darwin

/// 親セッションに紐づくサブエージェント（一覧の単独行には出さない）。
struct Subagent: Identifiable, Sendable, Equatable {
    let id: String
    var name: String
    var status: StateTag
    var detail: String
    var startedAt: Date?
    var updated: Date

    func current(at now: Date) -> Subagent {
        var copy = self
        if status == .working && now.timeIntervalSince(updated) > 1800 {
            copy.status = .history
        }
        return copy
    }

    func elapsedText(at now: Date) -> String {
        if let startedAt {
            let end = status.active ? now : max(startedAt, updated)
            let seconds = max(0, end.timeIntervalSince(startedAt))
            if status.active || seconds >= 1 {
                return Subagents.formatDuration(seconds)
            }
        }
        return Subagents.formatRelative(updated, at: now)
    }
}

extension Session {
    var runningSubagentCount: Int {
        subagents.filter { $0.status.active }.count
    }

    var subagentSummary: String {
        guard !subagents.isEmpty else { return "" }
        let running = runningSubagentCount
        return running > 0
            ? "サブエージェント \(subagents.count)（実行中 \(running)）"
            : "サブエージェント \(subagents.count)"
    }
}

enum Subagents {
    static func sort(_ items: [Subagent]) -> [Subagent] {
        items.sorted { lhs, rhs in
            if lhs.status.active != rhs.status.active { return lhs.status.active }
            if lhs.updated != rhs.updated { return lhs.updated > rhs.updated }
            return lhs.id < rhs.id
        }
    }

    static func formatDuration(_ rawSeconds: TimeInterval) -> String {
        let total = max(0, Int(rawSeconds.rounded(.down)))
        if total < 60 { return "\(total)秒" }
        let minutes = total / 60
        if minutes < 60 {
            let secs = total % 60
            return secs > 0 && minutes < 10 ? "\(minutes)分\(secs)秒" : "\(minutes)分"
        }
        let hours = minutes / 60
        let remMinutes = minutes % 60
        return remMinutes > 0 ? "\(hours)時間\(remMinutes)分" : "\(hours)時間"
    }

    static func formatRelative(_ date: Date, at now: Date) -> String {
        let seconds = max(Int(now.timeIntervalSince(date)), 0)
        if seconds < 60 { return "たった今" }
        if seconds < 3600 { return "\(seconds / 60)分前" }
        if seconds < 86400 { return "\(seconds / 3600)時間前" }
        let days = seconds / 86400
        return "\(days)日前"
    }
}

// MARK: - Codex サブエージェント

struct CodexSubagentBaseRow: Sendable {
    let id: String
    let name: String
    let status: StateTag
    let detail: String
    let rawPreview: String
    let rolloutPath: String
    let createdAt: Double
    let updatedAt: Double
    let turn: String
    let projectedAt: Double
    let includeRollout: Bool
}

enum CodexSubagents {
    static func parentID(source: String, attachedParent: String) -> String? {
        if UUID(uuidString: attachedParent) != nil {
            return attachedParent
        }
        guard source.contains("parent_thread_id"),
              let obj = (try? JSONSerialization.jsonObject(with: Data(source.utf8))) as? Object,
              let sub = obj["subagent"] as? Object,
              let spawn = sub["thread_spawn"] as? Object,
              let parent = spawn["parent_thread_id"] as? String,
              UUID(uuidString: parent) != nil else {
            return nil
        }
        return parent
    }

    static func displayName(nickname: String, role: String, agentPath: String,
                            name: String, title: String, preview: String) -> String {
        let cleanNick = cleaned(nickname, 40)
        let cleanRole = cleaned(role, 30)
        if !cleanNick.isEmpty && !cleanRole.isEmpty {
            return "\(cleanNick)（\(cleanRole)）"
        }
        if !cleanNick.isEmpty { return cleanNick }
        let pathTail = cleaned((agentPath as NSString).lastPathComponent, 40)
        if !pathTail.isEmpty && pathTail != "/" && pathTail != "root" {
            return cleanRole.isEmpty ? pathTail : "\(pathTail)（\(cleanRole)）"
        }
        if let fallback = [name, title, preview].map({ cleaned($0, 60) }).first(where: { !$0.isEmpty }) {
            return fallback
        }
        return cleanRole.isEmpty ? "サブエージェント" : cleanRole
    }

    static func loadBaseRows(db: Database, log: Database?, columns: [[String]],
                             completionColumn: String, startColumn: String,
                             parentKeys: Set<String>, now: Date) -> [String: [CodexSubagentBaseRow]] {
        guard !parentKeys.isEmpty else { return [:] }
        let hasColumn: (String) -> Bool = { target in columns.contains { $0[1] == target } }
        let nameCol = hasColumn("name") ? "name" : "NULL"
        let previewCol = hasColumn("preview") ? "preview" : "title"
        let rolloutCol = hasColumn("rollout_path") ? "rollout_path" : "NULL"
        let createdCol = hasColumn("created_at") ? "created_at" : "updated_at"
        let nicknameCol = hasColumn("agent_nickname") ? "agent_nickname" : "NULL"
        let roleCol = hasColumn("agent_role") ? "agent_role" : "NULL"
        let pathCol = hasColumn("agent_path") ? "agent_path" : "NULL"
        let attachedCol = hasColumn("attached_thread_parent_id") ? "attached_thread_parent_id" : "NULL"
        let whereAttached = hasColumn("attached_thread_parent_id") ? "OR attached_thread_parent_id IS NOT NULL" : ""

        let sql = """
            SELECT id, coalesce(source,''), coalesce(\(attachedCol),''),
                   coalesce(\(nicknameCol),''), coalesce(\(roleCol),''), coalesce(\(pathCol),''),
                   substr(coalesce(\(nameCol),''),1,120), substr(coalesce(title,''),1,120),
                   substr(coalesce(\(previewCol),''),1,600),
                   \(createdCol), updated_at, coalesce(\(rolloutCol),'')
            FROM threads
            WHERE archived=0 AND (source LIKE '%subagent%' \(whereAttached))
            ORDER BY updated_at DESC
            """
        guard let rows = try? db.rows(sql), !rows.isEmpty else { return [:] }

        var directParent = [String: String]()
        directParent.reserveCapacity(rows.count)
        for row in rows {
            guard UUID(uuidString: row[0]) != nil,
                  let parent = parentID(source: row[1], attachedParent: row[2]) else { continue }
            directParent[row[0]] = parent
        }

        // 孫サブエージェントも最上位の親セッションへまとめる（循環を防止）
        func rootParent(of id: String) -> String? {
            var current = directParent[id]
            var depth = 0
            while let next = current, depth < 8 {
                if parentKeys.contains(next) { return next }
                current = directParent[next]
                depth += 1
            }
            return nil
        }

        let turnMetaStmt = try? log?.prepare("""
            SELECT status, \(completionColumn), t.turn_id, \(startColumn)
            FROM thread_turns t WHERE thread_id=? ORDER BY rollout_ordinal DESC LIMIT 1
            """)
        let turnItemStmt = try? log?.prepare("""
            SELECT substr(json_extract(item_json,'$.text'),1,1200)
            FROM thread_items i
            WHERE i.thread_id=? AND i.turn_id=? AND i.item_type='agentMessage'
            ORDER BY i.rollout_ordinal DESC LIMIT 1
            """)

        let cutoff = now.timeIntervalSince1970 - 7 * 86400
        var grouped = [String: [CodexSubagentBaseRow]]()

        for row in rows {
            let id = row[0]
            guard UUID(uuidString: id) != nil,
                  let root = rootParent(of: id),
                  let updatedStamp = Double(row[10]) else { continue }
            let createdStamp = Double(row[9]) ?? updatedStamp
            let label = displayName(nickname: row[3], role: row[4], agentPath: row[5],
                                    name: row[6], title: row[7], preview: row[8])
            let rawPreview = row[8]
            var status: StateTag = .history
            var detail = ""
            var turn = ""
            var projectedAt = 0.0
            let recent = updatedStamp > cutoff

            if recent, let turnMetaStmt, let meta = try? turnMetaStmt.firstRow(id) {
                status = codexState(meta[0])
                let comp = Usage.epoch(Double(meta[1]))
                turn = meta[2]
                let started = Usage.epoch(Double(meta[3]))
                projectedAt = max(comp, started)
                if let text = try? turnItemStmt?.firstRow(id, turn)?.first, !text.isEmpty {
                    detail = sessionExcerpt(text)
                }
            }
            if detail.isEmpty && !rawPreview.isEmpty {
                detail = cleaned(rawPreview, 240)
            }
            let entry = CodexSubagentBaseRow(
                id: id,
                name: label,
                status: status,
                detail: detail,
                rawPreview: rawPreview,
                rolloutPath: row[11],
                createdAt: createdStamp,
                updatedAt: updatedStamp,
                turn: turn,
                projectedAt: projectedAt,
                includeRollout: recent
            )
            grouped[root, default: []].append(entry)
        }
        return grouped
    }

    static func resolve(_ baseRows: [CodexSubagentBaseRow],
                        rollout: (String, Bool) -> (turn: CodexRolloutTurn?, modified: Date)?,
                        now: Date) -> [Subagent] {
        let items = baseRows.map { base -> Subagent in
            var status = base.status
            var detail = base.detail
            var updated = Date(timeIntervalSince1970: base.updatedAt)
            var turn = base.turn

            if base.includeRollout && !base.rolloutPath.isEmpty,
               let parsed = rollout(base.rolloutPath, status != .working) {
                if let event = parsed.turn, turn.isEmpty ||
                    event.supersedes(id: turn, status: status, projectedAt: base.projectedAt, threadUpdatedAt: base.updatedAt) {
                    status = event.status
                    updated = Date(timeIntervalSince1970: max(base.updatedAt, event.time))
                    let response = sessionExcerpt(event.response)
                    if turn != event.id {
                        detail = response.isEmpty ? cleaned(base.rawPreview, 240) : response
                        turn = event.id
                    } else if !response.isEmpty {
                        detail = response
                    }
                } else if let event = parsed.turn, event.id == turn, event.status == .replied,
                          status == .replied, detail.isEmpty {
                    detail = sessionExcerpt(event.response)
                }
                if status == .working,
                   parsed.turn == nil || (parsed.turn?.id == turn && parsed.turn?.status == .working) {
                    updated = max(updated, parsed.modified)
                }
                if let event = parsed.turn, event.id == turn, status == event.status, let wait = event.wait {
                    status = .waiting
                    if !wait.detail.isEmpty { detail = wait.detail }
                }
            }

            let started = base.createdAt > 0 ? Date(timeIntervalSince1970: base.createdAt) : nil
            return Subagent(
                id: base.id,
                name: base.name,
                status: status,
                detail: detail,
                startedAt: started,
                updated: updated
            ).current(at: now)
        }
        return Subagents.sort(items)
    }
}

// MARK: - Claude Code サブエージェント

struct ClaudeSubagentCacheEntry: Sendable {
    let jsonlStamp: FileStamp?
    let metaStamp: FileStamp?
    let subagent: Subagent
}

enum ClaudeSubagents {
    private static func directoryChildren(_ root: URL) -> [URL] {
        (try? FileManager.default.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
            options: .skipsHiddenFiles
        ))?.filter { url in
            let values = try? url.resourceValues(forKeys: [.isSymbolicLinkKey])
            return values?.isSymbolicLink == false
        } ?? []
    }

    static func projectEntries(_ root: URL) -> [(project: URL, entries: [URL])] {
        directoryChildren(root).compactMap { project in
            guard (try? project.resourceValues(forKeys:[.isDirectoryKey]).isDirectory) == true else { return nil }
            return (project,directoryChildren(project))
        }
    }

    static func scan(projectEntries: [(project: URL, entries: [URL])],
                     cache: inout [URL: ClaudeSubagentCacheEntry], now: Date) -> [String: [Subagent]] {
        var grouped = [String: [Subagent]]()
        var activeKeys = Set<URL>()

        func scanAgents(at subagentsDir: URL, for sessionID: String) {
            guard let values = try? subagentsDir.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
                  values.isDirectory == true, values.isSymbolicLink == false else { return }
            let files = directoryChildren(subagentsDir)
            var bases = [String: (jsonl: URL?, meta: URL?)]()
            for file in files {
                let name = file.lastPathComponent
                guard name.hasPrefix("agent-") else { continue }
                if name.hasSuffix(".jsonl") {
                    let base = String(name.dropLast(6))
                    bases[base, default: (nil, nil)].jsonl = file
                } else if name.hasSuffix(".meta.json") {
                    let base = String(name.dropLast(10))
                    bases[base, default: (nil, nil)].meta = file
                }
            }
            guard !bases.isEmpty else { return }

            var list = [Subagent]()
            list.reserveCapacity(bases.count)
            for (base, pair) in bases {
                guard let primaryURL = pair.jsonl ?? pair.meta else { continue }
                let cacheKey = subagentsDir.appendingPathComponent(base)
                activeKeys.insert(cacheKey)
                let jsonlStamp = pair.jsonl.flatMap(FileStamp.read)
                let metaStamp = pair.meta.flatMap(FileStamp.read)
                if let cached = cache[cacheKey],
                   cached.jsonlStamp == jsonlStamp,
                   cached.metaStamp == metaStamp {
                    list.append(cached.subagent.current(at: now))
                    continue
                }
                if let parsed = parse(base: base, jsonl: pair.jsonl, jsonlStamp: jsonlStamp,
                                      meta: pair.meta, metaStamp: metaStamp, now: now) {
                    cache[cacheKey] = ClaudeSubagentCacheEntry(
                        jsonlStamp: jsonlStamp,
                        metaStamp: metaStamp,
                        subagent: parsed
                    )
                    list.append(parsed.current(at: now))
                } else if primaryURL == pair.meta {
                    cache[cacheKey] = nil
                }
            }
            if !list.isEmpty {
                let previous = grouped[sessionID] ?? []
                let latest = Dictionary((previous + list).map { ($0.id, $0) }, uniquingKeysWith: {
                    $0.updated >= $1.updated ? $0 : $1
                })
                grouped[sessionID] = Subagents.sort(Array(latest.values))
            }
        }

        for (projectDir,entries) in projectEntries {
            let projectName = projectDir.lastPathComponent
            if projectName.hasPrefix("ssh-") {
                let sessionID = String(projectName.dropFirst(4))
                if UUID(uuidString: sessionID) != nil { scanAgents(at: projectDir, for: sessionID) }
            }
            for entry in entries {
                let sessionID = entry.lastPathComponent
                guard UUID(uuidString: sessionID) != nil,
                      (try? entry.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else { continue }
                scanAgents(at: entry.appendingPathComponent("subagents", isDirectory: true), for: sessionID)
            }
        }
        cache = cache.filter { activeKeys.contains($0.key) }
        return grouped
    }

    private static func parse(base: String, jsonl: URL?, jsonlStamp: FileStamp?,
                              meta: URL?, metaStamp: FileStamp?, now: Date) -> Subagent? {
        var agentType = ""
        var description = ""
        var metaFinished: Bool?
        if let meta, let data = try? Data(contentsOf: meta),
           let obj = (try? JSONSerialization.jsonObject(with: data)) as? Object {
            agentType = cleaned(obj["agentType"] as? String, 40)
            description = cleaned(obj["description"] as? String, 80)
            metaFinished = obj["finished"] as? Bool
        }

        var startedAt: Date?
        var latestTimestamp: Date?
        var firstPrompt = ""
        var lastResponse = ""
        var lastStopReason = ""
        var interrupted = false
        var failed = false

        if let jsonl, let handle = try? FileHandle(forReadingFrom: jsonl) {
            defer { try? handle.close() }
            let fileSize = (try? handle.seekToEnd()) ?? 0

            // 先頭から開始時刻と初期依頼を取得
            try? handle.seek(toOffset: 0)
            if let head = try? handle.read(upToCount: 8192) {
                for line in head.split(separator: 10) {
                    guard let obj = (try? JSONSerialization.jsonObject(with: line)) as? Object else { continue }
                    if startedAt == nil {
                        let ts = Usage.epoch(obj["timestamp"])
                        if ts.isFinite && ts > 0 { startedAt = Date(timeIntervalSince1970: ts) }
                    }
                    if firstPrompt.isEmpty, obj["type"] as? String == "user",
                       obj["isMeta"] as? Bool != true,
                       let msg = obj["message"] as? Object {
                        let text = extractText(from: msg["content"])
                        if !text.isEmpty && !text.hasPrefix("<") {
                            firstPrompt = cleaned(text, 80)
                        }
                    }
                    if startedAt != nil && !firstPrompt.isEmpty { break }
                }
            }

            // 末尾から最新状態と最新抜粋を取得（isSidechain: true も含めて読む）
            let tailOffset = fileSize > 32768 ? fileSize - 32768 : 0
            try? handle.seek(toOffset: tailOffset)
            if let tail = try? handle.read(upToCount: 32768) {
                for line in tail.split(separator: 10) {
                    guard let obj = (try? JSONSerialization.jsonObject(with: line)) as? Object,
                          let type = obj["type"] as? String else { continue }
                    let ts = Usage.epoch(obj["timestamp"])
                    if ts.isFinite && ts > 0 {
                        let date = Date(timeIntervalSince1970: ts)
                        if latestTimestamp == nil || date > latestTimestamp! { latestTimestamp = date }
                    }
                    guard let msg = obj["message"] as? Object else { continue }
                    if type == "user" {
                        let text = extractText(from: msg["content"])
                        if text.hasPrefix("[Request interrupted") {
                            interrupted = true
                        }
                    } else if type == "assistant" {
                        interrupted = false
                        failed = obj["isApiErrorMessage"] as? Bool == true || obj["error"] as? String == "rate_limit"
                        if let reason = msg["stop_reason"] as? String, !reason.isEmpty {
                            lastStopReason = reason
                        }
                        if let blocks = msg["content"] as? [Object],
                           let text = blocks.last(where: { $0["type"] as? String == "text" })?["text"] as? String {
                            let excerpt = sessionExcerpt(text)
                            if !excerpt.isEmpty { lastResponse = excerpt }
                        }
                    }
                }
            }
        }

        let fileDate = max(jsonlStamp?.date ?? .distantPast, metaStamp?.date ?? .distantPast)
        let updated = max(latestTimestamp ?? .distantPast, fileDate)
        guard updated != .distantPast else { return nil }

        let name: String
        if !description.isEmpty && !agentType.isEmpty && description.caseInsensitiveCompare(agentType) != .orderedSame {
            name = "\(description) · \(agentType)"
        } else if !description.isEmpty {
            name = description
        } else if !agentType.isEmpty {
            name = agentType
        } else if !firstPrompt.isEmpty {
            name = firstPrompt
        } else {
            name = base.hasPrefix("agent-") ? String(base.dropFirst(6)) : base
        }

        let status: StateTag
        if interrupted {
            status = .interrupted
        } else if failed {
            status = .failed
        } else if metaFinished == true || lastStopReason == "end_turn" || lastStopReason == "stop_sequence" {
            status = .replied
        } else if now.timeIntervalSince(updated) <= 1800 {
            status = .working
        } else {
            status = .history
        }

        let detail = lastResponse.isEmpty ? firstPrompt : lastResponse
        let agentID = base.hasPrefix("agent-") ? String(base.dropFirst(6)) : base
        return Subagent(
            id: agentID,
            name: name,
            status: status,
            detail: detail,
            startedAt: startedAt ?? fileDate,
            updated: updated
        )
    }

    private static func extractText(from content: Any?) -> String {
        if let text = content as? String { return text }
        guard let blocks = content as? [Object] else { return "" }
        if blocks.contains(where: { $0["type"] as? String == "tool_result" }) { return "" }
        return blocks.compactMap { $0["type"] as? String == "text" ? $0["text"] as? String : nil }
            .joined(separator: "\n")
    }
}
