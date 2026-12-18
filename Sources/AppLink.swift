import Foundation

enum AppLinkError: LocalizedError {
    case sourceMissing, conflict
    var errorDescription: String? {
        switch self {
        case .sourceMissing: "Session Desk.app が見つかりません。"
        case .conflict: "アプリケーションフォルダに別の同名ファイルがあるため、変更しませんでした。"
        }
    }
}

struct AppLink {
    let source: URL
    let directory: URL
    var link: URL { directory.appendingPathComponent("Session Desk.app", isDirectory: false) }

    init(source: URL = Bundle.main.bundleURL,
         directory: URL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications", isDirectory: true)) {
        self.source = source.resolvingSymlinksInPath().standardizedFileURL
        self.directory = directory
    }

    var registered: Bool {
        let files = FileManager.default
        return files.fileExists(atPath: link.path) &&
            link.resolvingSymlinksInPath().standardizedFileURL.path == source.path
    }

    var shouldOffer: Bool {
        source.pathExtension == "app" && !registered && !source.path.hasPrefix("/Applications/")
    }

    // 利用者が「追加」を押したときだけ実行する。実体、別リンク、壊れたリンクのいずれも置換しない。
    func register() throws {
        let files = FileManager.default
        guard source.pathExtension == "app",
              files.isExecutableFile(atPath: source.appendingPathComponent("Contents/MacOS/SessionDesk").path) else {
            throw AppLinkError.sourceMissing
        }
        if registered { return }
        if (try? files.destinationOfSymbolicLink(atPath: link.path)) != nil ||
            (try? files.attributesOfItem(atPath: link.path)) != nil {
            throw AppLinkError.conflict
        }
        try files.createDirectory(at: directory, withIntermediateDirectories: true)
        try files.createSymbolicLink(at: link, withDestinationURL: source)
        guard registered else { throw AppLinkError.sourceMissing }
    }
}
