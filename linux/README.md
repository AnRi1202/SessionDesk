# Session Desk for myDesktop

XFCEのアプリ一覧で「Session Desk」を選びます。初期画面はこのPCの稼働状況で、操作待ち、実行中、未読の順に表示します。「実行中」に入ったセッションは先頭に加わり、作業を続けている間は同じ並び順で「作業内容」の抜粋が更新されます。他の状態は更新の新しい順です。MacからはSSH経由で両方の端末をまとめて見られます。

## 操作

- 行のクリックで元のアプリを開きます。☆ はピン留め、右クリックで詳細、IDのコピー、Codex・Claude CLI・Antigravity CLIの再開コマンドのコピーを使えます。
- Codex、Claude Code、Claude CLI、Antigravity CLIの完了やGrok Botの未読更新は「要確認・未読」に入ります。Session Deskから元のアプリやCLIで開くか、行の✓または右クリックの「この一覧で確認済みにする」を選ぶと、その結果が一覧から外れます。新しい応答や更新は再び表示されます。
- 未読の表示期間は初期値が24時間です。サイドバーの「未読の表示期間…」から1〜168時間に変更できます。応答の完了時刻、またはGrok Botの最終活動時刻から期間を過ぎると未読一覧から外れ、「セッション履歴」には残ります。
- サイドバーのサービス名で絞り込めます。過去の記録は「セッション履歴」で検索できます。
- アプリやCLIに入力・承認の要求が記録されると「操作待ち」として一覧の先頭に表示されます。承認待ちを判別できる行では「承認を待ってる」と表示します。Codexの質問は「回答待ち」と表示し、非同期の質問にも対応します。行かXFCEの通知から開けます。
- Ctrl+F で検索、Ctrl+R で更新、Ctrl+Q で終了します。履歴は起動中に15秒間隔で確認します。システムトレイが使えるときは閉じるボタンでトレイに格納します。
- 「同期をリセット」で、進行中の取得結果を破棄して状態を取得し直します。確認済みの記録、ピン留め、未読の表示期間は保持します。
- Codex、Claude DesktopのCodeとCowork、Grok BotはデスクトップのURLハンドラを使います。Codex CLI、Claude CLI、Antigravity CLIは元のディレクトリでWezTermの新しいタブで再開します。そのディレクトリが消えている場合は再開できません。
- Mac版またはWeb版から CLI の会話を再開すると、MacでTigerVNCが開き、VNCのディスプレイ `:1` のWezTermに新しいタブが開きます。WezTermのウィンドウがなければ起動します。

## 構成と動作確認

`~/dev/personal/SessionDesk/` にアイコンの `SessionDesk.png` と `linux/` を置きます。UbuntuのPython 3、PyQt5、WezTerm、xdg-utilsを使います。操作待ちのシステム通知には `notify-send`（`libnotify-bin`）を使います。ユーザー用の起動項目は `~/.local/share/applications/session-desk.desktop` です。

```sh
cd ~/dev/personal/SessionDesk
./linux/install.sh
/usr/bin/python3 -B linux/sessions.py --check
QT_QPA_PLATFORM=offscreen /usr/bin/python3 -B linux/desk.py --smoke /tmp/sessiondesk-demo.png
gtk-launch session-desk
```

`--check` は件数と起動先のディスプレイを確認します。`--smoke` は架空データで描画と検索を試します。Macからの取得はGUIと独立して動作します。Webサーバーと自動起動設定は不要です。
