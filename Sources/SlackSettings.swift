import SwiftUI

/// 「Slack 連携」の設定画面。トークンは保存後に入力欄から消し、画面には保存済みかどうかだけを出す。
struct SlackSettings: View {
    @ObservedObject var bridge: SlackBridge
    @ViewState private var appToken = ""
    @ViewState private var botToken = ""
    @ViewState private var testing = false

    var body: some View {
        VStack(alignment:.leading,spacing:12) {
            Toggle("Slack 連携",isOn:$bridge.enabled)
            HStack {
                Text("状態").foregroundStyle(.secondary)
                Text(bridge.state.label).textSelection(.enabled)
            }.font(.callout)
            Divider()
            token("アプリレベルトークン（xapp-）",kind:.app,text:$appToken)
            token("ボットトークン（xoxb-）",kind:.bot,text:$botToken)
            VStack(alignment:.leading,spacing:4) {
                Text("自分の Slack ユーザー ID").font(.callout)
                TextField("U から始まる ID",text:$bridge.userID).textFieldStyle(.roundedBorder)
                if !bridge.userID.isEmpty && !SlackGate.validUserID(bridge.userID) {
                    Text("ユーザー ID は U または W で始まる英大文字と数字です。").font(.caption).foregroundStyle(.red)
                }
            }
            Toggle("作業の完了も送る",isOn:$bridge.sendCompletions)
            Toggle("「プレビューを隠す」中は会話名と本文を送らない",isOn:$bridge.hideWithPrivateView)
            Divider()
            HStack {
                Button("テスト送信") {
                    testing = true
                    Task {
                        await bridge.sendTest()
                        testing = false
                    }
                }.disabled(testing || !bridge.configured)
                if testing { ProgressView().controlSize(.small) }
                Spacer()
                Button("トークンを削除",role:.destructive) { bridge.removeTokens() }
                    .disabled(bridge.storedTokens.isEmpty)
            }
            if let feedback = bridge.feedback {
                Text(feedback).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
            }
            Text("自分とのDMにだけ投稿し、設定したユーザーからのDMとボタンだけを受け付けます。Slack から送った操作は ~/Library/Application Support/Session Desk/remote-actions.jsonl に記録します。")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
        }.padding(20).frame(width:420,alignment:.leading)
    }

    private func token(_ title: String, kind: SlackTokenKind, text: Binding<String>) -> some View {
        VStack(alignment:.leading,spacing:4) {
            HStack {
                Text(title).font(.callout)
                Spacer()
                Text(bridge.storedTokens.contains(kind) ? "キーチェーンに保存済み" : "未保存")
                    .font(.caption).foregroundStyle(.secondary)
            }
            HStack {
                SecureField(bridge.storedTokens.contains(kind) ? "置き換える場合だけ入力" : kind.prefix + "…",text:text)
                    .textFieldStyle(.roundedBorder)
                Button("保存") {
                    if bridge.save(text.wrappedValue,kind:kind) { text.wrappedValue = "" }
                }.disabled(text.wrappedValue.isEmpty)
            }
        }
    }
}
