import AppKit
import OSLog
import SwiftUI
import UserNotifications

struct NotificationSettings: View {
    @ObservedObject var desk: Desk
    @ViewState private var testing = false
    @ViewState private var feedback: String?

    var body: some View {
        VStack(alignment:.leading,spacing:13) {
            Toggle("操作待ち・要確認・エラー",isOn:$desk.alertAttention)
            Toggle("作業完了・応答・未読の更新",isOn:$desk.alertReplies)
            Toggle("全作業の完了・停滞・待ち再通知",isOn:$desk.alertTriggers)
            Toggle("使用量の警告",isOn:$desk.alertUsage)
            Divider()
            HStack {
                Button("テスト通知を送る") {
                    testing = true
                    Task {
                        feedback = await SystemNotifications.test()
                        testing = false
                    }
                }.disabled(testing)
                if testing { ProgressView().controlSize(.small) }
            }
            if let feedback {
                Text(feedback).font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal:false,vertical:true)
            }
        }.padding(20).frame(width:365,alignment:.leading)
    }
}

@MainActor
enum SystemNotifications {
    private static let testDelay = 15
    private static let permissionMessage = "システム設定 → 通知 → Session Desk で「通知を許可」をオンにしてください。"
    static let workflowSound = UNNotificationSound.default

    static func authorize() async throws -> Bool {
        try await UNUserNotificationCenter.current().requestAuthorization(options:[.alert,.sound])
    }

    static func post(id: String, title: String, subtitle: String = "", body: String,
                     item: Session? = nil, sound: UNNotificationSound = .default,
                     usageSource: String? = nil, trigger: UNNotificationTrigger? = nil) async throws {
        let content = UNMutableNotificationContent()
        content.title = title
        content.subtitle = subtitle
        content.body = body
        content.sound = sound
        if let item {
            content.userInfo = NotificationTarget(item).userInfo
        }
        if let usageSource { content.userInfo = ["usageSource":usageSource] }
        let request = UNNotificationRequest(identifier:id,content:content,trigger:trigger)
        try await UNUserNotificationCenter.current().add(request)
    }

    static func testSession(_ item: Session, desk: Desk) async {
        do {
            guard try await authorize() else { desk.problem = permissionMessage; return }
            let banner = SessionBanner(item:item,event:"テスト",privateView:desk.privateView)
            try await post(id:"test/" + item.id,title:banner.title,subtitle:banner.subtitle,
                           body:banner.body,item:item,sound:workflowSound)
        } catch {
            desk.problem = error.localizedDescription
        }
    }

    static func test() async -> String {
        do {
            guard try await authorize() else {
                return permissionMessage
            }
            let trigger = UNTimeIntervalNotificationTrigger(timeInterval:Double(testDelay),repeats:false)
            try await post(id:"test",title:"Session Desk のテスト通知",body:"このMacで通知を受け取れます。",
                           sound:workflowSound,trigger:trigger)
            return "\(testDelay)秒後にテスト通知を出します。画面共有中にバナーが出ない場合は、通知センターを確認してください。"
        } catch let error as UNError where error.code == .notificationsNotAllowed {
            return permissionMessage
        } catch {
            return "テスト通知を送信できませんでした。\n" + error.localizedDescription
        }
    }
}

@MainActor
final class DeskDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
    private weak var desk: Desk?
    private var pendingTarget: NotificationTarget?
    private var pendingUsageSource: String?
    private var openingNotification: Task<Void,Never>?

    func attach(_ desk: Desk) {
        self.desk = desk
        if let pendingTarget {
            self.pendingTarget = nil
            openSession(pendingTarget)
        }
        if let pendingUsageSource {
            self.pendingUsageSource = nil
            offerHandoff(for:pendingUsageSource)
        }
    }

    var restore: (() -> Void)?
    private var statusItem: DeskStatusItem?
    private var pending: Set<String> = []
    private var activeWorking: Set<String> = []
    private var deliveredAlerts = SessionNotificationTracker()
    private let logger = Logger(subsystem:"io.github.AnRi1202.SessionDesk",category:"Notifications")

    func applicationWillFinishLaunching(_ notification: Notification) {
        UNUserNotificationCenter.current().delegate = self
    }

    func installStatusItem(desk: Desk, menuBarUsage: MenuBarUsage, openWindow: @escaping (String) -> Void) {
        if statusItem == nil { statusItem = DeskStatusItem(desk:desk,menuBarUsage:menuBarUsage,openWindow:openWindow) }
    }

    func syncRequests(_ sessions: [Session]) {
        let current = Set(sessions.map(\.id))
        let resolved = pending.subtracting(current)
        pending = current
        guard !resolved.isEmpty else { return }
        let ids = resolved.flatMap { ["waiting/" + $0,"waiting-reminder/" + $0,$0] }
        let center = UNUserNotificationCenter.current()
        center.removePendingNotificationRequests(withIdentifiers:ids)
        center.removeDeliveredNotifications(withIdentifiers:ids)
    }

    func syncActiveSessions(_ sessions: [Session]) {
        let current = Set(sessions.filter { $0.status == .working }.map(\.id))
        let finished = activeWorking.subtracting(current)
        activeWorking = current
        var ids = finished.map { "stalled/" + $0 }
        ids += deliveredAlerts.resolvedNotificationIDs(for:sessions)
        guard !ids.isEmpty else { return }
        let center = UNUserNotificationCenter.current()
        center.removePendingNotificationRequests(withIdentifiers:ids)
        center.removeDeliveredNotifications(withIdentifiers:ids)
    }

    func notifyTriggers(_ triggers: [MonitorTrigger]) {
        Task {
            do {
                guard try await SystemNotifications.authorize(), let desk else { return }
                for trigger in triggers where trigger.shouldNotify {
                    guard trigger.kind == .loop ? desk.alertAttention : desk.alertTriggers else { continue }
                    let sound: UNNotificationSound = switch trigger.kind {
                    case .waiting, .waitingReminder, .completed, .allClear: SystemNotifications.workflowSound
                    default: .default
                    }
                    do {
                        let banner = SessionBanner(trigger,privateView:desk.privateView)
                        try await SystemNotifications.post(
                            id:trigger.notificationID,
                            title:banner.title,
                            subtitle:banner.subtitle,
                            body:banner.body,
                            item:trigger.item,
                            sound:sound
                        )
                        if trigger.kind == .completed, let item = trigger.item {
                            deliveredAlerts.track(sessionID:item.id,status:item.status)
                        }
                    } catch {
                        logger.error("Could not post a monitor trigger notification: \(error.localizedDescription, privacy: .private)")
                    }
                }
            } catch {
                logger.error("Could not request notification authorization: \(error.localizedDescription, privacy: .private)")
            }
        }
    }

    func notifySessions(_ alerts: [SessionAlert]) {
        Task {
            do {
                guard try await SystemNotifications.authorize(), let desk else { return }
                for alert in alerts where desk.allowsAlert(alert.kind) {
                    let item = alert.item
                    let waiting = alert.kind == .waiting
                    if waiting && !desk.isCurrentWaitingAlert(alert) { continue }
                    let sound: UNNotificationSound = waiting || alert.kind == .reply ? SystemNotifications.workflowSound : .default
                    do {
                        let banner = SessionBanner(alert,privateView:desk.privateView)
                        try await SystemNotifications.post(id:(waiting ? "waiting/" : "session/") + item.id,
                                                           title:banner.title,subtitle:banner.subtitle,
                                                           body:banner.body,item:item,sound:sound)
                        if !waiting {
                            let currentStatus = desk.snapshot.sessions.first { $0.id == item.id }?.status ?? item.status
                            deliveredAlerts.track(sessionID:item.id,status:currentStatus)
                        }
                    } catch {
                        logger.error("Could not post a session notification: \(error.localizedDescription, privacy: .private)")
                    }
                }
            } catch {
                logger.error("Could not request notification authorization: \(error.localizedDescription, privacy: .private)")
            }
        }
    }

    func notifyUsage(_ alert: UsageAlert) {
        Task {
            do {
                guard try await SystemNotifications.authorize(), desk?.alertUsage == true else { return }
                try await SystemNotifications.post(id:"usage-" + (alert.sourceID ?? alert.title),
                                                   title:alert.title,body:alert.body,usageSource:alert.sourceID)
            } catch {
                logger.error("Could not post a usage notification: \(error.localizedDescription, privacy: .private)")
            }
        }
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                           willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        [.banner,.list,.sound]
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                           didReceive response: UNNotificationResponse) async {
        guard response.actionIdentifier == UNNotificationDefaultActionIdentifier else { return }
        let data = response.notification.request.content.userInfo
        if let source = data["usageSource"] as? String {
            await offerHandoff(for:source)
        } else if let target = NotificationTarget(data) {
            await openSession(target)
        } else {
            await showDesk()
        }
    }

    private func openSession(_ target: NotificationTarget) {
        guard let desk else {
            pendingTarget = target
            return
        }
        // 通知の応答処理を先に返し、再オープンで遷移先の手前に一覧が出るのを防ぐ。
        openingNotification?.cancel()
        openingNotification = Task {
            defer { if !Task.isCancelled { openingNotification = nil } }
            do {
                try await desk.openNotification(target)
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                showDesk()
                guard let item = target.match(in:desk.snapshot.sessions), desk.sheet == nil else {
                    desk.problem = error.localizedDescription
                    return
                }
                let dialog = NSAlert()
                dialog.messageText = "セッションを開けません"
                dialog.informativeText = item.sourceLabel + " · " + item.machine + "\n" + error.localizedDescription
                dialog.addButton(withTitle:"履歴で表示")
                dialog.addButton(withTitle:"閉じる")
                if dialog.runModal() == .alertFirstButtonReturn {
                    desk.select(.all)
                    desk.machine = item.machine
                    desk.query = item.key
                    desk.sheet = .browse
                }
            }
        }
    }

    private func offerHandoff(for source: String) {
        showDesk()
        guard let desk else {
            pendingUsageSource = source
            return
        }
        if desk.handoff == nil { desk.handoff = Handoff.Selection(usageSource:source) }
    }

    private func showDesk() {
        restore?()
        NSApp.activate()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows visible: Bool) -> Bool {
        if pendingTarget != nil || pendingUsageSource != nil || openingNotification != nil { return false }
        guard restore != nil else { return true }
        showDesk()
        return false
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationWillTerminate(_ notification: Notification) {
        desk?.stop()
    }
}
