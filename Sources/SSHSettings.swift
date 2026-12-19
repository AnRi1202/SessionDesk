import SwiftUI

@MainActor
struct SSHSettings: View {
    @ObservedObject var desk: Desk
    @Environment(\.dismiss) private var dismiss
    @FocusState private var hostFocused: Bool
    @ViewState private var host = ""
    @ViewState private var port = ""
    @ViewState private var editing: SSHDestination?
    @ViewState private var removing: SSHDestination?
    @ViewState private var testTask: Task<Void,Never>?
    @ViewState private var testResult: TestResult?

    private enum TestResult {
        case fetched(count: Int, warnings: Int)
        case failed(String)
    }

    private var destination: SSHDestination? { SSHDestination(host:host,port:port) }
    private var duplicate: Bool {
        guard let destination, destination != editing else { return false }
        return desk.sshDestinations.contains(destination)
    }

    var body: some View {
        VStack(alignment:.leading,spacing:14) {
            Text("SSH 接続先").font(.title2.bold()).accessibilityAddTraits(.isHeader)
            HStack {
                if let active = desk.activeSSH {
                    VStack(alignment:.leading,spacing:4) {
                        Label(active.label,systemImage:"desktopcomputer")
                            .lineLimit(1).truncationMode(.middle).help(active.label)
                            .accessibilityLabel("選択中の接続先 \(active.label)")
                        activeStatus.font(.caption)
                    }
                    Spacer()
                    Button("SSH 取り込みを停止") { desk.selectSSH(nil) }
                } else {
                    Label("この Mac のみ表示中",systemImage:"laptopcomputer")
                }
            }
            if !desk.sshDestinations.isEmpty {
                Divider()
                Text("登録済みの接続先").font(.headline).accessibilityAddTraits(.isHeader)
                if desk.sshDestinations.count > 4 {
                    ScrollView { savedDestinations.padding(.trailing,8) }
                        .frame(height:136)
                } else {
                    savedDestinations
                }
            }
            Divider()
            editor
            Text("初回はターミナルから同じ接続先へ SSH 接続し、ホスト鍵を確認してください。アプリからは入力なしで認証できる SSH 設定が必要です。接続先では SSH 経由で Python 3 の読み取り用スクリプトを実行します。Linux 側へのアプリのインストールは不要です。")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
            HStack {
                Spacer()
                Button("閉じる") {
                    clearTest()
                    dismiss()
                }.keyboardShortcut(.cancelAction)
            }
        }
        .padding(24)
        .frame(width:570)
        .onDisappear { clearTest() }
        .alert("登録した接続先を削除しますか？",
               isPresented:Binding(get:{ removing != nil },set:{ if !$0 { removing = nil } }),
               presenting:removing) { target in
            Button("削除",role:.destructive) {
                if editing == target { resetEditor() }
                desk.removeSSH(target)
            }
            Button("キャンセル",role:.cancel) {}
        } message: { target in
            Text("「\(target.label)」の登録を削除します。")
        }
    }

    @ViewBuilder private var activeStatus: some View {
        if let problem = desk.remoteProblem {
            Text(problem).foregroundStyle(.orange).lineLimit(2).help(problem)
        } else if desk.remoteTime == nil {
            Text("セッション一覧を取得中…").foregroundStyle(.secondary)
        } else {
            Text("セッション \(desk.remoteCount) 件を取得しました。").foregroundStyle(.secondary)
        }
    }

    private var savedDestinations: some View {
        VStack(spacing:6) {
            ForEach(desk.sshDestinations) { target in
                HStack(spacing:8) {
                    Text(target.label).lineLimit(1).truncationMode(.middle).help(target.label)
                    Spacer(minLength:8)
                    if desk.activeSSH == target {
                        Label("選択中",systemImage:"checkmark.circle.fill")
                            .foregroundStyle(.secondary)
                    } else {
                        Button("接続") { desk.selectSSH(target) }
                            .accessibilityLabel("\(target.label) に接続")
                    }
                    Button("編集") { edit(target) }
                        .accessibilityLabel("\(target.label) を編集")
                    Button("削除") { removing = target }
                        .accessibilityLabel("\(target.label) を削除")
                }.controlSize(.small)
            }
        }
    }

    private var editor: some View {
        VStack(alignment:.leading,spacing:8) {
            Text(editing == nil ? "接続先を追加" : "接続先を編集")
                .font(.headline).accessibilityAddTraits(.isHeader)
            HStack(alignment:.top,spacing:12) {
                VStack(alignment:.leading,spacing:4) {
                    Text("ホスト").font(.callout)
                    TextField("SSH の Host 別名または user@host",text:testInput($host))
                        .textFieldStyle(.roundedBorder).autocorrectionDisabled()
                        .accessibilityLabel("ホスト").focused($hostFocused)
                }
                VStack(alignment:.leading,spacing:4) {
                    Text("ポート（任意）").font(.callout)
                    TextField("省略可",text:testInput($port))
                        .textFieldStyle(.roundedBorder)
                        .accessibilityLabel("ポート（任意）")
                }.frame(width:120)
            }
            HStack {
                if editing != nil {
                    Button("編集をキャンセル") { resetEditor() }
                }
                Spacer()
                Button("接続をテスト") { testConnection() }
                    .disabled(destination == nil || testTask != nil)
                    .help("一度だけセッション一覧を読み取り、接続先を保存しません")
                Button("登録して接続") { saveDestination() }
                    .buttonStyle(.borderedProminent)
                    .disabled(destination == nil || duplicate || testTask != nil)
            }
            editorStatus
        }
    }

    @ViewBuilder private var editorStatus: some View {
        if testTask != nil {
            ProgressView("セッション一覧を取得中…").controlSize(.small)
        } else if (!host.isEmpty || !port.isEmpty) && destination == nil {
            Text("SSH の Host 別名または user@host を入力してください。ポートを指定する場合は 1〜65535 を入力してください。")
                .font(.caption).foregroundStyle(.orange)
        } else if let testResult {
            switch testResult {
            case .fetched(let count,let warnings):
                Text(warnings == 0
                     ? "接続成功。セッション \(count) 件を取得しました。"
                     : "接続成功。セッション \(count) 件を取得しました。読み取り警告が \(warnings) 件あります。")
                    .font(.caption).foregroundStyle(warnings == 0 ? Color.secondary : Color.orange)
            case .failed(let message):
                Text("接続テストに失敗しました。\(message)")
                    .font(.caption).foregroundStyle(.orange).textSelection(.enabled)
            }
        }
        if duplicate {
            Text("この接続先は登録済みです。一覧から選択できます。")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private func testInput(_ input: Binding<String>) -> Binding<String> {
        Binding(get:{ input.wrappedValue },set:{ value in
            clearTest()
            input.wrappedValue = value
        })
    }

    private func edit(_ target: SSHDestination) {
        clearTest()
        editing = target
        host = target.host
        port = target.port.map { String($0) } ?? ""
        hostFocused = true
    }

    private func resetEditor() {
        clearTest()
        editing = nil
        host = ""
        port = ""
    }

    private func saveDestination() {
        guard let destination, !duplicate, testTask == nil else { return }
        desk.saveSSH(destination,replacing:editing)
        resetEditor()
    }

    private func clearTest() {
        testTask?.cancel()
        testTask = nil
        testResult = nil
    }

    private func testConnection() {
        guard let destination, testTask == nil else { return }
        testResult = nil
        testTask = Task {
            guard !Task.isCancelled else { return }
            let result: TestResult
            do {
                let snapshot = try await Remote.fetch(nil,destination:destination)
                result = .fetched(count:snapshot.sessions.count,warnings:snapshot.issues.count)
            } catch {
                result = .failed(error.localizedDescription)
            }
            guard !Task.isCancelled else { return }
            testResult = result
            testTask = nil
        }
    }
}
