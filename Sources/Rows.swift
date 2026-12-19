import SwiftUI

struct SectionRows: Identifiable {
    let id: String
    var items: [Session]
}

enum SessionListEntry: Identifiable {
    case header(SectionRows)
    case row(Session)
    case spacer(String)

    var id: String {
        switch self {
        case .header(let group): "header/" + group.id
        case .row(let item): "row/" + item.id
        case .spacer(let group): "spacer/" + group
        }
    }

    // Keep a row's identity when its status or date moves it under another heading.
    static func flatten(_ groups: [SectionRows], spaced: Bool = false) -> [Self] {
        groups.flatMap { group -> [Self] in
            [.header(group)] + group.items.map(Self.row) + (spaced ? [.spacer(group.id)] : [])
        }
    }
}

struct SessionRow: View {
    let desk: Desk
    let item: Session
    let compact: Bool
    let pinned: Bool
    let privateView: Bool
    let currentSource: Bool
    let relativeTime: String
    @ViewState private var hovered = false
    @ViewState private var details = false
    @ViewState private var showSubagents = false

    @MainActor
    init(desk: Desk, item: Session, compact: Bool = false) {
        self.desk = desk
        self.item = item
        self.compact = compact
        self.pinned = desk.pins.contains(item.id)
        self.privateView = desk.privateView
        self.currentSource = desk.isCurrentSource(item)
        self.relativeTime = relative(item.updated,desk.updated ?? Date())
    }

    private var openTitle: String {
        if item.remote && (item.codexCLI || item.channel == .cli || item.gravityCLI) {
            return "WezTerm から \(item.machine) に SSH で接続して再開"
        }
        if item.remote && item.channel == .codex { return "Mac の ChatGPT で開く" }
        return "\(item.origin) で開く"
    }
    var prompt: String {
        if privateView { return "" }
        if !item.detail.isEmpty { return item.detail }
        if !item.request.isEmpty && item.request != item.title { return item.request }
        return ""
    }

    private var status: some View {
        HStack(spacing:9) {
            StatusLabel(item:item)
            Text(relativeTime).font(.system(size:11)).monospacedDigit()
                .foregroundStyle(.secondary).frame(width:compact ? nil : 58,alignment:.trailing)
        }
    }

    var body: some View {
        VStack(alignment:.leading,spacing:0) {
            HStack(spacing:0) {
                Button { desk.open(item.app,item) } label: {
                    HStack(spacing:compact ? 8 : 13) {
                        AppIcon(app:item.app,size:compact ? 28 : 37)
                        VStack(alignment:.leading,spacing:5) {
                            HStack(spacing:9) {
                                Text(item.title).font(.system(size:14,weight:.semibold)).lineLimit(1)
                                Spacer(minLength:5)
                                if !compact { status }
                            }
                            if compact { status }
                            if !privateView && !item.insightLabel.isEmpty {
                                Text(item.insightLabel).font(.caption2.monospacedDigit()).lineLimit(2)
                                    .foregroundStyle(item.insightWarning ? Color.orange : Color.secondary)
                                    .padding(.horizontal,5).background(.secondary.opacity(0.09),in:RoundedRectangle(cornerRadius:4))
                                    .help(item.insightDetail)
                            }
                            if item.status == .working && !prompt.isEmpty {
                                Text("作業内容  " + prompt).font(.system(size:12)).foregroundStyle(.secondary)
                                    .lineLimit(2,reservesSpace:true)
                            } else if !prompt.isEmpty {
                                Text(prompt).font(.system(size:12)).foregroundStyle(.secondary).lineLimit(1)
                            }
                            HStack(spacing:9) {
                                Text(item.origin).lineLimit(1)
                                if item.status == .waiting && !currentSource {
                                    Text("前回取得時点").foregroundStyle(.orange)
                                }
                                if !compact && !item.project.isEmpty && !privateView {
                                    Image(systemName:"folder").padding(.trailing,-5)
                                    Text(item.project).lineLimit(1).truncationMode(.middle)
                                }
                                if hovered && !compact {
                                    Spacer()
                                    Label("開く",systemImage:"arrow.up.right").foregroundStyle(Color.lagoon)
                                }
                            }.font(.system(size:11)).foregroundStyle(.secondary.opacity(0.82))
                        }
                    }.padding(.vertical,12).padding(.trailing,10).contentShape(Rectangle())
                }.buttonStyle(.plain).help(openTitle)
                ToolButton(symbol:pinned ? "pin.fill" : "pin",tip:pinned ? "ピンを外す" : "ピン留め",active:pinned) {
                    desk.pin(item)
                }.opacity(pinned || hovered ? 1 : 0.45)
                if item.status.canAcknowledge || item.openedResult {
                    ToolButton(symbol:item.canArchive ? "archivebox" : "checkmark.circle",tip:item.canArchive ? "最近の結果からアーカイブ" : "この一覧で確認済みにする",active:item.status == .unread) {
                        desk.acknowledge(item)
                    }.opacity(hovered || item.status == .unread ? 1 : 0.45)
                }
                ToolButton(symbol:"info.circle",tip:"依頼と応答をプレビュー",active:details) { details.toggle() }
                    .popover(isPresented:$details,arrowEdge:.trailing) {
                        DetailView(desk:desk,item:item,showing:$details)
                    }
            }
            if !item.subagents.isEmpty {
                let running = item.runningSubagentCount
                Button { showSubagents.toggle() } label: {
                    HStack(spacing:5) {
                        Image(systemName:showSubagents ? "chevron.down" : "chevron.right")
                            .font(.system(size:9,weight:.semibold))
                        Text(item.subagentSummary)
                    }
                    .font(.system(size:11,weight:.medium))
                    .foregroundStyle(running > 0 ? Color.lagoon : .secondary)
                    .padding(.horizontal,8).padding(.vertical,3)
                    .background(running > 0 ? Color.lagoon.opacity(0.11) : Color.primary.opacity(0.05),in:Capsule())
                }
                .buttonStyle(.plain)
                .padding(.leading,compact ? 36 : 50)
                .padding(.bottom,showSubagents ? 6 : 8)
                .help(showSubagents ? "サブエージェント一覧を閉じる" : "サブエージェント一覧を展開")
                if showSubagents {
                    SubagentListView(subagents:item.subagents,privateView:privateView,now:desk.updated ?? Date())
                        .padding(.leading,compact ? 36 : 50)
                        .padding(.trailing,8)
                        .padding(.bottom,10)
                }
            }
        }.padding(.leading,9).padding(.trailing,6)
            .sessionHighlight(in:desk,for:item.id,hovered:hovered)
            .onHover { hovered = $0 }
            .contextMenu {
                Button(openTitle) { desk.open(item.app,item) }
                if !privateView && Handoff.supports(item) {
                    Button("別のサービスで続ける…") { desk.handoff = Handoff.Selection(sessionID:item.id) }
                }
                Button(pinned ? "ピンを外す" : "ピン留め") { desk.pin(item) }
                if item.status.canAcknowledge || item.openedResult { Button(item.canArchive ? "最近の結果からアーカイブ" : "この一覧で確認済みにする") { desk.acknowledge(item) } }
                if !item.isLink {
                    Button("このセッションで通知をテスト") {
                        Task { await SystemNotifications.testSession(item,desk:desk) }
                    }
                }
                if let command = item.resumeCommand {
                    Button("再開コマンドをコピー") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(command,forType:.string)
                    }
                }
                Button("セッションIDをコピー") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(item.key,forType:.string)
                }
                if item.isLink { Button("一覧からリンクを外す") { desk.remove(item) } }
            }
    }
}

struct DetailView: View {
    @ObservedObject var desk: Desk
    let item: Session
    @Binding var showing: Bool
    @ViewState private var related: [Session] = []
    @ViewState private var copied: String?

    private var recordTitle: String {
        if item.status == .waiting { return "対応待ちの内容" }
        if [.code,.cowork].contains(item.channel) { return "直近の要約" }
        if [.codex,.cli,.gravity,.cursor].contains(item.channel) && [.replied,.unread].contains(item.status) { return "最新の応答" }
        return "直近の記録"
    }

    private var request: String { item.request == item.title ? "" : item.request }

    var body: some View {
        VStack(alignment:.leading,spacing:15) {
            HStack(alignment:.top,spacing:10) {
                AppIcon(app:item.app,size:32)
                VStack(alignment:.leading,spacing:4) {
                    Text(item.title).font(.title3.weight(.semibold)).textSelection(.enabled)
                    Text(item.origin).font(.caption).foregroundStyle(.secondary)
                }
                Spacer(minLength:8)
                StatusLabel(item:item)
                ToolButton(symbol:"xmark",tip:"プレビューを閉じる") { showing = false }
                    .keyboardShortcut(.cancelAction)
            }
            VStack(alignment:.leading,spacing:5) {
                if let completion = item.completionAt {
                    Label("完了 \(completion.formatted(date:.abbreviated,time:.shortened))",systemImage:"clock")
                } else {
                    Label("更新 \(item.updated.formatted(date:.abbreviated,time:.shortened))",systemImage:"clock")
                }
                if !item.folder.isEmpty {
                    Label(item.folder,systemImage:"folder").lineLimit(1).truncationMode(.middle)
                        .textSelection(.enabled).help(item.folder)
                }
            }.font(.caption).foregroundStyle(.secondary)
            #if PREVIEW
            contents
            #else
            ViewThatFits(in:.vertical) {
                contents.fixedSize(horizontal:false,vertical:true)
                ScrollView { contents }
            }.frame(maxHeight:390)
            #endif
            Divider()
            HStack {
                if item.status.canAcknowledge || item.openedResult {
                    Button(item.canArchive ? "アーカイブ" : "確認済みにする") {
                        showing = false
                        desk.acknowledge(item)
                    }.help("Session Desk 内でのみ反映します")
                }
                if item.isLink { Button("リンクを外す") { showing = false; desk.remove(item) } }
                Spacer()
                if let command = item.resumeCommand {
                    Button(copied == "再開コマンド" ? "コピー済み" : "再開コマンドをコピー") {
                        NSPasteboard.general.clearContents()
                        if NSPasteboard.general.setString(command,forType:.string) { copied = "再開コマンド" }
                    }
                }
                Button("元の会話を開く") { showing = false; desk.open(item.app,item) }
                    .buttonStyle(.borderedProminent).tint(Color.lagoon)
            }
        }.padding(20).frame(width:520)
            .task(id:item.id) {
                let data = desk.snapshot.sessions
                let id = item.id
                related = await Task.detached(priority:.utility) { Topics(data).related(to:id) }.value
            }
    }

    private var contents: some View {
        VStack(alignment:.leading,spacing:12) {
            if !desk.privateView && !item.insightLabel.isEmpty {
                Text(item.insightDetail).font(.caption).textSelection(.enabled)
            }
            if item.isLink || (item.detail.isEmpty && request.isEmpty) {
                Text(item.isLink ? "保存した会話リンクです。" : "このセッションの本文は取得できません。")
                    .font(.callout).foregroundStyle(.secondary)
                    .frame(maxWidth:.infinity,alignment:.leading).padding(12)
                    .background(Color.panel,in:RoundedRectangle(cornerRadius:9))
            } else {
                if !item.detail.isEmpty { excerpt(recordTitle,item.detail,accent:true) }
                if !request.isEmpty { excerpt("依頼",request,accent:false) }
            }
            if !item.subagents.isEmpty {
                VStack(alignment:.leading,spacing:6) {
                    Text(item.subagentSummary).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                        .accessibilityAddTraits(.isHeader)
                    SubagentListView(subagents:item.subagents,privateView:false,now:desk.updated ?? Date())
                }
            }
            if !related.isEmpty {
                Text("関連するセッション").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                ForEach(related) { other in
                    Button {
                        showing = false
                        desk.open(other.app,other)
                    } label: {
                        HStack {
                            AppIcon(app:other.app,size:19)
                            Text(other.title).lineLimit(1)
                            Spacer(minLength:6)
                            Text(other.machine).font(.caption).foregroundStyle(.secondary)
                            Image(systemName:"arrow.up.right")
                        }.contentShape(Rectangle())
                    }.buttonStyle(.plain).foregroundStyle(Color.lagoon)
                }
            }
        }.frame(maxWidth:.infinity,alignment:.leading)
    }

    private func excerpt(_ heading: String, _ value: String, accent: Bool) -> some View {
        VStack(alignment:.leading,spacing:5) {
            HStack {
                Text(heading).font(.subheadline.weight(.semibold))
                    .foregroundStyle(accent ? Color.lagoon : Color.primary)
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                if copied == heading { Text("コピー済み").font(.caption).foregroundStyle(.secondary) }
                ToolButton(symbol:"doc.on.doc",tip:"\(heading)をコピー") {
                    NSPasteboard.general.clearContents()
                    if NSPasteboard.general.setString(value,forType:.string) { copied = heading }
                }
            }
            Text(value).font(.system(size:13)).lineSpacing(4).textSelection(.enabled)
                .fixedSize(horizontal:false,vertical:true).frame(maxWidth:.infinity,alignment:.leading)
        }.padding(.horizontal,12).padding(.top,7).padding(.bottom,12)
            .background(Color.panel,in:RoundedRectangle(cornerRadius:9))
    }
}

private struct SubagentListView: View {
    let subagents: [Subagent]
    let privateView: Bool
    let now: Date

    var body: some View {
        VStack(alignment:.leading,spacing:5) {
            ForEach(subagents) { child in
                VStack(alignment:.leading,spacing:2) {
                    HStack(spacing:7) {
                        Circle().fill(child.status.tint).frame(width:5,height:5)
                        Text(privateView ? "サブエージェント" : child.name).font(.system(size:12,weight:.medium)).lineLimit(1)
                        Spacer(minLength:4)
                        Text(child.status.rawValue).font(.system(size:10.5,weight:.medium))
                            .foregroundStyle(child.status.tint)
                        Text(child.elapsedText(at:now)).font(.system(size:10.5)).monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                    if !privateView && !child.detail.isEmpty {
                        Text(child.detail).font(.system(size:11)).foregroundStyle(.secondary).lineLimit(2)
                            .padding(.leading,12)
                    }
                }
                .padding(.horizontal,9).padding(.vertical,6)
                .frame(maxWidth:.infinity,alignment:.leading)
                .background(Color.panel,in:RoundedRectangle(cornerRadius:7))
            }
        }
    }
}
