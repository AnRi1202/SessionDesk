import SwiftUI

struct Board: View {
    @ObservedObject var desk: Desk
    @ObservedObject var menuBarUsage: MenuBarUsage
    @Environment(\.openWindow) private var openWindow
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ViewState private var showLinkOffer = false
    @ViewState private var showSSHSettings = false
    @ViewState private var linkFeedback = ""
    @ViewState private var registered = false
    @ViewState private var service: Provider?
    @ViewState private var workingOrder: [String] = []
    @ViewState private var hookStatus = ""
    @AppStorage("dashboardSessionsFraction") private var sessionsFraction = 0.65
    @AppStorage("dashboardMacFraction") private var macFraction: Double?
    private let appLink = AppLink()

    var body: some View {
        let sections = desk.boardSections()
        let working = Self.workingRows(sections[.working] ?? [],previous:workingOrder)
        let visible = sections.merging([.working:working]) { _, ordered in ordered }.mapValues { items in
            items.filter { service == nil || $0.app == service }
        }
        VStack(spacing:0) {
            GeometryReader { bounds in
                toolbar(compact:bounds.size.width < 1040)
            }.frame(height:126).zIndex(1)
            Divider()
            panes(visible)
        }.background(Color.paper.ignoresSafeArea())
            #if !PREVIEW
            .background(WindowVisibilityObserver { visible in desk.setMonitorVisible(visible) })
            .onDisappear { desk.setMonitorVisible(false) }
            #endif
            .onAppear {
                registered = appLink.registered
                #if !PREVIEW
                hookStatus = HookSetup.statusLabel()
                #endif
                showLinkOffer = appLink.shouldOffer && !UserDefaults.standard.bool(forKey:"didOfferAppLink")
            }
            .onChange(of:working.map(\.id),initial:true) { _, ids in workingOrder = ids }
            .sheet(item:$desk.sheet) { sheet in
                switch sheet {
                case .browse: SessionBrowser(desk:desk)
                case .addLink: AddLink(desk:desk)
                case .unreadSettings: UnreadSettings(desk:desk)
                case .dailyReport: ReportSheet(desk:desk,initialKind:.daily)
                case .weeklyReport: ReportSheet(desk:desk,initialKind:.weekly)
                case .reportSettings: ReportSettingsSheet(desk:desk)
                }
            }
            .sheet(isPresented:$showSSHSettings) { SSHSettings(desk:desk) }
            .handoffSheet(desk:desk,enabled:desk.sheet != .browse && !showSSHSettings)
            .alert("Raycast から起動できるようにしますか？",isPresented:$showLinkOffer) {
                Button("追加") {
                    UserDefaults.standard.set(true,forKey:"didOfferAppLink")
                    registerForRaycast()
                }.keyboardShortcut(.defaultAction)
                Button("あとで",role:.cancel) {
                    UserDefaults.standard.set(true,forKey:"didOfferAppLink")
                }
            } message: {
                Text("「アプリケーション」に Session Desk.app を指すリンクを作ります。")
            }
            .alert("Raycast からの起動",isPresented:Binding(get:{ !linkFeedback.isEmpty },set:{ _ in linkFeedback = "" })) {
                Button("OK") { linkFeedback = "" }
            } message: { Text(linkFeedback) }
    }

    static func workingRows(_ rows: [Session], previous: [String]) -> [Session] {
        let known = Set(previous)
        let current = Dictionary(uniqueKeysWithValues:rows.map { ($0.id,$0) })
        return rows.filter { !known.contains($0.id) } + previous.compactMap { current[$0] }
    }

    private func panes(_ visible: [AgentSection:[Session]]) -> some View {
        DashboardSplit(fraction:sessionsFraction,minimumLeft:desk.remoteEnabled ? 561 : 380,minimumRight:320,
                       label:"セッション一覧の幅",onResize:{ sessionsFraction = $0 }) {
            sessions(visible)
        } right: {
            MonitorPanel(desk:desk)
        }
    }

    private func toolbar(compact: Bool) -> some View {
        HStack(spacing:10) {
            Brand()
            if !compact { Text("Session Desk").font(.system(size:16,weight:.semibold,design:.rounded)) }
            Spacer()
            UsageSummary(desk:desk,menuBarUsage:menuBarUsage)
            Button { desk.sheet = .browse } label: {
                HStack(spacing:7) {
                    Image(systemName:"magnifyingglass")
                    if !compact {
                        Text("セッションを探す")
                        Text("⌘F").foregroundStyle(.tertiary)
                    }
                }.font(.system(size:12)).padding(.horizontal,10).frame(height:28)
                    .background(Color.rule,in:RoundedRectangle(cornerRadius:7))
            }.buttonStyle(.plain).keyboardShortcut("f")
                .accessibilityLabel("セッションを探す").help("セッションを探す ⌘F")
            ToolButton(symbol:"arrow.clockwise",tip:"今すぐ更新 ⌘R",nativeHelp:false) { Task { await desk.refresh() } }
                .keyboardShortcut("r").disabled(desk.syncControlsDisabled)
                .modifier(ToolbarHelp(title:"今すぐ更新 ⌘R",detail:refreshHelp))
            ToolButton(symbol:"arrow.counterclockwise",tip:"同期をリセット",nativeHelp:false) { Task { await desk.resetSync() } }
                .disabled(desk.syncControlsDisabled)
                .accessibilityHint("取得キャッシュを作り直して再取得します")
                .modifier(ToolbarHelp(title:"同期をリセット",detail:"キャッシュを作り直して再取得"))
            if desk.sleepPreventionState.isPreventingSleep {
                HStack(spacing:4) {
                    Image(systemName:"cup.and.saucer.fill")
                    if !compact { Text("スリープ防止中") }
                }
                .font(.system(size:11,weight:.medium))
                .foregroundStyle(Color.lagoon)
                .padding(.horizontal,7).frame(height:24)
                .background(Color.lagoon.opacity(0.11),in:Capsule())
                .accessibilityLabel(desk.sleepPreventionState.shortLabel)
                .modifier(ToolbarHelp(title:desk.sleepPreventionState.shortLabel,detail:"エージェント実行中のアイドルスリープを防止"))
            }
            #if PREVIEW
            Image(systemName:"slider.horizontal.3").foregroundStyle(.secondary)
            #else
            settings
            #endif
        }.padding(.horizontal,25).padding(.top,30).padding(.bottom,11)
    }

    private var refreshHelp: String {
        desk.remoteEnabled ? "Mac と \(desk.remoteLabel) の状況を取り直す" : "Mac の状況を取り直す"
    }

    var settings: some View {
        Menu {
            Button("SSH 接続先…") { showSSHSettings = true }
            if desk.remoteEnabled && macFraction != nil {
                Button("Mac と \(desk.remoteLabel) の幅を自動調整に戻す") { macFraction = nil }
            }
            Toggle("外部 AI で作業の流れをまとめる（\(desk.monitorService.label)）",isOn:$desk.useModel)
            Menu("監視 AI サービス") {
                ForEach(MonitorService.allCases) { service in
                    Button(desk.monitorService == service ? "✓ \(service.label)" : service.label) {
                        desk.monitorService = service
                    }
                }
            }
            Toggle("本文の索引を作る",isOn:$desk.bodyIndexEnabled)
            Button("索引を削除して作り直す") { desk.updateIndex(rebuild:true) }.disabled(!desk.bodyIndexEnabled)
            Toggle("プレビューを隠す",isOn:$desk.privateView)
            Divider()
            Toggle("エージェント実行中はスリープしない",isOn:$desk.preventSleepWhileWorking)
            Toggle("電源接続時のみ",isOn:$desk.preventSleepOnlyOnAC)
                .disabled(!desk.preventSleepWhileWorking)
            if !desk.sleepPreventionState.shortLabel.isEmpty {
                Text(desk.sleepPreventionState.shortLabel)
            }
            Divider()
            Menu("別アカウント ChatGPT 上限") {
                Button(desk.maxCodexDesktopInstances == 1 ? "✓ 1 件（省メモリ）" : "1 件（省メモリ）") {
                    desk.maxCodexDesktopInstances = 1
                }
                Button(desk.maxCodexDesktopInstances == 2 ? "✓ 2 件" : "2 件") {
                    desk.maxCodexDesktopInstances = 2
                }
                Button(desk.maxCodexDesktopInstances == 0 ? "✓ 制限なし" : "制限なし") {
                    desk.maxCodexDesktopInstances = 0
                }
            }
            if !desk.idleCodexInstances.isEmpty {
                Button("未使用の ChatGPT を終了（\(desk.idleCodexInstances.count) 件）") {
                    desk.terminateIdleCodexInstances()
                }
            }
            Button("最近の結果の表示期間…") { desk.sheet = .unreadSettings }
            Button("日報を開く") { desk.sheet = .dailyReport }
            Button("週報を開く") { desk.sheet = .weeklyReport }
            Button("日報・週報の設定…") { desk.sheet = .reportSettings }
            Button("通知設定…") { openWindow(id:"notifications") }
            Button("Slack 連携…") { openWindow(id:"slack") }
            Menu(hookStatus.isEmpty ? "状態フック" : "状態フック · " + hookStatus) {
                Button("フックを導入…") {
                    HookSetup.run(install:true)
                    hookStatus = HookSetup.statusLabel()
                }
                Button("フックを解除…") {
                    HookSetup.run(install:false)
                    hookStatus = HookSetup.statusLabel()
                }
                Button("導入状態を再確認") { hookStatus = HookSetup.statusLabel() }
            }
            MenuBarServiceSettings(usage:menuBarUsage)
            if desk.snapshot.grokAccess == .permissionRequired {
                Button("Grok Bot のアクセシビリティを許可") { GrokSidebar.requestPermission() }
            }
            Divider()
            Button("会話リンクを追加") { desk.sheet = .addLink }
            Button(registered ? "アプリケーションに追加済み" : "Raycast 用に追加") {
                showLinkOffer = true
            }.disabled(registered)
        } label: { Image(systemName:"slider.horizontal.3").font(.system(size:15)) }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            .accessibilityLabel("設定").modifier(ToolbarHelp(title:"設定"))
    }

    func registerForRaycast() {
        do {
            try appLink.register()
            registered = appLink.registered
            linkFeedback = "アプリケーションにリンクを追加しました。Raycast で「Session Desk」を検索してください。"
        } catch {
            linkFeedback = error.localizedDescription + " Raycast の Settings → Applications でこのフォルダを追加できます。"
        }
    }

    func sessions(_ sections: [AgentSection:[Session]]) -> some View {
        let macGroups = sections.mapValues { $0.filter { !$0.remote } }
        return VStack(alignment:.leading,spacing:0) {
            HStack(spacing:12) {
                Text("セッションの稼働状況").font(.system(size:22,weight:.bold))
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength:0)
                syncStatus
            }.padding(.horizontal,26).padding(.top,21).padding(.bottom,14)
            sessionFilters.padding(.horizontal,26).padding(.bottom,12)
            if desk.remoteEnabled {
                let remoteGroups = sections.mapValues { $0.filter(\.remote) }
                let macCount = macGroups.values.reduce(0) { $0 + $1.count }
                let remoteCount = remoteGroups.values.reduce(0) { $0 + $1.count }
                let imbalance = Double(macCount - remoteCount) / Double(max(1,macCount + remoteCount))
                DashboardSplit(fraction:macFraction ?? (0.5 + 0.16 * imbalance),
                               minimumLeft:240,minimumRight:240,label:"Mac と \(desk.remoteLabel) の幅",
                               onResize:{ macFraction = $0 }) {
                    machineSessions(macGroups,remote:false)
                } right: {
                    machineSessions(remoteGroups,remote:true)
                }
            } else {
                machineSessions(macGroups,remote:false)
            }
        }
    }

    @ViewBuilder private var syncStatus: some View {
        if let operation = desk.syncOperation {
            HStack(spacing:6) {
                ProgressView().controlSize(.small).accessibilityHidden(true)
                Text(operation.progress)
            }.font(.caption).foregroundStyle(.secondary)
        } else if let result = desk.syncFeedback {
            let successful = result.failures.isEmpty
            HStack(spacing:7) {
                Label(result.message,systemImage:successful ? "checkmark.circle" : "exclamationmark.circle")
                Text(result.completedAt,format:.dateTime.hour().minute().second()).monospacedDigit()
            }.font(.caption).foregroundStyle(successful ? Color.secondary : Color.orange)
                .help(result.failures.joined(separator:"\n"))
                .accessibilityHint(result.failures.joined(separator:" "))
        }
    }

    private func machineSessions(_ groups: [AgentSection:[Session]], remote: Bool) -> some View {
        let time = remote ? desk.remoteTime : desk.updated
        let failures = desk.snapshot.issues.keys.map(\.rawValue).sorted().joined(separator:"、")
        let problem = remote ? desk.remoteProblem : (failures.isEmpty ? nil : failures + " の取得に失敗")
        return VStack(alignment:.leading,spacing:0) {
            HStack(spacing:10) {
                let name = remote ? desk.remoteLabel : "Mac"
                Label(name,systemImage:remote ? "desktopcomputer" : "laptopcomputer")
                    .font(.system(size:14,weight:.semibold)).lineLimit(1).truncationMode(.middle).help(name)
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength:10)
                sourceStatus(at:time,problem:problem)
            }.padding(.horizontal,desk.remoteEnabled ? 15 : 26).padding(.top,11).padding(.bottom,5)
            if groups.values.allSatisfy(\.isEmpty) {
                if remote && (problem == "未接続" || (problem != nil && time == nil)) {
                    machineMessage("セッションを取得できません")
                } else if time == nil {
                    ProgressView("セッションを取得中").controlSize(.small)
                        .frame(maxWidth:.infinity,maxHeight:.infinity)
                } else {
                    machineMessage(service != nil
                                   ? "条件に合うセッションはありません"
                                   : "表示するセッションはありません")
                }
            } else {
                #if PREVIEW
                sessionGroups(groups).frame(maxHeight:.infinity,alignment:.topLeading).clipped()
                #else
                ScrollView { sessionGroups(groups) }
                #endif
            }
        }.frame(maxWidth:.infinity,maxHeight:.infinity,alignment:.topLeading)
    }

    private func machineMessage(_ message: String) -> some View {
        Text(message).font(.system(size:12)).foregroundStyle(.secondary)
            .padding(.horizontal,26).frame(maxWidth:.infinity,maxHeight:.infinity)
    }

    var sessionFilters: some View {
        #if PREVIEW
        Label("全サービス",systemImage:"chevron.down").font(.system(size:11))
            .padding(.horizontal,7).padding(.vertical,4)
            .background(Color.rule,in:RoundedRectangle(cornerRadius:5))
        #else
        Picker("サービス",selection:$service) {
            Text("全サービス").tag(nil as Provider?)
            ForEach(Provider.allCases.filter { $0 != .chat },id:\.self) { provider in
                Text(provider.rawValue).tag(Optional(provider))
            }
        }.labelsHidden().fixedSize().controlSize(.small)
        #endif
    }

    func sessionGroups(_ sections: [AgentSection:[Session]]) -> some View {
        let groups = AgentSection.allCases.compactMap { section -> SectionRows? in
            guard let items = sections[section], !items.isEmpty else { return nil }
            return SectionRows(id:section.rawValue,items:items)
        }
        let entries = SessionListEntry.flatten(groups,spaced:true)
        return LazyVStack(alignment:.leading,spacing:0) {
            ForEach(entries) { entry in
                Group {
                    switch entry {
                    case .header(let group):
                        if let section = AgentSection(rawValue:group.id) {
                            HStack(spacing:7) {
                                Image(systemName:section.symbol)
                                Text(section.rawValue)
                                Text("\(group.items.count) 件").foregroundStyle(.secondary).monospacedDigit()
                            }.font(.system(size:12,weight:.semibold)).foregroundStyle(section.tint)
                                .accessibilityAddTraits(.isHeader)
                                .padding(.leading,9).padding(.top,10).padding(.bottom,5)
                        }
                    case .row(let item):
                        VStack(spacing:0) {
                            SessionRow(desk:desk,item:item,compact:desk.remoteEnabled)
                            Rectangle().fill(Color.rule).frame(height:1)
                                .padding(.leading,desk.remoteEnabled ? 45 : 59)
                        }
                    case .spacer:
                        Spacer(minLength:12).frame(height:12)
                    }
                }
            }
        }.padding(.horizontal,desk.remoteEnabled ? 6 : 17).padding(.bottom,16)
            .animation(reduceMotion ? nil : .easeInOut(duration:0.22),value:entries.map(\.id))
    }

    private func sourceStatus(at time: Date?, problem: String?) -> some View {
        HStack(spacing:5) {
            Circle().fill(problem != nil ? .orange : time == nil ? .secondary : .lagoon).frame(width:6,height:6)
            if let problem { Text(problem).lineLimit(1).foregroundStyle(.orange).help(problem) }
            else if let time { Text(time,format:.dateTime.hour().minute().second()).monospacedDigit() }
            else { Text("取得中") }
        }.font(.system(size:11)).foregroundStyle(.secondary)
    }
}

#if !PREVIEW
private struct WindowVisibilityObserver: NSViewRepresentable {
    let onChange: @MainActor (Bool) -> Void

    @MainActor
    final class Coordinator: NSObject {
        var onChange: @MainActor (Bool) -> Void
        private weak var observedWindow: NSWindow?
        private var tokens: [NSObjectProtocol] = []

        init(onChange: @escaping @MainActor (Bool) -> Void) { self.onChange = onChange }

        @MainActor func attach(to window: NSWindow?) {
            guard observedWindow !== window else { return }
            detach()
            observedWindow = window
            guard let window else {
                onChange(false)
                return
            }
            let center = NotificationCenter.default
            tokens.append(center.addObserver(forName:NSWindow.didChangeOcclusionStateNotification,
                                             object:window,queue:.main) { [weak self, weak window] _ in
                Task { @MainActor in
                    self?.onChange(window?.occlusionState.contains(.visible) == true)
                }
            })
            tokens.append(center.addObserver(forName:NSWindow.willCloseNotification,
                                             object:window,queue:.main) { [weak self] _ in
                Task { @MainActor in self?.onChange(false) }
            })
            onChange(window.occlusionState.contains(.visible))
        }

        @MainActor func detach() {
            for token in tokens { NotificationCenter.default.removeObserver(token) }
            tokens.removeAll()
            observedWindow = nil
        }

        isolated deinit {
            for token in tokens { NotificationCenter.default.removeObserver(token) }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(onChange:onChange) }

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        DispatchQueue.main.async { context.coordinator.attach(to:view.window) }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        context.coordinator.onChange = onChange
        DispatchQueue.main.async { context.coordinator.attach(to:nsView.window) }
    }

    static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) {
        coordinator.detach()
    }
}
#endif

private struct DashboardSplit<Left: View, Right: View>: View {
    let fraction: Double
    let minimumLeft: CGFloat
    let minimumRight: CGFloat
    let label: String
    let onResize: (Double) -> Void
    @ViewBuilder let left: () -> Left
    @ViewBuilder let right: () -> Right
    @GestureState private var dividerDrag: CGFloat = 0

    var body: some View {
        GeometryReader { geometry in
            let dividerWidth: CGFloat = 11
            let width = max(0,geometry.size.width - dividerWidth)
            let maxLeft = max(width - minimumRight,width / 2)
            let minLeft = min(minimumLeft,maxLeft)
            let clamp: (CGFloat) -> CGFloat = { min(max($0,minLeft),maxLeft) }
            let preferredWidth = clamp(width * fraction)
            let leftWidth = clamp(preferredWidth + dividerDrag)
            let saveWidth: (CGFloat) -> Void = { proposed in
                let adjusted = clamp(proposed)
                if width > 0 && adjusted != preferredWidth { onResize(adjusted / width) }
            }
            HStack(spacing:0) {
                left().frame(width:leftWidth)
                ZStack {
                    Rectangle().fill(Color.rule).frame(width:1)
                    Capsule().fill(dividerDrag == 0 ? Color.secondary.opacity(0.55) : Color.lagoon)
                        .frame(width:3,height:26)
                }.frame(width:dividerWidth)
                    .contentShape(Rectangle())
                    .pointerStyle(.columnResize)
                    .help("ドラッグで\(label)を調整")
                    .gesture(DragGesture(minimumDistance:2,coordinateSpace:.global)
                        .updating($dividerDrag) { value, drag, _ in drag = value.translation.width }
                        .onEnded { value in saveWidth(preferredWidth + value.translation.width) })
                    .accessibilityElement(children:.ignore)
                    .accessibilityLabel(label)
                    .accessibilityValue(Text(Double(leftWidth / max(1,width)),format:.percent.precision(.fractionLength(0))))
                    .accessibilityAdjustableAction { direction in
                        switch direction {
                        case .increment: saveWidth(preferredWidth + 24)
                        case .decrement: saveWidth(preferredWidth - 24)
                        @unknown default: break
                        }
                    }
                right().frame(width:width - leftWidth)
            }
        }
    }
}

private extension AgentSection {
    var symbol: String {
        switch self {
        case .waiting: "bell.fill"
        case .working: "waveform"
        case .review: "exclamationmark.circle"
        case .attention: "tray"
        }
    }

    var tint: Color {
        switch self {
        case .waiting: StateTag.waiting.tint
        case .working: StateTag.working.tint
        case .review: StateTag.check.tint
        case .attention: StateTag.unread.tint
        }
    }
}

struct MonitorPanel: View {
    @ObservedObject var desk: Desk
    private enum Page: String, CaseIterable {
        case overview = "概要", activity = "履歴", chat = "AIに質問"
    }

    private enum Queue: String, CaseIterable {
        case action = "要対応", results = "最近の結果", working = "実行中"

        var symbol: String {
            switch self {
            case .action: "bell"
            case .results: "tray"
            case .working: "waveform"
            }
        }

        var tint: Color {
            switch self {
            case .action: StateTag.waiting.tint
            case .results: StateTag.unread.tint
            case .working: Color.lagoon
            }
        }
    }

    #if PREVIEW
    @ViewState private var page: Page = CommandLine.arguments.contains("--chat") ? .chat :
        CommandLine.arguments.contains("--activity") ? .activity : .overview
    @ViewState private var queue: Queue = CommandLine.arguments.contains("--results") ? .results : .action
    #else
    @ViewState private var page: Page = .overview
    @ViewState private var queue: Queue = .action
    #endif
    @ViewState private var draft = ""
    @ViewState private var drafts: [UUID:String] = [:]
    @FocusState private var focused: Bool
    @ViewState private var followsLatest = true
    @ViewState private var showDetectedChanges = false

    private var question: String { draft.trimmingCharacters(in:.whitespacesAndNewlines) }
    private var questionTooLong: Bool { question.count > Desk.monitorQuestionLimit }
    private var sourceIssues: String {
        desk.snapshot.issues.keys.map(\.rawValue).sorted().joined(separator:"、")
    }
    private var incomplete: Bool {
        desk.updated == nil || !sourceIssues.isEmpty
            || (desk.remoteEnabled && (desk.remoteTime == nil || desk.remoteProblem != nil))
    }

    var body: some View {
        VStack(alignment:.leading,spacing:0) {
            HStack {
                Text("スマート監視").font(.system(size:21,weight:.bold)).accessibilityAddTraits(.isHeader)
                Spacer(minLength:8)
                Button("日報") { desk.sheet = .dailyReport }
                    .buttonStyle(.bordered).controlSize(.small)
                    .help("日報を作成・表示")
                Button("週報") { desk.sheet = .weeklyReport }
                    .buttonStyle(.bordered).controlSize(.small)
                    .help("週報を作成・表示")
                Button { Task { await desk.refresh() } } label: {
                    if desk.syncOperation != nil || desk.monitorRefreshPhase == .collecting {
                        ProgressView().controlSize(.small).accessibilityLabel("状況を取得中")
                    } else {
                        Label("状況を更新",systemImage:"arrow.clockwise")
                    }
                }.buttonStyle(.bordered).controlSize(.small)
                    .disabled(desk.syncControlsDisabled)
                    .help(desk.remoteEnabled ? "Mac と \(desk.remoteLabel) の状況を取り直す" : "Mac の状況を取り直す")
            }.padding(.horizontal,18).padding(.top,16).padding(.bottom,8)
            HStack(spacing:12) {
                source("Mac",at:desk.updated,problem:sourceIssues.isEmpty ? nil : sourceIssues + " の取得に失敗")
                if desk.remoteEnabled { source(desk.remoteLabel,at:desk.remoteTime,problem:desk.remoteProblem) }
            }.padding(.horizontal,18).padding(.bottom,10)
            pageTabs.padding(.horizontal,18).padding(.bottom,12)
            Divider()
            switch page {
            case .overview: scrollable { overview }
            case .activity: scrollable { activity }
            case .chat: conversation
            }
        }.frame(maxWidth:.infinity,maxHeight:.infinity,alignment:.topLeading)
            .background(Color.panel)
            .onChange(of:desk.privateView) {
                draft = ""
                drafts.removeAll()
            }
    }

    private var pageTabs: some View {
        HStack(spacing:3) {
            ForEach(Page.allCases,id:\.self) { target in
                let selected = page == target
                Button { page = target } label: {
                    Text(target.rawValue).font(.system(size:12,weight:selected ? .semibold : .medium))
                        .frame(maxWidth:.infinity).padding(.vertical,5)
                        .foregroundStyle(selected ? Color.primary : .secondary)
                        .background(selected ? Color.paper : .clear,in:RoundedRectangle(cornerRadius:6))
                        .contentShape(Rectangle())
                }.buttonStyle(.plain).accessibilityAddTraits(selected ? .isSelected : [])
            }
        }.padding(3).background(Color.rule.opacity(0.7),in:RoundedRectangle(cornerRadius:8))
            .accessibilityElement(children:.contain).accessibilityLabel("スマート監視の表示")
    }

    private func source(_ name: String, at time: Date?, problem: String?) -> some View {
        HStack(spacing:4) {
            Image(systemName:problem == nil ? (time == nil ? "clock" : "checkmark.circle") : "exclamationmark.circle")
                .foregroundStyle(problem == nil ? Color.secondary : Color.orange)
                .accessibilityHidden(true)
            Text(name).fontWeight(.medium).truncationMode(.middle)
            if let problem {
                Text(problem == "未接続" ? "未接続" : "取得エラー").foregroundStyle(Color.orange)
            } else if let time {
                Text(time,format:.dateTime.hour().minute()).monospacedDigit()
                    .help("最終取得時刻 " + time.formatted(.dateTime.hour().minute().second()))
            } else {
                Text("取得中")
            }
        }.font(.system(size:11)).foregroundStyle(.secondary)
            .lineLimit(1).help(problem.map { name + " · " + $0 } ?? "\(name) の最終取得の状況")
            .accessibilityElement(children:.combine)
    }

    private func scrollable<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        #if PREVIEW
        content().frame(maxHeight:.infinity,alignment:.topLeading).clipped()
        #else
        ScrollView { content() }
        #endif
    }

    private var overview: some View {
        let status = desk.monitorOverview()
        let actions = status.waiting + status.review + status.stalled
        return VStack(alignment:.leading,spacing:14) {
            #if !PREVIEW
            if !desk.privateView { AITodoSection(desk:desk) }
            #endif
            HStack(spacing:7) {
                queueButton(.action,count:actions.count)
                queueButton(.results,count:status.results.count)
                queueButton(.working,count:status.working.count)
            }
            switch queue {
            case .action:
                if actions.isEmpty {
                    emptyQueue("対応が必要な作業はありません")
                } else {
                    sessionGroup("操作待ち",symbol:"hand.raised",items:status.waiting,tint:.orange)
                    sessionGroup("要確認・エラー・中断",symbol:"exclamationmark.circle",items:status.review,tint:StateTag.check.tint)
                    sessionGroup("停滞の可能性",symbol:"hourglass",items:status.stalled,tint:.orange,stalled:true)
                }
            case .results:
                if status.results.isEmpty { emptyQueue("最近の結果はありません") }
                sessionGroup(Queue.results.rawValue,symbol:"tray",items:status.results,tint:StateTag.unread.tint)
            case .working:
                if status.working.isEmpty { emptyQueue("実行中の作業はありません") }
                sessionGroup("実行中",symbol:"waveform",items:status.working,tint:Color.lagoon)
            }
        }.padding(.horizontal,16).padding(.vertical,14)
            .frame(maxWidth:.infinity,alignment:.leading)
    }

    private func queueButton(_ target: Queue, count: Int) -> some View {
        let selected = queue == target
        return Button { queue = target } label: {
            VStack(alignment:.leading,spacing:6) {
                HStack(spacing:6) {
                    Image(systemName:target.symbol).font(.system(size:12)).accessibilityHidden(true)
                    Text(count,format:.number).font(.system(size:21,weight:.semibold,design:.rounded)).monospacedDigit()
                }.foregroundStyle(count == 0 ? Color.secondary : target.tint)
                Text(target.rawValue).font(.system(size:11,weight:.medium)).lineLimit(1)
            }.padding(.horizontal,9).padding(.vertical,8)
                .frame(maxWidth:.infinity,alignment:.leading)
                .background(selected ? target.tint.opacity(0.10) : Color.paper,in:RoundedRectangle(cornerRadius:8))
                .overlay(RoundedRectangle(cornerRadius:8).strokeBorder(selected ? target.tint.opacity(0.65) : Color.rule))
                .contentShape(Rectangle())
        }.buttonStyle(.plain)
            .accessibilityLabel("\(target.rawValue) \(count)件")
            .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func emptyQueue(_ message: String) -> some View {
        let text = desk.updated == nil ? "セッションを取得中…" : incomplete ? "取得できた範囲では0件です" : message
        return Label(text,systemImage:incomplete ? "info.circle" : "checkmark.circle")
            .font(.callout).foregroundStyle(.secondary)
            .padding(.vertical,13).frame(maxWidth:.infinity,alignment:.leading)
    }

    @ViewBuilder private func sessionGroup(_ title: String, symbol: String, items: [Session],
                                           tint: Color, stalled: Bool = false) -> some View {
        if !items.isEmpty {
            VStack(alignment:.leading,spacing:0) {
                Label(title,systemImage:symbol)
                    .font(.system(size:12,weight:.semibold)).foregroundStyle(tint)
                    .accessibilityAddTraits(.isHeader).padding(.bottom,5)
                VStack(spacing:0) {
                    ForEach(items) { item in
                        if item.id != items.first?.id { Divider().padding(.leading,39) }
                        sessionRow(item,stalled:stalled)
                    }
                }.padding(.horizontal,9).background(Color.paper,in:RoundedRectangle(cornerRadius:8))
            }
        }
    }

    private func sessionRow(_ item: Session, stalled: Bool) -> some View {
        let action = switch item.status {
        case .waiting: item.awaitingApproval ? "承認待ち" : item.awaitingAnswer ? "回答待ち" : "操作待ち"
        case .failed: "エラー"
        case .interrupted: "中断"
        case .check: "要確認"
        case .unread, .replied: item.statusLabel
        default: ""
        }
        let excerpt = item.detail.isEmpty && item.status != .waiting ? item.request : item.detail
        let age = stalled ? "10分以上更新なし" : action
        return HStack(spacing:6) {
            Button { desk.open(item.app,item) } label: {
                HStack(alignment:.top,spacing:8) {
                    AppIcon(app:item.app,size:22).padding(.top,1)
                    VStack(alignment:.leading,spacing:4) {
                        Text(item.title).font(.system(size:13,weight:.semibold)).lineLimit(1)
                        if !desk.privateView && !excerpt.isEmpty && excerpt != item.title {
                            Text(excerpt).font(.system(size:12)).foregroundStyle(.secondary)
                                .lineLimit(2).multilineTextAlignment(.leading)
                        }
                        HStack(spacing:6) {
                            if !age.isEmpty { Text(age).foregroundStyle(stalled ? Color.orange : item.status.tint) }
                            Text(item.machine)
                            Text(item.updated,format:.dateTime.hour().minute()).monospacedDigit()
                        }.font(.system(size:11)).foregroundStyle(.secondary)
                    }
                    Spacer(minLength:0)
                    Image(systemName:"arrow.up.right").font(.system(size:10)).foregroundStyle(.secondary)
                        .accessibilityHidden(true).padding(.top,4)
                }.padding(.vertical,8).contentShape(Rectangle())
            }.buttonStyle(.plain).help("元のセッションを開く")
                .accessibilityHint("元のセッションを開く")
            if item.canArchive { archiveButton(item) }
        }.sessionHighlight(in:desk,for:item.id)
    }

    private func archiveButton(_ item: Session) -> some View {
        ToolButton(symbol:"archivebox",tip:"最近の結果からアーカイブ",active:item.status == .unread) {
            desk.acknowledge(item)
        }
    }

    private var activity: some View {
        let results = desk.monitorOverview().results
        return VStack(alignment:.leading,spacing:14) {
            if desk.monitorNotices.isEmpty && desk.monitorEvents.isEmpty && desk.monitorTriggers.isEmpty {
                Label("取得後の変化や通知がここに届きます",systemImage:"clock")
                    .font(.callout).foregroundStyle(.secondary)
            }
            if !desk.monitorNotices.isEmpty {
                Text("通知").font(.headline).accessibilityAddTraits(.isHeader)
                ForEach(desk.monitorNotices.reversed()) { message in
                    let target = message.item.flatMap { notified -> Session? in
                        guard notified.status == .unread || notified.status == .replied else { return nil }
                        return results.first { $0.resultKey == notified.resultKey && $0.resultStamp == notified.resultStamp }
                    }
                    notice(message,archiveTarget:target)
                }
            }
            if !desk.monitorEvents.isEmpty || !desk.monitorTriggers.isEmpty {
                if desk.monitorNotices.isEmpty {
                    Text("検出した状態の変化").font(.headline).accessibilityAddTraits(.isHeader)
                    detectedChanges
                } else {
                    DisclosureGroup("検出した状態の変化",isExpanded:$showDetectedChanges) {
                        detectedChanges
                    }.font(.callout)
                }
            }
        }.padding(.horizontal,18).padding(.vertical,14).frame(maxWidth:.infinity,alignment:.leading)
    }

    @ViewBuilder private var detectedChanges: some View {
        if !desk.monitorTriggers.isEmpty { triggerStrip }
        ForEach(desk.monitorEvents) { event in
            eventRow(event)
            Divider()
        }
    }

    private var conversation: some View {
        VStack(spacing:0) {
            threadBar
            if let latest = desk.latestMonitorReportID, latest != desk.selectedMonitorThread.id {
                Button { switchThread(latest) } label: {
                    Label("最新の報告を見る",systemImage:"arrow.up.circle.fill")
                }.buttonStyle(.plain).font(.callout).foregroundStyle(Color.lagoon)
                    .disabled(desk.answering)
            }
            threadContent.id(desk.selectedMonitorThread.id)
            Divider()
            composer
        }
    }

    private var threadBar: some View {
        let current = desk.selectedMonitorThread
        let history = desk.monitorThreads.filter { $0.report != nil || $0.hasQuestion }
        let title = current.report == nil ? (current.hasQuestion ? "会話" : "現在の状況")
            : current.id == desk.latestMonitorReportID ? "最新の報告" : "過去の報告"
        return HStack(spacing:12) {
            Text(title).fontWeight(.semibold)
            Spacer(minLength:0)
            reportRefreshButton
            #if PREVIEW
            Image(systemName:"clock.arrow.circlepath").accessibilityLabel("会話履歴").help("会話履歴")
            #else
            Menu {
                ForEach(history.reversed()) { thread in
                    Button { switchThread(thread.id) } label: {
                        if thread.id == current.id {
                            Label(thread.title,systemImage:"checkmark")
                        } else { Text(thread.title) }
                    }
                }
            } label: {
                Image(systemName:"clock.arrow.circlepath").accessibilityLabel("会話履歴").help("会話履歴")
            }.menuStyle(.borderlessButton).fixedSize().disabled(desk.answering || history.allSatisfy { $0.id == current.id })
            #endif
            Button { switchThread(nil) } label: {
                Image(systemName:"plus").accessibilityLabel("新しい会話").help("新しい会話")
            }.buttonStyle(.plain).foregroundStyle(Color.lagoon).disabled(desk.answering)
        }.font(.system(size:12)).padding(.horizontal,20).padding(.top,12).padding(.bottom,6)
    }

    private func switchThread(_ id: UUID?) {
        drafts[desk.selectedMonitorThread.id] = draft
        if let id { desk.selectMonitorThread(id) } else { desk.startMonitorThread() }
        draft = drafts[desk.selectedMonitorThread.id,default:""]
        followsLatest = true
        focused = id == nil
    }

    private var latestReply: MonitorMessage? {
        desk.selectedMonitorThread.replies.last { $0.role != .notice }
    }

    private var threadContent: some View {
        #if PREVIEW
        transcript.frame(maxHeight:.infinity,alignment:.topLeading).clipped()
        #else
        ScrollViewReader { scroll in
            ScrollView { transcript }
                .defaultScrollAnchor(.bottom,for:.initialOffset)
                .onScrollGeometryChange(for:Bool.self) { geometry in
                    geometry.visibleRect.maxY >= geometry.contentSize.height - 32
                } action: { _, nearBottom in followsLatest = nearBottom }
                .onChange(of:latestReply?.id) {
                    if followsLatest || latestReply?.role == .question {
                        scroll.scrollTo("monitor-thread-end",anchor:.bottom)
                    }
                }
                .onChange(of:desk.answering) { _, answering in
                    if answering { scroll.scrollTo("monitor-thread-end",anchor:.bottom) }
                }
        }
        #endif
    }

    private var transcript: some View {
        VStack(alignment:.leading,spacing:15) {
            let current = desk.selectedMonitorThread
            if let report = current.report {
                reportText(report.text,time:report.at)
            } else if !current.hasQuestion {
                if let overview = desk.monitorNarrative {
                    reportText(overview,time:nil)
                } else {
                    Text(desk.updated == nil ? "セッションを確認中…" : "今は進行中の作業や最近の更新がありません。作業が始まると、ここに報告が届きます。")
                        .font(.callout).foregroundStyle(.secondary).lineSpacing(3)
                }
            }
            ForEach(current.replies.filter { $0.role != .notice }) { message in
                bubble(message.text,author:message.author,at:message.at,user:message.role == .question,
                       failed:message.role == .failure)
            }
            if desk.answering || desk.reporting {
                HStack(spacing:7) {
                    ProgressView().controlSize(.small).accessibilityHidden(true)
                    Text(desk.answering ? "\(desk.monitorService.label) で回答を作成中…" : "最新の報告を作成中…")
                }.font(.caption).foregroundStyle(.secondary)
            } else if desk.reportFailed {
                Text(desk.modelStatus).font(.caption).foregroundStyle(.secondary)
            }
            Color.clear.frame(height:1).id("monitor-thread-end").accessibilityHidden(true)
        }.padding(.horizontal,22).padding(.top,14).padding(.bottom,10)
            .frame(maxWidth:.infinity,alignment:.leading)
    }

    private func bubble(_ text: String, author: String, at time: Date? = nil, user: Bool = false,
                        failed: Bool = false) -> some View {
        HStack(alignment:.top,spacing:25) {
            if user { Spacer(minLength:0) }
            VStack(alignment:user ? .trailing : .leading,spacing:5) {
                HStack(spacing:7) {
                    if !user { Image(systemName:failed ? "exclamationmark.circle" : "waveform") }
                    Text(author).fontWeight(.semibold)
                    if let time { Text(time,format:.dateTime.hour().minute()).monospacedDigit() }
                }.font(.caption).foregroundStyle(failed ? Color.orange : .secondary)
                Text(text).font(.system(size:13)).lineSpacing(3).textSelection(.enabled)
                    .fixedSize(horizontal:false,vertical:true)
                    .padding(.horizontal,11).padding(.vertical,8)
                    .background(user ? Color.lagoon.opacity(0.13) : Color.rule.opacity(0.55),
                                in:RoundedRectangle(cornerRadius:10))
            }
            if !user { Spacer(minLength:0) }
        }.frame(maxWidth:.infinity)
    }

    /// バナー通知と同じ内容。押すと元のセッションを開く。
    private func notice(_ message: MonitorMessage, archiveTarget: Session?) -> some View {
        let lines = message.text.split(separator:"\n",maxSplits:1).map(String.init)
        let content = HStack(alignment:.top,spacing:8) {
            Image(systemName:"bell.badge").foregroundStyle(Color.lagoon).accessibilityHidden(true)
            VStack(alignment:.leading,spacing:3) {
                HStack(spacing:6) {
                    Text(message.author).fontWeight(.semibold)
                    Text(message.at,format:.dateTime.hour().minute()).monospacedDigit()
                }.font(.caption).foregroundStyle(.secondary)
                Text(lines.first ?? "").font(.system(size:12,weight:.semibold))
                    .fixedSize(horizontal:false,vertical:true)
                if lines.count > 1 {
                    Text(lines[1]).font(.system(size:12)).foregroundStyle(.secondary).lineSpacing(2)
                        .fixedSize(horizontal:false,vertical:true)
                }
            }
            Spacer(minLength:0)
            if message.item != nil {
                Image(systemName:"arrow.up.right").font(.caption).foregroundStyle(.secondary).accessibilityHidden(true)
            }
        }.padding(.horizontal,10).padding(.vertical,7)
            .background(Color.lagoon.opacity(0.06),in:RoundedRectangle(cornerRadius:9))
            .overlay(RoundedRectangle(cornerRadius:9).stroke(Color.lagoon.opacity(0.18)))
            .contentShape(Rectangle())
        return HStack(spacing:6) {
            if let item = message.item {
                Button {
                    Task {
                        do { try await desk.openNotification(NotificationTarget(item)) }
                        catch { desk.problem = error.localizedDescription }
                    }
                } label: { content }
                    .buttonStyle(.plain).help("元の会話を開く").accessibilityHint("元の会話を開く")
            } else {
                content
            }
            if let archiveTarget { archiveButton(archiveTarget) }
        }
    }

    private func reportText(_ text: String, time: Date?) -> some View {
        VStack(alignment:.leading,spacing:6) {
            HStack(spacing:6) {
                Image(systemName:time == nil ? "list.bullet" : "waveform")
                Text(time == nil ? "セッションの記録から" : "スマート監視")
                if let time { Text(time,format:.dateTime.hour().minute()).monospacedDigit() }
            }.font(.system(size:11,weight:.medium)).foregroundStyle(Color.lagoon)
            Text(text).font(.system(size:13)).lineSpacing(4).textSelection(.enabled)
                .fixedSize(horizontal:false,vertical:true)
        }.frame(maxWidth:.infinity,alignment:.leading)
    }

    private func suggestion(_ title: String, _ prompt: String) -> some View {
        Button {
            draft = prompt
            focused = true
        } label: {
            Text(title).font(.system(size:12,weight:.medium))
                .padding(.horizontal,10).padding(.vertical,6)
                .background(Color.lagoon.opacity(0.09),in:Capsule())
        }.buttonStyle(.plain).foregroundStyle(Color.lagoon).help(prompt + "（入力欄に挿入）")
    }

    private var composer: some View {
        VStack(alignment:.leading,spacing:5) {
            if draft.isEmpty && desk.canAskMonitor && desk.monitorNarrative != nil {
                HStack(spacing:6) {
                    suggestion("次にすること", MonitorContext.nextQuestion)
                    suggestion("進捗まとめ", MonitorContext.progressQuestion)
                    suggestion("最近の結果", MonitorContext.resultsQuestion)
                }.padding(.bottom,4)
            }
            HStack(alignment:.bottom,spacing:8) {
                Group {
                    #if PREVIEW
                    Text("作業について質問").foregroundStyle(.secondary)
                    #else
                    TextField("作業について質問",text:$draft,axis:.vertical)
                        .textFieldStyle(.plain).lineLimit(1...4).focused($focused)
                    #endif
                }.font(.system(size:13)).frame(maxWidth:.infinity,alignment:.leading)
                    .padding(.horizontal,10).padding(.vertical,7)
                    .background(Color.paper,in:RoundedRectangle(cornerRadius:8))
                    .overlay(RoundedRectangle(cornerRadius:8).strokeBorder(Color.rule))
                Button(action:sendQuestion) {
                    Label("送信",systemImage:"arrow.up").fontWeight(.semibold)
                }.buttonStyle(.borderedProminent).tint(Color.lagoon)
                    .accessibilityLabel("質問を送信").help("送信 ⌘↩")
                    .keyboardShortcut(.return,modifiers:.command)
                    .disabled(question.isEmpty || questionTooLong || !desk.canAskMonitor)
            }
            if questionTooLong {
                Text("質問は\(Desk.monitorQuestionLimit)文字までです。").font(.caption).foregroundStyle(Color.orange)
            } else if desk.syncControlsDisabled {
                Text("更新が終わると送信できます。").font(.caption).foregroundStyle(.secondary)
            } else if !desk.modelReady {
                Text(desk.modelStatus).font(.caption).foregroundStyle(.secondary)
            }
        }.padding(.horizontal,16).padding(.vertical,12)
    }

    private var triggerStrip: some View {
        VStack(alignment:.leading,spacing:6) {
            HStack {
                Label("最近の変化",systemImage:"bolt.horizontal.circle")
                    .font(.system(size:11,weight:.semibold)).foregroundStyle(.secondary)
                Spacer()
                Text("\(desk.monitorTriggers.count)件")
                    .font(.system(size:11)).foregroundStyle(.tertiary)
            }
            VStack(alignment:.leading,spacing:5) {
                ForEach(desk.monitorTriggers) { trigger in
                    Button {
                        if let item = trigger.item {
                            desk.open(item.app,item)
                        }
                    } label: {
                        HStack(alignment:.top,spacing:7) {
                            Image(systemName:trigger.symbol)
                                .font(.system(size:12))
                                .foregroundStyle(trigger.urgent ? Color.orange : Color.lagoon)
                                .padding(.top,1)
                            VStack(alignment:.leading,spacing:2) {
                                HStack(spacing:6) {
                                    Text(trigger.label).font(.system(size:11,weight:.semibold))
                                    Spacer(minLength:4)
                                    Text(trigger.at,format:.dateTime.hour().minute())
                                        .font(.system(size:10)).monospacedDigit().foregroundStyle(.secondary)
                                }
                                Text(desk.privateView ? trigger.label : trigger.summary)
                                    .font(.system(size:11.5)).foregroundStyle(.secondary)
                                    .lineLimit(2).multilineTextAlignment(.leading)
                            }
                        }
                        .padding(.horizontal,8).padding(.vertical,6)
                        .frame(maxWidth:.infinity,alignment:.leading)
                        .background(Color.rule.opacity(0.45),in:RoundedRectangle(cornerRadius:8))
                    }
                    .buttonStyle(.plain)
                    .disabled(trigger.item == nil)
                    .help(trigger.item != nil ? "クリックして元のセッションを開く" : "全体の状況")
                    .sessionHighlight(in:desk,for:trigger.item?.id)
                }
            }
        }.padding(.vertical,6)
    }

    private func sendQuestion() {
        if desk.askMonitor(question) { draft = "" }
    }

    private var reportRefreshButton: some View {
        Button { Task { await desk.refreshMonitor() } } label: {
            if desk.monitorRefreshPhase == .collecting {
                Text("状況を取得中…")
            } else if desk.monitorRefreshPhase == .generating {
                Text("報告を作成中…")
            } else {
                Label("報告を更新",systemImage:"arrow.clockwise")
            }
        }.buttonStyle(.bordered).controlSize(.small)
        .disabled(desk.monitorRefreshPhase != nil || desk.syncControlsDisabled || desk.answering)
            .help("最新のセッション状況を取り直し、報告を更新")
    }

    private func eventRow(_ event: MonitorEvent) -> some View {
        Button { desk.open(event.item.app,event.item) } label: {
            HStack(alignment:.top,spacing:9) {
                Circle().fill(event.status?.tint ?? Color.secondary).frame(width:6,height:6).padding(.top,5)
                VStack(alignment:.leading,spacing:4) {
                    Text(event.label).font(.system(size:12,weight:.semibold))
                    if !desk.privateView { Text(event.item.title).font(.system(size:12)).lineLimit(1) }
                    Text(desk.privateView ? event.item.machine : event.item.origin).lineLimit(1)
                        .font(.system(size:11)).foregroundStyle(.secondary)
                }
                Spacer(minLength:5)
                Text(event.at,format:.dateTime.hour().minute().second())
                    .font(.system(size:11)).monospacedDigit().foregroundStyle(.secondary)
            }.padding(.vertical,9).contentShape(Rectangle())
        }.buttonStyle(.plain).help("セッションを開く")
            .sessionHighlight(in:desk,for:event.item.id)
    }
}
