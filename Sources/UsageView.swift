import SwiftUI
import AppKit

func usageColor(_ used: Double?) -> Color {
    guard let used else { return .secondary }
    return used >= 90 ? Color(red:0.75,green:0.22,blue:0.17) : used >= 70 ? .orange : .lagoon
}

private func paceColor(_ direction: Pace.Direction?) -> Color {
    switch direction {
    case .faster: .orange
    case .slower: .lagoon
    default: .secondary
    }
}

struct UsageSummary: View {
    @ObservedObject var desk: Desk
    @ObservedObject var menuBarUsage: MenuBarUsage
    @ViewState private var shownService: MenuBarService?

    private var quotas: [Quota] { desk.usageSummary + [menuBarUsage.antigravitySummary] }
    private var names: [String:String] { desk.usageNames }

    var body: some View {
        let now = Date().timeIntervalSince1970
        let codex = recommendation(for:"Codex",now:now)
        let claude = recommendation(for:"Claude",now:now)
        let overall = Usage.recommendedOverall(codex:codex,claude:claude,
                                               external:(menuBarUsage.antigravity ?? []) + quotas.filter { $0.name == "Cursor" },now:now)
        return HStack(spacing:7) {
            VStack(alignment:.leading,spacing:5) {
                recommendationRow("全体の推奨",quota:overall,includeService:true)
                    .accessibilityIdentifier("overall-usage-recommendation")
                recommendationRow("Codex の推奨",quota:codex)
                    .accessibilityIdentifier("codex-usage-recommendation")
            }
            .frame(minWidth:144,maxWidth:218,alignment:.leading)
            ForEach(MenuBarService.allCases,id:\.self) { service in
                Divider().frame(height:68)
                serviceButton(service,best:service == .claude ? claude : nil)
            }
        }.padding(.horizontal,9).padding(.vertical,7)
            .background(Color.rule,in:RoundedRectangle(cornerRadius:7))
            .task {
                while !Task.isCancelled {
                    menuBarUsage.refresh(dashboard:true)
                    try? await Task.sleep(for:.seconds(300))
                }
            }
    }

    private func recommendationRow(_ title: String, quota: Quota?, includeService: Bool = false) -> some View {
        let label = quota.map {
            includeService ? Usage.recommendationName($0,names:names) : Usage.accountName($0,names:names)
        }
        return VStack(alignment:.leading,spacing:1) {
            HStack(spacing:5) {
                Text(title).fontWeight(.semibold).fixedSize()
                if let peak = quota?.peak {
                    Text("残" + Usage.percent(100-peak)).monospacedDigit().fixedSize()
                }
            }
            if let label {
                Text(label).truncationMode(.middle)
            } else {
                Text("候補なし").foregroundStyle(.secondary)
            }
        }.font(.system(size:11)).lineLimit(1).foregroundStyle(quota == nil ? Color.secondary : Color.lagoon)
            .help([label,"最も厳しい枠の残り割合を比較します"].compactMap { $0 }.joined(separator:"\n"))
            .accessibilityElement(children:.combine)
    }

    private func recommendation(for name: String, now: Double) -> Quota? {
        Usage.recommended(desk.usage,service:name,current:quotas.first { $0.name == name }?.id,now:now)
    }

    private func serviceButton(_ service: MenuBarService, best: Quota?) -> some View {
        let name = service.rawValue
        let presented = Binding(get:{ shownService == service },set:{ visible in
            if !visible && shownService == service { shownService = nil }
        })
        return Button { shownService = shownService == service ? nil : service } label: {
            column(name,best:best)
                .lineLimit(1)
                .frame(minWidth:88,maxWidth:service == .codex || service == .claude ? 306 : 200,alignment:.topLeading)
                .frame(height:72,alignment:.topLeading)
                .contentShape(Rectangle())
        }.buttonStyle(.plain)
            .accessibilityIdentifier("dashboard-usage-" + name.lowercased())
            .accessibilityHint(name + " の使用量を開く")
            .help(name + " の使用量を開く")
            .popover(isPresented:presented) {
                VStack(alignment:.leading,spacing:12) {
                    Text(name + " の使用量").font(.title3.weight(.semibold)).accessibilityAddTraits(.isHeader)
                    switch service {
                    case .codex, .claude:
                        UsagePanel(desk:desk,now:Date(),services:[service])
                    case .antigravity:
                        AntigravityUsageDetails(groups:menuBarUsage.antigravity)
                    case .cursor:
                        if desk.cursorUsage == nil {
                            Text("使用量を取得中…").foregroundStyle(.secondary)
                        }
                        CursorUsageDetails(quota:desk.cursorUsage)
                    }
                }.padding(18).frame(width:560,alignment:.leading)
            }
    }

    private func column(_ name: String, best: Quota?) -> some View {
        let local = name == "Codex" || name == "Claude"
        let q = quotas.first { $0.name == name }
        let meters = q.map(Usage.compactMeters) ?? []
        let note = q?.note ?? ""
        return VStack(alignment:.leading,spacing:4) {
            HStack(spacing:5) {
                Text(name).font(.system(size:12,weight:.semibold)).fixedSize()
                Image(systemName:"chevron.down").font(.system(size:8,weight:.semibold))
                    .foregroundStyle(.secondary).accessibilityHidden(true)
                if let q, !q.account.isEmpty || !q.label.isEmpty {
                    let label = Usage.accountName(q,names:names)
                    Text(label).foregroundStyle(.secondary).truncationMode(.middle).help(label)
                }
            }
            if q?.note.hasPrefix("上限到達") == true {
                Text("上限到達").foregroundStyle(usageColor(100))
            } else if meters.isEmpty {
                Text(note.isEmpty ? (local ? "記録なし" : "取得中…") : note).foregroundStyle(.secondary)
            } else {
                // 枠が 2 つあるときは 5h を上、週を下に並べる
                ViewThatFits(in:.horizontal) {
                    VStack(alignment:.leading,spacing:3) { ForEach(meters) { meter($0,showReset:true) } }.fixedSize()
                    VStack(alignment:.leading,spacing:3) { ForEach(meters) { meter($0,showReset:false) } }.fixedSize()
                    VStack(alignment:.leading,spacing:3) {
                        ForEach(meters) { m in
                            HStack(spacing:3) {
                                Text(m.name == "5時間" ? "5h" : m.name)
                                bar(m.used,expected:Usage.pace(m)?.expected).frame(width:18,height:5)
                                Text(Usage.percent(m.used)).foregroundStyle(usageColor(m.used))
                            }
                        }
                    }.fixedSize()
                    VStack(alignment:.leading,spacing:3) {
                        ForEach(meters) { m in
                            Text((m.name == "5時間" ? "5h" : m.name) + " " + Usage.percent(m.used))
                                .foregroundStyle(usageColor(m.used)).truncationMode(.middle)
                        }
                    }.font(.system(size:11))
                }
            }
            if let best, let peak = best.peak {
                let label = Usage.accountName(best,names:names)
                HStack(spacing:4) {
                    Text(best.id == q?.id ? "継続" : "推奨").fontWeight(.semibold).fixedSize()
                    ViewThatFits(in:.horizontal) {
                        HStack(spacing:4) {
                            Text(label).truncationMode(.middle).frame(minWidth:52,maxWidth:110,alignment:.leading)
                            Text("残" + Usage.percent(100-peak)).fixedSize()
                        }
                        Text(label).truncationMode(.middle)
                    }
                }.foregroundStyle(Color.lagoon)
                    .help(label + " · 24時間以内の記録で最も少ない残り枠を比較")
            } else if name == "Claude" {
                Text("推奨候補なし").foregroundStyle(.secondary)
            } else if !local, let m = meters.first {
                Text("残り " + Usage.percent(name == "Cursor" ? m.remaining : q?.peak.map { 100-$0 })).foregroundStyle(.secondary)
            } else if name == "Antigravity" {
                Text("モデル別の上限").foregroundStyle(.secondary)
            }
        }.font(.system(size:11))
    }

    private func meter(_ m: Meter, showReset: Bool) -> some View {
        let now = Date().timeIntervalSince1970
        let pace = Usage.pace(m,now:now)
        let paceText = Usage.paceText(m,now:now)
        let left = Usage.shortLeft(m,now:now)
        return HStack(spacing:4) {
            Text(m.name == "5時間" ? "5h" : m.name).foregroundStyle(.secondary)
            bar(m.used,expected:pace?.expected).frame(width:28,height:6)
            Text(Usage.percent(m.used)).fontWeight(.semibold).monospacedDigit()
                .foregroundStyle(usageColor(m.used))
                .frame(minWidth:30,alignment:.trailing)
            if let pace {
                Text(pace.direction.symbol).font(.system(size:11,weight:.bold))
                    .foregroundStyle(paceColor(pace.direction))
            }
            if showReset, m.used != nil, !left.isEmpty {
                Text(left).font(.system(size:10)).foregroundStyle(.secondary).monospacedDigit()
            }
        }
        .help([m.name + "枠 " + Usage.percent(m.used) + " 使用",
               Usage.resetText(m,now:now),paceText].filter { !$0.isEmpty }.joined(separator:"\n"))
        .accessibilityElement(children:.ignore)
        .accessibilityLabel([m.name + "枠",Usage.percent(m.used),
                             left.isEmpty ? "" : "リセットまで " + left,paceText]
                            .filter { !$0.isEmpty }.joined(separator:"、"))
    }
}

struct AntigravityUsageDetails: View {
    let groups: [Quota]?

    private var groupCards: some View {
        VStack(alignment:.leading,spacing:12) {
            ForEach(groups ?? []) { group in
                VStack(alignment:.leading,spacing:10) {
                    Text(group.label).font(.system(size:14,weight:.semibold))
                    UsageAccountMeters(quota:group,now:Date())
                }
                .padding(14)
                .frame(maxWidth:.infinity,alignment:.leading)
                .background(Color.primary.opacity(0.045),in:RoundedRectangle(cornerRadius:10))
            }
        }
        .frame(maxWidth:.infinity,alignment:.leading)
    }

    var body: some View {
        if let groups, !groups.isEmpty {
            #if PREVIEW
            groupCards
            #else
            ViewThatFits(in:.vertical) {
                groupCards.fixedSize(horizontal:false,vertical:true)
                ScrollView { groupCards.padding(.trailing,4) }.frame(height:520)
            }.frame(maxHeight:520)
            #endif
        } else {
            Text(groups == nil ? "使用量を取得中…" : "使用量を取得できません")
                .font(.caption).foregroundStyle(.secondary)
        }
    }
}

struct CursorUsageDetails: View {
    let quota: Quota?

    var body: some View {
        VStack(alignment:.leading,spacing:5) {
            if let meter = quota?.meters.first {
                Text("Cursor · " + meter.name + " " + Usage.percent(meter.used))
                    .foregroundStyle(usageColor(meter.used))
            } else if let note = quota?.note {
                Text("Cursor · " + note).foregroundStyle(.secondary)
            }
            Link(destination:MenuBarUsage.cursorUsageURL) {
                Label("Cursor の使用量を開く",systemImage:"arrow.up.right.square")
            }
        }
    }
}

struct UsagePanel: View {
    @ObservedObject var desk: Desk
    let now: Date
    let services: Set<MenuBarService>
    var maxCardsHeight: CGFloat = 540
    @ViewState private var launchError: String?
    @ViewState private var renaming: Quota?
    @ViewState private var draft = ""
    @ViewState private var detailID: Quota.ID?
    private var quotas: [Quota] {
        desk.usage.filter { quota in services.contains { $0.rawValue == quota.name } }
    }
    private var names: [String:String] { desk.usageNames }
    private var selectedAccount: Quota.ID? { quotas.first { $0.id == desk.selectedUsageAccountID }?.id }

    var body: some View {
        if quotas.isEmpty {
            Text(desk.updated == nil ? "使用量を取得中…" : "使用量の記録がありません").foregroundStyle(.secondary)
        } else {
            accountUsage
        }
    }

    private var accountUsage: some View {
        VStack(alignment:.leading,spacing:9) {
            accountSelection
            if let launchError {
                Text(launchError).font(.caption).foregroundStyle(.red)
            }
            Text("縦線は均等に使う場合の目安  ·  ↑ 速い  = 標準  ↓ 余裕")
                .font(.caption).foregroundStyle(.secondary)
            #if PREVIEW
            cards
            #else
            ViewThatFits(in:.vertical) {
                cards.fixedSize(horizontal:false,vertical:true)
                ScrollView { cards.padding(.trailing,4) }.frame(height:maxCardsHeight)
            }.frame(maxHeight:maxCardsHeight)
            #endif
        }
        .frame(maxWidth:.infinity,alignment:.leading)
        .alert("アカウント名",isPresented:Binding(get:{ renaming != nil },set:{ if !$0 { renaming = nil } })) {
            TextField("名前",text:$draft)
            Button("保存") {
                if let q = renaming { desk.renameUsageAccount(q,draft) }
                renaming = nil
            }.keyboardShortcut(.defaultAction)
            Button("キャンセル",role:.cancel) { renaming = nil }
        } message: { Text("Session Desk の中だけで使う表示名です。空にすると既定の名前に戻ります。") }
    }

    private var accountSelection: some View {
        LazyVGrid(columns:[GridItem(.adaptive(minimum:112,maximum:140),spacing:8)],alignment:.leading,spacing:8) {
            accountButton(nil)
            ForEach(quotas) { quota in accountButton(quota) }
        }
        .fixedSize(horizontal:false,vertical:true)
        .accessibilityElement(children:.contain)
        .accessibilityLabel("アカウント")
        .accessibilityIdentifier("usage-account-picker")
    }

    private func accountButton(_ quota: Quota?) -> some View {
        let selected = selectedAccount == quota?.id
        let title = quota.map(accountButtonTitle) ?? "すべて"
        let fullTitle = quota.map(accountChoice) ?? "すべてのアカウント"
        return Button { desk.selectedUsageAccountID = quota?.id } label: {
            VStack(spacing:3) {
                if let quota, let provider = Provider(rawValue:quota.name) {
                    AppIcon(app:provider,size:22)
                } else {
                    Image(systemName:quota == nil ? "person.2.fill" : "person.crop.circle")
                        .font(.system(size:14,weight:.medium)).frame(width:22,height:22)
                }
                Text(title).font(.caption).lineLimit(1)
            }
            .foregroundStyle(selected ? Color.lagoon : Color.primary)
            .padding(.horizontal,8).frame(maxWidth:.infinity).frame(height:49)
            .background(selected ? Color.lagoon.opacity(0.11) : Color.rule,in:RoundedRectangle(cornerRadius:7))
            .overlay(alignment:.topTrailing) {
                if selected {
                    Image(systemName:"checkmark").font(.system(size:8,weight:.bold))
                        .foregroundStyle(Color.lagoon).padding(5).accessibilityHidden(true)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(fullTitle)
        .accessibilityLabel(fullTitle)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func accountButtonTitle(_ quota: Quota) -> String {
        let name = Usage.accountName(quota,names:names)
        let workspace = quota.workspace.trimmingCharacters(in:.whitespacesAndNewlines)
        guard names[quota.id] == nil, !workspace.isEmpty else { return name }
        let sharedWorkspace = quotas.contains {
            $0.id != quota.id && $0.name == quota.name &&
                $0.workspace.trimmingCharacters(in:.whitespacesAndNewlines) == workspace
        }
        return sharedWorkspace ? name : workspace
    }

    private var cards: some View {
        let visible = quotas.filter { selectedAccount == nil || $0.id == selectedAccount }
        let showServiceHeader = services.count > 1
        return VStack(alignment:.leading,spacing:14) {
            ForEach(["Codex","Claude"],id:\.self) { service in
                let items = visible.filter { $0.name == service }
                if !items.isEmpty {
                    VStack(alignment:.leading,spacing:10) {
                        if showServiceHeader {
                            Text(service).font(.system(size:15,weight:.semibold))
                                .accessibilityAddTraits(.isHeader)
                        }
                        ForEach(items) { q in account(q) }
                    }
                }
            }
            if services.contains(.codex), !desk.runningCodexInstances.isEmpty {
                codexInstancesCard
            }
        }.frame(maxWidth:.infinity,alignment:.leading)
    }

    private var codexInstancesCard: some View {
        let activeAccounts = desk.activeCodexAccountIDs
        let idleCount = desk.idleCodexInstances.count
        return VStack(alignment:.leading,spacing:7) {
            HStack {
                Text("起動中の別アカウント ChatGPT（\(desk.runningCodexInstances.count)）")
                    .font(.system(size:12,weight:.semibold)).foregroundStyle(.secondary)
                Spacer()
                if idleCount > 0 {
                    Button("未使用を終了（\(idleCount)）") {
                        desk.terminateIdleCodexInstances()
                    }
                    .controlSize(.small)
                }
            }
            ForEach(desk.runningCodexInstances) { instance in
                let active = activeAccounts.contains(instance.accountID)
                HStack(spacing:8) {
                    Circle().fill(active ? Color.lagoon : Color.secondary.opacity(0.45))
                        .frame(width:7,height:7)
                    VStack(alignment:.leading,spacing:1) {
                        Text(desk.codexInstanceLabel(instance))
                            .font(.system(size:12,weight:.medium)).lineLimit(1)
                        Text(active ? "稼働中のセッションあり · PID \(instance.pid)" : "待機中 · PID \(instance.pid)")
                            .font(.system(size:10.5)).foregroundStyle(.secondary)
                    }
                    Spacer(minLength:6)
                    Button("終了") {
                        desk.terminateCodexInstance(instance)
                    }
                    .controlSize(.small)
                }
            }
        }
        .padding(10)
        .background(Color.primary.opacity(0.045),in:RoundedRectangle(cornerRadius:9))
    }

    private func accountChoice(_ q: Quota) -> String {
        let name = Usage.accountName(q,names:names)
        let duplicate = quotas.contains {
            $0.id != q.id && $0.name == q.name && Usage.accountName($0,names:names) == name
        }
        let suffix = duplicate && !q.account.isEmpty ? "…" + q.account.suffix(6) : ""
        return [q.name,name,q.workspace,suffix].filter { !$0.isEmpty }.joined(separator:" · ")
    }

    private func account(_ q: Quota) -> some View {
        let name = Usage.accountName(q,names:names)
        return VStack(alignment:.leading,spacing:10) {
            HStack {
                Button { detailID = q.id } label: {
                    HStack(spacing:8) {
                        VStack(alignment:.leading,spacing:1) {
                            Text(name).font(.system(size:14,weight:.medium)).lineLimit(1).truncationMode(.middle)
                            let sub = [q.workspace,q.plan].filter { !$0.isEmpty }.joined(separator:" · ")
                            if !sub.isEmpty {
                                Text(sub).font(.system(size:11)).foregroundStyle(.secondary).lineLimit(1)
                            }
                        }
                        Spacer(minLength:8)
                        Image(systemName:"info.circle").font(.system(size:14)).foregroundStyle(.secondary)
                    }
                    .padding(.vertical,3).contentShape(Rectangle())
                }.buttonStyle(.plain)
                    .accessibilityLabel(accountChoice(q) + "の詳細")
                    .help(accountChoice(q) + "の詳細")
                    .popover(isPresented:Binding(get:{ detailID == q.id },set:{ if !$0 { detailID = nil } })) {
                        UsageDetail(quota:q,name:name,now:now)
                    }
                if let profile = q.profile {
                    if profile.provider == .codex {
                        Button(profile.ready ? "デスクトップで開く" : "デスクトップでログイン…") {
                            Task {
                                do {
                                    try await desk.openCodexDesktop(profile)
                                    if profile.ready { desk.selectedUsageAccountID = q.id }
                                    launchError = nil
                                } catch { launchError = error.localizedDescription }
                            }
                        }
                        .controlSize(.small)
                        .accessibilityLabel(accountChoice(q) + "をデスクトップで開く")
                    }
                    Button(profile.ready ? "CLIで開始" : "ログイン…") {
                        do {
                            try profile.launch()
                            if profile.ready { desk.selectedUsageAccountID = q.id }
                            launchError = nil
                        } catch { launchError = error.localizedDescription }
                    }
                    .controlSize(.small)
                    .accessibilityLabel(accountChoice(q) + (profile.ready ? "で開始" : "にログイン"))
                }
            }
            UsageAccountMeters(quota:q,now:now)
        }
            .padding(14)
            .background(Color.primary.opacity(0.045),in:RoundedRectangle(cornerRadius:10))
            .contextMenu {
                Button("名前を変更…") { draft = names[q.id] ?? ""; renaming = q }
                if !q.account.isEmpty {
                    Button("アカウントIDをコピー") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(q.account,forType:.string)
                    }
                }
            }
    }
}

struct UsageAccountMeters: View {
    let quota: Quota
    let now: Date

    var body: some View {
        VStack(alignment:.leading,spacing:10) {
            if !quota.note.isEmpty {
                Text(quota.note).font(.system(size:12,weight:.medium))
                    .foregroundStyle(quota.note.hasPrefix("上限到達") ? usageColor(100) : .secondary)
            }
            if quota.meters.isEmpty && quota.note.isEmpty {
                Text("使用率の記録がありません").foregroundStyle(.secondary)
            }
            ForEach(Usage.orderedMeters(quota.meters)) { meter in UsageMeterRow(meter:meter,now:now) }
        }
    }
}

private struct UsageMeterRow: View {
    let meter: Meter
    let now: Date

    var body: some View {
        let t = now.timeIntervalSince1970
        let reset = Usage.resetText(meter,now:t)
        let pace = Usage.pace(meter,now:t)
        let paceText = Usage.paceText(meter,now:t)
        let resetLabel = Text(meter.used == nil ? "使用率の更新待ち" : reset.isEmpty ? "" : "リセット " + reset)
        let paceLabel = Text(pace.map { $0.direction.symbol + " " + paceText } ?? "")
            .foregroundStyle(paceColor(pace?.direction))
        VStack(alignment:.leading,spacing:5) {
            HStack(alignment:.firstTextBaseline,spacing:6) {
                Text(meter.name + "枠").font(.system(size:13,weight:.medium))
                Spacer()
                Text(Usage.percent(meter.used)).font(.system(size:15,weight:.semibold)).monospacedDigit()
                    .foregroundStyle(usageColor(meter.used))
                Text("使用 · 残り " + Usage.percent(meter.remaining)).font(.system(size:12))
                    .foregroundStyle(.secondary).monospacedDigit()
            }
            bar(meter.used,expected:pace?.expected).frame(height:8).accessibilityHidden(true)
            ViewThatFits(in:.horizontal) {
                HStack(spacing:6) {
                    resetLabel.fixedSize()
                    Spacer(minLength:6)
                    if pace != nil { paceLabel.fixedSize() }
                }
                VStack(alignment:.leading,spacing:2) {
                    resetLabel
                    if pace != nil { paceLabel }
                }
            }.font(.system(size:11)).foregroundStyle(.secondary).monospacedDigit()
        }
        .accessibilityElement(children:.ignore)
        .accessibilityLabel([meter.name + "枠",Usage.percent(meter.used) + "使用",reset,paceText].filter { !$0.isEmpty }.joined(separator:"、"))
    }
}

/// 使用率のバー。expected を渡すと、枠の経過割合（予定ペース）の位置に目盛りを描く
func bar(_ used: Double?, expected: Double? = nil) -> some View {
    GeometryReader { box in
        ZStack(alignment:.leading) {
            Capsule().fill(Color.primary.opacity(0.14))
            if let used, used > 0 {
                Capsule().fill(usageColor(used)).frame(width:max(2,box.size.width*min(used,100)/100))
            }
            if let expected {
                Rectangle().fill(Color.primary.opacity(0.72)).frame(width:1.5,height:box.size.height+4)
                    .offset(x:min(max(box.size.width*expected/100-0.75,0),box.size.width-1.5))
            }
        }
    }
}

/// 選択したアカウントの枠と取得元
struct UsageDetail: View {
    let quota: Quota
    let name: String
    let now: Date

    var body: some View {
        VStack(alignment:.leading,spacing:9) {
            HStack {
                Text(quota.name + " · " + name).font(.headline).lineLimit(1)
                Spacer()
                if !quota.plan.isEmpty { Text(quota.plan).font(.caption).foregroundStyle(.secondary) }
            }
            UsageAccountMeters(quota:quota,now:now)
            Divider()
            Text(source).font(.system(size:13)).foregroundStyle(.secondary)
                .fixedSize(horizontal:false,vertical:true).textSelection(.enabled)
        }.padding(14).frame(width:400)
    }

    var source: String {
        let when = quota.observed > 0 ? relative(Date(timeIntervalSince1970:quota.observed),now) + "の値。" : ""
        return when + (quota.name == "Codex" ? "このPCの Codex の記録から取得" : "Claude CLI のステータスラインが保存した値")
            + (quota.account.isEmpty ? "" : "\nID " + quota.account)
    }
}

struct MenuBarIcon {
    struct Target {
        let service: MenuBarService
        let horizontalRange: Range<CGFloat>
    }

    let image: NSImage
    let targets: [Target]

    func target(atX x: CGFloat) -> Target? {
        targets.first { $0.horizontalRange.contains(x) }
    }
}

/// メニューバーにはサービスのアイコンと、上から5時間、週の使用量を表示する
@MainActor
func menuIcon(_ quotas: [Quota], selected: Quota.ID?, names: [String:String], agents: [Session],
              now: Double = Date().timeIntervalSince1970) -> MenuBarIcon {
    let config = NSImage.SymbolConfiguration(pointSize:15,weight:.medium)
    let waiting = agents.contains { $0.status == .waiting }
    let symbolName = waiting ? "bell.badge.fill" : "square.3.layers.3d"
    let symbol = NSImage(systemSymbolName:symbolName,accessibilityDescription:nil)?
        .withSymbolConfiguration(config) ?? NSImage()
    let foreground = NSColor.labelColor
    let valueStyle: [NSAttributedString.Key:Any] = [.font:NSFont.monospacedDigitSystemFont(ofSize:13,weight:.semibold),.foregroundColor:foreground]
    let label = NSAttributedString(string:agents.isEmpty ? "" : "\(agents.count)",attributes:valueStyle)
    let iconWidth: CGFloat = 16, gap: CGFloat = 4, barWidth: CGFloat = 14, paceWidth: CGFloat = 7
    let symbolSize = symbol.size
    let labelSize = label.size()
    let countGap: CGFloat = label.length == 0 ? 0 : 3
    var width = ceil(symbolSize.width + countGap + labelSize.width)
    let groups = quotas.compactMap { quota -> (target: MenuBarIcon.Target, quota: Quota, rows: [Meter], x: CGFloat)? in
        guard let service = MenuBarService(rawValue:quota.name) else { return nil }
        let rows = Usage.compactMeters(quota)
        let x = width + gap
        let end = x + iconWidth + (rows.isEmpty ? 0 : barWidth + paceWidth + 2)
        let target = MenuBarIcon.Target(service:service,horizontalRange:(width + gap / 2)..<(end + gap / 2))
        width = end
        return (target,quota,rows,x)
    }
    let size = NSSize(width:ceil(width),height:ceil(max(19,symbolSize.height,labelSize.height)))
    let paceStyle: [NSAttributedString.Key:Any] = [.font:NSFont.systemFont(ofSize:8,weight:.bold),.foregroundColor:foreground]
    let image = NSImage(size:size,flipped:false) { _ in
        symbol.draw(in:NSRect(x:0,y:(size.height-symbolSize.height)/2,width:symbolSize.width,height:symbolSize.height))
        label.draw(at:NSPoint(x:symbolSize.width+countGap,y:(size.height-labelSize.height)/2))
        for (target,quota,rows,iconX) in groups {
            if let icon = target.service.brandImage {
                icon.draw(in:NSRect(x:iconX,y:(size.height-iconWidth)/2,width:iconWidth,height:iconWidth))
            }
            if quota.id == selected {
                foreground.setFill()
                NSBezierPath(roundedRect:NSRect(x:iconX+(iconWidth-5)/2,y:0.5,width:5,height:1.5),
                             xRadius:0.75,yRadius:0.75).fill()
            }
            let x = iconX + iconWidth + 2
            let height: CGFloat = rows.count == 2 ? 4.5 : 6
            let rowGap: CGFloat = 4
            let total = CGFloat(rows.count)*height + CGFloat(max(0,rows.count-1))*rowGap
            var y = (size.height + total)/2
            for m in rows {
                let h = height
                y -= height
                let frame = NSRect(x:x+0.5,y:y+0.5,width:barWidth-1,height:h-1)
                foreground.withAlphaComponent(0.35).setStroke()
                let outline = NSBezierPath(roundedRect:frame,xRadius:(h-1)/2,yRadius:(h-1)/2)
                outline.lineWidth = 1
                outline.stroke()
                if let used = m.used, used > 0 {
                    let width = max(1.5,barWidth*min(used,100)/100)
                    foreground.setFill()
                    NSBezierPath(roundedRect:NSRect(x:x,y:y,width:width,height:h),
                                 xRadius:min(h,width)/2,yRadius:h/2).fill()
                }
                let pace = Usage.pace(m,now:now)
                if let pace {
                    let marker = x + min(max(barWidth*pace.expected/100,1),barWidth-1)
                    NSGraphicsContext.saveGraphicsState()
                    NSGraphicsContext.current?.compositingOperation = .destinationOut
                    foreground.setFill()
                    NSBezierPath(rect:NSRect(x:marker-1.25,y:y,width:2.5,height:h)).fill()
                    NSGraphicsContext.restoreGraphicsState()
                    foreground.setFill()
                    NSBezierPath(rect:NSRect(x:marker-0.5,y:y-1,width:1,height:h+2)).fill()
                }
                let mark = NSAttributedString(string:pace?.direction.symbol ?? "–",attributes:paceStyle)
                mark.draw(at:NSPoint(x:x+barWidth+1,y:y+(h-mark.size().height)/2))
                y -= rowGap
            }
        }
        return true
    }
    image.cacheMode = .never
    let status = waiting ? "、操作待ちあり" : ""
    let usage = quotas.map { quota in
        let meters = Usage.compactMeters(quota).map {
            [$0.name + "枠",Usage.percent($0.used),Usage.paceText($0,now:now)]
                .filter { !$0.isEmpty }.joined(separator:"、")
        }
        let title = quota.id == selected ? quota.name + " · " + Usage.accountName(quota,names:names) : quota.name
        return ([title] + meters + (quota.note.isEmpty ? [] : [quota.note])).joined(separator:"、")
    }
    image.accessibilityDescription = (["Session Desk、稼働中 \(agents.count) 件" + status] + usage)
        .joined(separator:"\n")
    return MenuBarIcon(image:image,targets:groups.map(\.target))
}
