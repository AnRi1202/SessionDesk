import AppKit
import ApplicationServices

struct GrokSidebar: Sendable {
    enum Access: Equatable, Sendable {
        case permissionRequired, closed, unavailable, available
    }

    let access: Access
    var labels: Set<String> = []

    private static let markers: Set<String> = ["Main Bot", "Working", "Needs attention", "Unread activity"]

    func statuses(for titles: [String]) -> [String: StateTag] {
        let counts = Dictionary(grouping:titles,by:{ $0 }).mapValues(\.count)
        var statuses: [String: StateTag] = [:]
        for label in labels {
            var parts = label.components(separatedBy:", ")
            var markers = Set<String>()
            while parts.count > 1, counts[parts.joined(separator:", ")] == nil,
                  let last = parts.last, Self.markers.contains(last) {
                markers.insert(parts.removeLast())
            }
            let title = cleaned(parts.joined(separator:", "),90)
            guard counts[title] == 1 else { continue }
            if markers.contains("Needs attention") { statuses[title] = .waiting }
            else if markers.contains("Working"), statuses[title] != .waiting { statuses[title] = .working }
            else if markers.contains("Unread activity"), statuses[title] == nil { statuses[title] = .unread }
        }
        return statuses
    }

    static func requestPermission() {
        let options = ["AXTrustedCheckOptionPrompt":true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
    }

    private final class SidebarCache: @unchecked Sendable {
        static let shared = SidebarCache()
        private let lock = NSLock()
        private var pid: pid_t = 0
        private var listNode: AXUIElement?

        func get(pid: pid_t) -> AXUIElement? {
            lock.lock()
            defer { lock.unlock() }
            return self.pid == pid ? listNode : nil
        }

        func set(pid: pid_t, node: AXUIElement?) {
            lock.lock()
            defer { lock.unlock() }
            self.pid = pid
            self.listNode = node
        }
    }

    static func read() -> GrokSidebar {
        guard let bundleID = Provider.grok.bundle,
              let app = NSRunningApplication.runningApplications(withBundleIdentifier:bundleID).first
        else {
            SidebarCache.shared.set(pid:0,node:nil)
            return GrokSidebar(access:.closed)
        }
        guard AXIsProcessTrusted() else { return GrokSidebar(access:.permissionRequired) }

        let pid = app.processIdentifier
        let deadline = DispatchTime.now() + .milliseconds(900)
        if let cached = SidebarCache.shared.get(pid:pid),
           let role: String = attribute(cached,kAXRoleAttribute), role == kAXGroupRole,
           names(cached).contains("Bot list") {
            let labels = buttonLabels(in:cached,before:deadline)
            if !labels.isEmpty {
                return GrokSidebar(access:.available,labels:labels)
            }
        }

        let target = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(target,0.15)
        let windows: [AXUIElement] = attribute(target,kAXWindowsAttribute) ?? []
        var pending = Array(windows.reversed())
        while DispatchTime.now() < deadline, let node = pending.popLast() {
            if let role: String = attribute(node,kAXRoleAttribute), role == kAXGroupRole,
               names(node).contains("Bot list") {
                AXUIElementSetMessagingTimeout(node,0.15)
                SidebarCache.shared.set(pid:pid,node:node)
                let labels = buttonLabels(in:node,before:deadline)
                return GrokSidebar(access:labels.isEmpty ? .unavailable : .available,labels:labels)
            }
            pending.append(contentsOf:children(node).reversed())
        }
        SidebarCache.shared.set(pid:pid,node:nil)
        if !windows.isEmpty {
            // Electron は要求を受けてアクセシビリティツリーを提供する。
            AXUIElementSetAttributeValue(target,"AXManualAccessibility" as CFString,kCFBooleanTrue)
        }
        return GrokSidebar(access:.unavailable)
    }

    private static func buttonLabels(in list: AXUIElement,before deadline: DispatchTime) -> Set<String> {
        var labels = Set<String>()
        var pending = children(list)
        while DispatchTime.now() < deadline, let node = pending.popLast() {
            let role: String? = attribute(node,kAXRoleAttribute)
            if role == kAXButtonRole { labels.formUnion(names(node)) }
            else { pending.append(contentsOf:children(node)) }
        }
        return labels
    }

    private static func names(_ node: AXUIElement) -> [String] {
        [kAXTitleAttribute,kAXDescriptionAttribute].compactMap { attribute(node,$0) }
    }

    private static func children(_ node: AXUIElement) -> [AXUIElement] {
        attribute(node,kAXChildrenAttribute) ?? []
    }

    private static func attribute<T>(_ node: AXUIElement,_ name: String) -> T? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(node,name as CFString,&value) == .success else { return nil }
        return value as? T
    }
}
