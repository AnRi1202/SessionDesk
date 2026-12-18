import AppKit

/// 設定メニューからフックを導入・解除する。変更内容を見せ、確認後に書き込む。
@MainActor
enum HookSetup {
    static var receiver: String {
        (Bundle.main.executableURL ?? Bundle.main.bundleURL).deletingLastPathComponent()
            .appendingPathComponent(HookEvents.marker).path
    }

    static var installer: HookInstaller {
        HookInstaller(home:FileManager.default.homeDirectoryForCurrentUser,receiver:receiver)
    }

    static func statusLabel() -> String { installer.statusLabel() }

    static func run(install: Bool) {
        let installer = installer
        if install && !FileManager.default.isExecutableFile(atPath:installer.receiver) {
            inform("フックの受け口が見つかりません","\(installer.receiver) がありません。./build.sh でアプリを作り直してからお試しください。")
            return
        }
        let changes: [HookInstaller.Change]
        do { changes = try installer.plan(install:install) }
        catch {
            inform(install ? "フックを導入できません" : "フックを解除できません",error.localizedDescription)
            return
        }
        guard !changes.isEmpty else {
            let done = install ? "フックは導入済みです。" : "Session Desk が追加したフックはありません。"
            inform(install ? "変更はありません" : "解除するものはありません",done)
            return
        }
        let dialog = NSAlert()
        dialog.messageText = install ? "フックを導入しますか？" : "フックを解除しますか？"
        dialog.informativeText = install
            ? "Claude Code と Codex が状態を Session Desk に知らせるよう、次の項目を追加します。書き込む前に元のファイルを .sessiondesk-backup-日時 として保存します。"
            : "Session Desk が追加した項目だけを削除します。書き込む前に元のファイルを .sessiondesk-backup-日時 として保存します。"
        dialog.accessoryView = textView(changes.map { change in
            ([change.file.path] + change.entries).joined(separator:"\n")
        }.joined(separator:"\n\n"))
        dialog.addButton(withTitle:install ? "導入" : "解除")
        dialog.addButton(withTitle:"キャンセル")
        guard dialog.runModal() == .alertFirstButtonReturn else { return }
        do {
            let backups = try installer.apply(changes)
            let saved = backups.isEmpty ? "" : "\n\nバックアップ:\n" + backups.map(\.path).joined(separator:"\n")
            let next = install ? "\n\n起動中の Claude Code・Codex には反映されない場合があります。新しく始めたセッションで確認してください。Codex では /hooks で追加したフックを確認し、信頼します。" : ""
            inform(install ? "フックを導入しました" : "フックを解除しました",installer.statusLabel() + next + saved)
        } catch {
            inform(install ? "フックを導入できません" : "フックを解除できません",error.localizedDescription)
        }
    }

    private static func inform(_ title: String, _ text: String) {
        let dialog = NSAlert()
        dialog.messageText = title
        dialog.informativeText = text
        dialog.addButton(withTitle:"OK")
        dialog.runModal()
    }

    private static func textView(_ text: String) -> NSView {
        let scroll = NSScrollView(frame:NSRect(x:0,y:0,width:560,height:240))
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        let view = NSTextView(frame:scroll.bounds)
        view.isEditable = false
        view.font = .monospacedSystemFont(ofSize:11,weight:.regular)
        view.string = text
        view.autoresizingMask = [.width]
        scroll.documentView = view
        return scroll
    }
}
