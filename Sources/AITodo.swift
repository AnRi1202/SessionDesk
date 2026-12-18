import Foundation

// ~/Documents/obsidian/planning/AI_TODO.md を読み取り専用で解析し、
// Mac・myDesktop のセッション一覧と紐づけて表示用データを組み立てる。

enum AITodoRawState: String, Codable, Equatable, Sendable {
    case pending
    case done
    case blocked
}

enum AITodoStatus: String, Codable, Equatable, Sendable, CaseIterable {
    case inProgress = "処理中"
    case pending = "待機"
    case done = "完了"
    case blocked = "できなかった"
}

struct AITodoTask: Identifiable, Equatable, Codable, Sendable {
    let id: String
    let title: String
    let rawState: AITodoRawState
    var category: String = ""
    var target: String = ""
    var content: String = ""
    var completionCriteria: String = ""
    var results: [String] = []
    var resultPaths: [String] = []
    var reason: String = ""
}

struct AITodoEntry: Identifiable, Equatable, Sendable {
    let task: AITodoTask
    let status: AITodoStatus
    let linkedSessionID: String?
    let linkedSessionTitle: String?
    let linkedSessionMachine: String?
    let linkedSessionStatus: StateTag?
    let linkedSessionApp: Provider?

    var id: String { task.id }
    var primaryResultPath: String? { task.resultPaths.first }
}

struct AITodoSnapshot: Equatable, Sendable {
    var fileURL: URL
    var exists: Bool = false
    var updatedAt: Date?
    var entries: [AITodoEntry] = []

    var pendingCount: Int { entries.filter { $0.status == .pending }.count }
    var inProgressCount: Int { entries.filter { $0.status == .inProgress }.count }
    var doneCount: Int { entries.filter { $0.status == .done }.count }
    var blockedCount: Int { entries.filter { $0.status == .blocked }.count }

    var allowedRevealPaths: Set<String> {
        Set(entries.flatMap { $0.task.resultPaths })
    }
}

enum AITodoParser {
    static func defaultURL(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> URL {
        home.appendingPathComponent("Documents/obsidian/planning/AI_TODO.md")
    }

    static func parse(_ markdown: String, home: URL = FileManager.default.homeDirectoryForCurrentUser) -> [AITodoTask] {
        let lines = markdown.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).map(String.init)
        var inQueue = false
        var tasks: [AITodoTask] = []
        var current: AITodoTask?
        var inResultBlock = false
        var resultIndent = 0
        var fallbackIndex = 0

        func finishCurrent() {
            if var item = current {
                item.resultPaths = extractPaths(from: item.results, home: home)
                tasks.append(item)
                current = nil
            }
            inResultBlock = false
            resultIndent = 0
        }

        for rawLine in lines {
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)

            if trimmed.hasPrefix("## ") {
                let heading = trimmed.dropFirst(3).trimmingCharacters(in: .whitespaces)
                if heading == "キュー" {
                    inQueue = true
                    continue
                } else if inQueue {
                    finishCurrent()
                    break
                }
            }
            guard inQueue else { continue }
            guard !trimmed.isEmpty else { continue }

            let indent = leadingSpaces(rawLine)

            // タスク本体の行: `- [ ] ID | タイトル` / `- [x]` / `- [!]`
            if indent <= 1, let header = parseTaskHeader(trimmed, fallbackIndex: &fallbackIndex) {
                finishCurrent()
                current = header
                continue
            }

            guard current != nil else { continue }

            // 結果ブロック配下の複数行パス（`- 結果:` の下にさらに字下げされた `- /path/...`）
            if inResultBlock && indent > resultIndent && (trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ")) {
                let entry = String(trimmed.dropFirst(2)).trimmingCharacters(in: .whitespaces)
                if !entry.isEmpty {
                    current?.results.append(entry)
                }
                continue
            }

            if trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") {
                let body = String(trimmed.dropFirst(2)).trimmingCharacters(in: .whitespaces)
                if let (field, value) = splitField(body) {
                    inResultBlock = false
                    switch field {
                    case "種類":
                        current?.category = value
                    case "対象":
                        current?.target = value
                    case "内容":
                        current?.content = value
                    case "完了条件":
                        current?.completionCriteria = value
                    case "結果":
                        inResultBlock = true
                        resultIndent = indent
                        if !value.isEmpty {
                            current?.results.append(value)
                        }
                    case "理由":
                        current?.reason = value
                    default:
                        break
                    }
                }
            }
        }

        finishCurrent()
        return tasks
    }

    private static func leadingSpaces(_ line: String) -> Int {
        var count = 0
        for ch in line {
            if ch == " " { count += 1 }
            else if ch == "\t" { count += 2 }
            else { break }
        }
        return count
    }

    private static func parseTaskHeader(_ trimmed: String, fallbackIndex: inout Int) -> AITodoTask? {
        let prefixes: [(String, AITodoRawState)] = [
            ("- [ ] ", .pending),
            ("- [x] ", .done),
            ("- [X] ", .done),
            ("- [!] ", .blocked)
        ]
        guard let matched = prefixes.first(where: { trimmed.hasPrefix($0.0) }) else { return nil }
        let rest = String(trimmed.dropFirst(matched.0.count)).trimmingCharacters(in: .whitespaces)
        guard !rest.isEmpty else { return nil }

        let id: String
        let title: String
        if let pipe = rest.firstIndex(of: "|") {
            let rawID = rest[..<pipe].trimmingCharacters(in: .whitespaces)
            let rawTitle = rest[rest.index(after: pipe)...].trimmingCharacters(in: .whitespaces)
            if !rawID.isEmpty && !rawTitle.isEmpty {
                id = rawID
                title = rawTitle
            } else {
                fallbackIndex += 1
                id = "TODO-\(fallbackIndex)"
                title = rest
            }
        } else {
            fallbackIndex += 1
            id = "TODO-\(fallbackIndex)"
            title = rest
        }
        return AITodoTask(id: id, title: title, rawState: matched.1)
    }

    private static func splitField(_ body: String) -> (String, String)? {
        let known = ["種類", "対象", "内容", "完了条件", "結果", "理由"]
        for name in known {
            if body.hasPrefix(name + ":") {
                let value = String(body.dropFirst(name.count + 1)).trimmingCharacters(in: .whitespaces)
                return (name, value)
            }
            if body.hasPrefix(name + "：") {
                let value = String(body.dropFirst(name.count + 1)).trimmingCharacters(in: .whitespaces)
                return (name, value)
            }
        }
        return nil
    }

    static func extractPaths(from results: [String], home: URL) -> [String] {
        var paths: [String] = []
        var seen = Set<String>()
        for raw in results {
            let candidates = pathCandidates(in: raw, home: home)
            for candidate in candidates where seen.insert(candidate).inserted {
                paths.append(candidate)
            }
        }
        return paths
    }

    private static func pathCandidates(in text: String, home: URL) -> [String] {
        let cleanedText = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanedText.isEmpty else { return [] }

        // 行全体がパス（バッククォート付きを含む）の場合を優先してそのまま扱う
        let unquoted = stripPathDelimiters(cleanedText)
        if let resolved = normalizePath(unquoted, home: home), !unquoted.contains("\n") {
            // 末尾に補足（（…）等）がついていなければそのまま採用
            if !unquoted.contains("（") && !unquoted.contains(" (") {
                return [resolved]
            }
        }

        // 文中に含まれるパス候補を空白・読点区切りで拾う
        var found: [String] = []
        let separators = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "、,（）()"))
        for part in cleanedText.components(separatedBy: separators) {
            let token = stripPathDelimiters(part)
            if let resolved = normalizePath(token, home: home) {
                found.append(resolved)
            }
        }
        return found
    }

    private static func stripPathDelimiters(_ token: String) -> String {
        token.trimmingCharacters(in: CharacterSet(charactersIn: "`\"'<>。.,"))
    }

    private static func normalizePath(_ token: String, home: URL) -> String? {
        guard !token.isEmpty else { return nil }
        if token.hasPrefix("~/") {
            let rel = String(token.dropFirst(2))
            guard !rel.isEmpty else { return nil }
            return home.appendingPathComponent(rel).standardizedFileURL.path
        }
        if token.hasPrefix("/"), token.count > 2, !token.hasPrefix("//") {
            return URL(fileURLWithPath: token).standardizedFileURL.path
        }
        return nil
    }
}

actor AITodoMatcher {
    private struct SessionText: Equatable {
        let title, request, detail: String

        init(_ session: Session) {
            title = session.title
            request = session.request
            detail = session.detail
        }
    }

    private struct CachedScores {
        let text: SessionText
        let scores: [(index: Int, score: Int)]
    }

    private var queries: [Query] = []
    private var cache: [String:CachedScores] = [:]

    func link(tasks: [AITodoTask], sessions: [Session]) -> [AITodoEntry] {
        let currentQueries = tasks.map(Query.init)
        if queries != currentQueries {
            queries = currentQueries
            cache.removeAll()
        }
        guard !tasks.isEmpty else { return [] }
        var previous = cache
        cache = [:]
        cache.reserveCapacity(sessions.count)
        var matches = [(session: Session, score: Int)?](repeating:nil,count:tasks.count)
        for session in sessions where !session.isLink {
            let text = SessionText(session)
            let cached: CachedScores
            if let old = previous.removeValue(forKey:session.id), old.text == text {
                cached = old
            } else {
                cached = CachedScores(text:text,scores:scores(for:text))
            }
            cache[session.id] = cached
            for (index,score) in cached.scores {
                let candidate = (session:session,score:score)
                if let current = matches[index], !Self.isBetter(candidate:candidate,than:current) { continue }
                matches[index] = candidate
            }
        }

        return zip(tasks,matches).map { task, match in
            let best = match?.session
            let status: AITodoStatus
            switch task.rawState {
            case .done:
                status = .done
            case .blocked:
                status = .blocked
            case .pending:
                status = (best?.status.active == true) ? .inProgress : .pending
            }
            return AITodoEntry(
                task: task,
                status: status,
                linkedSessionID: best?.id,
                linkedSessionTitle: best?.title,
                linkedSessionMachine: best?.machine,
                linkedSessionStatus: best?.status,
                linkedSessionApp: best?.app
            )
        }
    }

    private func scores(for text: SessionText) -> [(index: Int, score: Int)] {
        // NFC に揃えてから完全一致で探し、検索語ごとの合成文字の比較を省く。
        let lower = [text.title,text.request,text.detail].joined(separator:"\n")
            .lowercased().precomposedStringWithCanonicalMapping
        let literal = lower as NSString
        var normalized: NSString?
        return queries.enumerated().compactMap { index, query in
            let score = query.score(in:literal,lowered:lower,normalized:&normalized)
            return score > 0 ? (index,score) : nil
        }
    }

    private struct Query: Equatable {
        let id: String?
        let title: String?
        let shortTitle: String?

        init(_ task: AITodoTask) {
            let id = task.id.trimmingCharacters(in:.whitespacesAndNewlines)
                .lowercased().precomposedStringWithCanonicalMapping
            self.id = id.count >= 6 && !id.hasPrefix("todo-") ? id : nil
            let normalized = task.title.lowercased().split(whereSeparator:\.isWhitespace)
                .joined(separator:" ").precomposedStringWithCanonicalMapping
            title = normalized.count >= 6 ? normalized : nil
            shortTitle = AITodoMatcher.primaryTitlePhrase(normalized)
        }

        func score(in text: NSString, lowered: String, normalized: inout NSString?) -> Int {
            if let id, text.range(of:id,options:.literal).location != NSNotFound { return 3 }
            guard title != nil || shortTitle != nil else { return 0 }
            let body = normalized ?? lowered.split(whereSeparator:\.isWhitespace).joined(separator:" ") as NSString
            normalized = body
            if let title, body.range(of:title,options:.literal).location != NSNotFound { return 2 }
            if let shortTitle, body.range(of:shortTitle,options:.literal).location != NSNotFound { return 1 }
            return 0
        }
    }

    private static func isBetter(candidate: (session: Session, score: Int), than current: (session: Session, score: Int)) -> Bool {
        if candidate.score != current.score {
            return candidate.score > current.score
        }
        if candidate.session.status.active != current.session.status.active {
            return candidate.session.status.active
        }
        return candidate.session.updated > current.session.updated
    }

    private static func primaryTitlePhrase(_ normalized: String) -> String? {
        if let idx = normalized.firstIndex(where: { $0 == "（" || $0 == "(" }) {
            let prefix = normalized[..<idx].trimmingCharacters(in: .whitespaces)
            return prefix.count >= 8 ? prefix : nil
        }
        return nil
    }
}

struct AITodoReader: Sendable {
    private var lastStamp: FileStamp?
    private var lastExists = false
    private(set) var tasks: [AITodoTask] = []

    mutating func reloadIfNeeded(url: URL, home: URL = FileManager.default.homeDirectoryForCurrentUser) -> (tasks: [AITodoTask], exists: Bool, updatedAt: Date?, changed: Bool) {
        guard let stamp = FileStamp.read(url) else {
            let changed = lastExists || !tasks.isEmpty
            lastStamp = nil
            lastExists = false
            tasks = []
            return ([], false, nil, changed)
        }
        if lastExists && lastStamp == stamp {
            return (tasks, true, stamp.date, false)
        }
        guard let text = try? String(contentsOf: url, encoding: .utf8) else {
            return (tasks, true, stamp.date, false)
        }
        tasks = AITodoParser.parse(text, home: home)
        lastStamp = stamp
        lastExists = true
        return (tasks, true, stamp.date, true)
    }
}
