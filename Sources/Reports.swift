import Foundation

// 日報・週報の集計、ソフトウェア版・外部 AI 版の文章化、
// Obsidian への安全な書き出し（generated_by: session-desk があるファイルのみ上書き）を扱う。

enum PeriodReportKind: String, CaseIterable, Codable, Equatable, Sendable, Identifiable {
    case daily
    case weekly

    var id: Self { self }

    var label: String {
        switch self {
        case .daily: "日報"
        case .weekly: "週報"
        }
    }
}

enum PeriodReportTarget: String, CaseIterable, Codable, Equatable, Sendable {
    case current
    case previous
}

struct PeriodRange: Equatable, Codable, Sendable {
    let kind: PeriodReportKind
    let key: String
    let label: String
    let start: Date
    let end: Date
    let startDay: String
    let endDay: String

    var filename: String { key + ".md" }

    static func daily(for date: Date, calendar: Calendar = .current) -> PeriodRange {
        let start = calendar.startOfDay(for: date)
        let end = calendar.date(byAdding: .day, value: 1, to: start) ?? start.addingTimeInterval(86_400)
        let day = dayString(start, calendar: calendar)
        return PeriodRange(kind: .daily, key: day, label: day, start: start, end: end, startDay: day, endDay: day)
    }

    static func weeklyRolling(endingOn date: Date, calendar: Calendar = .current) -> PeriodRange {
        let todayStart = calendar.startOfDay(for: date)
        let start = calendar.date(byAdding: .day, value: -6, to: todayStart) ?? todayStart.addingTimeInterval(-6 * 86_400)
        let end = calendar.date(byAdding: .day, value: 1, to: todayStart) ?? todayStart.addingTimeInterval(86_400)
        let key = isoWeekString(for: todayStart, timeZone: calendar.timeZone)
        let startDay = dayString(start, calendar: calendar)
        let endDay = dayString(todayStart, calendar: calendar)
        return PeriodRange(
            kind: .weekly,
            key: key,
            label: "\(startDay) 〜 \(endDay)（\(key)）",
            start: start,
            end: end,
            startDay: startDay,
            endDay: endDay
        )
    }

    static func previousISOWeek(before date: Date, calendar: Calendar = .current) -> PeriodRange {
        var iso = Calendar(identifier: .iso8601)
        iso.timeZone = calendar.timeZone
        let thisWeekStart = iso.dateInterval(of: .weekOfYear, for: date)?.start ?? calendar.startOfDay(for: date)
        let start = iso.date(byAdding: .day, value: -7, to: thisWeekStart) ?? thisWeekStart.addingTimeInterval(-7 * 86_400)
        let end = thisWeekStart
        let lastDay = iso.date(byAdding: .day, value: -1, to: end) ?? end.addingTimeInterval(-86_400)
        let key = isoWeekString(for: start, timeZone: calendar.timeZone)
        let startDay = dayString(start, calendar: calendar)
        let endDay = dayString(lastDay, calendar: calendar)
        return PeriodRange(
            kind: .weekly,
            key: key,
            label: "\(startDay) 〜 \(endDay)（\(key)）",
            start: start,
            end: end,
            startDay: startDay,
            endDay: endDay
        )
    }

    static func resolve(kind: PeriodReportKind, target: PeriodReportTarget, now: Date, calendar: Calendar = .current) -> PeriodRange {
        switch (kind, target) {
        case (.daily, .current):
            return daily(for: now, calendar: calendar)
        case (.daily, .previous):
            let yesterday = calendar.date(byAdding: .day, value: -1, to: now) ?? now.addingTimeInterval(-86_400)
            return daily(for: yesterday, calendar: calendar)
        case (.weekly, .current):
            return weeklyRolling(endingOn: now, calendar: calendar)
        case (.weekly, .previous):
            return previousISOWeek(before: now, calendar: calendar)
        }
    }

    static func dayString(_ date: Date, calendar: Calendar = .current) -> String {
        let c = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
    }

    static func isoWeekString(for date: Date, timeZone: TimeZone = .current) -> String {
        var iso = Calendar(identifier: .iso8601)
        iso.timeZone = timeZone
        let c = iso.dateComponents([.yearForWeekOfYear, .weekOfYear], from: date)
        return String(format: "%04d-W%02d", c.yearForWeekOfYear ?? 0, c.weekOfYear ?? 0)
    }
}

struct ReportSessionItem: Equatable, Codable, Sendable, Identifiable {
    let id: String
    let title: String
    let service: String
    let machine: String
    let status: String
    let at: Double
}

struct ReportWaitingItem: Equatable, Codable, Sendable, Identifiable {
    let id: String
    let title: String
    let service: String
    let machine: String
    let count: Int
    let durationSeconds: Double
}

struct ReportUsageMeterTrend: Equatable, Codable, Sendable {
    let name: String
    let firstUsed: Double
    let lastUsed: Double
    let peakUsed: Double
    let samples: Int
}

struct ReportUsageTrend: Equatable, Codable, Sendable, Identifiable {
    let id: String
    let service: String
    let accountLabel: String
    let meters: [ReportUsageMeterTrend]
}

struct PeriodReportSummary: Equatable, Codable, Sendable {
    let range: PeriodRange
    let completed: [ReportSessionItem]
    let waitingCount: Int
    let waitingTotalSeconds: Double
    let waitingItems: [ReportWaitingItem]
    let stillWorking: [ReportSessionItem]
    let errors: [ReportSessionItem]
    let usageTrends: [ReportUsageTrend]
    let macSessionCount: Int
    let remoteSessionCount: Int

    var isEmpty: Bool {
        completed.isEmpty && waitingCount == 0 && stillWorking.isEmpty && errors.isEmpty && usageTrends.isEmpty
    }
}

enum ReportExportOutcome: Equatable, Codable, Sendable {
    case written(String)
    case skippedHumanFile(String)
    case disabled
    case failed(String)

    var exportedPath: String? {
        if case .written(let path) = self { return path }
        return nil
    }

    var notice: String? {
        switch self {
        case .written(let path):
            return "Obsidian に書き出しました: \(path)"
        case .skippedHumanFile(let path):
            return "既存のファイルに自動生成マーカーがないため上書きしませんでした: \(path)"
        case .disabled:
            return nil
        case .failed(let message):
            return "書き出しに失敗しました: \(message)"
        }
    }
}

struct PeriodReport: Equatable, Codable, Sendable, Identifiable {
    var id: String { kind.rawValue + "/" + range.key }
    let kind: PeriodReportKind
    let range: PeriodRange
    let generatedAt: Date
    let usedAI: Bool
    let serviceName: String?
    let markdown: String
    let summary: PeriodReportSummary
    var exportOutcome: ReportExportOutcome
}

enum PeriodReportBuilder {
    static func summarize(range: PeriodRange,
                          sessions: [Session],
                          entries: [ActivityEntry],
                          currentQuotas: [Quota],
                          quotaNames: [String: String] = [:],
                          now: Date = Date()) -> PeriodReportSummary {
        let startEpoch = range.start.timeIntervalSince1970
        let endEpoch = range.end.timeIntervalSince1970
        let effectiveEndEpoch = min(endEpoch, now.timeIntervalSince1970)
        let inRange: (Date) -> Bool = { date in
            let t = date.timeIntervalSince1970
            return t >= startEpoch && t < endEpoch
        }

        let stateEntries = entries.filter { $0.kind == .state && $0.at >= startEpoch && $0.at < endEpoch }
        let usageEntries = entries.filter { $0.kind == .usage && $0.at >= startEpoch && $0.at < endEpoch }
        let nonLinks = sessions.filter { !$0.isLink }

        // 1. 完了した作業（スナップショット + アクティビティログ）
        var completedByID: [String: ReportSessionItem] = [:]
        for item in nonLinks {
            let stamp = item.completionAt ?? item.updated
            let isCompleted = item.completionAt != nil || item.status == .unread || item.status == .replied
            if isCompleted && inRange(stamp) {
                completedByID[item.id] = ReportSessionItem(
                    id: item.id,
                    title: cleaned(item.title, 80),
                    service: item.sourceLabel,
                    machine: item.machine,
                    status: item.status.rawValue,
                    at: stamp.timeIntervalSince1970
                )
            }
        }
        for entry in stateEntries {
            guard let id = entry.id, let status = entry.status,
                  status == StateTag.unread.rawValue || status == StateTag.replied.rawValue else { continue }
            let existing = completedByID[id]
            if existing == nil || entry.at > existing!.at {
                completedByID[id] = ReportSessionItem(
                    id: id,
                    title: cleaned(entry.title, 80),
                    service: entry.service ?? "",
                    machine: entry.machine ?? "Mac",
                    status: status,
                    at: entry.at
                )
            }
        }

        // 2. 操作待ち（回数と合計待ち時間）
        struct WaitingAccumulator {
            var title: String
            var service: String
            var machine: String
            var count: Int = 0
            var duration: Double = 0
            var openWaitStart: Double?
        }
        var waitMap: [String: WaitingAccumulator] = [:]
        var loggedWaitingIDs = Set<String>()

        for entry in stateEntries {
            guard let id = entry.id else { continue }
            let status = entry.status ?? ""
            if status == StateTag.waiting.rawValue {
                loggedWaitingIDs.insert(id)
                var acc = waitMap[id] ?? WaitingAccumulator(
                    title: cleaned(entry.title, 80),
                    service: entry.service ?? "",
                    machine: entry.machine ?? "Mac"
                )
                acc.count += 1
                acc.openWaitStart = max(startEpoch, entry.waitingSince ?? entry.at)
                waitMap[id] = acc
            } else if entry.previousStatus == StateTag.waiting.rawValue {
                var acc = waitMap[id] ?? WaitingAccumulator(
                    title: cleaned(entry.title, 80),
                    service: entry.service ?? "",
                    machine: entry.machine ?? "Mac"
                )
                if acc.count == 0 { acc.count = 1 }
                let duration: Double
                if let recorded = entry.waitingDuration, recorded >= 0 {
                    duration = recorded
                } else if let opened = acc.openWaitStart {
                    duration = max(0, entry.at - opened)
                } else {
                    duration = 0
                }
                acc.duration += duration
                acc.openWaitStart = nil
                waitMap[id] = acc
            }
        }

        // ログに残っていない現在操作待ちのセッションも補完する
        for item in nonLinks where item.status == .waiting {
            let waitSince = item.waitingSince ?? item.updated.timeIntervalSince1970
            let waitDate = Date(timeIntervalSince1970: waitSince)
            guard inRange(waitDate) || inRange(item.updated) else { continue }
            if !loggedWaitingIDs.contains(item.id) {
                var acc = waitMap[item.id] ?? WaitingAccumulator(
                    title: cleaned(item.title, 80),
                    service: item.sourceLabel,
                    machine: item.machine
                )
                if acc.count == 0 { acc.count = 1 }
                if acc.openWaitStart == nil {
                    acc.openWaitStart = max(startEpoch, waitSince)
                }
                waitMap[item.id] = acc
            }
        }

        // 期間の終了時点でまだ操作待ちのままの分を加算する
        var waitingItems: [ReportWaitingItem] = []
        var waitingCount = 0
        var waitingTotalSeconds: Double = 0
        for (id, var acc) in waitMap {
            if let openStart = acc.openWaitStart, effectiveEndEpoch > openStart {
                acc.duration += min(effectiveEndEpoch - openStart, 86_400)
            }
            waitingCount += acc.count
            waitingTotalSeconds += acc.duration
            waitingItems.append(ReportWaitingItem(
                id: id,
                title: acc.title,
                service: acc.service,
                machine: acc.machine,
                count: acc.count,
                durationSeconds: acc.duration
            ))
        }
        waitingItems.sort {
            if $0.durationSeconds != $1.durationSeconds { return $0.durationSeconds > $1.durationSeconds }
            return $0.count > $1.count
        }

        // 3. 実行中のまま終わった・残っているもの
        var lastStateInPeriod: [String: ActivityEntry] = [:]
        for entry in stateEntries {
            if let id = entry.id {
                lastStateInPeriod[id] = entry
            }
        }
        var workingByID: [String: ReportSessionItem] = [:]
        let includesNow = now.timeIntervalSince1970 >= startEpoch && now.timeIntervalSince1970 < endEpoch
        if includesNow {
            for item in nonLinks where item.status == .working {
                workingByID[item.id] = ReportSessionItem(
                    id: item.id,
                    title: cleaned(item.title, 80),
                    service: item.sourceLabel,
                    machine: item.machine,
                    status: item.status.rawValue,
                    at: item.updated.timeIntervalSince1970
                )
            }
        }
        for (id, entry) in lastStateInPeriod where entry.status == StateTag.working.rawValue {
            if workingByID[id] == nil && completedByID[id] == nil {
                // 期間が現在を含み、現在のスナップショットで完了済みなら除外する
                if includesNow, let live = nonLinks.first(where: { $0.id == id }), live.status != .working {
                    continue
                }
                workingByID[id] = ReportSessionItem(
                    id: id,
                    title: cleaned(entry.title, 80),
                    service: entry.service ?? "",
                    machine: entry.machine ?? "Mac",
                    status: StateTag.working.rawValue,
                    at: entry.at
                )
            }
        }
        if !includesNow {
            for item in nonLinks where item.status == .working && inRange(item.updated) {
                if workingByID[item.id] == nil && completedByID[item.id] == nil {
                    workingByID[item.id] = ReportSessionItem(
                        id: item.id,
                        title: cleaned(item.title, 80),
                        service: item.sourceLabel,
                        machine: item.machine,
                        status: item.status.rawValue,
                        at: item.updated.timeIntervalSince1970
                    )
                }
            }
        }

        // 4. エラー・中断・要確認
        var errorsByID: [String: ReportSessionItem] = [:]
        let errorStatuses: Set<String> = [StateTag.failed.rawValue, StateTag.interrupted.rawValue, StateTag.check.rawValue]
        for item in nonLinks where [.failed, .interrupted, .check].contains(item.status) && inRange(item.updated) {
            errorsByID[item.id] = ReportSessionItem(
                id: item.id,
                title: cleaned(item.title, 80),
                service: item.sourceLabel,
                machine: item.machine,
                status: item.status.rawValue,
                at: item.updated.timeIntervalSince1970
            )
        }
        for entry in stateEntries {
            guard let id = entry.id, let status = entry.status, errorStatuses.contains(status) else { continue }
            if errorsByID[id] == nil || entry.at > errorsByID[id]!.at {
                errorsByID[id] = ReportSessionItem(
                    id: id,
                    title: cleaned(entry.title, 80),
                    service: entry.service ?? "",
                    machine: entry.machine ?? "Mac",
                    status: status,
                    at: entry.at
                )
            }
        }

        // 5. サービス別・アカウント別の使用量推移
        let usageTrends = buildUsageTrends(from: usageEntries, fallbackQuotas: includesNow ? currentQuotas : [],
                                           quotaNames: quotaNames)

        // 端末別のユニーク活動セッション数
        var macIDs = Set<String>()
        var remoteIDs = Set<String>()
        let allItems = Array(completedByID.values) + Array(workingByID.values) + Array(errorsByID.values)
        for item in allItems {
            if item.machine == "myDesktop" { remoteIDs.insert(item.id) } else { macIDs.insert(item.id) }
        }
        for item in waitingItems {
            if item.machine == "myDesktop" { remoteIDs.insert(item.id) } else { macIDs.insert(item.id) }
        }

        return PeriodReportSummary(
            range: range,
            completed: completedByID.values.sorted { $0.at > $1.at },
            waitingCount: waitingCount,
            waitingTotalSeconds: waitingTotalSeconds,
            waitingItems: waitingItems,
            stillWorking: workingByID.values.sorted { $0.at > $1.at },
            errors: errorsByID.values.sorted { $0.at > $1.at },
            usageTrends: usageTrends,
            macSessionCount: macIDs.count,
            remoteSessionCount: remoteIDs.count
        )
    }

    private static func buildUsageTrends(from entries: [ActivityEntry],
                                         fallbackQuotas: [Quota],
                                         quotaNames: [String: String]) -> [ReportUsageTrend] {
        struct AccountBucket {
            var service: String
            var accountLabel: String
            var meterOrder: [String] = []
            var samples: [String: [Double]] = [:]
        }
        var buckets: [String: AccountBucket] = [:]
        var bucketOrder: [String] = []

        for entry in entries {
            guard let id = entry.id, let service = entry.service, let meters = entry.meters, !meters.isEmpty else { continue }
            if buckets[id] == nil {
                bucketOrder.append(id)
                buckets[id] = AccountBucket(service: service, accountLabel: entry.accountLabel ?? service)
            }
            if let label = entry.accountLabel, !label.isEmpty {
                buckets[id]?.accountLabel = label
            }
            for m in meters {
                if buckets[id]?.samples[m.name] == nil {
                    buckets[id]?.meterOrder.append(m.name)
                    buckets[id]?.samples[m.name] = []
                }
                buckets[id]?.samples[m.name]?.append(m.used)
            }
        }

        if buckets.isEmpty && !fallbackQuotas.isEmpty {
            for quota in fallbackQuotas {
                let meters = quota.meters.compactMap { meter -> ActivityMeter? in
                    guard let used = meter.used, used.isFinite else { return nil }
                    return ActivityMeter(name: meter.name, used: (used * 10).rounded() / 10)
                }
                guard !meters.isEmpty else { continue }
                let label = Usage.recommendationName(quota, names: quotaNames)
                bucketOrder.append(quota.id)
                var bucket = AccountBucket(service: quota.name, accountLabel: label)
                for m in meters {
                    bucket.meterOrder.append(m.name)
                    bucket.samples[m.name] = [m.used]
                }
                buckets[quota.id] = bucket
            }
        }

        return bucketOrder.compactMap { id in
            guard let bucket = buckets[id] else { return nil }
            let meters = bucket.meterOrder.compactMap { name -> ReportUsageMeterTrend? in
                guard let values = bucket.samples[name], let first = values.first, let last = values.last else { return nil }
                return ReportUsageMeterTrend(
                    name: name,
                    firstUsed: first,
                    lastUsed: last,
                    peakUsed: values.max() ?? last,
                    samples: values.count
                )
            }
            guard !meters.isEmpty else { return nil }
            return ReportUsageTrend(id: id, service: bucket.service, accountLabel: bucket.accountLabel, meters: meters)
        }
    }

    static func softwareMarkdown(kind: PeriodReportKind, summary: PeriodReportSummary) -> String {
        var lines: [String] = []
        lines.append("# \(kind.label) \(summary.range.label)")
        lines.append("")
        lines.append("## 概要")
        let waitDurationText = summary.waitingTotalSeconds > 0
            ? "（合計 \(formatDuration(summary.waitingTotalSeconds))）"
            : ""
        lines.append("- 対象端末: Mac \(summary.macSessionCount)件 / myDesktop \(summary.remoteSessionCount)件")
        lines.append("- 完了した作業: \(summary.completed.count)件")
        lines.append("- 操作待ち: \(summary.waitingCount)回\(waitDurationText)")
        lines.append("- 実行中のまま残っている作業: \(summary.stillWorking.count)件")
        lines.append("- エラー・要確認: \(summary.errors.count)件")

        lines.append("")
        lines.append("## 完了した作業")
        if summary.completed.isEmpty {
            lines.append("- この期間に完了した作業はありません。")
        } else {
            for item in summary.completed.prefix(25) {
                lines.append("- [\(item.machine) / \(item.service)] \(item.title)")
            }
            if summary.completed.count > 25 {
                lines.append("- ほか \(summary.completed.count - 25)件")
            }
        }

        lines.append("")
        lines.append("## 操作待ち")
        if summary.waitingItems.isEmpty {
            lines.append("- 操作待ちの記録はありません。")
        } else {
            for item in summary.waitingItems.prefix(15) {
                let dur = item.durationSeconds > 0 ? "・合計 \(formatDuration(item.durationSeconds))" : ""
                lines.append("- [\(item.machine) / \(item.service)] \(item.title)（\(item.count)回\(dur)）")
            }
        }

        lines.append("")
        lines.append("## 実行中のまま残っている作業")
        if summary.stillWorking.isEmpty {
            lines.append("- 実行中のまま残っている作業はありません。")
        } else {
            for item in summary.stillWorking.prefix(15) {
                lines.append("- [\(item.machine) / \(item.service)] \(item.title)")
            }
        }

        lines.append("")
        lines.append("## エラー・要確認")
        if summary.errors.isEmpty {
            lines.append("- エラーや要確認の記録はありません。")
        } else {
            for item in summary.errors.prefix(15) {
                lines.append("- [\(item.machine) / \(item.service) / \(item.status)] \(item.title)")
            }
        }

        lines.append("")
        lines.append("## サービス別・アカウント別の使用量推移")
        if summary.usageTrends.isEmpty {
            lines.append("- この期間の使用量記録はありません。")
        } else {
            for trend in summary.usageTrends {
                let meterText = trend.meters.map { m -> String in
                    let first = Int(m.firstUsed.rounded())
                    let last = Int(m.lastUsed.rounded())
                    let peak = Int(m.peakUsed.rounded())
                    if m.samples <= 1 || first == last {
                        return "\(m.name) \(last)%"
                    }
                    let peakNote = peak > max(first, last) ? "（最大 \(peak)%）" : ""
                    return "\(m.name) \(first)% → \(last)%\(peakNote)"
                }.joined(separator: " / ")
                lines.append("- \(trend.accountLabel): \(meterText)")
            }
        }

        return lines.joined(separator: "\n")
    }

    static func aiMarkdown(kind: PeriodReportKind, summary: PeriodReportSummary, service: MonitorService) async throws -> String {
        struct Payload: Encodable {
            let kind: String
            let period: String
            let summary: PeriodReportSummary
        }
        let payload = Payload(kind: kind.label, period: summary.range.label, summary: summary)
        let data = try JSONEncoder().encode(payload)
        let instructions = """
            あなたは Session Desk のレポート作成担当です。提供された観測サマリー（JSON）だけをもとに、日本語の Markdown で簡潔な\(kind.label)を作成してください。
            見出し構成は次の通りにしてください。
            # \(kind.label) \(summary.range.label)
            ## 要点（2〜4行で全体の振り返り）
            ## 完了した作業
            ## 操作待ちとボトルネック
            ## 実行中のまま残っている作業
            ## エラー・要確認
            ## 使用量の推移
            セミコロンは使わないでください。
            記録にない事実・件名・数値・推測を作らないでください。該当がない節は「記録はありません。」と短く書いてください。
            個人情報、ファイルパス、URL、識別子は書かないでください。
            """
        let raw = try await ExternalMonitorModel.respond(service: service, instructions: instructions, input: data, timeout: 60)
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw CocoaError(.fileReadUnknown) }
        return trimmed
    }

    static func formatDuration(_ seconds: TimeInterval) -> String {
        let totalMinutes = Int((seconds / 60).rounded())
        if totalMinutes < 1 {
            return "\(max(1, Int(seconds.rounded())))秒"
        }
        if totalMinutes < 60 {
            return "\(totalMinutes)分"
        }
        let hours = totalMinutes / 60
        let rem = totalMinutes % 60
        return rem == 0 ? "\(hours)時間" : "\(hours)時間\(rem)分"
    }
}

enum PeriodReportExporter {
    static let markerKey = "generated_by"
    static let markerValue = "session-desk"

    static func defaultDirectory(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> URL {
        home.appendingPathComponent("Documents/obsidian/planning/agent-reports", isDirectory: true)
    }

    static func resolveDirectory(_ rawPath: String?, home: URL = FileManager.default.homeDirectoryForCurrentUser) -> URL {
        let trimmed = (rawPath ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return defaultDirectory(home: home) }
        if trimmed == "~" { return home }
        if trimmed.hasPrefix("~/") {
            return home.appendingPathComponent(String(trimmed.dropFirst(2)), isDirectory: true)
        }
        return URL(fileURLWithPath: trimmed, isDirectory: true)
    }

    static func renderWithFrontmatter(kind: PeriodReportKind,
                                      range: PeriodRange,
                                      body: String,
                                      generatedAt: Date,
                                      usedAI: Bool) -> String {
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime]
        iso.timeZone = .current
        let header = """
        ---
        \(markerKey): \(markerValue)
        report_kind: \(kind.rawValue)
        period: \(range.key)
        period_start: \(range.startDay)
        period_end: \(range.endDay)
        generated_at: \(iso.string(from: generatedAt))
        ai_assisted: \(usedAI ? "true" : "false")
        ---
        """
        let cleanBody = stripLeadingFrontmatter(body).trimmingCharacters(in: .whitespacesAndNewlines)
        return header + "\n\n" + cleanBody + "\n"
    }

    static func hasGeneratedMarker(in text: String) -> Bool {
        let lines = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).map(String.init)
        guard lines.first?.trimmingCharacters(in: .whitespaces) == "---" else { return false }
        var markerFound = false
        for line in lines.dropFirst() {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed == "---" || trimmed == "..." {
                return markerFound
            }
            if let colon = trimmed.firstIndex(of: ":") {
                let key = trimmed[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                let value = trimmed[trimmed.index(after: colon)...]
                    .trimmingCharacters(in: .whitespaces)
                    .trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
                    .lowercased()
                if key == markerKey && value == markerValue {
                    markerFound = true
                }
            }
        }
        return false
    }

    static func canOverwrite(fileURL: URL) -> Bool {
        let fm = FileManager.default
        guard fm.fileExists(atPath: fileURL.path) else { return true }
        guard let text = try? String(contentsOf: fileURL, encoding: .utf8) else { return false }
        return hasGeneratedMarker(in: text)
    }

    static func export(kind: PeriodReportKind,
                       range: PeriodRange,
                       body: String,
                       generatedAt: Date,
                       usedAI: Bool,
                       directory: URL) -> ReportExportOutcome {
        let targetURL = directory.appendingPathComponent(range.filename)
        if !canOverwrite(fileURL: targetURL) {
            return .skippedHumanFile(targetURL.path)
        }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let content = renderWithFrontmatter(kind: kind, range: range, body: body, generatedAt: generatedAt, usedAI: usedAI)
            try Data(content.utf8).write(to: targetURL, options: .atomic)
            return .written(targetURL.path)
        } catch {
            return .failed(error.localizedDescription)
        }
    }

    private static func stripLeadingFrontmatter(_ text: String) -> String {
        let lines = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).map(String.init)
        guard lines.first?.trimmingCharacters(in: .whitespaces) == "---" else { return text }
        for idx in 1..<lines.count {
            let trimmed = lines[idx].trimmingCharacters(in: .whitespaces)
            if trimmed == "---" || trimmed == "..." {
                return lines.dropFirst(idx + 1).joined(separator: "\n")
            }
        }
        return text
    }
}

struct AutoReportJob: Equatable, Sendable {
    let kind: PeriodReportKind
    let range: PeriodRange
    let allowAI: Bool
}

enum AutoReportPlanner {
    static func plan(now: Date,
                     lastObservedDay: String?,
                     lastAutoDailyKey: String?,
                     lastAutoWeeklyKey: String?,
                     lastAutoAIDate: String?,
                     calendar: Calendar = .current) -> (todayKey: String, jobs: [AutoReportJob]) {
        let todayKey = PeriodRange.dayString(now, calendar: calendar)
        guard let lastObservedDay, lastObservedDay != todayKey else {
            return (todayKey, [])
        }

        var jobs: [AutoReportJob] = []
        var aiAvailableToday = lastAutoAIDate != todayKey

        let dailyRange = PeriodRange.resolve(kind: .daily, target: .previous, now: now, calendar: calendar)
        if lastAutoDailyKey != dailyRange.key {
            jobs.append(AutoReportJob(kind: .daily, range: dailyRange, allowAI: aiAvailableToday))
            aiAvailableToday = false
        }

        // 月曜日（Gregorian weekday == 2）は前週分の週報も自動生成する
        if calendar.component(.weekday, from: now) == 2 {
            let weeklyRange = PeriodRange.previousISOWeek(before: now, calendar: calendar)
            if lastAutoWeeklyKey != weeklyRange.key {
                jobs.append(AutoReportJob(kind: .weekly, range: weeklyRange, allowAI: aiAvailableToday))
                aiAvailableToday = false
            }
        }

        return (todayKey, jobs)
    }
}
