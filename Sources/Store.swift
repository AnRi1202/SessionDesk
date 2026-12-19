import SwiftUI
import FoundationModels

enum DeskSheet: String, Identifiable {
    case browse, addLink, unreadSettings, dailyReport, weeklyReport, reportSettings
    var id: Self { self }
}

enum MonitorRefreshPhase {
    case collecting, generating
}

enum SyncOperation {
    case refresh, reset

    var progress: String {
        self == .refresh ? "セッションを更新中…" : "同期をリセット中…"
    }

    var completion: String {
        self == .refresh ? "更新完了" : "同期リセット完了"
    }
}

struct SyncFeedback {
    let message: String
    let failures: [String]
    let completedAt: Date
}

@MainActor
final class Desk: ObservableObject {
    static let unreadHoursRange = 1...168
    static let monitorQuestionLimit = 500
    static let monitorNoticeLimit = 30
    static let autoReportInterval: TimeInterval = 300
    static let failedReportRetryDelay: TimeInterval = 30
    let scanner: Scanner
    init(scanner: Scanner = Scanner(), ssh: SSHDestination? = nil, restoreSSH: Bool = false, stateDefaults: UserDefaults = .standard,
         modelAvailability: (() -> SystemLanguageModel.Availability)? = nil,
         generateReport: (@MainActor (MonitorContext) async throws -> String)? = nil,
         launchSession: (@MainActor (Provider, Session?) async throws -> Bool)? = nil,
         clock: @escaping () -> Date = Date.init,
         fetchRemoteSnapshot: @escaping @MainActor (String?, SSHDestination) async throws -> RemoteSnapshot = { try await Remote.fetch($0,destination:$1) },
         generateAnswer: (@MainActor (MonitorContext, String, [MonitorMessage]) async throws -> String)? = nil,
         loadCursorUsage: (@Sendable () -> Quota)? = nil,
         bodySearchAvailable: Bool = false,
         keepAwake: KeepAwake? = nil,
         activityLogEnabled: Bool = false,
         autoReportsEnabled: Bool = false,
         aiTodoURL: URL? = nil,
         generatePeriodReport: (@MainActor (PeriodReportKind, PeriodReportSummary) async throws -> String)? = nil) {
        searchIndex = SearchIndex(home:scanner.home)
        bodyIndexEnabled = bodySearchAvailable && (stateDefaults.object(forKey:"bodyIndexEnabled") as? Bool ?? true)
        self.scanner = scanner
        let registry = SSHRegistry(defaults:stateDefaults)
        sshDestinations = ssh.map { [$0] } ?? registry.destinations
        activeSSH = ssh ?? (restoreSSH ? registry.active : nil)
        self.stateDefaults = stateDefaults
        self.customModelAvailability = modelAvailability
        self.customGenerateReport = generateReport
        self.customGenerateAnswer = generateAnswer
        self.customLaunchSession = launchSession
        self.clock = clock
        self.fetchRemoteSnapshot = fetchRemoteSnapshot
        self.loadCursorUsage = loadCursorUsage
        self.activityLogEnabled = activityLogEnabled
        self.autoReportsEnabled = autoReportsEnabled
        self.activityLog = ActivityLog(fileURL: ActivityLog.defaultURL(home: scanner.home))
        let todoFile = aiTodoURL ?? AITodoParser.defaultURL(home: scanner.home)
        self.aiTodoURL = aiTodoURL ?? (activityLogEnabled && stateDefaults.bool(forKey:"readAITodo") ? todoFile : nil)
        self.customGeneratePeriodReport = generatePeriodReport
        self.aiTodo = AITodoSnapshot(fileURL: todoFile)
        reportExportEnabled = stateDefaults.object(forKey:"reportExportEnabled") as? Bool ?? false
        reportExportDirectory = stateDefaults.string(forKey:"reportExportDirectory") ?? ""
        lastObservedReportDay = stateDefaults.string(forKey:"lastObservedReportDay")
        monitorService = stateDefaults.string(forKey:"monitorService").flatMap(MonitorService.init(rawValue:))
            ?? ExternalMonitorModel.defaultService()
        useModel = stateDefaults.bool(forKey:"ai")
        privateView = stateDefaults.bool(forKey:"private")
        alertAttention = stateDefaults.object(forKey:"notifyAttention") as? Bool ?? true
        alertReplies = stateDefaults.object(forKey:"notifyReplies") as? Bool ?? true
        alertTriggers = stateDefaults.object(forKey:"notifyTriggers") as? Bool ?? true
        alertUsage = stateDefaults.object(forKey:"notifyUsage") as? Bool ?? true
        let sleepWhileWorking = stateDefaults.object(forKey:"preventSleepWhileWorking") as? Bool ?? true
        let sleepOnlyOnAC = stateDefaults.object(forKey:"preventSleepOnlyOnAC") as? Bool ?? true
        preventSleepWhileWorking = sleepWhileWorking
        preventSleepOnlyOnAC = sleepOnlyOnAC
        let keeper = keepAwake ?? KeepAwake.passive(enabled:sleepWhileWorking,onlyOnACPower:sleepOnlyOnAC)
        keeper.enabled = sleepWhileWorking
        keeper.onlyOnACPower = sleepOnlyOnAC
        self.keepAwake = keeper
        let limit = stateDefaults.object(forKey:"maxCodexDesktopInstances") as? Int ?? 1
        maxCodexDesktopInstances = [0,1,2].contains(limit) ? limit : 1
        openedResults = stateDefaults.dictionary(forKey:"openedResults") as? [String:Double] ?? [:]
        seen = stateDefaults.dictionary(forKey:"seen") as? [String:Double] ?? [:]
        seenCompletions = stateDefaults.dictionary(forKey:"seenCompletions") as? [String:Double] ?? [:]
        unreadGrok = stateDefaults.dictionary(forKey:"unreadGrok") as? [String:Double] ?? [:]
        pins = Set(stateDefaults.stringArray(forKey:"pins") ?? [])
        links = (try? JSONDecoder().decode([Bookmark].self,from:stateDefaults.data(forKey:"links") ?? Data())) ?? []
        let hours = stateDefaults.integer(forKey:"unreadRetentionHours")
        unreadHours = Self.unreadHoursRange.contains(hours) ? hours : 24
        self.sleepPreventionState = keeper.state
        keeper.onStateChange = { [weak self] next in
            self?.sleepPreventionState = next
        }
    }

    @Published private(set) var sshDestinations: [SSHDestination]
    @Published private(set) var activeSSH: SSHDestination?
    var persistsSSH = true
    var remoteEnabled: Bool { activeSSH != nil }
    var remoteLabel: String { activeSSH?.label ?? "SSH" }

    func saveSSH(_ destination: SSHDestination, replacing previous: SSHDestination? = nil) {
        if let previous, previous != destination {
            sshDestinations.removeAll { $0 == previous }
        }
        if !sshDestinations.contains(destination) { sshDestinations.append(destination) }
        selectSSH(destination)
    }

    func removeSSH(_ destination: SSHDestination) {
        sshDestinations.removeAll { $0 == destination }
        selectSSH(activeSSH == destination ? nil : activeSSH)
    }

    func selectSSH(_ destination: SSHDestination?) {
        if let destination, !sshDestinations.contains(destination) { return }
        if persistsSSH { SSHRegistry.save(sshDestinations,active:destination,to:stateDefaults) }
        guard destination != activeSSH else {
            if remoteProblem != nil { fetchRemote(full:true) }
            return
        }
        remoteTask?.cancel()
        remoteTask = nil
        activeSSH = destination
        machine = "両方"
        remoteSessions.removeAll()
        remoteUnavailableProviders.removeAll()
        sessionAlerts.removeRemote()
        revision = nil
        remoteTime = nil
        remoteProblem = nil
        syncFeedback = nil
        resetReport()
        combine()
        fetchRemote(full:true)
    }

    let searchIndex: SearchIndex
    @Published var indexProgress = "索引の準備中"
    @Published var bodyIndexEnabled: Bool {
        didSet {
            stateDefaults.set(bodyIndexEnabled,forKey:"bodyIndexEnabled")
            indexTask?.cancel()
            indexTask = nil
            if bodyIndexEnabled { updateIndex() }
        }
    }
    private var indexTask: Task<Void,Never>?
    private var nextAutomaticIndexUpdate = ContinuousClock.now

    func updateIndex(rebuild: Bool = false, automatic: Bool = false) {
        if rebuild { indexTask?.cancel(); indexTask = nil }
        guard bodyIndexEnabled, indexTask == nil else { return }
        let now = ContinuousClock.now
        guard !automatic || now >= nextAutomaticIndexUpdate else { return }
        nextAutomaticIndexUpdate = now.advanced(by:.seconds(15))
        let index = searchIndex, sessions = latest.sessions
        indexTask = Task(priority:.background) {
            defer { if !Task.isCancelled { indexTask = nil } }
            do {
                if rebuild { try await Task.detached(priority:.background) { try index.rebuild() }.value }
                try Task.checkCancellation()
                try await index.update(sessions) { completed,total in
                    await MainActor.run {
                        guard !Task.isCancelled else { return }
                        let text = completed == total ? "索引更新済み（\(total)件）" : "索引作成中 \(completed) / \(total)件"
                        if self.indexProgress != text { self.indexProgress = text }
                    }
                }
            } catch {
                if !Task.isCancelled { indexProgress = "索引の更新に失敗しました。次回の取得時に再試行します" }
            }
        }
    }

    @Published var machine = "両方"
    @Published var remoteTime: Date?
    @Published var remoteProblem: String?
    private var revision: String?
    private var remoteSessions: [Session] = []
    private var remoteUnavailableProviders: Set<Provider> = []
    private var remoteTask: Task<Void,Never>?
    private var nextRemote = Date.distantPast
    var scoped: [Session] { machine == "両方" ? snapshot.sessions : snapshot.sessions.filter { $0.machine == machine } }
    var remoteCount: Int { remoteSessions.count }
    var menuAgents: [Session] {
        snapshot.sessions.filter { $0.status.active && canShowAgent($0) }
    }

    func boardSections(at time: Date? = nil) -> [AgentSection:[Session]] {
        let now = time ?? clock()
        var sections: [AgentSection:[Session]] = [:]
        for item in snapshot.sessions where canShowAgent(item) {
            if let section = AgentSection(item,at:now,unreadHours:unreadHours) {
                sections[section,default:[]].append(item)
            }
        }
        return sections
    }

    func matches(_ item: Session, filter: Filter, at time: Date? = nil) -> Bool {
        (!filter.showsAgents || canShowAgent(item)) &&
            filter.includes(item,pins:pins,now:time ?? clock(),unreadHours:unreadHours)
    }

    private func canShowAgent(_ item: Session) -> Bool {
        if item.remote && remoteProblem == "未接続" { return false }
        return item.status == .waiting || isCurrentSource(item)
    }

    func isCurrentSource(_ item: Session) -> Bool {
        if item.remote { return remoteProblem != "未接続" && !remoteUnavailableProviders.contains(item.app) }
        return snapshot.issues[item.app] == nil
    }

    func fetchRemote(full: Bool = false) {
        guard let destination = activeSSH, remoteTask == nil else { return }
        let started = Date()
        let requestedRevision = full ? nil : revision
        nextRemote = started.addingTimeInterval(15)
        remoteTask = Task {
            do {
                try Task.checkCancellation()
                let payload = try await fetchRemoteSnapshot(requestedRevision,destination)
                guard !Task.isCancelled else { return }
                applyRemote(payload,observedAt:started,keepWaiting:!full)
            } catch {
                guard !Task.isCancelled else { return }
                remoteProblem = "未接続"
            }
            remoteTask = nil
            combine()
        }
    }

    func applyRemote(_ payload: RemoteSnapshot, observedAt: Date = Date(), keepWaiting: Bool = true) {
        guard let destination = activeSSH else { return }
        let failed = Set(Provider.allCases.filter { payload.issues.contains($0.rawValue) })
        remoteUnavailableProviders = failed
        if !payload.unchanged {
            let received = payload.sessions.compactMap { row -> Session? in
                guard var item = row.session else { return nil }
                item.ssh = destination
                return item
            }
            remoteSessions = keepWaiting ? keepingWaitingRequests(in:received,from:remoteSessions,ifUnavailable:failed) : received
            revision = payload.revision
        }
        remoteTime = Date()
        remoteProblem = payload.issues.isEmpty ? nil : payload.issues.joined(separator:"、") + " の取得に失敗"
        let available = Set(Provider.allCases).subtracting(failed).subtracting([.chat])
        observeAlerts(remoteSessions.map { $0.current(at:observedAt) },remote:true,available:available,at:observedAt)
    }
    @Published var snapshot = Snapshot()
    @Published var handoff: Handoff.Selection?
    var requestsChanged: (([Session]) -> Void)?
    var activeSessionsChanged: (([Session]) -> Void)?
    var localSessionsScanned: (([Session]) -> Void)?
    var sessionAlertsChanged: (([SessionAlert]) -> Void)?
    var monitorTriggersChanged: (([MonitorTrigger]) -> Void)?
    private var sessionAlerts = SessionAlerts()
    @Published var alertAttention: Bool {
        didSet { stateDefaults.set(alertAttention,forKey:"notifyAttention") }
    }
    @Published var alertReplies: Bool {
        didSet { stateDefaults.set(alertReplies,forKey:"notifyReplies") }
    }
    @Published var alertTriggers: Bool {
        didSet { stateDefaults.set(alertTriggers,forKey:"notifyTriggers") }
    }
    @Published var alertUsage: Bool {
        didSet { stateDefaults.set(alertUsage,forKey:"notifyUsage") }
    }
    @Published var preventSleepWhileWorking: Bool {
        didSet {
            stateDefaults.set(preventSleepWhileWorking,forKey:"preventSleepWhileWorking")
            keepAwake.enabled = preventSleepWhileWorking
        }
    }
    @Published var preventSleepOnlyOnAC: Bool {
        didSet {
            stateDefaults.set(preventSleepOnlyOnAC,forKey:"preventSleepOnlyOnAC")
            keepAwake.onlyOnACPower = preventSleepOnlyOnAC
        }
    }
    @Published private(set) var sleepPreventionState: SleepPreventionState
    private let keepAwake: KeepAwake
    @Published var maxCodexDesktopInstances: Int {
        didSet { stateDefaults.set(maxCodexDesktopInstances,forKey:"maxCodexDesktopInstances") }
    }
    @Published private(set) var runningCodexInstances: [ManagedCodexInstance] = []
    @Published var usage: [Quota] = [] {
        didSet {
            if let selectedUsageAccountID, !usage.contains(where:{ $0.id == selectedUsageAccountID }) {
                self.selectedUsageAccountID = nil
            }
        }
    }
    @Published var selectedUsageAccountID: Quota.ID?
    @Published private(set) var usageNames = Usage.names()
    @Published var cursorUsage: Quota?
    var usageSummary: [Quota] {
        var current = Usage.current(usage)
        if let selected = usage.first(where:{ $0.id == selectedUsageAccountID }) {
            current = current.map { $0.name == selected.name ? selected : $0 }
        }
        if let cursorUsage { current.append(cursorUsage) }
        return current
    }

    func renameUsageAccount(_ quota: Quota, _ name: String) {
        Usage.rename(quota,name)
        usageNames = Usage.names()
    }

    var notify: ((UsageAlert) -> Void)?
    private var warned: [String:Int] = [:]
    private var exhaustedIDs = Set<String>()
    private var sampledServices = Set<String>()
    private(set) var antigravityUsage: [Quota] = []
    var allUsage: [Quota] { usage + antigravityUsage + [cursorUsage].compactMap { $0 } }
    @Published var filter: Filter = .all
    @Published var query = ""
    @Published var problem: String?
    @Published var sheet: DeskSheet?
    @Published private(set) var syncOperation: SyncOperation?
    @Published private(set) var syncFeedback: SyncFeedback?
    var syncControlsDisabled: Bool { syncOperation != nil || monitorRefreshPhase == .collecting }
    @Published var updated: Date?
    @Published var monitorEvents: [MonitorEvent] = []
    @Published var monitorTriggers: [MonitorTrigger] = []
    @Published private(set) var monitorNotices: [MonitorMessage] = []
    @Published private(set) var monitorNarrative: String?
    @Published private(set) var monitorReport: MonitorReport?
    @Published private(set) var monitorThreads = [MonitorThread()]
    @Published private(set) var selectedMonitorThreadID: UUID?
    var latestMonitorReportID: UUID? {
        guard monitorReport != nil else { return nil }
        return monitorThreads.last { $0.report != nil }?.id
    }

    var selectedMonitorThread: MonitorThread {
        monitorThreads.first { $0.id == selectedMonitorThreadID } ?? monitorThreads[monitorThreads.count - 1]
    }
    var monitorMessages: [MonitorMessage] { selectedMonitorThread.messages }
    @Published private(set) var answering = false
    @Published var monitorAvailability: SystemLanguageModel.Availability?
    @Published private(set) var reporting = false
    @Published private(set) var reportFailed = false
    @Published private(set) var monitorRefreshPhase: MonitorRefreshPhase?
    @Published var pins: Set<String>
    @Published private(set) var lastOpenedSessionID: String?
    @Published var monitorService: MonitorService {
        didSet {
            stateDefaults.set(monitorService.rawValue,forKey:"monitorService")
            if monitorService != oldValue {
                cancelAnswer()
                resetReport()
                updateMonitor(force:true)
            }
        }
    }
    @Published var useModel: Bool {
        didSet {
            stateDefaults.set(useModel,forKey:"ai")
            if !useModel { cancelAnswer() }
            updateMonitor(force:true)
        }
    }
    @Published var privateView: Bool {
        didSet {
            stateDefaults.set(privateView,forKey:"private")
            if privateView != oldValue {
                resetReport()
                monitorActivity = MonitorActivity()
                clearMonitorConversation()
                if let aiTodoURL, privateView {
                    aiTodoReader = AITodoReader()
                    aiTodoMatcher = AITodoMatcher()
                    pendingAITodo = nil
                    aiTodoRevision += 1
                    aiTodo = AITodoSnapshot(fileURL:aiTodoURL)
                } else {
                    refreshAITodo()
                }
                dailyReport = nil
                weeklyReport = nil
            }
            updateMonitor(force:true)
        }
    }
    @Published var reportExportEnabled: Bool {
        didSet { stateDefaults.set(reportExportEnabled,forKey:"reportExportEnabled") }
    }
    @Published var reportExportDirectory: String {
        didSet { stateDefaults.set(reportExportDirectory,forKey:"reportExportDirectory") }
    }
    @Published private(set) var dailyReport: PeriodReport?
    @Published private(set) var weeklyReport: PeriodReport?
    @Published private(set) var generatingReportKind: PeriodReportKind?
    @Published private(set) var reportError: String?
    @Published private(set) var aiTodo: AITodoSnapshot
    @Published private(set) var unreadHours: Int
    private var links: [Bookmark]
    private let stateDefaults: UserDefaults
    private let clock: () -> Date
    private let fetchRemoteSnapshot: @MainActor (String?, SSHDestination) async throws -> RemoteSnapshot
    private let activityLogEnabled: Bool
    private let autoReportsEnabled: Bool
    private let activityLog: ActivityLog
    private var activityTracker = ActivityTracker()
    private let aiTodoURL: URL?
    private var aiTodoReader = AITodoReader()
    private var aiTodoMatcher = AITodoMatcher()
    private struct AITodoUpdate: Sendable {
        let tasks: [AITodoTask]
        let sessions: [Session]
        let snapshot: AITodoSnapshot
    }
    private var pendingAITodo: AITodoUpdate?
    private var aiTodoRevision = 0
    private var aiTodoRequestedFile = (exists:false,updatedAt:Date?.none)
    private var aiTodoTask: Task<Void,Never>?
    private var lastObservedReportDay: String?
    private let customGeneratePeriodReport: (@MainActor (PeriodReportKind, PeriodReportSummary) async throws -> String)?
    private var autoReportTask: Task<Void,Never>?
    private var openedResults: [String:Double]
    private var seen: [String:Double]
    private var seenCompletions: [String:Double]
    private var unreadGrok: [String:Double]
    private var latest = Snapshot()
    private var polling: Task<Void,Never>?
    private var localTask: Task<Void,Never>?
    private var hookWatcher: HookWatcher?
    private var hookRefresh: Task<Void,Never>?
    private var hookRefreshPending = false
    private var usageTask: Task<Void,Never>?
    private let loadCursorUsage: (@Sendable () -> Quota)?
    private var cursorUsageTask: Task<Void,Never>?
    private var nextCursorUsage = Date.distantPast
    private var monitorActivity = MonitorActivity()
    private let customModelAvailability: (() -> SystemLanguageModel.Availability)?
    private let customGenerateReport: (@MainActor (MonitorContext) async throws -> String)?
    private let customGenerateAnswer: (@MainActor (MonitorContext, String, [MonitorMessage]) async throws -> String)?
    private let customLaunchSession: (@MainActor (Provider, Session?) async throws -> Bool)?
    private var reportTask: Task<Void,Never>?
    private var answerTask: Task<Void,Never>?
    private var reportScope: [String:String] = [:]
    private var reportedScope: [String:String]?
    private var reportedContext: MonitorContext?
    private var lastCompletedAutoReport = Date.distantPast
    private var lastReportAttempt = Date.distantPast
    private(set) var monitorVisible = true

    func setMonitorVisible(_ visible: Bool) {
        guard monitorVisible != visible else { return }
        monitorVisible = visible
        if visible { updateMonitor() }
    }

    private func resolveModelAvailability() -> SystemLanguageModel.Availability {
        customModelAvailability?() ?? ExternalMonitorModel.availability(for:monitorService)
    }

    private func runReport(_ context: MonitorContext) async throws -> String {
        if let customGenerateReport {
            return try await customGenerateReport(context)
        }
        return try await context.report(service:monitorService)
    }

    private func runAnswer(_ context: MonitorContext, _ question: String, _ history: [MonitorMessage],
                           quickAnswer: String?) async throws -> String {
        if let customGenerateAnswer {
            return try await customGenerateAnswer(context,question,history)
        }
        return try await context.answer(question,history:history,quickAnswer:quickAnswer,service:monitorService)
    }

    var modelReady: Bool { monitorAvailability == .available }
    var canAskMonitor: Bool {
        !answering && monitorRefreshPhase != .collecting && syncOperation == nil
    }
    var activeCodexAccountIDs: Set<String> {
        Set(snapshot.sessions.compactMap { item -> String? in
            guard !item.remote, item.app == .codex, item.status.active else { return nil }
            return item.accountID
        })
    }
    var idleCodexInstances: [ManagedCodexInstance] {
        let active = activeCodexAccountIDs
        return runningCodexInstances.filter { !active.contains($0.accountID) }
    }

    var modelStatus: String {
        guard useModel else {
            return "端末の記録から、待ち状況・停滞・使用量を確認できます。"
        }
        switch monitorAvailability {
        case .available:
            return reportFailed
                ? "\(monitorService.label) での報告に失敗したため、ソフトウェア監視で表示中です。"
                : "\(monitorService.label)（状態変化時に最短5分間隔で自動報告・手動/質問は即時）"
        case .unavailable(.modelNotReady):
            return "\(monitorService.label) CLI（\(monitorService.cliName)）が見つからないため、ソフトウェア監視で動作中です。"
        default:
            return "\(monitorService.label) を利用できないため、ソフトウェア監視で動作中です。"
        }
    }

    func start() {
        guard polling == nil else { return }
        if hookWatcher == nil {
            hookWatcher = HookWatcher(directory:HookEvents.directory(home:scanner.home)) { [weak self] in
                self?.hookEventsArrived()
            }
        }
        refreshAITodo()
        polling = Task(priority:.utility) {
            while !Task.isCancelled {
                await refresh(manual:false)
                let runningCodex = latest.sessions.contains { $0.channel == .codex && $0.status == .working }
                try? await Task.sleep(for:.seconds(runningCodex ? 3 : 15),tolerance:.milliseconds(500))
            }
        }
    }

    func stop() {
        remoteTask?.cancel()
        remoteTask = nil
        localTask?.cancel()
        usageTask?.cancel()
        cursorUsageTask?.cancel()
        polling?.cancel()
        polling = nil
        pendingAITodo = nil
        aiTodoRevision += 1
        hookWatcher = nil
        hookRefreshPending = false
        hookRefresh?.cancel()
        monitorRefreshPhase = nil
        cancelAnswer()
        resetReport()
        keepAwake.releaseImmediately()
        autoReportTask?.cancel()
        autoReportTask = nil
    }

    func refresh(manual:Bool = true) async {
        if manual {
            await sync(.refresh)
            return
        }
        guard !syncControlsDisabled else { return }
        if Date() >= nextRemote { fetchRemote() }
        refreshUsage()
        refreshCursorUsage()
        await refreshLocal()
    }

    func resetSync() async {
        guard monitorRefreshPhase != .collecting else { return }
        await sync(.reset)
    }

    private func sync(_ operation: SyncOperation) async {
        guard syncOperation == nil else { return }
        let full = operation == .reset
        syncOperation = operation
        syncFeedback = nil
        defer {
            if full { monitorActivity = MonitorActivity() }
            syncOperation = nil
            updateMonitor()
        }
        let before = snapshot.sessions
        if full { resetReport() }
        async let remote: Void = syncRemote(full:full)
        refreshUsage()
        refreshCursorUsage(force:true)
        await localTask?.value
        await refreshLocal(clearCache:full)
        await remote
        guard !Task.isCancelled else { return }
        var failures = [String]()
        var failedHosts = [String]()
        let localIssues = latest.issues.keys.map(\.rawValue).sorted().joined(separator:"、")
        if !localIssues.isEmpty {
            failedHosts.append("Mac")
            failures.append("Macで\(localIssues)を取得できませんでした。")
        }
        if remoteEnabled, let remoteProblem {
            failedHosts.append(remoteLabel)
            failures.append("\(remoteLabel)の取得状況　\(remoteProblem)")
        }
        let message: String
        if !failures.isEmpty {
            message = failedHosts.joined(separator:"・") + "で取得エラー"
        } else if before == snapshot.sessions {
            message = operation.completion + " · 差分なし"
        } else {
            message = operation.completion
        }
        syncFeedback = SyncFeedback(message:message,failures:failures,completedAt:Date())
    }

    private func syncRemote(full: Bool) async {
        if full {
            remoteTask?.cancel()
            remoteTask = nil
            revision = nil
            nextRemote = .distantPast
        } else {
            await remoteTask?.value
        }
        guard !Task.isCancelled else { return }
        fetchRemote(full:full)
        await remoteTask?.value
    }

    func refreshMonitor() async {
        guard monitorRefreshPhase == nil, syncOperation == nil, !answering else { return }
        monitorRefreshPhase = .collecting
        defer { monitorRefreshPhase = nil }

        let previousReport = reportTask
        resetReport()
        await refresh()
        await previousReport?.value
        guard monitorRefreshPhase == .collecting, !Task.isCancelled else { return }

        monitorRefreshPhase = .generating
        updateMonitor(force:true)
        if let reportTask {
            await reportTask.value
        } else {
            let now = clock()
            let context = monitorContext(at:now)
            if let text = context.softwareReport(triggers:monitorTriggers,quotas:usage,at:now), !text.isEmpty {
                publishMonitorReport(text,at:now)
            }
        }
    }

    /// フックのイベントが届いたら、実行中の取得の後にもう一度取り直す（取得中に届いた分を落とさない）。
    func hookEventsArrived() {
        hookRefreshPending = true
        guard hookRefresh == nil else { return }
        hookRefresh = Task(priority:.utility) {
            defer { hookRefresh = nil }
            while hookRefreshPending && !Task.isCancelled {
                hookRefreshPending = false
                if let localTask { await localTask.value }
                await refreshLocal()
            }
        }
    }

    private func refreshLocal(clearCache: Bool = false) async {
        if let localTask {
            await localTask.value
            return
        }
        let scanner = self.scanner
        let task = Task(priority:.utility) {
            defer { localTask = nil }
            let started = Date()
            let scan = await Task.detached(priority:.utility) {
                if clearCache { await scanner.resetCache() }
                return await scanner.scan(now:started)
            }.value
            guard !Task.isCancelled else { return }
            var adjusted = scan
            if !clearCache {
                adjusted.sessions = keepingWaitingRequests(in:adjusted.sessions,from:latest.sessions,ifUnavailable:Set(adjusted.issues.keys))
            }
            latest = adjusted
            localSessionsScanned?(privateView ? [] : adjusted.sessions)
            updateIndex(automatic:syncOperation == nil)
            updated = Date()
            refreshCodexInstances()
            combine()
            let available = Set(Provider.allCases.filter { $0 != .chat && latest.issues[$0] == nil })
            observeAlerts(latest.sessions,remote:false,available:available,at:started)
        }
        localTask = task
        await task.value
    }

    private func refreshUsage() {
        guard usageTask == nil else { return }
        let home = scanner.home
        usageTask = Task(priority:.utility) {
            defer { usageTask = nil }
            let quotas = await Task.detached(priority:.utility) { Usage.scan(home:home) }.value
            if !Task.isCancelled { applyUsage(quotas) }
        }
    }

    private func refreshCursorUsage(force: Bool = false) {
        guard let loadCursorUsage, cursorUsageTask == nil, force || Date() >= nextCursorUsage else { return }
        cursorUsageTask = Task(priority:.utility) {
            defer { cursorUsageTask = nil }
            let quota = await Task.detached(priority:.utility,operation:loadCursorUsage).value
            guard !Task.isCancelled else { return }
            nextCursorUsage = Date().addingTimeInterval(quota.peak == nil ? 60 : 300)
            applyCursorUsage(quota)
        }
    }

    private func keepingWaitingRequests(in sessions: [Session], from previous: [Session],
                                       ifUnavailable failed: Set<Provider>) -> [Session] {
        guard !failed.isEmpty else { return sessions }
        let received = Set(sessions.map(\.id))
        return sessions + previous.filter { $0.status == .waiting && failed.contains($0.app) && !received.contains($0.id) }
    }

    func allowsAlert(_ kind: SessionAlert.Kind) -> Bool {
        kind.needsAttention ? alertAttention : alertReplies
    }

    private func observeAlerts(_ sessions: [Session], remote: Bool, available: Set<Provider>, at: Date) {
        let alerts = sessionAlerts.observe(sessions,remote:remote,available:available,at:at).filter { alert in
            let item = alert.item
            return allowsAlert(alert.kind) &&
                (!(item.status.canAcknowledge || item.completionAt != nil) || !hasSeen(item))
        }
        guard !alerts.isEmpty else { return }
        sessionAlertsChanged?(alerts)
        for alert in alerts {
            if alert.kind == .waiting {
                Task { [weak self] in
                    guard let self, self.isCurrentWaitingAlert(alert) else { return }
                    self.postMonitorNotice(SessionBanner(alert,privateView:self.privateView),item:alert.item)
                }
            } else {
                postMonitorNotice(SessionBanner(alert,privateView:privateView),item:alert.item)
            }
        }
    }

    func isCurrentWaitingAlert(_ alert: SessionAlert) -> Bool {
        alertAttention && snapshot.pendingRequests.contains {
            $0.id == alert.item.id && $0.waitingSince == alert.item.waitingSince
        }
    }

    private func notifyUsage(_ alert: UsageAlert) {
        notify?(alert)
        postMonitorNotice([alert.title,alert.body],item:nil)
    }

    func applyUsage(_ quotas: [Quota], now: Double = Date().timeIntervalSince1970) {
        if quotas != usage { usage = quotas }
        observeUsage(quotas,services:["Codex","Claude"],now:now)
    }

    func applyCursorUsage(_ quota: Quota, now: Double = Date().timeIntervalSince1970) {
        cursorUsage = quota
        if quota.peak != nil { observeUsage([quota],services:["Cursor"],now:now) }
    }

    func applyAntigravityUsage(_ quotas: [Quota], now: Double = Date().timeIntervalSince1970) {
        antigravityUsage = quotas
        if !quotas.isEmpty { observeUsage(quotas,services:["Antigravity"],now:now) }
    }

    func alternative(for id: String, now: Double = Date().timeIntervalSince1970) -> Quota? {
        let rows = allUsage
        guard let source = rows.first(where:{ $0.id == id }) else { return nil }
        return Usage.alternative(for:source,in:rows,now:now)
    }

    func openAlternative(for id: String, targetID: String) throws {
        guard let target = alternative(for:id), target.id == targetID else { throw OpenError.usageChanged }
        switch target.name {
        case "Codex","Claude":
            guard let profile = target.profile, profile.ready else { throw OpenError.profile }
            try profile.launch()
        case "Antigravity": try TerminalLaunch(session:nil,channel:.gravity).run()
        case "Cursor": try TerminalLaunch(session:nil,channel:.cursor).run()
        default: throw OpenError.invalid
        }
    }

    func loadHandoffSources() async {
        if updated == nil { await refresh(manual:false) }
        await usageTask?.value
        await cursorUsageTask?.value
    }

    private func observeUsage(_ rows: [Quota], services: Set<String>, now: Double) {
        defer { sampledServices.formUnion(services) }
        // アカウント不明の Claude の拒否記録は解除時に一覧から消える。
        if services.contains("Claude"), !rows.contains(where:{ $0.id == "Claude/" }) {
            exhaustedIDs.remove("Claude/")
        }
        let aliases = stateDefaults.dictionary(forKey:"usageNames") as? [String:String] ?? [:]
        if activityLogEnabled {
            _ = activityTracker.observeUsage(rows,names:aliases,at:Date(timeIntervalSince1970:now),log:activityLog,privateView:privateView)
        }
        for q in rows {
            let exhausted = q.exhausted(at:now)
            let previous = exhaustedIDs.contains(q.id)
            if exhausted { exhaustedIDs.insert(q.id) }
            else if q.peak != nil || q.meters.contains(where:{ $0.resets > 0 && $0.resets <= now }) {
                exhaustedIDs.remove(q.id)
            }
            let name = Usage.recommendationName(q,names:aliases)
            for m in q.meters {
                let key = q.id + "/" + m.name, mark = Usage.mark(m.used)
                let before = warned[key]
                if m.used != nil || (m.resets > 0 && m.resets <= now) { warned[key] = mark }
                if alertUsage, !exhausted, let before, mark == 80, before < mark, let used = m.used {
                    let left = Usage.until(m.resets,now:now)
                    notifyUsage(UsageAlert(title:"\(name) の\(m.name)枠が \(Int(used))%",body:left.isEmpty ? "" : "リセット " + left))
                }
            }
            guard alertUsage, exhausted, !previous, sampledServices.contains(q.name) else { continue }
            let full = q.meters.filter { ($0.used ?? 0) >= 100 && ($0.resets == 0 || $0.resets > now) }
            let windows = full.map(\.name).joined(separator:"・")
            let title = windows.isEmpty ? "\(name) が利用上限に到達" : "\(name) の\(windows)枠が 100%"
            let reset = Usage.until(full.map(\.resets).max() ?? q.blockedUntil,now:now)
            var detail = [String]()
            if let next = alternative(for:q.id,now:now), let peak = next.peak {
                let label = next.name == "Antigravity" || aliases[next.id] != nil
                    ? Usage.recommendationName(next,names:aliases) : next.name
                detail.append("切り替え候補 \(label)（残り\(Usage.percent(100-peak))）")
            } else { detail.append("利用できる切り替え先はありません") }
            if !reset.isEmpty { detail.append("リセット " + reset) }
            notifyUsage(UsageAlert(title:title,body:detail.joined(separator:" · "),sourceID:q.id))
        }
    }

    func setUnreadHours(_ hours: Int) {
        guard Self.unreadHoursRange.contains(hours), hours != unreadHours else { return }
        unreadHours = hours
        stateDefaults.set(hours,forKey:"unreadRetentionHours")
        combine()
    }

    func combine(at time: Date? = nil) {
        let now = time ?? clock()
        var data = latest
        if remoteEnabled {
            data.sessions += remoteSessions.map { item in
                var row = item.current(at:now)
                if remoteProblem == "未接続" && row.status == .working { row.status = .history }
                return row
            }
        }
        data.sessions += links.map(\.session)
        let maxAge = TimeInterval(Self.unreadHoursRange.upperBound * 3600)
        var grokUnread = unreadGrok.filter { $0.value >= now.timeIntervalSince1970 - maxAge }
        data.sessions = data.sessions.map { item in
            var item = item
            if item.status == .replied && item.completionAt != nil {
                item.status = .unread
            }
            if item.channel == .grok {
                let stamp = item.updated.timeIntervalSince1970
                // Grok Bot can clear its own badge when the user opens the conversation.
                if item.status == .history && grokUnread[item.id] == stamp { item.status = .unread }
                if item.status == .unread, !hasSeen(item), item.isRecentUnread(at:now,hours:Self.unreadHoursRange.upperBound) {
                    grokUnread[item.id] = stamp
                }
            }
            if item.status.canAcknowledge && hasSeen(item) {
                item.status = item.completionAt == nil ? .history : .replied
            } else if item.status == .unread, openedResults[item.resultKey] == item.resultStamp,
                      item.isRecentResult(at:now,hours:unreadHours) {
                item.openedResult = true
                item.status = .replied
            } else if item.status == .unread && !item.isRecentUnread(at:now,hours:unreadHours) {
                item.status = item.completionAt == nil ? .history : .replied
            }
            return item
        }.sorted { $0.updated == $1.updated ? $0.id < $1.id : $0.updated > $1.updated }
        if grokUnread != unreadGrok {
            unreadGrok = grokUnread
            stateDefaults.set(grokUnread,forKey:"unreadGrok")
        }
        let snapshotChanged = data != snapshot
        if snapshotChanged {
            snapshot = data
            requestsChanged?(data.pendingRequests)
            activeSessionsChanged?(data.sessions)
        }
        let macWorking = data.sessions.filter { !$0.remote && $0.status == .working }.count
        keepAwake.update(macWorkingCount:macWorking,now:now)
        if activityLogEnabled && (updated != nil || remoteTime != nil || !data.sessions.isEmpty) {
            let current = data.sessions.filter { isCurrentSource($0) }
            _ = activityTracker.observeSessions(current,at:now,log:activityLog,privateView:privateView)
        }
        refreshAITodo(sessionsChanged:snapshotChanged)
        scheduleAutoReportsIfNeeded(at:now)
        updateMonitor()
    }

    func updateMonitor(force: Bool = false, at time: Date? = nil) {
        let now = time ?? clock()
        let active = menuAgents
        let currentSessions = snapshot.sessions.filter { isCurrentSource($0) }
        var activity = monitorActivity
        activity.observe(active,at:now) { id in
            self.snapshot.sessions.first { $0.id == id && self.isCurrentSource($0) }
        }
        let notifiable = activity.evaluate(currentSessions,privateView:privateView,at:now)
        monitorActivity = activity
        if monitorEvents != activity.events { monitorEvents = activity.events }
        if monitorTriggers != activity.triggers { monitorTriggers = activity.triggers }
        let enabled = notifiable.filter { $0.kind == .loop ? alertAttention : alertTriggers }
        if !enabled.isEmpty {
            monitorTriggersChanged?(enabled)
            for trigger in enabled where trigger.shouldNotify {
                postMonitorNotice(SessionBanner(trigger,privateView:privateView),item:trigger.item)
            }
        }

        let context = monitorContext(at:now)
        let narrative = context.softwareReport(triggers:monitorTriggers,quotas:usage,at:now)
        if monitorNarrative != narrative { monitorNarrative = narrative }
        let availability = useModel ? resolveModelAvailability() : nil
        if monitorAvailability != availability { monitorAvailability = availability }
        guard monitorRefreshPhase != .collecting, syncOperation == nil else { return }
        guard useModel, modelReady, !context.targets.isEmpty else {
            resetReport()
            showMonitorOverview()
            return
        }

        if force { resetReport() }
        if context.scope != reportScope {
            reportScope = context.scope
            if monitorReport != nil { monitorReport = nil }
            reportedContext = nil
            reportFailed = false
        }
        guard monitorVisible || force else { return }
        let needsReport = reportedScope != context.scope
        let requiredDelay = reportFailed ? Self.failedReportRetryDelay : Self.autoReportInterval
        let referenceTime = reportFailed ? lastReportAttempt : lastCompletedAutoReport
        guard !answering, reportTask == nil, needsReport,
              now.timeIntervalSince(referenceTime) >= requiredDelay else { return }
        lastReportAttempt = now
        reporting = true
        reportTask = Task {
            let answer = try? await runReport(context)
            guard !Task.isCancelled else { return }
            reporting = false
            reportTask = nil
            if context.scope == reportScope {
                if let answer, !answer.isEmpty {
                    publishMonitorReport(answer,at:now)
                    reportedContext = context
                    reportedScope = context.scope
                    lastCompletedAutoReport = now
                    reportFailed = false
                } else {
                    reportFailed = true
                    monitorReport = nil
                    showMonitorOverview()
                    lastReportAttempt = clock()
                }
            }
            updateMonitor(at:clock())
        }
    }

    private func monitorContext(at time: Date) -> MonitorContext {
        MonitorContext(snapshot.sessions.filter { isCurrentSource($0) },privateView:privateView,now:time)
    }

    struct MonitorOverview {
        let waiting: [Session]
        let review: [Session]
        let stalled: [Session]
        let results: [Session]
        let working: [Session]
    }

    func monitorOverview(at time: Date? = nil) -> MonitorOverview {
        let now = time ?? clock()
        let sections = boardSections(at:now)
        func current(_ section: AgentSection) -> [Session] {
            (sections[section] ?? []).filter { isCurrentSource($0) }
                .sorted { ($0.updated,$0.id) > ($1.updated,$1.id) }
        }
        let working = current(.working)
        let interrupted = snapshot.sessions.filter {
            $0.status == .interrupted && $0.isRecentResult(at:now,hours:24) && isCurrentSource($0)
        }
        let review = (current(.review) + interrupted).sorted { $0.updated > $1.updated }
        return MonitorOverview(waiting:current(.waiting),review:review,
                               stalled:working.reversed().filter {
                                   now.timeIntervalSince($0.updated) >= MonitorActivity.stallThreshold
                               },results:current(.attention),working:working)
    }

    var monitorPriorities: [Session] {
        let sections = boardSections()
        return [AgentSection.waiting,.review,.attention].flatMap { section in
            (sections[section] ?? []).filter { !$0.openedResult && isCurrentSource($0) }.sorted { $0.updated > $1.updated }
        }
    }

    // Keep past reports accessible without presenting one as the current situation.
    private func showMonitorOverview() {
        if selectedMonitorThreadID == nil && selectedMonitorThread.report != nil {
            monitorThreads.append(MonitorThread())
        }
    }

    private func publishMonitorReport(_ text: String, at time: Date) {
        monitorReport = MonitorReport(text:text,observedAt:time)
        let report = MonitorMessage(role:.report,text:text,at:time)
        let thread = MonitorThread(report:report)
        let live = selectedMonitorThread
        if selectedMonitorThreadID == nil && live.messages.isEmpty {
            monitorThreads[monitorThreads.count - 1] = thread
        } else if selectedMonitorThreadID == nil && live.report == nil && !live.hasQuestion {
            // 通知だけが届いている現在の状況には、その上に報告を載せて通知を残す。
            monitorThreads[monitorThreads.count - 1].report = report
        } else {
            monitorThreads.append(thread)
        }
    }

    @discardableResult
    func askMonitor(_ rawQuestion: String) -> Bool {
        let question = rawQuestion.trimmingCharacters(in:.whitespacesAndNewlines)
        guard canAskMonitor, !question.isEmpty, question.count <= Self.monitorQuestionLimit else { return false }
        selectedMonitorThreadID = selectedMonitorThread.id
        let now = clock()
        let context = monitorContext(at:now)
        let recentTurns = monitorMessages.filter { message in
            message.role == .question || (message.role == .answer && message.source != nil && message.source != "即時")
        }.suffix(4)
        let latestReportID = monitorMessages.last { $0.role == .report }?.id
        let turnIDs = Set(recentTurns.map(\.id))
        let history = monitorMessages.filter { $0.id == latestReportID || turnIDs.contains($0.id) }
        appendMonitorMessage(.question,text:question,at:now)
        // まずソフトウェア監視で即答し、外部 AI が使えるときはその回答を続けて届ける。
        let withModel = useModel && modelReady
        let quick = context.softwareAnswer(question,triggers:monitorTriggers,quotas:usage,at:now)
        appendMonitorMessage(.answer,text:quick,at:clock(),source:withModel ? "即時" : nil)
        guard withModel else { return true }
        let service = monitorService.label
        let answerWithoutAccountData = context.softwareAnswer(question,triggers:monitorTriggers,at:now)
        let summary = quick == answerWithoutAccountData ? quick : nil
        answering = true
        answerTask = Task {
            let response = try? await runAnswer(context,question,history,quickAnswer:summary)
            guard !Task.isCancelled else { return }
            if let response, !response.isEmpty {
                appendMonitorMessage(.answer,text:response,at:clock(),source:service)
            } else {
                appendMonitorMessage(.failure,text:"\(service) での回答を作成できませんでした。上の即時回答はソフトウェア監視によるものです。",
                                     at:clock(),source:service)
            }
            answerTask = nil
            answering = false
            updateMonitor()
        }
        return true
    }

    func selectMonitorThread(_ id: UUID) {
        guard !answering, monitorThreads.contains(where: { $0.id == id }) else { return }
        let followLatest = id == latestMonitorReportID && monitorThreads.last?.id == id
            && monitorThreads.last?.hasQuestion == false
        selectedMonitorThreadID = followLatest ? nil : id
    }

    func startMonitorThread() {
        guard !answering else { return }
        if let empty = monitorThreads.first(where:{ $0.messages.isEmpty }) {
            selectedMonitorThreadID = empty.id
        } else {
            let thread = MonitorThread()
            monitorThreads.append(thread)
            selectedMonitorThreadID = thread.id
        }
    }

    private func clearMonitorConversation() {
        cancelAnswer()
        selectedMonitorThreadID = nil
        monitorThreads = [MonitorThread()]
        monitorNotices.removeAll()
    }

    private func cancelAnswer() {
        answerTask?.cancel()
        answerTask = nil
        answering = false
    }

    private func appendMonitorMessage(_ role: MonitorMessage.Role, text: String, at time: Date,
                                      source: String? = nil, item: Session? = nil) {
        let id = selectedMonitorThread.id
        guard let index = monitorThreads.firstIndex(where: { $0.id == id }) else { return }
        let message = MonitorMessage(role:role,text:text,at:time,source:source,item:item)
        monitorThreads[index].replies.append(message)
        guard role == .notice else { return }
        let notices = monitorThreads[index].replies.filter { $0.role == .notice }
        if notices.count > Self.monitorNoticeLimit {
            let dropped = Set(notices.prefix(notices.count - Self.monitorNoticeLimit).map(\.id))
            monitorThreads[index].replies.removeAll { dropped.contains($0.id) }
        }
    }

    /// Mac の通知履歴は表示中の会話にかかわらず共有する。
    private func postMonitorNotice(_ banner: SessionBanner, item: Session?) {
        postMonitorNotice([banner.title,banner.subtitle,banner.body],item:item)
    }

    private func postMonitorNotice(_ lines: [String], item: Session?) {
        let text = lines.filter { !$0.isEmpty }.joined(separator:"\n")
        guard !text.isEmpty else { return }
        let now = clock()
        monitorNotices.append(MonitorMessage(role:.notice,text:text,at:now,item:item))
        if monitorNotices.count > Self.monitorNoticeLimit {
            monitorNotices.removeFirst(monitorNotices.count - Self.monitorNoticeLimit)
        }
        // Web 版は従来どおり会話の中に通知を表示する。
        appendMonitorMessage(.notice,text:text,at:now,item:item)
    }

    private func resetReport() {
        reportTask?.cancel()
        reportTask = nil
        if reporting { reporting = false }
        if monitorReport != nil { monitorReport = nil }
        reportScope = [:]
        reportedScope = nil
        reportedContext = nil
        if reportFailed { reportFailed = false }
        lastCompletedAutoReport = .distantPast
        lastReportAttempt = .distantPast
    }

    func select(_ f: Filter) {
        filter = f
        query = ""
    }

    func pin(_ item: Session) {
        if pins.contains(item.id) { pins.remove(item.id) } else { pins.insert(item.id) }
        stateDefaults.set(Array(pins),forKey:"pins")
    }

    private func hasSeen(_ item: Session) -> Bool {
        if let completion = item.completionAt {
            return (seenCompletions[item.id] ?? -.infinity) >= completion.timeIntervalSince1970
        }
        return (seen[item.id] ?? -.infinity) >= item.updated.timeIntervalSince1970
    }

    func acknowledge(_ item: Session) {
        guard item.status.canAcknowledge || item.openedResult else { return }
        if let completion = item.completionAt {
            seenCompletions[item.id] = max(seenCompletions[item.id] ?? -.infinity,completion.timeIntervalSince1970)
            stateDefaults.set(seenCompletions,forKey:"seenCompletions")
        } else {
            seen[item.id] = max(seen[item.id] ?? -.infinity,item.updated.timeIntervalSince1970)
            stateDefaults.set(seen,forKey:"seen")
        }
        combine()
    }

    func add(_ link: Bookmark) {
        links.removeAll { $0.session.id == link.session.id }
        links.append(link)
        save()
        select(.links)
    }

    func remove(_ item: Session) {
        links.removeAll { $0.session.id == item.id }
        if pins.contains(item.id) { pin(item) }
        save()
        if filter == .links, links.isEmpty {
            select(.agents)
        }
    }

    private func save() {
        stateDefaults.set(try? JSONEncoder().encode(links),forKey:"links")
        combine()
    }

    func refreshCodexInstances() {
        let found = CodexDesktop.runningInstances(home:scanner.home)
        if found != runningCodexInstances {
            runningCodexInstances = found
        }
    }

    func codexInstanceLabel(_ instance: ManagedCodexInstance) -> String {
        if let quota = usage.first(where:{ $0.name == "Codex" && $0.account == instance.accountID }) {
            return Usage.accountName(quota,names:usageNames)
        }
        let identities = Usage.codexIdentities(home:scanner.home,store:stateDefaults)
        if let identity = identities[instance.accountID] {
            let parts = [identity.email,identity.workspace].filter { !$0.isEmpty }
            if !parts.isEmpty { return parts.joined(separator:" · ") }
        }
        return "ID …" + instance.accountID.suffix(6)
    }

    func terminateCodexInstance(_ instance: ManagedCodexInstance) {
        CodexDesktop.terminate([instance])
        Task {
            try? await Task.sleep(for:.milliseconds(300))
            refreshCodexInstances()
        }
    }

    @discardableResult
    func terminateIdleCodexInstances() -> Int {
        let targets = idleCodexInstances
        guard !targets.isEmpty else { return 0 }
        CodexDesktop.terminate(targets)
        Task {
            try? await Task.sleep(for:.milliseconds(300))
            refreshCodexInstances()
        }
        return targets.count
    }

    func openCodexDesktop(_ profile: AccountProfile) async throws {
        try await Launcher.codexDesktop(profile,maxExtraInstances:maxCodexDesktopInstances,
                                        activeAccountIDs:activeCodexAccountIDs)
        try? await Task.sleep(for:.milliseconds(300))
        refreshCodexInstances()
    }

    func openNotification(_ target: NotificationTarget) async throws {
        // 起動直後は一覧が空のことがある。初回の取得が進行中なら同じ処理を待つ。
        if target.match(in:snapshot.sessions) == nil {
            if target.remote {
                guard let activeSSH, activeSSH.id == target.sshID else { throw RemoteError.offline }
                fetchRemote()
                await remoteTask?.value
            } else {
                await refreshLocal()
            }
        }
        let item: Session
        if let current = target.match(in:snapshot.sessions) {
            item = current
        } else if target.remote {
            // Require a fresh match, including the remote working directory and CLI type.
            throw RemoteError.missing
        } else {
            throw OpenError.historyMissing
        }
        try Task.checkCancellation()
        lastOpenedSessionID = item.id
        try await launch(item.app,session:item)
    }

    func open(_ app: Provider, _ s: Session? = nil) {
        if let s { lastOpenedSessionID = s.id }
        Task {
            do { try await launch(app,session:s) }
            catch is CancellationError { }
            catch { problem = error.localizedDescription }
        }
    }

    func launch(_ app: Provider, session: Session?) async throws {
        if let session, session.remote, session.ssh == nil || session.ssh != activeSSH {
            throw RemoteError.offline
        }
        let opened = session.map { item in
            ResultVisibility.receiptTarget(snapshot.sessions.first { $0.id == item.id } ?? item,home:scanner.home)
        }
        let confirmed: Bool
        if let customLaunchSession {
            confirmed = try await customLaunchSession(app,session)
        } else {
            let wasUnread = await Task.detached {
                opened.flatMap(ResultVisibility.unreadReceipt) == true
            }.value
            try await Launcher.open(app,session:session,
                                    maxExtraInstances:maxCodexDesktopInstances,
                                    activeAccountIDs:activeCodexAccountIDs)
            if app == .codex {
                try? await Task.sleep(for:.milliseconds(300))
                refreshCodexInstances()
            }
            guard let opened, opened.status == .unread else { return }
            let unique = !snapshot.sessions.contains {
                $0.id != opened.id && $0.app == opened.app && $0.title == opened.title
            }
            confirmed = try await ResultVisibility.wait(for:opened,wasUnread:wasUnread,unique:unique)
        }
        if confirmed, let opened, opened.status == .unread,
           snapshot.sessions.contains(where:{ $0.resultKey == opened.resultKey &&
               $0.resultStamp == opened.resultStamp && $0.status == .unread }) {
            openedResults[opened.resultKey] = max(openedResults[opened.resultKey] ?? -.infinity,opened.resultStamp)
            stateDefaults.set(openedResults,forKey:"openedResults")
            combine()
        }
    }

    // MARK: - 日報・週報と AI_TODO

    var resolvedReportDirectory: URL {
        PeriodReportExporter.resolveDirectory(reportExportDirectory,home:scanner.home)
    }

    var displayReportDirectory: String {
        let trimmed = reportExportDirectory.trimmingCharacters(in:.whitespacesAndNewlines)
        return trimmed.isEmpty ? "~/Documents/obsidian/planning/agent-reports" : trimmed
    }

    func currentReport(for kind: PeriodReportKind) -> PeriodReport? {
        kind == .daily ? dailyReport : weeklyReport
    }

    func setReportExportDirectory(_ raw: String) {
        reportExportDirectory = raw.trimmingCharacters(in:.whitespacesAndNewlines)
    }

    @discardableResult
    func generatePeriodReport(kind: PeriodReportKind, target: PeriodReportTarget = .current,
                              allowAI: Bool = true, isAuto: Bool = false, at time: Date? = nil,
                              calendar: Calendar = .current) async -> PeriodReport {
        let now = time ?? clock()
        let range = PeriodRange.resolve(kind:kind,target:target,now:now,calendar:calendar)
        return await generatePeriodReport(range:range,allowAI:allowAI,isAuto:isAuto,at:now,calendar:calendar)
    }

    @discardableResult
    func generatePeriodReport(range: PeriodRange, allowAI: Bool = true, isAuto: Bool = false,
                              at time: Date? = nil, calendar: Calendar = .current) async -> PeriodReport {
        let now = time ?? clock()
        let kind = range.kind
        generatingReportKind = kind
        reportError = nil
        defer { if generatingReportKind == kind { generatingReportKind = nil } }

        let log = activityLog
        let entries = await Task.detached(priority:.utility) {
            log.load(from:range.start,to:range.end)
        }.value
        func summarize(hidingDetails: Bool) -> PeriodReportSummary {
            var sessions = snapshot.sessions
            var history = entries
            if hidingDetails {
                for index in sessions.indices { sessions[index].title = "セッション" }
                for index in history.indices {
                    history[index].title = nil
                    history[index].accountLabel = nil
                    history[index].account = nil
                }
            }
            return PeriodReportBuilder.summarize(
                range:range,
                sessions:sessions,
                entries:history,
                currentQuotas:hidingDetails ? [] : allUsage,
                quotaNames:hidingDetails ? [:] : usageNames,
                now:now
            )
        }
        var hidden = privateView
        var summary = summarize(hidingDetails:hidden)
        let autoAIEnabled = stateDefaults.object(forKey:"ai") as? Bool == true
        let canUseAI = allowAI && useModel && (!isAuto || autoAIEnabled) && !hidden &&
            (customGeneratePeriodReport != nil || resolveModelAvailability() == .available)
        var markdown = ""
        var usedAI = false
        var serviceName: String?
        if canUseAI {
            do {
                if let customGeneratePeriodReport {
                    markdown = try await customGeneratePeriodReport(kind,summary)
                } else {
                    markdown = try await PeriodReportBuilder.aiMarkdown(kind:kind,summary:summary,service:monitorService)
                }
                if !markdown.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty {
                    usedAI = true
                    serviceName = monitorService.label
                }
            } catch {
                markdown = ""
            }
        }
        if privateView && !hidden {
            hidden = true
            summary = summarize(hidingDetails:true)
        }
        if hidden || !useModel {
            markdown = ""
            usedAI = false
            serviceName = nil
        }
        if markdown.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty {
            markdown = PeriodReportBuilder.softwareMarkdown(kind:kind,summary:summary)
        }

        if isAuto && usedAI && !Task.isCancelled {
            stateDefaults.set(PeriodRange.dayString(now,calendar:calendar),forKey:"lastAutoReportAIDate")
        }

        let exportOutcome: ReportExportOutcome
        if reportExportEnabled && !Task.isCancelled {
            exportOutcome = PeriodReportExporter.export(
                kind:kind,
                range:range,
                body:markdown,
                generatedAt:now,
                usedAI:usedAI,
                directory:resolvedReportDirectory
            )
        } else {
            exportOutcome = .disabled
        }

        let report = PeriodReport(
            kind:kind,
            range:range,
            generatedAt:now,
            usedAI:usedAI,
            serviceName:serviceName,
            markdown:markdown,
            summary:summary,
            exportOutcome:exportOutcome
        )
        if !Task.isCancelled {
            if kind == .daily { dailyReport = report } else { weeklyReport = report }
        }
        return report
    }

    func scheduleAutoReportsIfNeeded(at now: Date, calendar: Calendar = .current) {
        guard autoReportsEnabled, autoReportTask == nil else { return }
        let plan = AutoReportPlanner.plan(
            now:now,
            lastObservedDay:lastObservedReportDay,
            lastAutoDailyKey:stateDefaults.string(forKey:"lastAutoDailyReportDate"),
            lastAutoWeeklyKey:stateDefaults.string(forKey:"lastAutoWeeklyReportKey"),
            lastAutoAIDate:stateDefaults.string(forKey:"lastAutoReportAIDate"),
            calendar:calendar
        )
        if lastObservedReportDay != plan.todayKey {
            lastObservedReportDay = plan.todayKey
            stateDefaults.set(plan.todayKey,forKey:"lastObservedReportDay")
        }
        guard !plan.jobs.isEmpty else { return }
        autoReportTask = Task {
            defer { autoReportTask = nil }
            for job in plan.jobs {
                guard !Task.isCancelled else { return }
                let report = await generatePeriodReport(range:job.range,allowAI:job.allowAI,isAuto:true,at:now,calendar:calendar)
                guard !Task.isCancelled else { return }
                if job.kind == .daily {
                    stateDefaults.set(report.range.key,forKey:"lastAutoDailyReportDate")
                } else {
                    stateDefaults.set(report.range.key,forKey:"lastAutoWeeklyReportKey")
                }
            }
        }
    }

    func waitForAutoReports() async {
        await autoReportTask?.value
    }

    func refreshAITodo(sessionsChanged: Bool = true) {
        guard let aiTodoURL, !privateView else { return }
        let loaded = aiTodoReader.reloadIfNeeded(url:aiTodoURL,home:scanner.home)
        guard sessionsChanged || loaded.changed || loaded.exists != aiTodoRequestedFile.exists ||
              loaded.updatedAt != aiTodoRequestedFile.updatedAt else { return }
        aiTodoRequestedFile = (loaded.exists,loaded.updatedAt)
        let next = AITodoSnapshot(fileURL:aiTodoURL,exists:loaded.exists,updatedAt:loaded.updatedAt)
        aiTodoRevision += 1
        if loaded.tasks.isEmpty {
            pendingAITodo = nil
            aiTodoMatcher = AITodoMatcher()
            if next != aiTodo { aiTodo = next }
            return
        }
        pendingAITodo = AITodoUpdate(tasks:loaded.tasks,sessions:snapshot.sessions,snapshot:next)
        guard aiTodoTask == nil else { return }
        aiTodoTask = Task(priority:.utility) {
            defer { aiTodoTask = nil }
            while let update = pendingAITodo {
                pendingAITodo = nil
                let revision = aiTodoRevision
                var result = update.snapshot
                result.entries = await aiTodoMatcher.link(tasks:update.tasks,sessions:update.sessions)
                if revision == aiTodoRevision, !privateView, result != aiTodo {
                    aiTodo = result
                }
            }
        }
    }

    func allowedRevealPaths() -> Set<String> {
        var paths = aiTodo.allowedRevealPaths
        if let dailyPath = dailyReport?.exportOutcome.exportedPath { paths.insert(dailyPath) }
        if let weeklyPath = weeklyReport?.exportOutcome.exportedPath { paths.insert(weeklyPath) }
        return paths
    }
}
