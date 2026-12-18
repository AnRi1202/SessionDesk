import AppKit
import Combine
import SwiftUI

#if !PREVIEW
@main
struct SessionDesk: App {
    @NSApplicationDelegateAdaptor(DeskDelegate.self) private var delegate
    @StateObject private var desk = Desk(remoteEnabled: UserDefaults.standard.bool(forKey:"myDesktop"),
                                        loadCursorUsage:ExtraUsage.cursor,
                                        bodySearchAvailable:true,
                                        keepAwake:KeepAwake.system(),
                                        activityLogEnabled:true,
                                        autoReportsEnabled:true)
    @StateObject private var menuBarUsage = MenuBarUsage()
    @StateObject private var slack = SlackBridge()
    @Environment(\.openWindow) private var openWindow
    var body: some Scene {
        Window("Session Desk",id:"desk") {
            Board(desk:desk,menuBarUsage:menuBarUsage)
                .frame(minWidth:920,minHeight:630)
                .onAppear { [delegate, desk] in
                    delegate.restore = { [openWindow] in openWindow(id:"desk") }
                    delegate.installStatusItem(desk:desk,menuBarUsage:menuBarUsage) { [openWindow] in openWindow(id:$0) }
                    menuBarUsage.onAntigravityUsage = { [weak desk] in desk?.applyAntigravityUsage($0) }
                    desk.notify = { [weak delegate] in delegate?.notifyUsage($0) }
                    desk.requestsChanged = { [weak delegate] in delegate?.syncRequests($0) }
                    desk.activeSessionsChanged = { [weak delegate] in delegate?.syncActiveSessions($0) }
                    desk.localSessionsScanned = { sessions in
                        Task.detached(priority:.utility) { await TerminalTitleSync.shared.sync(sessions) }
                    }
                    desk.sessionAlertsChanged = { [weak delegate] in delegate?.notifySessions($0) }
                    desk.monitorTriggersChanged = { [weak delegate] in delegate?.notifyTriggers($0) }
                    desk.start()
                    delegate.attach(desk)
                    slack.attach(desk)
                }
                .onOpenURL { url in
                    guard let target = AntigravityDesktop.resumeTarget(url) else { return }
                    Task {
                        do { try await desk.openNotification(target) }
                        catch is CancellationError { }
                        catch { desk.problem = error.localizedDescription }
                    }
                }
                .alert("セッションを開けません",isPresented:Binding(get:{ desk.problem != nil },set:{ _ in desk.problem = nil })) {
                    Button("OK") { desk.problem = nil }
                } message: { Text(desk.problem ?? "") }
        }.defaultSize(width:1120,height:765).windowStyle(.hiddenTitleBar)
        .commands {
            CommandGroup(replacing:.newItem) {
                Button("会話リンクを追加") { desk.sheet = .addLink }.keyboardShortcut("n")
            }
        }

        Window("通知設定",id:"notifications") {
            NotificationSettings(desk:desk)
        }.windowResizability(.contentSize)
            .defaultLaunchBehavior(.suppressed)

        Window("Slack 連携",id:"slack") {
            SlackSettings(bridge:slack)
        }.windowResizability(.contentSize)
            .defaultLaunchBehavior(.suppressed)
    }
}

#endif

@MainActor
final class DeskStatusItem: NSObject, NSPopoverDelegate {
    private struct IconState: Equatable {
        let quotas: [Quota]
        let selected: Quota.ID?
        let names: [String:String]
        let agentCount: Int
        let waiting: Bool
        let minuteBucket: Int
    }

    private enum PopoverTarget: Equatable {
        case overview
        case service(MenuBarService)
    }

    private let item = NSStatusBar.system.statusItem(withLength:NSStatusItem.variableLength)
    private var popover: NSPopover?
    private weak var desk: Desk?
    private let openWindow: (String) -> Void
    private let menuBarUsage: MenuBarUsage
    private var changes: AnyCancellable?
    private var lastState: IconState?
    private var serviceItems: [MenuBarService:NSStatusItem] = [:]
    private var services: [MenuBarService] = []
    private var shownTarget: PopoverTarget?
    private var lastTransientClose: (target: PopoverTarget, at: TimeInterval)?
    private var toggling = false
    func button(for service: MenuBarService) -> NSStatusBarButton? { serviceItems[service]?.button }
    var shownService: MenuBarService? {
        if case .service(let service) = shownTarget { return service }
        return nil
    }
    var button: NSStatusBarButton? { item.button }

    init(desk: Desk, menuBarUsage: MenuBarUsage, openWindow: @escaping (String) -> Void) {
        self.desk = desk
        self.openWindow = openWindow
        self.menuBarUsage = menuBarUsage
        super.init()
        button?.target = self
        button?.imagePosition = .imageOnly
        button?.action = #selector(togglePopover)
        updateImage(desk)
        // @Published 通知のあとで、更新済みの使用量と選択をまとめて読み取る。
        changes = desk.objectWillChange.merge(with:menuBarUsage.objectWillChange)
            .debounce(for:.milliseconds(16),scheduler:DispatchQueue.main).sink { [weak self, weak desk] in
            if let desk { self?.updateImage(desk) }
        }
    }

    private func updateImage(_ desk: Desk) {
        menuBarUsage.refresh()
        let summary = menuBarUsage.summary(desk.usageSummary)
        let agents = desk.menuAgents
        let now = Date().timeIntervalSince1970
        let state = IconState(quotas:summary,selected:desk.selectedUsageAccountID,names:desk.usageNames,
                              agentCount:agents.count,waiting:agents.contains { $0.status == .waiting },
                              minuteBucket:Int(now / 60))
        guard state != lastState else { return }
        lastState = state
        let icon = menuIcon(summary,selected:state.selected,names:state.names,agents:agents,now:now)
        let visible = icon.targets.map(\.service)
        if visible != services {
            closePopover()
            for previous in serviceItems.values { NSStatusBar.system.removeStatusItem(previous) }
            serviceItems.removeAll()
            services = visible
            // macOS inserts new items at the left edge of the menu bar.
            for service in visible.reversed() {
                let entry = NSStatusBar.system.statusItem(withLength:NSStatusItem.variableLength)
                serviceItems[service] = entry
                guard let button = entry.button else { continue }
                button.target = self
                button.action = #selector(togglePopover)
                button.imagePosition = .imageOnly
            }
        }

        func strip(from start: CGFloat, to end: CGFloat, service: MenuBarService? = nil) -> NSImage {
            let size = NSSize(width:end-start,height:icon.image.size.height)
            let image = NSImage(size:size,flipped:false) { _ in
                icon.image.draw(at:NSPoint(x:-start,y:0),from:.zero,operation:.sourceOver,fraction:1)
                return true
            }
            image.isTemplate = service == nil
            image.cacheMode = .never
            return image
        }
        let heading = strip(from:0,to:icon.targets.first?.horizontalRange.lowerBound ?? icon.image.size.width)
        heading.accessibilityDescription = icon.image.accessibilityDescription
        button?.image = heading
        button?.setAccessibilityLabel("Session Desk")
        button?.toolTip = icon.image.accessibilityDescription
        for target in icon.targets {
            guard let entry = serviceItems[target.service], let button = entry.button else { continue }
            let range = target.horizontalRange
            let width = range.upperBound - range.lowerBound
            button.image = strip(from:range.lowerBound,to:range.upperBound,service:target.service)
            entry.length = width + 2
            button.imageScaling = .scaleNone
            button.setAccessibilityLabel(target.service.rawValue)
            button.toolTip = icon.image.accessibilityDescription?.components(separatedBy:"\n")
                .first { $0.hasPrefix(target.service.rawValue) }
        }
    }

    private func closePopover() {
        guard let current = popover else { return }
        popover = nil
        shownTarget = nil
        current.delegate = nil
        current.animates = false
        current.close()
        current.contentViewController = nil
    }

    @objc private func togglePopover(_ sender: NSStatusBarButton) {
        guard let desk, !toggling else { return }
        toggling = true
        defer { toggling = false }
        let service = services.first { button(for:$0) === sender }
        let target: PopoverTarget = service.map(PopoverTarget.service) ?? .overview
        if popover != nil {
            let same = shownTarget == target
            closePopover()
            if same { return }
        } else if let closed = lastTransientClose,
                  closed.target == target,
                  Date().timeIntervalSinceReferenceDate - closed.at < 0.25 {
            lastTransientClose = nil
            return
        }
        guard sender.window != nil else { return }
        lastTransientClose = nil
        // 既存の NSPopover を使い回すと、setContentViewController 経由で _NSPopoverWindow.setFrame が再帰することがあるため毎回新しく作る。
        let next = NSPopover()
        next.behavior = .transient
        next.animates = false
        next.delegate = self
        let controller = NSHostingController(
            rootView:DeskMenu(desk:desk,menuBarUsage:menuBarUsage,service:service,openWindow:{ [weak self] id in
                self?.closePopover()
                self?.openWindow(id)
            },onContentHeight:{ [weak next] height in
                let targetHeight = min(max(120,ceil(height)),760)
                DispatchQueue.main.async { [weak next] in
                    guard let next, next.isShown else { return }
                    if abs(next.contentSize.height - targetHeight) >= 2 {
                        next.contentSize = NSSize(width:DeskMenu.width,height:targetHeight)
                    }
                }
            }))
        controller.sizingOptions = []
        let initialHeight = controller.sizeThatFits(in:CGSize(width:DeskMenu.width,height:760)).height
        next.contentSize = NSSize(width:DeskMenu.width,height:min(max(120,ceil(initialHeight)),760))
        next.contentViewController = controller
        popover = next
        shownTarget = target
        next.show(relativeTo:sender.bounds,of:sender,preferredEdge:.minY)
    }

    func popoverDidClose(_ notification: Notification) {
        guard let closed = notification.object as? NSPopover else { return }
        closed.delegate = nil
        closed.contentViewController = nil
        if popover === closed {
            if let target = shownTarget {
                lastTransientClose = (target,Date().timeIntervalSinceReferenceDate)
            }
            popover = nil
            shownTarget = nil
        }
    }
}

struct DeskMenu: View {
    static let width: CGFloat = 560
    @ObservedObject var desk: Desk
    @ObservedObject var menuBarUsage: MenuBarUsage
    var service: MenuBarService? = nil
    var openWindow: (String) -> Void = { _ in }
    var onContentHeight: ((CGFloat) -> Void)? = nil

    var visibleServices: Set<MenuBarService> {
        if let service { return menuBarUsage.visible.intersection([service]) }
        return menuBarUsage.visible
    }

    var body: some View {
        VStack(alignment:.leading,spacing:12) {
            HStack {
                Text(service.map { $0.rawValue + " の使用量" } ?? "アカウントの使用量")
                    .font(.title3.weight(.semibold)).accessibilityAddTraits(.isHeader)
                Spacer()
                ToolButton(symbol:"arrow.clockwise",tip:"今すぐ更新") {
                    menuBarUsage.refresh(force:true)
                    Task { await desk.refresh() }
                }
                    .disabled(desk.syncControlsDisabled)
            }
            content
            Divider()
            HStack {
                Button("Session Desk を開く") { showWindow("desk") }
                    .buttonStyle(.borderedProminent)
                Spacer()
                #if PREVIEW
                Image(systemName:"ellipsis.circle").font(.system(size:16)).foregroundStyle(.secondary)
                #else
                Menu {
                    MenuBarServiceSettings(usage:menuBarUsage)
                    Button("同期をリセット") { Task { await desk.resetSync() } }
                        .disabled(desk.syncControlsDisabled)
                    Button("通知設定…") { showWindow("notifications") }
                    Button("Slack 連携…") { showWindow("slack") }
                    Button("Session Desk を終了") { NSApp.terminate(nil) }
                } label: {
                    Image(systemName:"ellipsis.circle").font(.system(size:16))
                }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                .accessibilityLabel("設定とその他の操作").help("設定とその他の操作")
                #endif
            }
        }.padding(18).frame(width:Self.width)
            .fixedSize(horizontal:false,vertical:true)
            .onGeometryChange(for:CGFloat.self) { ceil($0.size.height) } action: { height in
                onContentHeight?(height)
            }
    }

    private var content: some View {
        VStack(alignment:.leading,spacing:14) {
            let services = visibleServices
            if !services.isDisjoint(with:[.codex,.claude]) {
                UsagePanel(desk:desk,now:Date(),services:services,maxCardsHeight:service == nil ? 420 : 540)
            }
            if services.contains(.antigravity) {
                if service == .antigravity {
                    AntigravityUsageDetails(groups:menuBarUsage.antigravity)
                } else {
                    DisclosureGroup {
                        AntigravityUsageDetails(groups:menuBarUsage.antigravity)
                    } label: {
                        Text("Antigravity").font(.subheadline.weight(.semibold))
                    }
                }
            }
            if services.contains(.cursor) {
                CursorUsageDetails(quota:desk.cursorUsage)
            }
            if service == nil && !desk.menuAgents.isEmpty {
                Divider()
                Text("稼働中のセッション").font(.headline).accessibilityAddTraits(.isHeader)
                #if PREVIEW
                agentRows
                #else
                ViewThatFits(in:.vertical) {
                    agentRows.fixedSize(horizontal:false,vertical:true)
                    ScrollView { agentRows.padding(.trailing,4) }.frame(height:140)
                }.frame(maxHeight:140)
                #endif
            }
            if service == nil && !desk.sleepPreventionState.shortLabel.isEmpty {
                HStack(spacing:6) {
                    Image(systemName:desk.sleepPreventionState.isPreventingSleep ? "cup.and.saucer.fill" : "battery.50percent")
                    Text(desk.sleepPreventionState.shortLabel)
                }
                .font(.caption)
                .foregroundStyle(desk.sleepPreventionState.isPreventingSleep ? Color.lagoon : .secondary)
            }
        }
    }

    private var agentRows: some View {
        VStack(spacing:6) {
            ForEach(desk.menuAgents) { item in
                Button { desk.open(item.app,item) } label: {
                    HStack {
                        StatusLabel(item:item)
                        Text(item.origin).foregroundStyle(.secondary)
                        Text(item.title).lineLimit(1).frame(maxWidth:.infinity,alignment:.leading)
                    }.padding(.vertical,4).contentShape(Rectangle())
                }.buttonStyle(.plain)
                    .sessionHighlight(in:desk,for:item.id)
            }
        }
    }

    private func showWindow(_ id: String) {
        openWindow(id)
        NSApp.activate()
    }
}

struct SessionBrowser: View {
    @ObservedObject var desk: Desk
    @ViewState private var bodyScope = false
    @FocusState private var searching: Bool
    @ViewState private var pageSize = 80
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var filtered: [Session] {
        let terms = desk.query.split(whereSeparator:{ $0.isWhitespace }).map(String.init)
        return desk.scoped.filter { s in
            guard desk.matches(s,filter:desk.filter) else { return false }
            if terms.isEmpty { return true }
            let searchable = s.searchable
            return terms.allSatisfy { searchable.localizedCaseInsensitiveContains($0) }
        }
    }

    func groups(_ items: [Session]) -> [SectionRows] {
        let cal = Calendar.current
        let now = Date()
        if desk.filter.showsAgents {
            return AgentSection.allCases.compactMap { section in
                let rows = items.filter { AgentSection($0,at:now,unreadHours:desk.unreadHours) == section }
                return rows.isEmpty ? nil : SectionRows(id:section.rawValue,items:rows)
            }
        }
        var sections = [SectionRows]()
        for item in items.prefix(pageSize) {
            let title: String
            if cal.isDate(item.updated,inSameDayAs:now) { title = "今日" }
            else if let yesterday = cal.date(byAdding:.day,value:-1,to:now),
                    cal.isDate(item.updated,inSameDayAs:yesterday) { title = "昨日" }
            else if now.timeIntervalSince(item.updated) < 7*86400 { title = "過去7日間" }
            else { title = "それ以前" }
            if let index = sections.firstIndex(where:{ $0.id == title }) {
                sections[index].items.append(item)
            } else { sections.append(SectionRows(id:title,items:[item])) }
        }
        return sections
    }

    var body: some View {
        VStack(alignment:.leading,spacing:0) {
            header.padding(.horizontal,24).padding(.vertical,18)
            if !bodyScope && desk.filter.showsAgents {
                agentFilters.padding(.horizontal,24).padding(.bottom,10)
            }
            if !bodyScope && desk.filter == .app(.grok), desk.machine != "myDesktop" {
                grokMonitoring.padding(.horizontal,24).padding(.bottom,8)
            }
            Divider()
            if bodyScope { BodySearchResults(desk:desk) } else {
                let items = filtered
                let entries = SessionListEntry.flatten(groups(items))
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment:.leading,spacing:0) {
                            rows(entries,total:items.count)
                        }.padding(.horizontal,16).padding(.bottom,16)
                            .animation(reduceMotion ? nil : .easeInOut(duration:0.22),value:entries.map(\.id))
                    }.onChange(of:desk.filter) { pageSize = 80; proxy.scrollTo("top",anchor:.top) }
                        .onChange(of:desk.machine) { pageSize = 80; proxy.scrollTo("top",anchor:.top) }
                        .onChange(of:desk.query) { pageSize = 80; proxy.scrollTo("top",anchor:.top) }
                }
            }
        }.frame(width:840,height:570)
            .background(Color.paper)
            .onAppear { searching = true }
            .handoffSheet(desk:desk)
    }

    @ViewBuilder func rows(_ entries:[SessionListEntry], total: Int) -> some View {
        Color.clear.frame(height:1).id("top")
        if desk.updated == nil {
            ProgressView("セッションを読み込んでいます").frame(maxWidth:.infinity).padding(.top,100)
        } else if entries.isEmpty { empty }
        else {
            ForEach(entries) { entry in
                Group {
                    switch entry {
                    case .header(let group):
                        Text(desk.filter.showsAgents ? "\(group.id)  \(group.items.count)件" : group.id)
                            .font(.system(size:13,weight:.semibold)).foregroundStyle(.secondary)
                            .accessibilityAddTraits(.isHeader).padding(.leading,11).padding(.top,14).padding(.bottom,5)
                    case .row(let item):
                        VStack(spacing:0) {
                            SessionRow(desk:desk,item:item)
                            Rectangle().fill(Color.rule).frame(height:1).padding(.leading,60).padding(.trailing,10)
                        }
                    case .spacer:
                        EmptyView()
                    }
                }
            }
            if !desk.filter.showsAgents && total > pageSize {
                Button("さらに表示（残り\(total-pageSize)件）") { pageSize += 100 }
                    .buttonStyle(.plain).foregroundStyle(Color.lagoon).frame(maxWidth:.infinity).padding(24)
            }
        }
    }

    var header: some View {
        HStack(spacing:10) {
            Menu(bodyScope ? "本文" : desk.filter.showsAgents ? Filter.agents.name : desk.filter.name) {
                ForEach([Filter.all,.agents,.attention,.pinned,.links],id:\.self) { filter in
                    Button(filter.name) { bodyScope = false; desk.select(filter) }
                }
                Button("本文") { bodyScope = true }
            }.fixedSize().accessibilityLabel("表示するセッション")
            if !bodyScope, case .app(let app) = desk.filter, desk.machine != "myDesktop" {
                Button { desk.open(app) } label: { Image(systemName:"arrow.up.right.square") }
                    .buttonStyle(.plain).foregroundStyle(.secondary).help("アプリを開く")
            }
            Spacer()
            if desk.remoteEnabled && !bodyScope {
                Picker("端末",selection:$desk.machine) {
                    ForEach(["両方","Mac","myDesktop"],id:\.self) { Text($0).tag($0) }
                }.labelsHidden().fixedSize()
            }
            HStack(spacing:7) {
                Image(systemName:"magnifyingglass").foregroundStyle(.secondary)
                TextField(bodyScope ? "会話の本文を検索" : desk.filter.showsAgents ? "エージェントを検索" : "セッションを検索",text:$desk.query)
                    .textFieldStyle(.plain).focused($searching)
                    .onExitCommand { desk.query = ""; searching = false }
                if desk.query.isEmpty {
                    Text("⌘F").font(.caption).foregroundStyle(.tertiary)
                } else {
                    Button { desk.query = "" } label: { Image(systemName:"xmark.circle.fill") }.buttonStyle(.plain)
                }
            }.padding(.horizontal,11).frame(width:220,height:33)
                .background(Color.primary.opacity(0.045),in:RoundedRectangle(cornerRadius:10))
                .overlay(RoundedRectangle(cornerRadius:10).stroke(searching ? Color.lagoon : Color.rule,lineWidth:1))
            ToolButton(symbol:"xmark",tip:"閉じる") { dismiss() }
                .keyboardShortcut(.cancelAction)
        }
    }

    var agentFilters: some View {
        HStack(spacing:6) {
            serviceButton(.agents,"全サービス")
            ForEach(Provider.allCases.filter { $0 != .chat },id:\.self) { provider in
                serviceButton(.app(provider),provider.rawValue)
            }
            Spacer(minLength:6)
        }
    }

    func serviceButton(_ filter: Filter, _ title: String) -> some View {
        let selected = desk.filter == filter
        return Button { desk.select(filter) } label: {
            Text(title).font(.system(size:12,weight:selected ? .semibold : .regular)).lineLimit(1)
                .padding(.horizontal,10).frame(height:28)
                .foregroundStyle(selected ? Color.lagoon : .secondary)
                .background(selected ? Color.lagoon.opacity(0.11) : Color.primary.opacity(0.05),in:Capsule())
        }.buttonStyle(.plain).accessibilityAddTraits(selected ? .isSelected : [])
    }

    @ViewBuilder var grokMonitoring: some View {
        switch desk.snapshot.grokAccess {
        case .permissionRequired:
            HStack {
                Text("実行中の Bot を表示するにはアクセシビリティの許可が必要です。")
                Button("許可を設定") { GrokSidebar.requestPermission() }
            }.font(.callout).foregroundStyle(.secondary)
        case .closed:
            Text("実行状況を取得するには Grok Bot のウィンドウを開いてください。")
                .font(.callout).foregroundStyle(.secondary)
        case .unavailable:
            Text("実行状況を取得するには Grok Bot のサイドバーに Bot を表示してください。")
                .font(.callout).foregroundStyle(.secondary)
        default:
            EmptyView()
        }
    }

    var empty: some View {
        VStack(spacing:14) {
            if !desk.query.isEmpty {
                Image(systemName:"magnifyingglass").font(.largeTitle)
                Text("一致するセッションがありません")
                Button("検索をクリア") { desk.query = "" }
            } else if desk.machine == "myDesktop" && (desk.remoteTime == nil || desk.filter.showsAgents && desk.remoteProblem == "未接続") {
                Text(desk.remoteProblem ?? "myDesktop に接続中…")
            } else if case .app(let app) = desk.filter, desk.machine != "myDesktop" {
                AppIcon(app:app,size:54)
                Text(desk.snapshot.issues[app] ?? "対応が必要なエージェントはありません")
                Button(app == .gravity && Launcher.application(.gravity) == nil ? "WezTerm で Antigravity を起動" : "\(app.rawValue) を開く") { desk.open(app) }
            } else {
                Image(systemName:desk.filter == .pinned ? "pin" : "tray").font(.largeTitle)
                if desk.filter.showsAgents {
                    Text("操作待ち・実行中・直近の要確認はありません")
                    Button("セッション履歴を開く") { desk.select(.all) }
                } else {
                    Text(desk.filter == .pinned ? "一覧のピンを押すと、ここに表示されます" : "該当するセッションはありません")
                }
            }
        }.foregroundStyle(.secondary).frame(maxWidth:.infinity).padding(.top,100)
    }
}

struct AddLink: View {
    @ObservedObject var desk: Desk
    @Environment(\.dismiss) var dismiss
    @ViewState private var title = ""
    @ViewState private var link = ""
    var bookmark: Bookmark? { Bookmark(title:title,link:link) }
    var body: some View {
        VStack(alignment:.leading,spacing:15) {
            Text("会話リンクを追加").font(.title2.bold())
            Text("Claude Chat または ChatGPT の会話を登録します。リンク先の内容は自動取得しません。")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
            TextField("タイトル",text:$title)
            TextField("https://claude.ai/chat/… または https://chatgpt.com/c/…",text:$link)
            if !link.isEmpty && !title.isEmpty && bookmark == nil {
                Text("会話ページのURLを確認してください。共有リンクには対応していません。").font(.caption).foregroundStyle(.orange)
            }
            HStack {
                Spacer()
                Button("キャンセル") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("追加") { if let bookmark { desk.add(bookmark); dismiss() } }
                    .disabled(bookmark == nil).keyboardShortcut(.defaultAction)
            }
        }.padding(25).frame(width:450).textFieldStyle(.roundedBorder)
    }
}

struct UnreadSettings: View {
    @ObservedObject var desk: Desk
    @Environment(\.dismiss) private var dismiss
    @ViewState private var hours = ""

    private var validHours: Int? {
        guard let value = Int(hours), Desk.unreadHoursRange.contains(value) else { return nil }
        return value
    }

    var body: some View {
        VStack(alignment:.leading,spacing:14) {
            Text("最近の結果の表示期間").font(.title2.bold())
            Text("応答の完了や最終更新から、指定した時間が経つと「最近の結果」から外れます。")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
            HStack {
                TextField("表示期間",text:$hours).labelsHidden().frame(width:65)
                    .accessibilityLabel("最近の結果の表示期間（時間）")
                Text("時間（1〜168）").foregroundStyle(.secondary)
            }
            HStack {
                Spacer()
                Button("キャンセル") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("保存") {
                    if let validHours { desk.setUnreadHours(validHours); dismiss() }
                }.disabled(validHours == nil).keyboardShortcut(.defaultAction)
            }
        }.padding(25).frame(width:390).textFieldStyle(.roundedBorder)
            .onAppear { hours = String(desk.unreadHours) }
    }
}
