import SwiftUI

extension Color {
    static let lagoon = Color(nsColor:NSColor(name:nil) { appearance in
        appearance.bestMatch(from:[.darkAqua,.aqua]) == .darkAqua ?
            NSColor(red:0.31,green:0.87,blue:0.76,alpha:1) : NSColor(red:0.01,green:0.42,blue:0.39,alpha:1)
    })
    static let paper = Color(nsColor:.textBackgroundColor)
    static let panel = Color(nsColor:NSColor(name:nil) { appearance in
        appearance.bestMatch(from:[.darkAqua,.aqua]) == .darkAqua ?
            NSColor(white:0.13,alpha:1) : NSColor(red:0.956,green:0.965,blue:0.966,alpha:1)
    })
    static let rule = Color.primary.opacity(0.09)
}

extension View {
    func sessionHighlight(in desk: Desk, for sessionID: String?, hovered: Bool = false) -> some View {
        modifier(SessionHighlight(desk:desk,sessionID:sessionID,hovered:hovered))
    }
}

private struct SessionHighlight: ViewModifier {
    let desk: Desk
    let sessionID: String?
    let hovered: Bool
    @ViewState private var active: Bool

    init(desk: Desk, sessionID: String?, hovered: Bool) {
        self.desk = desk
        self.sessionID = sessionID
        self.hovered = hovered
        _active = ViewState(initialValue:sessionID != nil && desk.lastOpenedSessionID == sessionID)
    }

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius:8)
        let fill = active ? 0.14 : (hovered ? 0.055 : 0)
        content.background(Color.lagoon.opacity(fill),in:shape)
            .overlay {
                if active {
                    shape.strokeBorder(Color.lagoon.opacity(0.65))
                        .allowsHitTesting(false).accessibilityHidden(true)
                }
            }
            .accessibilityAddTraits(active ? .isSelected : [])
            .onReceive(desk.$lastOpenedSessionID) { id in
                active = sessionID != nil && sessionID == id
            }
    }
}

private func rasterizeIcon(_ image: NSImage, pixels: Int = 128) -> CGImage? {
    let size = NSSize(width:pixels,height:pixels)
    guard let rep = NSBitmapImageRep(bitmapDataPlanes:nil,pixelsWide:pixels,pixelsHigh:pixels,
                                     bitsPerSample:8,samplesPerPixel:4,hasAlpha:true,isPlanar:false,
                                     colorSpaceName:.deviceRGB,bytesPerRow:0,bitsPerPixel:0) else { return nil }
    rep.size = size
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep:rep)
    NSGraphicsContext.current?.imageInterpolation = .high
    image.draw(in:NSRect(origin:.zero,size:size),from:.zero,operation:.copy,fraction:1)
    NSGraphicsContext.restoreGraphicsState()
    return rep.cgImage
}

@MainActor private let brandIcon: CGImage? = {
    #if PREVIEW
    let image = NSImage(contentsOfFile:"SessionDesk.png")
    #else
    let image = NSApp.applicationIconImage
    #endif
    return image.flatMap { rasterizeIcon($0,pixels:96) }
}()

struct Brand: View {
    var body: some View {
        Group {
            if let image = brandIcon {
                Image(decorative:image,scale:2).resizable().interpolation(.high)
            } else {
                Color.clear
            }
        }.frame(width:30,height:30).accessibilityHidden(true)
    }
}

@MainActor private let icons: [Provider:CGImage] = {
    var cache: [Provider:CGImage] = [:]
    for app in Provider.allCases {
        if let url = Launcher.application(app),
           let cg = rasterizeIcon(NSWorkspace.shared.icon(forFile:url.path),pixels:128) {
            cache[app] = cg
        }
    }
    if let cursor = MenuBarService.cursor.brandImage.flatMap({ rasterizeIcon($0,pixels:128) }) {
        cache[.cursor] = cursor
    }
    #if PREVIEW
    for (app,name) in [(Provider.grok,"Grok Bot.app/Contents/Resources/icon.icns"),
                       (.codex,"ChatGPT.app/Contents/Resources/electron.icns"),
                       (.claude,"Claude.app/Contents/Resources/electron.icns")] {
        if let image = NSImage(contentsOfFile:"/Applications/" + name),
           let cg = rasterizeIcon(image,pixels:128) {
            cache[app] = cg
        }
    }
    #endif
    return cache
}()

struct AppIcon: View {
    let app: Provider
    let size: CGFloat
    var body: some View {
        Group {
            if let image = icons[app] {
                Image(decorative:image,scale:2).resizable().interpolation(.high)
            } else {
                ZStack {
                    RoundedRectangle(cornerRadius:size*0.25).fill(app == .gravity ? .blue.opacity(0.12) : Color.rule)
                    Image(systemName:app == .gravity ? "chevron.up" : "bubble.left")
                        .font(.system(size:size*0.5,weight:.bold))
                        .foregroundStyle(app == .gravity ? Color.blue : .secondary)
                }.padding(size*0.065)
            }
        }.frame(width:size,height:size)
    }
}

extension StateTag {
    var tint: Color {
        switch self {
        case .working: .lagoon
        case .unread: .blue
        case .check, .waiting: .orange
        case .failed: .red
        default: .secondary
        }
    }
}

struct StatusLabel: View {
    let item: Session
    var body: some View {
        let state = item.status
        HStack(spacing:5) {
            if state == .working { Image(systemName:"waveform") }
            else if state == .waiting { Image(systemName:"bell.fill") }
            else if state == .replied { Image(systemName:"checkmark") }
            else { Circle().frame(width:5,height:5) }
            Text(item.statusLabel).fontWeight(.medium)
        }.font(.system(size:11)).foregroundStyle(state.tint).fixedSize()
    }
}

struct ToolButton: View {
    let symbol: String
    let tip: String
    var active = false
    var nativeHelp = true
    let action: () -> Void
    @ViewState private var hover = false

    var body: some View {
        Button(action:action) {
            Image(systemName:symbol).font(.system(size:14,weight:.medium))
                .frame(width:28,height:28)
                .foregroundStyle(active ? Color.lagoon : hover ? Color.primary : Color.secondary)
                .background(hover ? Color.rule : Color.clear,in:RoundedRectangle(cornerRadius:7))
                .contentShape(Rectangle())
        }.buttonStyle(.plain).help(nativeHelp ? tip : "").accessibilityLabel(tip).onHover { hover = $0 }
    }
}

struct ToolbarHelp: ViewModifier {
    let title: String
    var detail: String? = nil
    @ViewState private var hovered = false

    func body(content: Content) -> some View {
        content
            .onHover { hovered = $0 }
            .overlay(alignment:.bottomTrailing) {
                if hovered {
                    VStack(alignment:.leading,spacing:3) {
                        Text(title).font(.system(size:12,weight:.semibold))
                        if let detail {
                            Text(detail).font(.system(size:11)).foregroundStyle(.secondary)
                        }
                    }.fixedSize().padding(.horizontal,9).padding(.vertical,6)
                        .background(Color.paper,in:RoundedRectangle(cornerRadius:7))
                        .overlay(RoundedRectangle(cornerRadius:7).stroke(Color.rule))
                        .shadow(color:.black.opacity(0.22),radius:5,y:2)
                        .frame(height:0,alignment:.top).offset(y:5)
                        .allowsHitTesting(false).accessibilityHidden(true)
                }
            }
            .zIndex(hovered ? 1 : 0)
    }
}

private final class RelativeFormatters: @unchecked Sendable {
    static let shared = RelativeFormatters()
    private let lock = NSLock()
    private let sameYear: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "M/d"
        return f
    }()
    private let otherYear: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yy/M/d"
        return f
    }()

    func format(_ date: Date, sameYear isSameYear: Bool) -> String {
        lock.lock()
        defer { lock.unlock() }
        return (isSameYear ? sameYear : otherYear).string(from:date)
    }
}

func relative(_ date: Date, _ now: Date) -> String {
    let seconds = max(Int(now.timeIntervalSince(date)),0)
    if seconds < 60 { return "たった今" }
    if seconds < 3600 { return "\(seconds/60)分前" }
    if seconds < 86400 { return "\(seconds/3600)時間前" }
    let sameYear = Calendar.current.isDate(date,equalTo:now,toGranularity:.year)
    return RelativeFormatters.shared.format(date,sameYear:sameYear)
}

// Command Line Tools 単体でも、SwiftUI のプロパティラッパーを明示してビルドする。
typealias ViewState<Value> = SwiftUI.State<Value>
