import Foundation

struct SessionAlert {
    enum Kind: Hashable {
        case waiting, review, failed, reply, unread

        init?(_ status: StateTag) {
            switch status {
            case .waiting: self = .waiting
            case .check: self = .review
            case .failed: self = .failed
            case .replied: self = .reply
            case .unread: self = .unread
            default: return nil
            }
        }

        var needsAttention: Bool { self != .reply && self != .unread }

        var title: String {
            switch self {
            case .waiting: "入力または承認を待っています"
            case .review: "確認が必要なセッションがあります"
            case .failed: "セッションでエラーが発生しました"
            case .reply: "セッションに応答が届きました"
            case .unread: "セッションに未読の更新があります"
            }
        }
    }

    let item: Session
    let kind: Kind
    var finishedWork = false
    var remainingWorking = 0

    var notificationTitle: String {
        if kind == .waiting {
            if item.awaitingApproval { return item.statusLabel }
            if item.awaitingAnswer { return "質問への回答を待っています" }
        }
        if kind == .reply && finishedWork {
            return remainingWorking > 0
                ? "作業が完了しました（残り \(remainingWorking) 件実行中）"
                : "作業が完了しました"
        }
        return kind.title
    }
}

struct SessionAlerts {
    private struct Source: Hashable {
        let remote: Bool
        let provider: Provider
    }

    private struct Entry {
        let status: StateTag
        let updated: Date
        let request: String
        let detail: String
        var signals: [SessionAlert.Kind:Double]
    }

    private struct Snapshot {
        let at: Date
        let entries: [String:Entry]
    }

    private var sources: [Source:Snapshot] = [:]

    mutating func removeRemote() {
        sources = sources.filter { !$0.key.remote }
    }

    mutating func observe(_ sessions: [Session], remote: Bool, available: Set<Provider>, at: Date) -> [SessionAlert] {
        let grouped = Dictionary(grouping:sessions,by:\.app)
        let workingCount = sessions.filter { $0.status == .working }.count
        var alerts: [SessionAlert] = []
        for provider in available {
            let source = Source(remote:remote,provider:provider)
            let previous = sources[source]
            var entries: [String:Entry] = [:]
            for item in grouped[provider] ?? [] {
                let old = previous?.entries[item.id]
                var entry = Entry(status:item.status,updated:item.updated,request:item.request,detail:item.detail,
                                  signals:old?.signals ?? [:])
                let kind = item.status == .unread && item.completionAt != nil ? .reply : SessionAlert.Kind(item.status)
                if let kind {
                    let eventTime = kind == .reply ? (item.completionAt ?? item.updated) : item.updated
                    let stamp = kind == .waiting ? (item.waitingSince ?? 0) : eventTime.timeIntervalSince1970
                    let recent = previous.map { eventTime >= max($0.at,at.addingTimeInterval(-120)).addingTimeInterval(-2) } ?? false
                    if let old {
                        let fresh = eventTime > old.updated || (item.completionAt != nil && recent)
                        let changed = old.status != item.status && item.updated == old.updated
                        let recentAttention = kind.needsAttention && at.timeIntervalSince(item.updated) <= 120
                        let liveTransition = changed && (recentAttention || (old.status.active && kind != .unread))
                        let newRequest = kind == .waiting && (item.waitingSince != nil || old.status != .waiting)
                        let newSignal = kind == .waiting && item.waitingSince == nil
                            ? old.status != .waiting : stamp > (old.signals[kind] ?? -.infinity)
                        let readReceipt = kind == .reply && item.completionAt == nil && old.status == .unread && old.signals[.reply] != nil
                        let metadataChurn = kind == .reply && item.channel != .codex && old.status == .replied &&
                            item.status == .replied && !item.detail.isEmpty &&
                            item.detail == old.detail && item.request == old.request
                        let finished = old.status == .working && kind == .reply
                        if newSignal && !readReceipt && !metadataChurn && (fresh || liveTransition || newRequest) {
                            alerts.append(SessionAlert(item:item,kind:kind,finishedWork:finished,
                                                       remainingWorking:finished ? workingCount : 0))
                            entry.signals[kind] = stamp
                        }
                    } else {
                        if recent {
                            alerts.append(SessionAlert(item:item,kind:kind))
                        }
                        entry.signals[kind] = stamp
                    }
                }
                entries[item.id] = entry
            }
            sources[source] = Snapshot(at:at,entries:entries)
        }
        return alerts.sorted { $0.item.updated > $1.item.updated }
    }
}

/// macOS のバナーで、状態と会話名が最初の一行に収まるようにする。
struct SessionBanner {
    let title: String
    let subtitle: String
    let body: String

    init(item: Session, event: String, privateView: Bool, remaining: Int = 0, fallback: String = "クリックして元のセッションを開く") {
        let source = item.sourceLabel + " · " + item.machine + (remaining > 0 ? " · 残り \(remaining) 件実行中" : "")
        let shortID = String(item.key.suffix(6))
        guard !privateView else {
            title = event
            subtitle = source + " · " + shortID
            body = "プレビューは非表示です"
            return
        }
        let name = cleaned(item.title,44)
        let project = cleaned(item.project,24)
        let unnamed = name.isEmpty || name == item.sourceLabel || name == item.channel.rawValue
        title = event + " · " + (unnamed ? (project.isEmpty ? shortID : project + " · " + shortID) : name)
        subtitle = !unnamed && !project.isEmpty && project != name ? source + " · " + project : source
        let detail = cleaned(item.detail,140)
        let request = cleaned(item.request,120)
        if !detail.isEmpty {
            body = detail
        } else if !request.isEmpty && request != name {
            body = "元の依頼　" + request
        } else {
            body = fallback
        }
    }

    init(_ alert: SessionAlert, privateView: Bool) {
        let event: String
        switch alert.kind {
        case .waiting: event = alert.item.waitingLabel
        case .review: event = "要確認"
        case .failed: event = "エラー"
        case .reply: event = alert.finishedWork ? "完了" : "応答あり"
        case .unread: event = "未読"
        }
        self.init(item:alert.item,event:event,privateView:privateView,remaining:alert.remainingWorking,
                  fallback:alert.notificationTitle)
    }

    private init(title: String, subtitle: String, body: String) {
        self.title = title
        self.subtitle = subtitle
        self.body = body
    }

    init(_ trigger: MonitorTrigger, privateView: Bool) {
        guard let item = trigger.item else {
            self.init(title:trigger.notificationTitle,subtitle:trigger.notificationSubtitle,body:trigger.notificationBody)
            return
        }
        let event = switch trigger.kind {
        case .waitingReminder: item.waitingLabel + " 5分経過"
        case .stalled: "10分以上更新なし"
        default: trigger.label
        }
        self.init(item:item,event:event,privateView:privateView,fallback:trigger.notificationTitle)
    }
}

/// 通知には照合用の識別子だけを保存し、作業フォルダやプロファイルは履歴から取得する。
struct NotificationTarget: Sendable {
    let channel: Channel
    let key: String
    let remote: Bool
    let sshID: String?
    let codexCLI: Bool?
    let gravityCLI: Bool?

    init(_ item: Session) {
        channel = item.channel
        key = item.key
        remote = item.remote
        sshID = item.remote ? item.ssh?.id : nil
        codexCLI = item.codexCLI
        gravityCLI = item.gravityCLI
    }

    var userInfo: [AnyHashable:Any] {
        var data: [AnyHashable:Any] = ["channel":channel.rawValue,"key":key,"remote":remote]
        if let sshID { data["sshID"] = sshID }
        if channel == .codex { data["codexCLI"] = codexCLI }
        if channel == .gravity { data["gravityCLI"] = gravityCLI }
        return data
    }

    init?(_ data: [AnyHashable:Any]) {
        guard let raw = data["channel"] as? String, let channel = Channel(rawValue:raw),
              let key = data["key"] as? String, channel.accepts(key),
              let remote = data["remote"] as? Bool, !remote || channel.remoteCode != nil else { return nil }
        self.channel = channel
        self.key = key
        self.remote = remote
        sshID = remote ? data["sshID"] as? String : nil
        if remote, sshID == nil { return nil }
        codexCLI = data["codexCLI"] as? Bool
        gravityCLI = data["gravityCLI"] as? Bool
    }

    func match(in sessions: [Session]) -> Session? {
        sessions.first { $0.remote == remote && (!remote || $0.ssh?.id == sshID) && $0.channel == channel && $0.key.lowercased() == key.lowercased() }
    }
}

/// 配信済みのセッション通知を、最新のセッション状態（再開・既読・消滅）と同期して取り消す対象を選ぶ。
struct SessionNotificationTracker {
    private var activeSessionAlerts: [String:StateTag] = [:]

    mutating func track(sessionID: String, status: StateTag) {
        activeSessionAlerts[sessionID] = status
    }

    mutating func resolvedNotificationIDs(for sessions: [Session]) -> [String] {
        guard !activeSessionAlerts.isEmpty else { return [] }
        let byID = Dictionary(uniqueKeysWithValues:sessions.map { ($0.id,$0) })
        var resolved: [String] = []
        for (id, trackedStatus) in activeSessionAlerts {
            guard let item = byID[id] else {
                resolved.append(id)
                continue
            }
            let cleared: Bool
            switch item.status {
            case .working, .waiting, .history, .interrupted, .saved:
                cleared = true
            case .replied:
                cleared = item.openedResult || trackedStatus.canAcknowledge
            case .unread, .check, .failed:
                cleared = false
            }
            if cleared {
                resolved.append(id)
            } else {
                activeSessionAlerts[id] = item.status
            }
        }
        for id in resolved { activeSessionAlerts.removeValue(forKey:id) }
        return resolved.sorted().flatMap { ["session/" + $0,"completed/" + $0] }
    }
}
