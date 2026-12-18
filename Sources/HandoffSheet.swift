import AppKit
import SwiftUI

extension View {
    @MainActor
    func handoffSheet(desk: Desk, enabled: Bool = true) -> some View {
        sheet(item:Binding(get:{ enabled ? desk.handoff : nil },set:{ if enabled { desk.handoff = $0 } })) { selection in
            HandoffSheet(desk:desk,selection:selection)
        }
    }
}

private struct HandoffSheet: View {
    @ObservedObject var desk: Desk
    let selection: Handoff.Selection
    @Environment(\.dismiss) private var dismiss
    @ViewState private var choices: [Handoff.Choice] = []
    @ViewState private var sessionID = ""
    @ViewState private var draft: Handoff.Draft?
    @ViewState private var memo = ""
    @ViewState private var alternative: Quota?
    @ViewState private var noticeReady = false
    @ViewState private var feedback = ""
    @ViewState private var error = ""
    @ViewState private var busy = true
    @ViewState private var committing = false
    @ViewState private var generation: Task<Void,Never>?

    var body: some View {
        VStack(alignment:.leading,spacing:12) {
            Text("別のサービスで続ける").font(.title2.bold())
            if let draft {
                Text(draft.item.title).font(.headline).lineLimit(2)
                LabeledContent("切り替え先",value:draft.target ?? "現在使える切り替え先がありません")
                if draft.targetService == "Antigravity" {
                    Text("モデルグループは起動後に選んでください。").font(.callout).foregroundStyle(.secondary)
                }
                LabeledContent("作業フォルダ",value:draft.folder).font(.callout).textSelection(.enabled)
                editor("引き継ぎメモ",text:$memo,minimum:220)
                Text("メモをコピーし、移行先の CLI に貼り付けて作業を続けられます。")
                    .font(.callout).foregroundStyle(.secondary)
            } else if !choices.isEmpty {
                Picker("元のセッション",selection:$sessionID) {
                    Text("セッションを選択").tag("")
                    ForEach(choices) { Text($0.title).tag($0.id) }
                }
            } else if noticeReady {
                Text("対象のセッションを選べません。")
                if let alternative {
                    LabeledContent("切り替え先",value:Usage.recommendationName(alternative,names:desk.usageNames))
                }
            }
            if busy { ProgressView("引き継ぎ内容を準備中…").controlSize(.small) }
            if !error.isEmpty { Text(error).foregroundStyle(.red).font(.callout) }
            if !feedback.isEmpty { Text(feedback).font(.callout).textSelection(.enabled) }
            HStack {
                Spacer()
                Button("閉じる",role:.cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                if let draft {
                    Button("メモをコピー") {
                        copyMemo()
                    }.disabled(memo.isEmpty || desk.privateView)
                    Button("メモを保存") {
                        do { feedback = "保存先  " + (try desk.saveHandoff(draft,memo:memo)).path }
                        catch { self.error = error.localizedDescription }
                    }.disabled(committing || desk.privateView)
                    Button("メモをコピーして開く") {
                        finish {
                            copyMemo()
                            try desk.openHandoff(draft)
                        }
                    }.buttonStyle(.borderedProminent).disabled(draft.target == nil || memo.isEmpty || committing || desk.privateView)
                } else if !choices.isEmpty {
                    Button("メモを作成") { generation = Task { await prepare(sessionID) } }
                        .disabled(sessionID.isEmpty || busy)
                } else if let source = selection.usageSource, let alternative {
                    Button("新しいセッションを開く") {
                        finish { try desk.openAlternative(for:source,targetID:alternative.id) }
                    }
                }
            }
        }
        .padding(20).frame(width:660).frame(idealHeight:470)
        .task {
            if let id = selection.sessionID {
                await prepare(id)
            } else if let source = selection.usageSource {
                await desk.loadHandoffSources()
                guard !Task.isCancelled else { return }
                do {
                    let sessions = try desk.handoffChoices(usageSource:source)
                    choices = desk.privateView ? [] : sessions
                    if choices.isEmpty { alternative = desk.alternative(for:source) }
                    noticeReady = true
                } catch { self.error = error.localizedDescription }
                busy = false
            }
        }
        .onChange(of:desk.privateView) { _, hidden in if hidden { dismiss() } }
        .onDisappear { generation?.cancel() }
    }

    private func editor(_ label: String, text: Binding<String>, minimum: CGFloat) -> some View {
        VStack(alignment:.leading,spacing:4) {
            Text(label)
            TextEditor(text:text).font(.body.monospaced()).frame(minHeight:minimum)
                .accessibilityLabel(label)
                .border(Color.secondary.opacity(0.25))
        }
    }

    private func prepare(_ id: String) async {
        busy = true
        error = ""
        defer { busy = false }
        do {
            let prepared = try await desk.prepareHandoff(sessionID:id,usageSource:selection.usageSource)
            draft = prepared
            memo = prepared.memo
        } catch is CancellationError {
            return
        } catch { self.error = error.localizedDescription }
    }

    private func copyMemo() {
        NSPasteboard.general.clearContents()
        if NSPasteboard.general.setString(memo,forType:.string) { feedback = "メモをコピーしました。" }
    }

    private func finish(_ action: () throws -> Void) {
        guard !committing else { return }
        committing = true
        do {
            try action()
            dismiss()
        } catch {
            self.error = error.localizedDescription
            committing = false
        }
    }
}
