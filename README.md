# Session Desk

**日本語** · [English](README.en.md) · [使い方ガイド](docs/guide.md)

Codex、Claude Code、Cursor CLI、Antigravity、Grok Bot の作業を Mac の一画面にまとめます。**返事が必要な会話、実行中の作業、終わったタスク**を見分けて、元のアプリやターミナルに戻れます。

[Mac で始める](#mac-で始める) · [結果を確認する](#結果を確認する) · [履歴から探す](#履歴から探す) · [SSH 接続先を登録する](#ssh-接続先を登録する) · [データと連携](#データと連携)

![「最近の結果」で注文 API のテストを見つけ、依頼と応答を確認してアーカイブする操作](docs/images/monitor.gif)

*デモは Mac 版のプレビューで架空のセッションと接続先を再現したものです。日英の字幕があります。* [一覧の静止画を見る](docs/images/dashboard.png)

## Mac で始める

macOS 26 以降と、対応する macOS SDK と Swift 6 を含む Xcode Command Line Tools が必要です。Swift の外部パッケージは使いません。

```sh
git clone https://github.com/AnRi1202/SessionDesk.git
cd SessionDesk
./build.sh
open "./Session Desk.app"
```

初回はこの Mac の履歴が表示されます。CLI の再開には WezTerm と各 CLI を使います。Linux の履歴も見るには、設定の[「SSH 接続先…」](docs/guide.md#linux-に-ssh-で接続する)から端末を追加します。複数台を登録し、表示する1台を切り替えられます。デモの「myDesktop」は接続先名の例です。

## 結果を確認する

1. 「スマート監視」の **「要対応」** で、回答や承認を待っている作業を確認します。作業を続けるときは、行をクリックして元の会話を開きます。
2. **「最近の結果」** で終わった作業を見つけます。一覧の **ⓘ** を押すと、依頼と最新の応答を見比べられます。
3. 読み終えたら **「アーカイブ」** で最近の結果から外します。元の会話と履歴は残ります。

メニューバーでは使用量を確認でき、承認待ちや完了を macOS の通知で受け取れます。[使用量と通知の設定](docs/guide.md#アカウントの使用量)

## 履歴から探す

**⌘F** で「セッションを探す」を開きます。下の例では、先ほどアーカイブした「注文 API のテスト」を検索し、行のピンを押しています。左上のメニューで **「ピン留め」** を選ぶと、印を付けた会話だけが表示されます。

![API でセッション履歴を絞り込み、注文 API のテストをピン留めして一覧に表示する操作](docs/images/search.gif)

[検索結果の静止画を見る](docs/images/history.png) · [本文検索と表示設定](docs/guide.md#一覧の使い方)

## SSH 接続先を登録する

Linux 側には Python 3 があれば、Session Desk をインストールせずに一覧を取得できます。ターミナルから鍵認証でログインできることを確認し、Mac 版の設定で **「SSH 接続先…」** を開きます。

![SSH の別名をテストして登録し、ユーザー名とポートを指定した別の接続先へ切り替え、Mac 単体の表示に戻す操作](docs/images/ssh.gif)

[設定画面の静止画を見る](docs/images/ssh-settings.png) · [接続と再開の条件](docs/guide.md#linux-に-ssh-で接続する)

## データと連携

- 検索用の本文索引と活動記録は `~/Library/Application Support/Session Desk/` に保存します。画面共有の前に「プレビューを隠す」と通知設定を確認してください。会話の件名は一覧に残ります。
- 外部 AI による監視は初期設定でオフです。オンにすると、選んだ CLI を通じて件名、状態、依頼や応答の抜粋を送信します。使用量の取得にも、インストール済みの CLI やログイン情報を使うことがあります。
- [Linux 端末の統合](docs/guide.md#linux-に-ssh-で接続する)、[ローカル Web 版](docs/guide.md#web-版を使う)、[Slack 連携](docs/guide.md#slack-から操作待ちに答える) は任意です。Web 版は同じ端末を使う人がアクセスできるため、信頼できる環境でのみ起動してください。

[対応サービスと制限](docs/guide.md#対応範囲) · [開発とテスト](docs/guide.md#開発と確認) · [MIT License](LICENSE)
