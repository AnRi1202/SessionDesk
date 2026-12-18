# Session Desk の開発

- 使い方と連携の設定は README.md、利用条件は LICENSE を参照する。Mac アプリは Sources/、CLI フックは Hook/、テストは Tests/、Web 版は web/、Linux 版は linux/ にある。Linux の変更前は linux/AGENTS.md も読む。
- 並行作業は `./scripts/worktree.sh create <task-name>` で隔離する。Swift のコンパイルは各スクリプトから `scripts/swiftc.sh` を通し、共有のビルド数制限を守る。
- 通常は `./scripts/verify.sh`、高速確認は `./scripts/verify.sh --fast` を使う。実履歴にアクセスでき、GUI が使える Mac での最終検証には `./scripts/verify.sh --full` を使う。実データの出力を共有しない。
- セッション履歴は読み取り専用。外部 AI、SSH、Slack など任意の連携は明示的な設定があるときだけ使う。テストと公開画像には架空のデータを使う。
- アプリアイコンは SessionDesk.png から生成する。メニューバーにはシステムのシンボル、Web 版には文字を使う。第三者のロゴ、通知音、ビルドしたアプリ、Preview.png、キャッシュ、個人の設定はコミットしない。

## 公開ドキュメント

- 日本語と英語の入口は `README.md` と `README.en.md`、操作の詳細は `docs/guide.md` と `docs/guide.en.md`。仕様を変えたら両言語を更新する。
- `docs/images/` に日英字幕付きの操作 GIF と静止画を置く。Mac 版のプレビュー用データで再現し、アカウント名や実際の会話、第三者のロゴが入らないことを確認する。
