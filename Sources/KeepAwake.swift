import Foundation
import IOKit.pwr_mgt
import IOKit.ps

/// スリープ防止の現在の状態。
enum SleepPreventionState: Equatable, Sendable {
    case disabled
    case inactive
    case pausedOnBattery
    case active(workingCount: Int)
    case gracePeriod(until: Date)

    var isPreventingSleep: Bool {
        switch self {
        case .active, .gracePeriod: true
        default: false
        }
    }

    var shortLabel: String {
        switch self {
        case .active: "スリープ防止中"
        case .gracePeriod: "スリープ防止中（猶予中）"
        case .pausedOnBattery: "バッテリー駆動のためスリープ防止休止"
        case .disabled, .inactive: ""
        }
    }
}

/// IOKit の電源アサーションを安全に管理するハンドル。破棄時に必ず解放する。
private final class SystemSleepAssertion: @unchecked Sendable {
    private let lock = NSLock()
    private var assertionID: IOPMAssertionID?
    private let name: String

    init(name: String) {
        self.name = name
    }

    func acquire() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if assertionID != nil { return true }
        var id: IOPMAssertionID = 0
        // システムのアイドルスリープだけを防ぎ、ディスプレイのスリープは許可する
        let result = IOPMAssertionCreateWithName(
            kIOPMAssertionTypePreventUserIdleSystemSleep as CFString,
            IOPMAssertionLevel(kIOPMAssertionLevelOn),
            name as CFString,
            &id
        )
        guard result == kIOReturnSuccess else { return false }
        assertionID = id
        return true
    }

    func release() {
        lock.lock()
        let current = assertionID
        assertionID = nil
        lock.unlock()
        if let current {
            IOPMAssertionRelease(current)
        }
    }

    deinit {
        release()
    }
}

/// 電源ソースの変化を RunLoop 経由で受け取る監視オブジェクト。
private final class PowerSourceWatcher: @unchecked Sendable {
    private let callback: @Sendable () -> Void
    private var source: CFRunLoopSource?

    init(onChange: @escaping @Sendable () -> Void) {
        self.callback = onChange
    }

    func start() {
        guard source == nil else { return }
        let context = Unmanaged.passUnretained(self).toOpaque()
        let cCallback: IOPowerSourceCallbackType = { ctx in
            guard let ctx else { return }
            let watcher = Unmanaged<PowerSourceWatcher>.fromOpaque(ctx).takeUnretainedValue()
            watcher.callback()
        }
        guard let runLoopSource = IOPSNotificationCreateRunLoopSource(cCallback, context)?.takeRetainedValue() else {
            return
        }
        source = runLoopSource
        CFRunLoopAddSource(CFRunLoopGetMain(), runLoopSource, .defaultMode)
    }

    func stop() {
        if let source {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .defaultMode)
            CFRunLoopSourceInvalidate(source)
            self.source = nil
        }
    }

    deinit {
        stop()
    }
}

/// Mac でエージェントが実行中の間、システムのアイドルスリープを防ぐ。
@MainActor
final class KeepAwake {
    nonisolated static let defaultGracePeriod: TimeInterval = 120
    nonisolated static let assertionName = "Session Desk: エージェント実行中"

    var enabled: Bool {
        didSet {
            if enabled != oldValue {
                refreshPowerState()
            }
        }
    }
    var onlyOnACPower: Bool {
        didSet {
            if onlyOnACPower != oldValue {
                refreshPowerState()
            }
        }
    }
    private(set) var state: SleepPreventionState = .inactive
    var onStateChange: ((SleepPreventionState) -> Void)?

    private let acquireAssertion: () -> Bool
    private let releaseAssertion: () -> Void
    private let isOnACPower: () -> Bool
    private let gracePeriod: TimeInterval
    private let clock: () -> Date
    private var powerWatcher: PowerSourceWatcher?

    private var holdingAssertion = false
    private var graceDeadline: Date?
    private var graceTask: Task<Void, Never>?
    private var lastWorkingCount = 0

    init(enabled: Bool = true,
         onlyOnACPower: Bool = true,
         gracePeriod: TimeInterval = defaultGracePeriod,
         clock: @escaping () -> Date = Date.init,
         acquire: @escaping () -> Bool,
         release: @escaping () -> Void,
         isOnACPower: @escaping () -> Bool,
         watchPowerChanges: Bool = false) {
        self.enabled = enabled
        self.onlyOnACPower = onlyOnACPower
        self.gracePeriod = max(0, gracePeriod)
        self.clock = clock
        self.acquireAssertion = acquire
        self.releaseAssertion = release
        self.isOnACPower = isOnACPower
        self.state = enabled ? .inactive : .disabled
        if watchPowerChanges {
            let watcher = PowerSourceWatcher { [weak self] in
                Task { @MainActor [weak self] in
                    self?.refreshPowerState()
                }
            }
            watcher.start()
            self.powerWatcher = watcher
        }
    }

    /// 実アプリ用。IOKit の電源アサーションと電源変化監視を有効にする。
    static func system(enabled: Bool = true,
                       onlyOnACPower: Bool = true,
                       gracePeriod: TimeInterval = defaultGracePeriod) -> KeepAwake {
        let handle = SystemSleepAssertion(name: assertionName)
        return KeepAwake(
            enabled: enabled,
            onlyOnACPower: onlyOnACPower,
            gracePeriod: gracePeriod,
            acquire: { handle.acquire() },
            release: { handle.release() },
            isOnACPower: { systemOnACPower() },
            watchPowerChanges: true
        )
    }

    /// テスト・プレビュー・Web 収集用。実機のスリープアサーションは作らない。
    static func passive(enabled: Bool = true,
                        onlyOnACPower: Bool = true,
                        gracePeriod: TimeInterval = defaultGracePeriod) -> KeepAwake {
        KeepAwake(
            enabled: enabled,
            onlyOnACPower: onlyOnACPower,
            gracePeriod: gracePeriod,
            acquire: { false },
            release: {},
            isOnACPower: { true },
            watchPowerChanges: false
        )
    }

    /// 現在の Mac が電源（AC）接続中かどうかを IOPowerSources で調べる。
    nonisolated static func systemOnACPower() -> Bool {
        guard let snapshot = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let type = IOPSGetProvidingPowerSourceType(snapshot)?.takeRetainedValue() as String? else {
            // バッテリーを持たないデスクトップ Mac など情報がない場合は AC 電源とみなす
            return true
        }
        return type == kIOPSACPowerValue
    }

    /// この Mac 上で Session Desk が現在スリープ防止アサーションを保持しているかを確認する。
    nonisolated static func isSystemAssertionActive(named name: String = assertionName) -> Bool {
        var unmanaged: Unmanaged<CFDictionary>?
        guard IOPMCopyAssertionsByProcess(&unmanaged) == kIOReturnSuccess,
              let byProcess = unmanaged?.takeRetainedValue() as? [AnyHashable: Any] else {
            return false
        }
        for value in byProcess.values {
            guard let assertions = value as? [[String: Any]] else { continue }
            for entry in assertions {
                if entry[kIOPMAssertionNameKey as String] as? String == name,
                   entry[kIOPMAssertionTypeKey as String] as? String == kIOPMAssertionTypePreventUserIdleSystemSleep {
                    return true
                }
            }
        }
        return false
    }

    func update(macWorkingCount: Int, now: Date? = nil) {
        let current = now ?? clock()
        lastWorkingCount = max(0, macWorkingCount)

        guard enabled else {
            cancelGrace()
            releaseIfNeeded()
            setState(.disabled)
            return
        }

        if onlyOnACPower && !isOnACPower() {
            cancelGrace()
            releaseIfNeeded()
            setState(lastWorkingCount > 0 ? .pausedOnBattery : .inactive)
            return
        }

        if lastWorkingCount > 0 {
            cancelGrace()
            if !holdingAssertion {
                holdingAssertion = acquireAssertion()
            }
            setState(holdingAssertion ? .active(workingCount: lastWorkingCount) : .inactive)
            return
        }

        // 実行中が 0 件になった場合：すでに防止中なら猶予を置いてから解除する
        if holdingAssertion {
            if gracePeriod <= 0 {
                cancelGrace()
                releaseIfNeeded()
                setState(.inactive)
                return
            }
            let deadline = graceDeadline ?? current.addingTimeInterval(gracePeriod)
            graceDeadline = deadline
            if current >= deadline {
                cancelGrace()
                releaseIfNeeded()
                setState(.inactive)
            } else {
                setState(.gracePeriod(until: deadline))
                scheduleGraceExpiration(remaining: deadline.timeIntervalSince(current))
            }
        } else {
            cancelGrace()
            setState(.inactive)
        }
    }

    func refreshPowerState(now: Date? = nil) {
        update(macWorkingCount: lastWorkingCount, now: now)
    }

    /// アプリ終了・停止時に猶予を待たず即座に解除する。
    func releaseImmediately() {
        cancelGrace()
        releaseIfNeeded()
        powerWatcher?.stop()
        powerWatcher = nil
        setState(enabled ? .inactive : .disabled)
    }

    private func scheduleGraceExpiration(remaining: TimeInterval) {
        guard graceTask == nil else { return }
        let wait = max(0.05, remaining)
        graceTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(wait))
            guard !Task.isCancelled, let self else { return }
            self.graceTask = nil
            self.update(macWorkingCount: self.lastWorkingCount)
        }
    }

    private func cancelGrace() {
        graceTask?.cancel()
        graceTask = nil
        graceDeadline = nil
    }

    private func releaseIfNeeded() {
        guard holdingAssertion else { return }
        holdingAssertion = false
        releaseAssertion()
    }

    private func setState(_ next: SleepPreventionState) {
        guard next != state else { return }
        state = next
        onStateChange?(next)
    }
}
