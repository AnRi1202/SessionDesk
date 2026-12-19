import Foundation

private struct WebRequest: Decodable {
    let action: String
    var id: String?
    var value: String?
    var title: String?
    var enabled: Bool?
    var hours: Int?
    var hidden: Bool?
    var notice, memo: String?
}

private func inlinePreview(_ text: String, limit: Int) -> String {
    guard !text.isEmpty else { return "" }
    var out = ""
    out.reserveCapacity(min(text.count, limit + 1))
    var count = 0
    var inSpace = true
    for ch in text {
        if ch.isWhitespace || ch.isNewline {
            if !inSpace {
                if count == limit { return out + "…" }
                out.append(" ")
                count += 1
                inSpace = true
            }
        } else {
            if count == limit { return out + "…" }
            out.append(ch)
            count += 1
            inSpace = false
        }
    }
    return inSpace && out.hasSuffix(" ") ? String(out.dropLast()) : out
}

private struct WebRow: Encodable {
    let id, key, title, channel, status, group, folder, account, provider, preview: String
    let updated: Double
    let remote, pinned, link, acknowledgeable, attention, currentSource, handoff: Bool

    @MainActor init(_ item: Session, desk: Desk, now: Date) {
        id = item.id
        key = item.key
        title = item.title
        channel = item.sourceLabel
        status = item.statusLabel
        provider = item.app.rawValue
        preview = desk.privateView ? "" : inlinePreview(item.detail.isEmpty ? item.request : item.detail, limit: 85)
        group = desk.matches(item, filter: .agents, at: now)
            ? AgentSection(item, at: now, unreadHours: desk.unreadHours)?.rawValue ?? "履歴"
            : "履歴"
        folder = item.folder
        account = item.accountLabel
        updated = item.updated.timeIntervalSince1970
        remote = item.remote
        pinned = desk.pins.contains(item.id)
        link = item.isLink
        acknowledgeable = item.status.canAcknowledge || item.openedResult
        attention = desk.matches(item, filter: .attention, at: now)
        currentSource = desk.isCurrentSource(item)
        handoff = !desk.privateView && currentSource && Handoff.supports(item)
    }
}

private struct WebMeter: Encodable {
    let name, pace, paceText, reset, nextReset: String
    let used, expected: Double?

    init(_ meter: Meter, now: Double) {
        let speed = Usage.pace(meter, now: now)
        name = meter.name
        pace = speed?.direction.symbol ?? ""
        paceText = Usage.paceText(meter, now: now)
        reset = Usage.shortLeft(meter, now: now)
        nextReset = Usage.resetText(meter, now: now)
        used = meter.used
        expected = speed?.expected
    }
}

private struct WebQuota: Encodable {
    let id, service, name, workspace, plan, account, alias: String
    let profileReady: Bool?
    let active: Bool
    let observed: Double
    let meters: [WebMeter]

    init(_ quota: Quota, names: [String: String], active: Bool, now: Double) {
        id = quota.id
        service = quota.name
        name = Usage.accountName(quota, names: names)
        workspace = quota.workspace
        plan = quota.plan
        account = quota.account
        alias = names[quota.id] ?? ""
        profileReady = quota.profile?.ready
        self.active = active
        observed = quota.observed
        meters = Usage.orderedMeters(quota.meters).map { WebMeter($0, now: now) }
    }
}

private struct WebRecommendation: Encodable {
    let name, remaining: String
}

private struct WebMessage: Encodable {
    let id, role, author, text: String
    let at: Double

    init?(_ item: MonitorMessage) {
        id = item.id.uuidString
        switch item.role {
        case .report: role = "report"
        case .question: role = "user"
        case .answer: role = "assistant"
        case .failure: role = "failure"
        case .notice: return nil
        }
        author = item.author
        text = item.text
        at = item.at.timeIntervalSince1970
    }
}

private struct WebReply: Encodable {
    let ok: Bool
    var error: String? = nil
}

@MainActor
private final class WebDesk {
    private struct StateCacheKey: Equatable {
        let updated: Date?
        let remoteTime: Date?
        let remoteProblem: String?
        let snapshot: Snapshot
        let usage: [Quota]
        let cursorUsage: Quota?
        let names: [String: String]
        let pins: Set<String>
        let unreadHours: Int
        let remoteEnabled: Bool
        let useModel: Bool
        let monitorService: MonitorService
        let privateView: Bool
        let alertAttention: Bool
        let alertReplies: Bool
        let alertUsage: Bool
        let narrative: String?
        let reportAt: Date?
        let threadCount: Int
        let selectedThread: UUID
        let messageCount: Int
        let eventCount: Int
        let reporting: Bool
        let answering: Bool
        let refreshing: Bool
        let feedbackAt: Date?
        let alertCount: Int
        let minuteBucket: Int
    }

    private let defaults: UserDefaults
    private let desk: Desk
    private var alerts: [Alert] = []
    private var handoffs: [UUID:(draft: Handoff.Draft, created: Date)] = [:]
    private let encoder = JSONEncoder()
    private var lastActivity = Date()
    private var pollingActive = false
    private var idleTask: Task<Void, Never>?
    private var cachedState: (key: StateCacheKey, data: Data)?
    private var nextAntigravityRefresh = Date.distantPast
    private var fetchingAntigravityUsage = false

    private struct Source: Encodable {
        let notice: String
        let checked: Double
        let rows: [WebRow]
    }

    private struct Detail: Encodable {
        let request, detail: String
        let related: [WebRow]
    }

    private struct Event: Encodable {
        let id, key, title, label, origin: String
    }

    private struct Alert: Encodable {
        let id = UUID()
        let title, body: String
        var key: String? = nil
        var usageSource: String? = nil
    }

    private struct HandoffChoices: Encodable {
        let choices: [Handoff.Choice]
        var alternativeID, alternativeName: String?
    }

    private struct HandoffPreview: Encodable {
        let id: UUID
        let title, memo, folder: String
        let target, targetService: String?

        init(_ draft: Handoff.Draft) {
            id = draft.id
            title = draft.item.title
            memo = draft.memo
            folder = draft.folder
            target = draft.target
            targetService = draft.targetService
        }
    }

    private struct Thread: Encodable {
        let id, title: String
        let replies: Int
    }

    private struct State: Encodable {
        let sources: [String: Source]
        let quotas: [WebQuota]
        let codexRecommendation, overallRecommendation: WebRecommendation?
        let cursorUsage: WebCursorUsage?
        let settings: Settings
        let monitor: Monitor
        let alerts: [Alert]
        let feedback: String
        let failures: [String]
    }

    private struct WebCursorUsage: Encodable {
        let meter: WebMeter?
        let note: String

        init(_ quota: Quota, now: Double) {
            meter = quota.meters.first.map { WebMeter($0, now: now) }
            note = quota.note
        }
    }

    private struct Settings: Encodable {
        let remote, ai, privateView, attention, replies, usage, grokPermission, raycastRegistered: Bool
        let unreadHours: Int
        let monitorService: String
    }

    private struct Monitor: Encodable {
        let narrative, status, selected, latest: String
        let priorities: [String]
        let canAsk, answering, reporting, refreshing: Bool
        let threads: [Thread]
        let messages: [WebMessage]
        let events: [Event]
    }

    init() {
        let local = UserDefaults(suiteName: "io.github.AnRi1202.SessionDesk.web")!
        if let desktop = UserDefaults(suiteName: "io.github.AnRi1202.SessionDesk") {
            let keys = [
                "ai", "monitorService", "private", "unreadRetentionHours", "notifyAttention",
                "notifyReplies", "notifyTriggers", "notifyUsage", "maxCodexDesktopInstances",
                "openedResults", "seen", "seenCompletions", "unreadGrok", "pins", "links", "usageNames"
            ]
            let inherited = keys.compactMap { key in desktop.object(forKey: key).map { (key, $0) } }
            local.register(defaults: Dictionary(uniqueKeysWithValues: inherited))
        }
        defaults = local
        let selected = UserDefaults(suiteName:"io.github.AnRi1202.SessionDesk")
            .flatMap { SSHRegistry(defaults:$0).active }
        desk = Desk(ssh:local.bool(forKey:"hideSSH") ? nil : selected,stateDefaults:local,
                    loadCursorUsage:ExtraUsage.cursor)
        desk.persistsSSH = false
        desk.sessionAlertsChanged = { [weak self] alerts in
            for alert in alerts {
                let item = alert.item
                self?.append(Alert(title: alert.notificationTitle, body: item.machine + " · " + item.sourceLabel, key: item.id))
            }
        }
        desk.monitorTriggersChanged = { [weak self] triggers in
            for trigger in triggers where trigger.shouldNotify {
                self?.append(Alert(title: trigger.notificationTitle, body: trigger.notificationSubtitle, key: trigger.item?.id))
            }
        }
        desk.notify = { [weak self] notice in
            self?.append(Alert(title: notice.title, body: notice.body, usageSource: notice.sourceID))
        }
        resumePolling()
        idleTask = Task(priority: .utility) { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(20), tolerance: .seconds(5))
                guard let self else { return }
                if self.pollingActive && Date().timeIntervalSince(self.lastActivity) > 45 {
                    self.desk.setMonitorVisible(false)
                    self.desk.stop()
                    self.pollingActive = false
                }
            }
        }
    }

    private func resumePolling() {
        lastActivity = Date()
        if !pollingActive {
            pollingActive = true
            desk.start()
        }
    }

    private var appLink: AppLink {
        let project = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
        return AppLink(source: project.appendingPathComponent("Session Desk.app", isDirectory: true))
    }

    private var names: [String: String] {
        defaults.dictionary(forKey: "usageNames") as? [String: String] ?? [:]
    }

    private func refreshAntigravityUsage() {
        guard !fetchingAntigravityUsage, Date() >= nextAntigravityRefresh else { return }
        fetchingAntigravityUsage = true
        nextAntigravityRefresh = Date().addingTimeInterval(300)
        Task {
            desk.applyAntigravityUsage(await AntigravityUsage.load())
            fetchingAntigravityUsage = false
            cachedState = nil
        }
    }

    private func append(_ alert: Alert) {
        cachedState = nil
        alerts.append(alert)
        if alerts.count > 30 { alerts.removeFirst(alerts.count - 30) }
    }

    private func snapshot(query: String) -> State {
        let now = Date()
        let terms = query.split(whereSeparator: \.isWhitespace).map(String.init)
        let matching = desk.snapshot.sessions.filter { item in
            terms.allSatisfy { item.searchable.localizedCaseInsensitiveContains($0) }
        }
        let all = matching.map { (WebRow($0, desk: desk, now: now), $0.remote) }
        let localIssues = desk.snapshot.issues.keys.map(\.rawValue).sorted()
        let sources = [
            "Mac": Source(notice: localIssues.isEmpty ? "" : localIssues.joined(separator: "、") + " の取得に失敗",
                          checked: desk.updated?.timeIntervalSince1970 ?? 0,
                          rows: all.filter { !$0.1 }.map { $0.0 }),
            "SSH": Source(notice: desk.remoteEnabled ? desk.remoteProblem ?? "" : "設定で無効",
                                checked: desk.remoteTime?.timeIntervalSince1970 ?? 0,
                                rows: all.filter { $0.1 }.map { $0.0 })
        ]
        let stamp = now.timeIntervalSince1970
        let current = Usage.current(desk.usage)
        let active = Set(current.map(\.id))
        let names = self.names
        let quotas = desk.usage.map { WebQuota($0, names: names, active: active.contains($0.id), now: stamp) }
        let codex = Usage.recommended(desk.usage, service: "Codex",
                                      current: current.first { $0.name == "Codex" }?.id, now: stamp)
        let claude = Usage.recommended(desk.usage, service: "Claude",
                                       current: current.first { $0.name == "Claude" }?.id, now: stamp)
        let externalUsage = desk.antigravityUsage + [desk.cursorUsage].compactMap { $0 }
        let overall = Usage.recommendedOverall(codex: codex, claude: claude, external: externalUsage, now: stamp)
        let codexRecommendation = codex.flatMap { quota in
            quota.peak.map { WebRecommendation(name: Usage.accountName(quota, names: names), remaining: Usage.percent(100 - $0)) }
        }
        let overallRecommendation = overall.flatMap { quota in
            quota.peak.map { WebRecommendation(name: Usage.recommendationName(quota, names: names), remaining: Usage.percent(100 - $0)) }
        }
        let settings = Settings(remote: desk.remoteEnabled, ai: desk.useModel, privateView: desk.privateView,
                                attention: desk.alertAttention, replies: desk.alertReplies, usage: desk.alertUsage,
                                grokPermission: desk.snapshot.grokAccess == .permissionRequired, raycastRegistered: appLink.registered,
                                unreadHours: desk.unreadHours, monitorService: desk.monitorService.rawValue)
        let status = desk.reporting ? "作業の報告を生成中…"
            : desk.useModel && desk.modelReady && !desk.reportFailed ? "" : desk.modelStatus
        let monitor = Monitor(narrative: desk.monitorNarrative ?? "", status: status,
                              selected: desk.selectedMonitorThread.id.uuidString,
                              latest: desk.latestMonitorReportID?.uuidString ?? "",
                              priorities: desk.monitorPriorities.map(\.id), canAsk: desk.canAskMonitor,
                              answering: desk.answering, reporting: desk.reporting, refreshing: desk.monitorRefreshPhase != nil,
                              threads: desk.monitorThreads.reversed().map { thread in
                                  Thread(id: thread.id.uuidString,
                                         title: thread.title,
                                         replies: thread.replies.count)
                              },
                              messages: desk.monitorMessages.compactMap(WebMessage.init),
                              events: desk.monitorEvents.map {
                                  Event(id: $0.id.uuidString, key: $0.item.id, title: $0.item.title,
                                        label: $0.label, origin: $0.item.origin)
                              })
        let cursorUsage = desk.cursorUsage.map { WebCursorUsage($0, now: stamp) }
        return State(sources: sources, quotas: quotas, codexRecommendation: codexRecommendation,
                     overallRecommendation: overallRecommendation, cursorUsage: cursorUsage,
                     settings: settings, monitor: monitor, alerts: alerts,
                     feedback: desk.syncFeedback?.message ?? "", failures: desk.syncFeedback?.failures ?? [])
    }

    private enum RequestError: LocalizedError {
        case invalid, missing, unavailable
        var errorDescription: String? {
            switch self {
            case .invalid: "操作または入力を確認してください。"
            case .missing: "対象が見つかりません。最新の一覧を確認してください。"
            case .unavailable: "監視 AI は現在回答できません。少し待ってからお試しください。"
            }
        }
    }

    private func item(_ id: String?) throws -> Session {
        guard let id, let item = desk.snapshot.sessions.first(where: { $0.id == id }) else { throw RequestError.missing }
        return item
    }

    private func set(_ key: String?, enabled: Bool?, hours: Int?, value: String?) throws {
        if key == "unreadHours" {
            guard let hours, Desk.unreadHoursRange.contains(hours) else { throw RequestError.invalid }
            desk.setUnreadHours(hours)
            return
        }
        if key == "monitorService" {
            guard let value, let service = MonitorService(rawValue: value) else { throw RequestError.invalid }
            if desk.monitorService != service { desk.monitorService = service }
            return
        }
        guard let enabled else { throw RequestError.invalid }
        switch key {
        case "remote":
            if enabled && !desk.remoteEnabled {
                guard let current = UserDefaults(suiteName:"io.github.AnRi1202.SessionDesk"),
                      let selected = SSHRegistry(defaults:current).active else { throw RequestError.invalid }
                desk.saveSSH(selected)
            } else if !enabled { desk.selectSSH(nil) }
            defaults.set(!enabled,forKey:"hideSSH")
        case "ai": if desk.useModel != enabled { desk.useModel = enabled }
        case "privateView":
            if desk.privateView != enabled {
                desk.privateView = enabled
                handoffs.removeAll()
            }
        case "attention": desk.alertAttention = enabled
        case "replies": desk.alertReplies = enabled
        case "usage": desk.alertUsage = enabled
        default: throw RequestError.invalid
        }
    }

    private func account(_ request: WebRequest) async throws {
        guard let quota = desk.usage.first(where: { $0.id == request.id }) else { throw RequestError.missing }
        if request.action == "renameAccount" {
            var aliases = names
            let alias = (request.value ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard alias.count <= 120 else { throw RequestError.invalid }
            aliases[quota.id] = alias.isEmpty ? nil : alias
            defaults.set(aliases, forKey: "usageNames")
            return
        }
        guard let profile = quota.profile else { throw RequestError.missing }
        if request.value == "desktop", profile.provider == .codex {
            try await desk.openCodexDesktop(profile)
        } else if request.value == "cli" {
            try profile.launch()
        } else {
            throw RequestError.invalid
        }
    }

    func handle(_ line: String) async throws -> Data {
        do {
            let request = try JSONDecoder().decode(WebRequest.self, from: Data(line.utf8))
            resumePolling()
            if request.action == "state" {
                desk.setMonitorVisible(request.hidden != true)
            }
            switch request.action {
            case "state":
                if request.hidden != true { refreshAntigravityUsage() }
                let query = request.value ?? ""
                if query.isEmpty {
                    let now = Date()
                    let key = StateCacheKey(
                        updated: desk.updated, remoteTime: desk.remoteTime, remoteProblem: desk.remoteProblem,
                        snapshot: desk.snapshot, usage: desk.usage, cursorUsage: desk.cursorUsage, names: names, pins: desk.pins,
                        unreadHours: desk.unreadHours, remoteEnabled: desk.remoteEnabled, useModel: desk.useModel,
                        monitorService: desk.monitorService, privateView: desk.privateView, alertAttention: desk.alertAttention,
                        alertReplies: desk.alertReplies, alertUsage: desk.alertUsage,
                        narrative: desk.monitorNarrative, reportAt: desk.monitorReport?.observedAt,
                        threadCount: desk.monitorThreads.count, selectedThread: desk.selectedMonitorThread.id,
                        messageCount: desk.monitorMessages.count, eventCount: desk.monitorEvents.count,
                        reporting: desk.reporting, answering: desk.answering,
                        refreshing: desk.monitorRefreshPhase != nil,
                        feedbackAt: desk.syncFeedback?.completedAt, alertCount: alerts.count,
                        minuteBucket: Int(now.timeIntervalSince1970 / 60)
                    )
                    if let cachedState, cachedState.key == key { return cachedState.data }
                    let encoded = try encoder.encode(snapshot(query: ""))
                    cachedState = (key, encoded)
                    return encoded
                }
                return try encoder.encode(snapshot(query: query))
            case "detail":
                let session = try item(request.id)
                let now = Date()
                let sessions = desk.snapshot.sessions
                let related = await Task.detached(priority: .utility) {
                    Topics(sessions).related(to: session.id)
                }.value
                return try encoder.encode(Detail(request: session.request, detail: session.detail,
                                                 related: related.map { WebRow($0, desk: desk, now: now) }))
            case "refresh": await desk.refresh()
            case "reset": await desk.resetSync()
            case "refreshMonitor":
                Task { await desk.refreshMonitor() }
            case "question":
                guard request.id == nil || request.id == desk.selectedMonitorThread.id.uuidString,
                      let value = request.value, desk.askMonitor(value) else { throw RequestError.unavailable }
            case "newThread": desk.startMonitorThread()
            case "selectThread":
                guard let id = request.id.flatMap(UUID.init(uuidString:)) else { throw RequestError.invalid }
                desk.selectMonitorThread(id)
            case "openSession":
                let session = try item(request.id)
                try await desk.launch(session.app, session: session)
            case "handoffChoices":
                let source = try handoffSource(request.notice)
                await desk.loadHandoffSources()
                let choices = try desk.handoffChoices(usageSource:source)
                if (desk.privateView || choices.isEmpty), let target = desk.alternative(for:source) {
                    return try encoder.encode(HandoffChoices(choices:[],alternativeID:target.id,
                                                             alternativeName:Usage.recommendationName(target,names:names)))
                }
                return try encoder.encode(HandoffChoices(choices:desk.privateView ? [] : choices))
            case "prepareHandoff":
                guard let sessionID = request.id else { throw RequestError.invalid }
                let source = try request.notice.map(handoffSource)
                let draft = try await desk.prepareHandoff(sessionID:sessionID,usageSource:source)
                if handoffs.count >= 32, let oldest = handoffs.min(by:{ $0.value.created < $1.value.created }) {
                    handoffs.removeValue(forKey:oldest.key)
                }
                handoffs[draft.id] = (draft,Date())
                return try encoder.encode(HandoffPreview(draft))
            case "saveHandoff", "openHandoff":
                guard let id = request.id.flatMap(UUID.init(uuidString:)), let entry = handoffs[id],
                      Date().timeIntervalSince(entry.created) < 900 else { throw Handoff.Failure.expired }
                if request.action == "saveHandoff" {
                    guard let memo = request.memo else { throw RequestError.invalid }
                    let file = try desk.saveHandoff(entry.draft,memo:memo)
                    return try encoder.encode(["path":file.path])
                }
                try desk.openHandoff(entry.draft)
                handoffs.removeValue(forKey:id)
            case "openAlternative":
                let source = try handoffSource(request.notice)
                guard let target = request.value else { throw RequestError.invalid }
                try desk.openAlternative(for:source,targetID:target)
            case "openApp":
                guard let app = request.id.flatMap(Provider.init(rawValue:)) else { throw RequestError.invalid }
                try await desk.launch(app, session: nil)
            case "pin":
                let session = try item(request.id)
                guard let enabled = request.enabled else { throw RequestError.invalid }
                if desk.pins.contains(session.id) != enabled { desk.pin(session) }
            case "acknowledge": desk.acknowledge(try item(request.id))
            case "addLink":
                guard let title = request.title, let value = request.value,
                      let link = Bookmark(title: title, link: value) else {
                    return try encoder.encode(WebReply(ok: false, error: "会話の件名と通常の ChatGPT または Claude Chat の URL を入力してください。"))
                }
                desk.add(link)
            case "removeLink":
                let session = try item(request.id)
                guard session.isLink else { throw RequestError.invalid }
                desk.remove(session)
            case "settings": try set(request.id, enabled: request.enabled, hours: request.hours, value: request.value)
            case "renameAccount", "openAccount": try await account(request)
            case "grokPermission": GrokSidebar.requestPermission()
            case "registerRaycast": try appLink.register()
            default: throw RequestError.invalid
            }
            cachedState = nil
            return try encoder.encode(WebReply(ok: true))
        } catch {
            return try encoder.encode(WebReply(ok: false, error: error.localizedDescription))
        }
    }

    private func handoffSource(_ notice: String?) throws -> String {
        guard let notice, let source = alerts.first(where:{ $0.id.uuidString == notice })?.usageSource else {
            throw RequestError.missing
        }
        return source
    }
}

@main
struct WebCollector {
    @MainActor static func main() async throws {
        let desk = WebDesk()
        let requests = AsyncStream<String> { continuation in
            Task.detached {
                while let line = readLine() { continuation.yield(line) }
                continuation.finish()
            }
        }
        for await line in requests {
            var reply = try await desk.handle(line)
            reply.append(10)
            try FileHandle.standardOutput.write(contentsOf: reply)
        }
    }
}
