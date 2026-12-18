# Session Desk Linux版

- GUIの入口は `desk.py`、読み取りとSSHからの呼び出しは `sessions.py`、ユーザー用ランチャーの生成は `install.sh`。元の履歴は変更しない。
- Mac側の `Sources/Remote.swift` とJSON形式、セッション種別、ステータスをそろえる。`--export` には会話の抜粋が含まれるため、確認には `--check` を使う。
- リモートで開くときの引数は既知の種別とIDに限定する。作業フォルダはこのPCの履歴から取得し、シェルを介さず引数に渡す。
- 変更後は README.md の確認手順を実行する。個人の会話を含むスクリーンショットを成果物に入れない。
