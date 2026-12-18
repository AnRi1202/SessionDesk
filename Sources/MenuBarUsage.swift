import SwiftUI

enum MenuBarService: String, CaseIterable {
    case codex = "Codex"
    case claude = "Claude"
    case antigravity = "Antigravity"
    case cursor = "Cursor"

    @MainActor
    var brandImage: NSImage? {
        Self.brandImages[self]
    }

    @MainActor private static let brandImages: [Self:NSImage] = {
        let symbols: [Self:String] = [
            .codex:"terminal", .claude:"text.bubble", .antigravity:"chevron.up.circle", .cursor:"cursorarrow"
        ]
        var images: [Self:NSImage] = [:]
        for (service, symbol) in symbols {
            images[service] = NSImage(systemSymbolName:symbol,accessibilityDescription:service.rawValue)
        }
        return images
    }()

}

struct MenuBarServiceSettings: View {
    @ObservedObject var usage: MenuBarUsage

    var body: some View {
        Menu("メニューバーに表示") {
            ForEach(MenuBarService.allCases,id:\.self) { service in
                Toggle(service.rawValue,isOn:Binding(get:{ usage.visible.contains(service) },set:{ shown in
                    if shown { usage.visible.insert(service) }
                    else { usage.visible.remove(service) }
                }))
            }
        }
    }
}

@MainActor
final class MenuBarUsage: ObservableObject {
    private static let defaultsKey = "menuBarVisibleServices"
    static let cursorUsageURL = URL(string:"https://cursor.com/dashboard?tab=usage")!

    @Published var visible: Set<MenuBarService> {
        didSet {
            defaults.set(MenuBarService.allCases.filter(visible.contains).map(\.rawValue),forKey:Self.defaultsKey)
            if visible.contains(.antigravity) && !oldValue.contains(.antigravity) { refresh(force:true) }
        }
    }
    var onAntigravityUsage: (([Quota]) -> Void)?
    @Published private(set) var antigravity: [Quota]? {
        didSet { if let antigravity { onAntigravityUsage?(antigravity) } }
    }
    private let defaults: UserDefaults
    private let loadAntigravity: @Sendable () async -> [Quota]
    private var nextRefresh = Date.distantPast
    private var refreshing = false

    init(defaults: UserDefaults = .standard, loadAntigravity: @escaping @Sendable () async -> [Quota] = AntigravityUsage.load) {
        self.defaults = defaults
        self.loadAntigravity = loadAntigravity
        visible = Set(defaults.stringArray(forKey:Self.defaultsKey)?.compactMap(MenuBarService.init(rawValue:))
                      ?? MenuBarService.allCases)
    }

    func refresh(force: Bool = false, dashboard: Bool = false) {
        guard dashboard || visible.contains(.antigravity), !refreshing, force || Date() >= nextRefresh else { return }
        refreshing = true
        nextRefresh = Date().addingTimeInterval(300)
        Task {
            antigravity = await loadAntigravity()
            refreshing = false
        }
    }

    var antigravitySummary: Quota {
        let meters = (antigravity ?? []).flatMap(\.meters)
        let tightest = ["5時間","週"].compactMap { name in
            meters.filter { $0.name == name && $0.used != nil }.max { ($0.used ?? 0) < ($1.used ?? 0) }
        }
        let note = antigravity == nil ? "取得中" : tightest.isEmpty ? "使用量を取得できません" : "各時間枠で最も消費が進んだモデルグループの使用量"
        return Quota(name:"Antigravity",meters:tightest,observed:0,note:note)
    }

    func summary(_ accounts: [Quota]) -> [Quota] {
        MenuBarService.allCases.filter(visible.contains).map { service in
            if service == .antigravity {
                return antigravitySummary
            }
            return accounts.first { $0.name == service.rawValue }
                ?? Quota(name:service.rawValue,meters:[],observed:0,note:service == .cursor ? "取得中…" : "使用量の記録なし")
        }
    }
}
