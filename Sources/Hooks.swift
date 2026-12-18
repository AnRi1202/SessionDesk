import Foundation
import CoreServices

/// フックのイベントが示す状態。
enum HookSignal: Equatable {
    case working
    case waiting(approval: Bool, text: String)
    case replied(text: String?)
    case ended

    init?(_ event: HookEvent) {
        switch event.event {
        case "UserPromptSubmit": self = .working
        case "PermissionRequest":
            self = .waiting(approval:true,text:event.tool.map { "\($0) の実行許可を待っています" } ?? "実行の許可を待っています")
        case "Notification":
            let text = event.message ?? ""
            switch event.kind {
            case "permission_prompt": self = .waiting(approval:true,text:text)
            case "elicitation_dialog", "elicitation_url_dialog", "agent_needs_input": self = .waiting(approval:false,text:text)
            // 種類のない古い版は、入力待ちのお知らせ（idle）以外を操作待ちとみなす
            case nil where !text.isEmpty && !text.localizedCaseInsensitiveContains("waiting for your input"):
                self = .waiting(approval:text.localizedCaseInsensitiveContains("permission"),text:text)
            default: return nil
            }
        case "Stop", "agent-turn-complete": self = .replied(text:event.message)
        case "SessionEnd": self = .ended
        default: return nil
        }
    }

    /// これより古いイベントは使わず、従来の推定に任せる（強制終了で Stop が届かない場合など）。
    var lifetime: TimeInterval {
        switch self {
        case .working: 1800
        default: 86400
        }
    }
}

/// フックのイベントを一覧の状態に重ねる。推定の方が新しければ推定を残す。
enum HookOverlay {
    /// 推定の更新時刻がイベントよりこの秒数以上新しいときは推定を採用する。
    static let grace: TimeInterval = 2

    static func keys(for item: Session) -> [String] {
        guard !item.remote else { return [] }
        switch item.app {
        case .claude: return (["claude/" + item.key] + (item.cliSessionID.map { ["claude/" + $0] } ?? [])).map { $0.lowercased() }
        case .codex: return ["codex/" + item.key.lowercased()]
        default: return []
        }
    }

    static func apply(_ sessions: [Session], latest: [String:HookEvent], now: Date) -> [Session] {
        guard !latest.isEmpty else { return sessions }
        return sessions.map { item in
            let event = keys(for:item).compactMap { latest[$0] }.max { $0.at < $1.at }
            guard let event else { return item }
            return apply(event,to:item,now:now)
        }
    }

    static func apply(_ event: HookEvent, to item: Session, now: Date) -> Session {
        guard let signal = HookSignal(event), now.timeIntervalSince(event.date) <= signal.lifetime,
              item.updated.timeIntervalSince1970 <= event.at + grace else { return item }
        var next = item
        switch signal {
        case .working:
            next.status = .working
            next.completionAt = nil
        case .waiting(let approval,let text):
            next.status = .waiting
            next.waitingSince = event.at
            next.awaitingApproval = approval
            next.awaitingAnswer = !approval
            next.completionAt = nil
            if !text.isEmpty { next.detail = sessionExcerpt(text) }
        case .replied(let text):
            // 同じターンの完了を推定でも検出していれば、その完了時刻を保つ（既読の判定がずれないように）
            if let completion = item.completionAt, abs(completion.timeIntervalSince1970 - event.at) <= 120,
               item.status == .replied || item.status == .unread {
                next.hookAt = event.date
                return next
            }
            next.status = .replied
            next.completionAt = event.date
            if let text, !text.isEmpty { next.detail = sessionExcerpt(text) }
        case .ended:
            guard item.status.active else { return item }
            next.status = item.completionAt == nil ? .history : .replied
        }
        if case .waiting = signal {} else {
            next.waitingSince = nil
            next.awaitingApproval = false
            next.awaitingAnswer = false
        }
        next.updated = max(item.updated,event.date)
        next.hookAt = event.date
        return next
    }
}

/// hook-events のファイルを増えた分だけ読み、セッションごとに最新のイベントを保持する。
struct HookLog {
    let directory: URL
    private var offsets: [String:(inode: UInt64, offset: UInt64)] = [:]
    private(set) var latest: [String:HookEvent] = [:]
    private var lastPrune = Date.distantPast

    init(home: URL) { directory = HookEvents.directory(home:home) }

    mutating func reset() {
        offsets.removeAll()
        latest.removeAll()
    }

    mutating func read(now: Date) {
        if now.timeIntervalSince(lastPrune) > 3600 || now < lastPrune {
            HookEvents.prune(directory,now:now)
            lastPrune = now
        }
        let names = Set([now,now.addingTimeInterval(-86400)].map(HookEvents.fileName(for:)))
        offsets = offsets.filter { names.contains($0.key) }
        for name in names.sorted() {
            let url = directory.appendingPathComponent(name)
            guard let stamp = FileStamp.read(url) else { continue }
            let size = UInt64(max(stamp.size,0))
            var start = offsets[name].flatMap { $0.inode == stamp.inode && $0.offset <= size ? $0.offset : nil } ?? 0
            // 最初の読み込みは末尾だけ（1日分でも十分に小さい）
            if offsets[name] == nil, size > 2 << 20 { start = size - (2 << 20) }
            guard size > start, let handle = try? FileHandle(forReadingFrom:url) else {
                offsets[name] = (stamp.inode,start)
                continue
            }
            defer { try? handle.close() }
            try? handle.seek(toOffset:start)
            let data = (try? handle.read(upToCount:Int(size - start))) ?? Data()
            // 書きかけの行は次回に回す
            guard let end = data.lastIndex(of:10) else {
                offsets[name] = (stamp.inode,start)
                continue
            }
            let decoder = JSONDecoder()
            for line in data[data.startIndex...end].split(separator:10) {
                if let event = try? decoder.decode(HookEvent.self,from:Data(line)) { ingest(event) }
            }
            offsets[name] = (stamp.inode,start + UInt64(end - data.startIndex + 1))
        }
        latest = latest.filter { now.timeIntervalSince($0.value.date) <= 86400 }
    }

    mutating func ingest(_ event: HookEvent) {
        guard HookSignal(event) != nil else { return }
        for key in event.sessionKeys.map({ $0.lowercased() }) where (latest[key]?.at ?? -.infinity) <= event.at {
            // セッションを閉じても、直前のターン完了は保持する。
            if HookSignal(event) == .ended, let previous = latest[key],
               case .replied = HookSignal(previous) { continue }
            latest[key] = event
        }
    }

    func apply(to sessions: [Session], now: Date) -> [Session] {
        HookOverlay.apply(sessions,latest:latest,now:now)
    }
}

/// hook-events を FSEvents で見張り、追記されたらすぐ知らせる。
final class HookWatcher: @unchecked Sendable {
    private var stream: FSEventStreamRef?
    private let onChange: @MainActor () -> Void

    init?(directory: URL, onChange: @escaping @MainActor () -> Void) {
        self.onChange = onChange
        try? FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true,
                                                 attributes:[.posixPermissions:0o700])
        var context = FSEventStreamContext(version:0,info:nil,retain:nil,release:nil,copyDescription:nil)
        context.info = Unmanaged.passUnretained(self).toOpaque()
        let callback: FSEventStreamCallback = { _, info, _, _, _, _ in
            guard let info else { return }
            let watcher = Unmanaged<HookWatcher>.fromOpaque(info).takeUnretainedValue()
            MainActor.assumeIsolated { watcher.onChange() }
        }
        let flags = FSEventStreamCreateFlags(kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagNoDefer)
        guard let stream = FSEventStreamCreate(nil,callback,&context,[directory.path] as CFArray,
                                               FSEventStreamEventId(kFSEventStreamEventIdSinceNow),0.1,flags) else { return nil }
        self.stream = stream
        FSEventStreamSetDispatchQueue(stream,.main)
        FSEventStreamStart(stream)
    }

    deinit {
        guard let stream else { return }
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
    }
}
