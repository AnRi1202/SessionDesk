# Session Desk

[日本語](README.md) · **English** · [User guide](docs/guide.en.md)

Track Codex, Claude Code, Cursor CLI, Antigravity, and Grok Bot in one macOS window. See **which sessions need a reply, which are running, and which have finished**. Open a row to return to the original app or terminal.

[Get started](#get-started) · [Check a result](#check-a-result) · [Find a session](#find-a-session) · [Add an SSH host](#add-an-ssh-host) · [Data and integrations](#data-and-integrations)

![Opening Recent results, comparing a test report with the original request, and archiving the result](docs/images/monitor.gif)

*The demos use Mac previews with fictional sessions and hosts, with captions in English and Japanese. The app interface is in Japanese.* [View the dashboard screenshot](docs/images/dashboard.png)

## Get started

Use macOS 26 or later and Xcode Command Line Tools with a matching macOS SDK and Swift 6. The build uses no third-party Swift packages.

```sh
git clone https://github.com/AnRi1202/SessionDesk.git
cd SessionDesk
./build.sh
open "./Session Desk.app"
```

The first launch shows sessions on this Mac. Resuming a CLI session requires WezTerm and the corresponding CLI. To include Linux sessions, open [**SSH 接続先…**](docs/guide.en.md#linux-over-ssh) in settings. You can register several hosts and select one at a time. The demo uses `myDesktop` as an example host name.

## Check a result

1. Look under **要対応** (Needs attention) for questions and approval requests. Click a session to return to the original conversation.
2. Select **最近の結果** (Recent results). Click **ⓘ** in the session list to compare the latest reply with the original request.
3. Choose **アーカイブ** (Archive) to clear the result from this view. The original conversation stays in your history.

You can also check usage in the menu bar and receive macOS notifications for approvals and completed tasks. [Usage and notifications](docs/guide.en.md#usage-and-notifications)

## Find a session

Press **⌘F** to search. In this demo, searching for `API` brings back the test report archived above. Click the pin on its row and choose **ピン留め** (Pinned) in the top-left menu to see just your pinned sessions.

![Searching history for API, pinning the order API test session, and opening the Pinned view](docs/images/search.gif)

[View the search screenshot](docs/images/history.png) · [Search and privacy](docs/guide.en.md#search-and-privacy)

## Add an SSH host

The Linux host needs Python 3. You can collect sessions without installing Session Desk there. Check that SSH can log in from your terminal without prompting, then open **SSH 接続先…** in the Mac app’s settings.

![Test an SSH alias, add a user and port for another host, switch hosts and return to Mac-only mode](docs/images/ssh.gif)

[View the settings screenshot](docs/images/ssh-settings.png) · [Connection and resume requirements](docs/guide.en.md#linux-over-ssh)

## Data and integrations

- Session Desk stores the local search index and activity log in `~/Library/Application Support/Session Desk/`. Before sharing your screen, check notification settings and **プレビューを隠す** (Hide previews). Session titles remain visible in the list.
- External AI monitoring starts off. Enabling it sends session titles, status, and short excerpts to the CLI you choose. Usage checks may use installed CLIs and signed-in accounts.
- [Linux over SSH](docs/guide.en.md#linux-over-ssh), the [local web app](docs/guide.en.md#local-web-app), and [Slack](docs/guide.en.md#slack) are optional. Run the web app only on a trusted machine, since other local users may be able to access it.

[Supported sessions](docs/guide.en.md#supported-sessions) · [Development and tests](docs/guide.en.md#development-and-tests) · [MIT License](LICENSE)
