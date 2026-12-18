import Foundation

// 日報・週報向けにセッション状態変化と使用量推移を JSONL 形式で永続化する。
// 件名・状態・時刻・サービス・端末・ID のみを記録し、会話本文は保存しない。

struct ActivityMeter: Codable, Equatable, Sendable {
    let name: String
    let used: Double
}

struct ActivityEntry: Codable, Equatable, Sendable {
    enum Kind: String, Codable, Sendable {
        case state
        case usage
    }

    let at: Double
    let kind: Kind
    var id: String?
    var title: String?
    var status: String?
    var previousStatus: String?
    var service: String?
    var machine: String?
    var waitingSince: Double?
    var waitingDuration: Double?
    var awaitingApproval: Bool?
    var awaitingAnswer: Bool?
    var account: String?
    var accountLabel: String?
    var meters: [ActivityMeter]?

    var date: Date { Date(timeIntervalSince1970: at) }

    static func stateChange(session: Session, previous: StateTag?, waitingDuration: Double?, at now: Date) -> ActivityEntry {
        ActivityEntry(
            at: now.timeIntervalSince1970,
            kind: .state,
            id: session.id,
            title: cleaned(session.title, 120),
            status: session.status.rawValue,
            previousStatus: previous?.rawValue,
            service: session.sourceLabel,
            machine: session.machine,
            waitingSince: session.status == .waiting ? (session.waitingSince ?? now.timeIntervalSince1970) : nil,
            waitingDuration: waitingDuration,
            awaitingApproval: session.status == .waiting ? session.awaitingApproval : nil,
            awaitingAnswer: session.status == .waiting ? session.awaitingAnswer : nil
        )
    }

    static func usageSnapshot(quota: Quota, accountLabel: String, meters: [ActivityMeter], at now: Date) -> ActivityEntry {
        ActivityEntry(
            at: now.timeIntervalSince1970,
            kind: .usage,
            id: quota.id,
            service: quota.name,
            account: quota.account,
            accountLabel: cleaned(accountLabel, 80),
            meters: meters
        )
    }
}

struct ActivityLog: Sendable {
    static let retentionDays = 90
    static let retentionInterval = TimeInterval(retentionDays * 86_400)

    let fileURL: URL

    init(fileURL: URL) {
        self.fileURL = fileURL
    }

    static func defaultURL(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> URL {
        home.appendingPathComponent("Library/Application Support/Session Desk/activity-log.jsonl")
    }

    func append(_ entries: [ActivityEntry], now: Date = Date(), pruneOld: Bool = false) {
        guard !entries.isEmpty else { return }
        let fm = FileManager.default
        let dir = fileURL.deletingLastPathComponent()
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)

        let encoder = JSONEncoder()
        var buffer = Data()
        for entry in entries {
            guard let line = try? encoder.encode(entry) else { continue }
            buffer.append(line)
            buffer.append(0x0A)
        }
        guard !buffer.isEmpty else { return }

        if fm.fileExists(atPath: fileURL.path) {
            if let handle = try? FileHandle(forWritingTo: fileURL) {
                defer { try? handle.close() }
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: buffer)
            }
        } else {
            try? buffer.write(to: fileURL, options: .atomic)
        }

        if pruneOld {
            prune(now: now)
        }
    }

    func load(from start: Date? = nil, to end: Date? = nil) -> [ActivityEntry] {
        guard let data = try? Data(contentsOf: fileURL), !data.isEmpty else { return [] }
        let text = String(decoding: data, as: UTF8.self)
        let decoder = JSONDecoder()
        let lower = start?.timeIntervalSince1970 ?? -.infinity
        let upper = end?.timeIntervalSince1970 ?? .infinity
        var entries: [ActivityEntry] = []
        for rawLine in text.split(whereSeparator: \.isNewline) {
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty,
                  let entry = try? decoder.decode(ActivityEntry.self, from: Data(trimmed.utf8)) else { continue }
            if entry.at >= lower && entry.at < upper {
                entries.append(entry)
            }
        }
        return entries.sorted { $0.at < $1.at }
    }

    @discardableResult
    func prune(now: Date = Date()) -> Int {
        guard let data = try? Data(contentsOf: fileURL), !data.isEmpty else { return 0 }
        let cutoff = now.timeIntervalSince1970 - Self.retentionInterval
        let text = String(decoding: data, as: UTF8.self)
        let decoder = JSONDecoder()
        let encoder = JSONEncoder()
        var kept = Data()
        var dropped = 0
        for rawLine in text.split(whereSeparator: \.isNewline) {
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty,
                  let entry = try? decoder.decode(ActivityEntry.self, from: Data(trimmed.utf8)) else {
                dropped += 1
                continue
            }
            if entry.at >= cutoff {
                if let encoded = try? encoder.encode(entry) {
                    kept.append(encoded)
                    kept.append(0x0A)
                }
            } else {
                dropped += 1
            }
        }
        if dropped > 0 {
            try? kept.write(to: fileURL, options: .atomic)
        }
        return dropped
    }
}

struct ActivityTracker: Sendable {
    static let usageMinInterval: TimeInterval = 1800

    private var initialized = false
    private var previousStatuses: [String: StateTag] = [:]
    private var waitingStartedAt: [String: Double] = [:]
    private var lastUsageRecorded: [String: (at: Double, signature: String)] = [:]
    private var lastPrunedDay: String?

    mutating func observeSessions(_ sessions: [Session], at now: Date, log: ActivityLog, privateView: Bool = false) -> [ActivityEntry] {
        let nonLinks = sessions.filter { !$0.isLink }
        let currentMap = Dictionary(nonLinks.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })

        if !initialized {
            initialized = true
            for item in nonLinks {
                previousStatuses[item.id] = item.status
                if item.status == .waiting {
                    waitingStartedAt[item.id] = item.waitingSince ?? item.updated.timeIntervalSince1970
                }
            }
            return []
        }

        var entries: [ActivityEntry] = []
        let nowEpoch = now.timeIntervalSince1970

        for item in nonLinks.sorted(by: { $0.updated < $1.updated }) {
            let old = previousStatuses[item.id]
            if old == nil {
                let recentUpdate = now.timeIntervalSince(item.completionAt ?? item.updated) <= 300
                let shouldRecordNew = item.status.active ||
                    (recentUpdate && [.unread, .replied, .failed, .interrupted, .check].contains(item.status))
                if shouldRecordNew {
                    if item.status == .waiting {
                        waitingStartedAt[item.id] = item.waitingSince ?? nowEpoch
                    }
                    entries.append(.stateChange(session: item, previous: nil, waitingDuration: nil, at: now))
                }
            } else if old != item.status {
                var waitingDuration: Double?
                if old == .waiting {
                    let start = waitingStartedAt.removeValue(forKey: item.id) ?? item.waitingSince ?? nowEpoch
                    waitingDuration = max(0, nowEpoch - start)
                }
                if item.status == .waiting {
                    waitingStartedAt[item.id] = item.waitingSince ?? nowEpoch
                }
                entries.append(.stateChange(session: item, previous: old, waitingDuration: waitingDuration, at: now))
            } else if item.status == .waiting && waitingStartedAt[item.id] == nil {
                waitingStartedAt[item.id] = item.waitingSince ?? nowEpoch
            }
        }

        previousStatuses = currentMap.mapValues(\.status)
        waitingStartedAt = waitingStartedAt.filter { currentMap[$0.key]?.status == .waiting }

        if privateView {
            for index in entries.indices { entries[index].title = nil }
        }

        if !entries.isEmpty {
            let dayKey = Self.dayKey(for: now)
            let shouldPrune = lastPrunedDay != dayKey
            if shouldPrune { lastPrunedDay = dayKey }
            log.append(entries, now: now, pruneOld: shouldPrune)
        }
        return entries
    }

    mutating func observeUsage(_ quotas: [Quota], names: [String: String], at now: Date, log: ActivityLog, privateView: Bool = false) -> [ActivityEntry] {
        let nowEpoch = now.timeIntervalSince1970
        var entries: [ActivityEntry] = []

        for quota in quotas {
            let meters = quota.meters.compactMap { meter -> ActivityMeter? in
                guard let used = meter.used, used.isFinite else { return nil }
                let rounded = (used * 10).rounded() / 10
                return ActivityMeter(name: meter.name, used: rounded)
            }
            guard !meters.isEmpty else { continue }
            let signature = meters.map { "\($0.name):\($0.used)" }.joined(separator: ",")
            if let prev = lastUsageRecorded[quota.id],
               prev.signature == signature,
               nowEpoch - prev.at < Self.usageMinInterval {
                continue
            }
            lastUsageRecorded[quota.id] = (at: nowEpoch, signature: signature)
            let label = Usage.recommendationName(quota, names: names)
            entries.append(.usageSnapshot(quota: quota, accountLabel: label, meters: meters, at: now))
        }

        if privateView {
            for index in entries.indices {
                entries[index].account = nil
                entries[index].accountLabel = nil
                entries[index].id = nil
            }
        }

        if !entries.isEmpty {
            let dayKey = Self.dayKey(for: now)
            let shouldPrune = lastPrunedDay != dayKey
            if shouldPrune { lastPrunedDay = dayKey }
            log.append(entries, now: now, pruneOld: shouldPrune)
        }
        return entries
    }

    private static func dayKey(for date: Date) -> String {
        let cal = Calendar.current
        let c = cal.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
    }
}
