import Foundation
import SQLite3

struct BodyMatch: Codable, Sendable {
    let before, match, after: String

    init(text: String, query: String) {
        guard let range = text.range(of:query,options:[.caseInsensitive,.literal]) else {
            before = ""; match = ""; after = ""
            return
        }
        let left = text[..<range.lowerBound], right = text[range.upperBound...]
        before = (left.suffix(40).startIndex == left.startIndex ? "" : "…") + left.suffix(40)
        match = String(text[range])
        after = right.prefix(60) + (right.prefix(60).endIndex != right.endIndex ? "…" : "")
    }
}

// この接続で書き込むのは専用の索引だけ。履歴 DB は Database で開く。
private final class IndexWriter {
    private var db: OpaquePointer?
    init(_ url: URL) throws {
        try FileManager.default.createDirectory(at:url.deletingLastPathComponent(),withIntermediateDirectories:true,
                                                attributes:[.posixPermissions:0o700])
        guard sqlite3_open(url.path,&db) == SQLITE_OK else { throw ReadError.database }
        chmod(url.path,0o600)
        sqlite3_busy_timeout(db,3000)
        try run("PRAGMA journal_mode=WAL")
        try run("CREATE TABLE IF NOT EXISTS files(path TEXT, session TEXT, size INTEGER, stamp TEXT, inode TEXT, offset INTEGER, complete INTEGER, skipping INTEGER, PRIMARY KEY(path,session))")
        try run("CREATE TABLE IF NOT EXISTS messages(id INTEGER PRIMARY KEY, path TEXT, session TEXT)")
        try run("CREATE INDEX IF NOT EXISTS source_messages ON messages(path,session)")
        try run("CREATE VIRTUAL TABLE IF NOT EXISTS body USING fts5(text, tokenize='trigram')")
        try run("""
            CREATE TRIGGER IF NOT EXISTS forget_message AFTER DELETE ON messages BEGIN
                DELETE FROM body WHERE rowid=old.id;
            END
            """)
    }
    deinit { sqlite3_close(db) }

    @discardableResult func run(_ sql: String, _ values: [String] = []) throws -> [[String]] {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db,sql,-1,&stmt,nil) == SQLITE_OK else { throw ReadError.database }
        defer { sqlite3_finalize(stmt) }
        for (i,value) in values.enumerated() {
            guard sqlite3_bind_text(stmt,Int32(i+1),value,-1,unsafeBitCast(-1,to:sqlite3_destructor_type.self)) == SQLITE_OK
            else { throw ReadError.database }
        }
        var rows = [[String]]()
        while true {
            switch sqlite3_step(stmt) {
            case SQLITE_ROW: rows.append((0..<sqlite3_column_count(stmt)).map { String(cString:sqlite3_column_text(stmt,$0)) })
            case SQLITE_DONE: return rows
            default: throw ReadError.database
            }
        }
    }

    func transaction<T>(_ work: () throws -> T) throws -> T {
        try run("BEGIN IMMEDIATE")
        do {
            let result = try work()
            try run("COMMIT")
            return result
        } catch {
            _ = try? run("ROLLBACK")
            throw error
        }
    }
}

struct SearchIndex: Sendable {
    let url: URL
    private let home: URL
    init(home: URL) {
        self.home = home
        url = home.appendingPathComponent("Library/Application Support/Session Desk/search-index.sqlite")
    }

    func rebuild() throws {
        let db = try IndexWriter(url)
        try db.transaction {
            try db.run("DELETE FROM messages")
            try db.run("DELETE FROM files")
        }
    }

    private func sourceFiles(_ local: [Session]) -> [(Session,URL)] {
        var sources = local.flatMap { item in item.bodySources.map { (item,$0) } }
        // 古い Codex DB は rollout_path を持たない。
        let missing = local.filter { item in
            item.channel == .codex && !item.bodySources.contains { FileManager.default.fileExists(atPath:$0.path) }
        }
        let missingIDs = Set(missing.map(\.id))
        sources.removeAll { missingIDs.contains($0.0.id) }
        for (directory,items) in Dictionary(grouping:missing,by:{ $0.codexProfileDirectory ?? home.appendingPathComponent(".codex").path }) {
            let root = URL(fileURLWithPath:directory).appendingPathComponent("sessions")
            let ids = Dictionary(items.map { ($0.key.lowercased(),$0) },uniquingKeysWith:{ first,_ in first })
            let entries = FileManager.default.enumerator(at:root,includingPropertiesForKeys:[.fileResourceTypeKey],options:.skipsHiddenFiles)
            var found = Set<String>()
            while let file = entries?.nextObject() as? URL {
                let type = try? file.resourceValues(forKeys:[.fileResourceTypeKey]).fileResourceType
                if type == .directory && !file.lastPathComponent.allSatisfy(\.isNumber) { entries?.skipDescendants() }
                if type == .regular, file.pathExtension == "jsonl",
                   let item = ids[String(file.deletingPathExtension().lastPathComponent.suffix(36)).lowercased()] {
                    sources.append((item,file))
                    found.insert(item.id)
                }
            }
            let history = URL(fileURLWithPath:directory).appendingPathComponent("thread_history_1.sqlite")
            if FileManager.default.fileExists(atPath:history.path) {
                sources += items.filter { !found.contains($0.id) }.map { ($0,history) }
            }
        }
        return sources
    }

    func update(_ sessions: [Session], progress: @Sendable (Int,Int) async -> Void) async throws {
        let local = sessions.filter { !$0.remote }
        let sources = sourceFiles(local)
        let db = try IndexWriter(url)
        let paths = Dictionary(grouping:sources,by:{ $0.0.id }).mapValues { Set($0.map { $0.1.path }) }
        let visible = Set(local.map(\.id))
        try db.transaction {
            for row in try db.run("SELECT path,session FROM files") {
                if visible.contains(row[1]) ? paths[row[1]]?.contains(row[0]) != true : !FileManager.default.fileExists(atPath:row[0]) {
                    try db.run("DELETE FROM messages WHERE path=? AND session=?",row)
                    try db.run("DELETE FROM files WHERE path=? AND session=?",row)
                }
            }
        }
        var failures = 0
        var lastProgress = -20
        for (i,source) in sources.enumerated() {
            try Task.checkCancellation()
            do {
                // 変更のないファイルは書き込みトランザクションを開始せずに飛ばす。
                let signature = try SourceSignature(item:source.0,file:source.1)
                if signature.isComplete(try indexedFile(db,key:[source.1.path,source.0.id])) { continue }
                if i - lastProgress >= 20 {
                    await progress(i,sources.count)
                    lastProgress = i
                }
                while try db.transaction({ try batch(db,item:source.0,file:source.1) }) {
                    try Task.checkCancellation()
                    await Task.yield()
                }
            } catch is CancellationError { throw CancellationError() }
            catch { failures += 1 }
        }
        if failures > 0 { throw ReadError.database }
        await progress(sources.count,sources.count)
    }

    private struct SourceSignature {
        let stamp: FileStamp
        let modified: String
        let database: Bool

        init(item: Session, file: URL) throws {
            guard let stamp = FileStamp.read(file) else { throw ReadError.missing }
            self.stamp = stamp
            database = item.channel == .gravity || file.pathExtension == "sqlite"
            var modified = "\(stamp.sec)/\(stamp.nsec)"
            if database, let wal = FileStamp.read(file.path + "-wal") {
                modified += "/\(wal.sec)/\(wal.nsec)/\(wal.size)"
            }
            self.modified = modified
        }

        func isComplete(_ row: [String]?) -> Bool {
            guard let row else { return false }
            return row[0] == String(stamp.size) && row[1] == modified &&
                row[2] == String(stamp.inode) && row[4] == "1"
        }
    }

    private func indexedFile(_ db: IndexWriter, key: [String]) throws -> [String]? {
        try db.run("SELECT size,stamp,inode,offset,complete,skipping FROM files WHERE path=? AND session=?",key).first
    }

    private func batch(_ db: IndexWriter, item: Session, file: URL) throws -> Bool {
        let signature = try SourceSignature(item:item,file:file)
        let stamp = signature.stamp, modified = signature.modified, database = signature.database
        let key = [file.path,item.id]
        let old = try indexedFile(db,key:key)
        if signature.isComplete(old) { return false }
        let size = String(stamp.size), inode = String(stamp.inode)
        var offset = Int64(old?[3] ?? "") ?? 0
        var skipping = old?[5] == "1"
        if let old, database || old[2] != inode || stamp.size < (Int64(old[0]) ?? 0) || (old[0] == size && old[1] != modified) {
            try db.run("DELETE FROM messages WHERE path=? AND session=?",key)
            offset = 0
            skipping = false
        }
        func insert(_ text: String) throws {
            guard !text.isEmpty else { return }
            try db.run("INSERT INTO messages(path,session) VALUES(?,?)",key)
            try db.run("INSERT INTO body(rowid,text) VALUES(last_insert_rowid(),?)",[maskedBody(text)])
        }
        var more = false
        if database {
            let history = try Database(file)
            if item.channel == .gravity {
                try history.forEachRow("SELECT user_body,agent_body FROM conversations_fts WHERE conversation_id=? AND chunk_index>=0 ORDER BY chunk_index",id:item.key) { row in
                    try Task.checkCancellation()
                    for text in row { try insert(text) }
                }
            } else {
                try history.forEachRow("""
                    SELECT item_type,item_json FROM thread_items WHERE thread_id=?
                    AND item_type IN ('userMessage','agentMessage') ORDER BY rollout_ordinal
                    """,id:item.key) { row in
                    try Task.checkCancellation()
                    guard let message = try? JSONSerialization.jsonObject(with:Data(row[1].utf8)) as? Object else { return }
                    if row[0] == "agentMessage" { try insert(message["text"] as? String ?? "") }
                    else {
                        for block in message["content"] as? [Object] ?? [] {
                            if let text = block["text"] as? String { try insert(text) }
                        }
                    }
                }
            }
            offset = stamp.size
        } else {
            let handle = try FileHandle(forReadingFrom:file)
            defer { try? handle.close() }
            try handle.seek(toOffset:UInt64(offset))
            var line = Data(), position = offset
            let boundary = offset + 256 * 1024
            while position < stamp.size {
                try Task.checkCancellation()
                guard let data = try handle.read(upToCount:Int(min(65536,stamp.size-position))), !data.isEmpty else { break }
                for part in data.split(separator:10,omittingEmptySubsequences:false).dropLast() {
                    position += Int64(part.count) + 1
                    if !skipping && line.count + part.count <= 8 * 1024 * 1024 {
                        line.append(part)
                        if let row = try? JSONSerialization.jsonObject(with:line) as? Object { try insert(Self.body(row)) }
                    }
                    offset = position
                    line.removeAll(keepingCapacity:true)
                    skipping = false
                }
                let tail = data.suffix(from:data.lastIndex(of:10).map { $0+1 } ?? data.startIndex)
                position += Int64(tail.count)
                if line.count + tail.count > 8 * 1024 * 1024 { skipping = true }
                if skipping {
                    line.removeAll()
                    offset = position
                } else {
                    line.append(tail)
                }
                if offset >= boundary { more = offset < stamp.size; break }
            }
            if position == stamp.size, !line.isEmpty, !skipping,
               let row = try? JSONSerialization.jsonObject(with:line) as? Object {
                try insert(Self.body(row))
                offset = position
                more = false
            }
        }
        try db.run("INSERT OR REPLACE INTO files(path,session,size,stamp,inode,offset,complete,skipping) VALUES(?,?,?,?,?,?,?,?)",
                   key + [size,modified,inode,String(offset),more ? "0" : "1",skipping ? "1" : "0"])
        return more
    }

    private static func body(_ row: Object) -> String {
        let type = row["type"] as? String
        guard row["isMeta"] as? Bool != true, row["isSidechain"] as? Bool != true else { return "" }
        let message: Object
        if type == "response_item" {
            guard let payload = row["payload"] as? Object, payload["type"] as? String == "message" else { return "" }
            message = payload
        } else if type == "event_msg", let payload = row["payload"] as? Object {
            guard ["user_message","agent_message"].contains(payload["type"] as? String ?? "") else { return "" }
            return payload["message"] as? String ?? ""
        } else {
            guard let nested = row["message"] as? Object else { return "" }
            message = nested
        }
        let role = message["role"] as? String ?? row["role"] as? String ?? type
        guard role == "user" || role == "assistant" else { return "" }
        if let text = message["content"] as? String { return text }
        return (message["content"] as? [Object] ?? []).compactMap {
            ["text","input_text","output_text"].contains($0["type"] as? String ?? "") ? $0["text"] as? String : nil
        }.joined(separator:"\n")
    }

    func search(_ query: String, previews: Bool) throws -> [String:BodyMatch] {
        let term = query.trimmingCharacters(in:.whitespacesAndNewlines)
        guard !term.isEmpty, term.count <= 500, FileManager.default.fileExists(atPath:url.path) else { return [:] }
        let long = term.unicodeScalars.count >= 3
        let predicate = long ? "body MATCH ?" : "text LIKE ? ESCAPE '\\'"
        let value = long ? "\"" + term.replacingOccurrences(of:"\"",with:"\"\"") + "\""
            : "%" + term.replacingOccurrences(of:"\\",with:"\\\\").replacingOccurrences(of:"%",with:"\\%")
                .replacingOccurrences(of:"_",with:"\\_") + "%"
        let rows = try Database(url).rows("SELECT session,\(previews ? "text" : "''"),max(body.rowid) FROM body JOIN messages ON messages.id=body.rowid WHERE \(predicate) GROUP BY session",id:value)
        return Dictionary(uniqueKeysWithValues:rows.map { ($0[0],BodyMatch(text:$0[1],query:term)) })
    }
}
