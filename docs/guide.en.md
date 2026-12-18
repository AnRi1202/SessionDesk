# Session Desk user guide

[日本語](guide.md) · **English** · [README](../README.en.md)

[Dashboard](#read-the-dashboard) · [Search](#search-and-privacy) · [Usage](#usage-and-notifications) · [Integrations](#optional-integrations) · [Troubleshooting](#troubleshooting)

## Read the dashboard

Build the [Mac app](../README.en.md#get-started) and open it. Session Desk reads session records from apps and CLIs installed on your Mac. The interface is in Japanese. The example below includes an optional Linux machine named `myDesktop`.

![A Mac and Linux dashboard with pending questions, running tasks, and a completed test run](images/dashboard.png)

| Label | What to do |
|---|---|
| 操作待ち | A session needs an answer or approval. Click its row to respond in the original app. |
| 実行中 | Check what is running. The short text under each title shows the current task when available. |
| 要確認・エラー・中断 | Inspect an error, interruption, or result that needs attention. |
| 最近の結果 | Read a recent reply. The default display period is 24 hours. |

The **スマート監視** panel groups sessions across connected machines. Choose **要対応** to see requests first, **最近の結果** to see finished tasks, or **実行中** to check on work in progress. Drag the divider to change the width of the panel.

For example, click **ⓘ** next to **注文 API のテスト** (Order API tests) in the session list. The preview shows the latest response and the initial request. Choose **元の会話を開く** to continue in the original session or **アーカイブ** to remove the result from the recent list. Archiving keeps the original conversation available in history.

## Search and privacy

Press **⌘F** or click **セッションを探す**. Type a title, excerpt, folder, service, account, or ID. Search for `API` in the example below and two rows match. Click the pin on the first row. Choose **ピン留め** (Pinned) from the menu at the top left to narrow the list to saved sessions.

![The search field contains API and two matching sessions are visible](images/history.png)

- **セッション履歴** shows the history. **要確認・未読** narrows the list to pending requests, issues, and unread replies. Use **⌘N** to add a supported conversation link.
- **本文** searches indexed message text on this Mac. Remote message bodies are outside this index. Use **本文の索引を作る** in settings to turn indexing off, or **索引を削除して作り直す** to rebuild the index.
- The default index is `~/Library/Application Support/Session Desk/search-index.sqlite`. The app records activity metadata, including titles, timestamps and IDs, in `activity-log.jsonl` in the same directory. Activity entries expire after 90 days.
- **プレビューを隠す** hides excerpts and notification details. Titles may still appear in the list or in reports sent to an enabled AI monitor. Check what is visible before sharing your screen.

## Supported sessions

| Source | Returning to a session |
|---|---|
| Codex desktop | Open the thread in the desktop app. The correct account or workspace may be required. |
| Codex CLI, Claude Code, Cursor CLI | Return to an identifiable running WezTerm pane or resume a finished session in a new tab. |
| Claude desktop | Open a recorded Code or Cowork conversation where supported. |
| Antigravity | Use the installed app or matching CLI for the recorded session type. |
| Grok Bot | Open the app from the session row. Status details depend on the available sidebar data. |
| Saved Claude and ChatGPT links | Open a manually saved URL in a supported app or browser. |

The Mac app uses local records and app-specific links. An update to another app can change which records or routes are available. If a running pane cannot be identified, check the original terminal. Right-click a session to copy its ID or, for supported CLIs, its resume command.

## Usage and notifications

The menu bar shows usage for supported accounts. Where two bars are present, the top one is the five-hour window and the bottom one is the weekly window. Select a service to view account details and reset times. **メニューバーに表示** selects which services appear. Quota checks may run installed tools such as `agy` and CodexBar using the existing login.

Open **通知設定…** to choose alerts for pending requests, results, and usage. The test notification arrives after 15 seconds. Check the macOS notification settings if banners do not appear. In the app, **最近の結果の表示期間…** changes the retention window from 1 to 168 hours.

If you choose to switch services after a usage warning, review the handoff note first. **メモをコピーして開く** copies the edited text to the clipboard and opens a new CLI in WezTerm. You decide what to paste into the new session.

## Optional integrations

### Linux over SSH

Put the project at `~/dev/personal/SessionDesk/` on the Linux machine and follow the [Linux setup notes](../linux/README.md). Configure a trusted SSH alias named `myDesktop` on the Mac and verify that non-interactive SSH works. Turn on **myDesktop のセッションを統合** to display both machines. The Linux GUI can stay closed.

The Mac retrieves titles, IDs, account labels, status, folders and short excerpts over SSH. Remote CLI launches use WezTerm on Linux and a TigerVNC profile at `~/.vnc/myDesktop.tigervnc` on the Mac, with local port 5901. Remote desktop Codex threads use the Mac app’s SSH connection.

### Local web app

From the Mac checkout, run `./web.sh` and open `http://127.0.0.1:8764/`. Set `SESSION_DESK_WEB_PORT` to choose another port. Stop the server with Ctrl+C. Keep this interface on a trusted computer. Other local users can potentially access it. Drafts and notes use browser storage. Some initial settings are inherited from the Mac app.

### AI monitoring and reports

The overview works without an AI provider. Enabling **外部 AI で作業の流れをまとめる** allows the monitor to use the signed-in Claude or Codex CLI selected in **監視 AI サービス**. It may send titles, status and short request or reply excerpts. Review the provider and the data involved before enabling it.

**日報** and **週報** summarize activity for a day or a week. Obsidian export requires a separate setting. Check the target folder before enabling it.

### Slack

Slack integration starts disabled. Create an app from [the manifest](../slack/manifest.json) in your own workspace. Install it, create an app-level token with `connections:write`, and copy your Slack member ID. Open **Slack 連携…** and enter the bot token, app-level token and member ID. The tokens are stored in macOS Keychain.

Enabling the integration can send conversation titles and request excerpts to Slack. Review preview settings before turning it on. Replies and approvals apply only to supported local CLI sessions that Session Desk can match to a foreground process in WezTerm. Check the target before confirming an action.

### Local preferences

Quit the Mac app before changing these optional preferences. For example, `defaults write io.github.AnRi1202.SessionDesk gitInsights -bool true` enables Git status checks. Replace `true` with `false` to disable the preference. Restart Session Desk to apply the change.

| Preference | Effect |
|---|---|
| `gitInsights` | Run Git in working folders from history. Only enable this for trusted repositories. |
| `pullRequestChecks` | With Git status enabled, query GitHub CLI for pull request and CI status. |
| `cursorCLIUsage` | Try the signed-in Cursor CLI in a temporary directory before using CodexBar. |
| `terminalTitles` | Provide the `desk_title` user variable to a compatible WezTerm configuration. |
| `readAITodo` | Read the task queue from `~/Documents/obsidian/planning/AI_TODO.md`. |

## Troubleshooting

- **An old status remains visible.** Use ⌘R and check the last update time. **同期をリセット** rebuilds the scan cache.
- **A terminal session will not open.** Check that the working directory still exists, that WezTerm is installed, and that the CLI can resume the session. Switching between WezTerm windows may require macOS Accessibility permission.
- **The Linux column is missing.** Check the SSH alias and enable remote sessions in settings. **未接続** means that the last connection failed.

## Development and tests

Use `./scripts/verify.sh --fast` for unit and syntax checks, the web collector build, and a scanner benchmark. The default `./scripts/verify.sh` also builds and signs the app locally. The `--full` option adds live history checks and GUI previews. Only run it on a Mac where reading those records is appropriate. Use fictional sessions in reports and keep credentials, private transcripts, screenshots of real sessions, and logs out of public issues.

[MIT License](../LICENSE)
