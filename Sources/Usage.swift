import Foundation
import Darwin

// アカウントごとの使用量表示。ローカルのファイルだけを読み、通信も認証情報の読み取りもしない。
// CodexBar には依存しない。Linux版の linux/usage.py と同じ規則で読む。
//   Codex   ~/.codex/sessions の rollout。session_meta の creator_account_id でアカウントを分け、
//           token_count イベントの rate_limits から最新の値を取る
//   Claude  linux/statusline.py がアカウントごとに保存した rate_limits と、会話ログに残る上限到達の記録

struct Meter: Equatable, Sendable, Identifiable {
    var name: String
    var used: Double?
    var resets: Double
    /// 枠の長さ（分）。わからないときは名前から推定する
    var window: Double = 0
    var id: String { name }

    var minutes: Double {
        if window > 0 { return window }
        if name.hasPrefix("5時間") { return 300 }
        if name.hasPrefix("週") { return 10080 }
        return 0
    }

    /// 残りの割合
    var remaining: Double? { used.map { max(0,100-$0) } }
}

/// 枠を均等に使う場合の使用率と、実際の使用率を比べる
struct Pace: Equatable, Sendable {
    enum Direction: Equatable, Sendable {
        case faster, steady, slower

        var symbol: String {
            switch self {
            case .faster: "↑"
            case .steady: "="
            case .slower: "↓"
            }
        }
    }

    var expected: Double
    /// 使用率 − 経過割合。正なら予定より使いすぎ
    var delta: Double
    /// このペースで上限に達する時刻。リセットまで持つなら nil
    var runsOut: Double?

    var direction: Direction {
        if delta >= 3 { return .faster }
        if delta <= -3 { return .slower }
        return .steady
    }
}

struct Quota: Equatable, Sendable, Identifiable {
    var name: String
    var meters: [Meter]
    var observed: Double
    var plan = ""
    var note = ""
    var blockedUntil = 0.0
    /// アカウントの識別子（Codex は creator_account_id、Claude は accountUuid）
    var account = ""
    /// 既定の表示名（メールアドレス）。利用者が付けた名前があればそちらを使う
    var label = ""
    /// ワークスペースや組織の名前
    var workspace = ""
    var profile: AccountProfile?
    var id: String { name + "/" + account }
    /// 最も厳しい枠の使用率
    var peak: Double? { meters.compactMap(\.used).max() }
}

struct UsageAlert: Sendable {
    let title, body: String
    var sourceID: String? = nil
}

extension Quota {
    func exhausted(at now: Double) -> Bool {
        if meters.contains(where:{ ($0.used ?? 0) >= 100 && ($0.resets == 0 || $0.resets > now) }) { return true }
        guard note.hasPrefix("上限到達") else { return false }
        if blockedUntil > 0 { return blockedUntil > now }
        return observed >= now - 86400 && !meters.contains { $0.resets > 0 && $0.resets <= now }
    }
}

enum Usage {
    static func cache(home: URL) -> URL {
        let base = ProcessInfo.processInfo.environment["XDG_CACHE_HOME"].map { URL(fileURLWithPath:$0) }
            ?? home.appendingPathComponent(".cache")
        return base.appendingPathComponent("session-desk/claude-rate-limits.json")
    }

    static func windowName(_ minutes: Double?) -> String {
        guard let minutes, minutes > 0 else { return "枠" }
        if minutes <= 360 { return "\(Int((minutes/60).rounded()))時間" }
        if minutes >= 10000 { return "週" }
        return "\(Int((minutes/1440).rounded()))日"
    }

    private struct RawMeter: Sendable {
        let name: String
        let rawUsed: Double?
        let resets: Double
        let window: Double

        func meter(now: Double) -> Meter {
            let value = rawUsed.flatMap { percent in
                percent.isFinite && percent >= 0 && (resets <= 0 || resets > now) ? min(percent,100) : nil
            }
            return Meter(name:name,used:value,resets:resets,window:window)
        }
    }

    private struct RawCodexRollout: Sendable {
        let stamp: FileStamp
        let creator: String
        let observed: Double
        let meters: [RawMeter]
        let plan: String
        let note: String
        let label: String
    }

    private final class UsageCache: @unchecked Sendable {
        static let shared = UsageCache()
        let lock = NSLock()
        var codexRollouts = [String:RawCodexRollout]()
        var codexCreators = [String:(stamp: FileStamp, creator: String)]()
        var claudeBlocks = [String:(stamp: FileStamp, blocked: Double)]()
        var codexAuth = [String:(stamp: FileStamp?, value: (String,Identity)?)]()
        var claudeAuth = [String:(stamp: FileStamp?, value: (String,String,String)?)]()
        var managedHomes = [String:(stamp: FileStamp?, value: [String:URL])]()
        var codexDBAccounts = [String:(stamp: SQLiteStamp?, value: [String])]()

        let isoFractional: ISO8601DateFormatter = {
            let f = ISO8601DateFormatter()
            f.formatOptions = [.withInternetDateTime,.withFractionalSeconds]
            return f
        }()
        let isoBasic: ISO8601DateFormatter = {
            let f = ISO8601DateFormatter()
            f.formatOptions = [.withInternetDateTime]
            return f
        }()
        let hhmm: DateFormatter = {
            let f = DateFormatter()
            f.dateFormat = "HH:mm"
            return f
        }()
        let mmddhhmm: DateFormatter = {
            let f = DateFormatter()
            f.dateFormat = "MM/dd HH:mm"
            return f
        }()
        let mdhhmm: DateFormatter = {
            let f = DateFormatter()
            f.dateFormat = "M/d HH:mm"
            return f
        }()

        func reset() {
            lock.lock()
            defer { lock.unlock() }
            codexRollouts.removeAll()
            codexCreators.removeAll()
            claudeBlocks.removeAll()
            codexAuth.removeAll()
            claudeAuth.removeAll()
            managedHomes.removeAll()
            codexDBAccounts.removeAll()
        }
    }

    static func resetCache() {
        UsageCache.shared.reset()
    }

    static func cachedManagedHomes(for file: URL) -> [String:URL]? {
        let stamp = FileStamp.read(file)
        let cache = UsageCache.shared
        cache.lock.lock()
        defer { cache.lock.unlock() }
        if let entry = cache.managedHomes[file.path], entry.stamp == stamp { return entry.value }
        return nil
    }

    static func storeManagedHomes(_ value: [String:URL], for file: URL) {
        let stamp = FileStamp.read(file)
        let cache = UsageCache.shared
        cache.lock.lock()
        defer { cache.lock.unlock() }
        cache.managedHomes[file.path] = (stamp,value)
    }

    static func cachedClaudeIdentity(for file: URL) -> (String,String,String)?? {
        let stamp = FileStamp.read(file)
        let cache = UsageCache.shared
        cache.lock.lock()
        defer { cache.lock.unlock() }
        if let entry = cache.claudeAuth[file.path], entry.stamp == stamp { return .some(entry.value) }
        return nil
    }

    static func storeClaudeIdentity(_ value: (String,String,String)?, for file: URL) {
        let stamp = FileStamp.read(file)
        let cache = UsageCache.shared
        cache.lock.lock()
        defer { cache.lock.unlock() }
        cache.claudeAuth[file.path] = (stamp,value)
    }

    static func cachedCodexDBAccounts(for file: URL) -> [String]? {
        let stamp = SQLiteStamp.read(file)
        let cache = UsageCache.shared
        cache.lock.lock()
        defer { cache.lock.unlock() }
        if let entry = cache.codexDBAccounts[file.path], entry.stamp == stamp { return entry.value }
        return nil
    }

    static func storeCodexDBAccounts(_ value: [String], for file: URL) {
        let stamp = SQLiteStamp.read(file)
        let cache = UsageCache.shared
        cache.lock.lock()
        defer { cache.lock.unlock() }
        cache.codexDBAccounts[file.path] = (stamp,value)
    }

    private static func fastISO8601(_ s: String) -> Double? {
        let bytes = Array(s.utf8)
        let n = bytes.count
        guard n >= 20, bytes[4] == 45, bytes[7] == 45, (bytes[10] == 84 || bytes[10] == 32),
              bytes[13] == 58, bytes[16] == 58 else { return nil }
        func digits(_ start: Int, _ count: Int) -> Int? {
            var v = 0
            for i in start..<(start + count) {
                let c = bytes[i]
                guard c >= 48 && c <= 57 else { return nil }
                v = v * 10 + Int(c - 48)
            }
            return v
        }
        guard let year = digits(0,4), let month = digits(5,2), let day = digits(8,2),
              let hour = digits(11,2), let minute = digits(14,2), let second = digits(17,2),
              month >= 1 && month <= 12, day >= 1 && day <= 31 else { return nil }
        var i = 19
        var fraction = 0.0
        if i < n && bytes[i] == 46 {
            i += 1
            var scale = 0.1
            while i < n && bytes[i] >= 48 && bytes[i] <= 57 {
                fraction += Double(bytes[i] - 48) * scale
                scale *= 0.1
                i += 1
            }
        }
        var tzOffset = 0
        if i == n - 1 && (bytes[i] == 90 || bytes[i] == 122) {
            tzOffset = 0
        } else if i + 6 == n && (bytes[i] == 43 || bytes[i] == 45) && bytes[i + 3] == 58,
                  let tzH = digits(i + 1,2), let tzM = digits(i + 4,2) {
            let sign = bytes[i] == 43 ? 1 : -1
            tzOffset = sign * (tzH * 3600 + tzM * 60)
        } else {
            return nil
        }
        var t = tm()
        t.tm_year = Int32(year - 1900)
        t.tm_mon = Int32(month - 1)
        t.tm_mday = Int32(day)
        t.tm_hour = Int32(hour)
        t.tm_min = Int32(minute)
        t.tm_sec = Int32(second)
        let whole = timegm(&t)
        return Double(whole - tzOffset) + fraction
    }

    static func epoch(_ value: Any?) -> Double {
        if let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() {
            let v = n.doubleValue
            return v / (v > 1e11 ? 1000 : 1)
        }
        if let s = value as? String, !s.isEmpty {
            if let fast = fastISO8601(s) { return fast }
            if let v = Double(s) { return epoch(NSNumber(value:v)) }
            let cache = UsageCache.shared
            cache.lock.lock()
            defer { cache.lock.unlock() }
            if let d = cache.isoFractional.date(from:s) { return d.timeIntervalSince1970 }
            if let d = cache.isoBasic.date(from:s) { return d.timeIntervalSince1970 }
        }
        return 0
    }

    static func meter(_ name: String, _ used: Any?, _ resets: Any?, now: Double, window: Double = 0) -> Meter {
        let stamp = epoch(resets)
        let number = (used as? NSNumber).flatMap { CFGetTypeID($0) == CFBooleanGetTypeID() ? nil : $0.doubleValue }
            ?? (used as? String).flatMap(Double.init)
        let value = number.flatMap { percent in
            percent.isFinite && percent >= 0 && (stamp <= 0 || stamp > now) ? min(percent,100) : nil
        }
        return Meter(name:name,used:value,resets:stamp,window:window)
    }

    static func tail(_ url: URL, size: Int = 262144) -> [Data] {
        guard let handle = try? FileHandle(forReadingFrom:url) else { return [] }
        defer { try? handle.close() }
        guard let end = try? handle.seekToEnd() else { return [] }
        let start = end > UInt64(size) ? end - UInt64(size) : 0
        try? handle.seek(toOffset:start)
        var lines = (try? handle.readToEnd() ?? Data())?.split(separator:0x0A) ?? []
        if start > 0, !lines.isEmpty { lines.removeFirst() }
        return lines
    }

    private static func json(_ line: Data) -> [String:Any]? {
        (try? JSONSerialization.jsonObject(with:line)) as? [String:Any]
    }

    private static func modified(_ url: URL) -> Double {
        FileStamp.read(url).map { Double($0.sec) + Double($0.nsec) / 1_000_000_000 } ?? 0
    }

    private static func children(_ url: URL) -> [URL] {
        (try? FileManager.default.contentsOfDirectory(at:url,includingPropertiesForKeys:nil)) ?? []
    }

    static let days = 14.0

    private static func meterSortKey(_ name: String, minutes: Double) -> (Int, Double) {
        if name == "5時間" { return (0, 300) }
        if name.hasPrefix("5時間") { return (1, minutes > 0 ? minutes : 300) }
        if name == "週" { return (2, 10080) }
        if name.hasPrefix("週") { return (3, minutes > 0 ? minutes : 10080) }
        if minutes > 0 { return (4, minutes) }
        return (5, .greatestFiniteMagnitude)
    }

    static func orderedMeters(_ meters: [Meter]) -> [Meter] {
        meters.enumerated().sorted { lhs, rhs in
            let a = meterSortKey(lhs.element.name, minutes: lhs.element.minutes)
            let b = meterSortKey(rhs.element.name, minutes: rhs.element.minutes)
            if a != b { return a < b }
            return lhs.offset < rhs.offset
        }.map(\.element)
    }

    private static func rawCodexMeters(_ limits: [String:Any]) -> ([RawMeter], String, String) {
        let parsed = ["primary","secondary"].compactMap { limits[$0] as? [String:Any] }.map { entry -> RawMeter in
            let win = (entry["window_minutes"] as? NSNumber)?.doubleValue ?? 0
            let used = entry["used_percent"]
            let number = (used as? NSNumber).flatMap { CFGetTypeID($0) == CFBooleanGetTypeID() ? nil : $0.doubleValue }
                ?? (used as? String).flatMap(Double.init)
            return RawMeter(name:windowName((entry["window_minutes"] as? NSNumber)?.doubleValue),
                            rawUsed:number,resets:epoch(entry["resets_at"]),window:win)
        }
        let meters = parsed.enumerated().sorted { lhs, rhs in
            let a = meterSortKey(lhs.element.name, minutes: lhs.element.window)
            let b = meterSortKey(rhs.element.name, minutes: rhs.element.window)
            if a != b { return a < b }
            return lhs.offset < rhs.offset
        }.map(\.element)
        var note = ""
        if let credits = limits["credits"] as? [String:Any], let balance = credits["balance"], !(balance is NSNull) {
            let text = "\(balance)"
            if !text.isEmpty && text != "0" { note = "クレジット " + text }
        }
        if let reached = limits["rate_limit_reached_type"], !(reached is NSNull) { note = "上限到達" }
        let plan = limits["plan_type"] as? String ?? ""
        return (meters,plan,note)
    }

    static func codex(directory: URL, now: Double) -> [Quota] {
        // 年/月/日 のフォルダを新しい順にたどり、直近14日間の rollout を新しい順に見る
        let cutoff = now - days * 86400
        var stamped = [(URL,FileStamp,Double)]()
        let years = children(directory.appendingPathComponent("sessions")).sorted { $0.lastPathComponent > $1.lastPathComponent }
        outer: for year in years {
            for month in children(year).sorted(by: { $0.lastPathComponent > $1.lastPathComponent }) {
                for day in children(month).sorted(by: { $0.lastPathComponent > $1.lastPathComponent }) {
                    let found = children(day).filter { $0.lastPathComponent.hasPrefix("rollout-") && $0.pathExtension == "jsonl" }
                    var allOld = !found.isEmpty
                    for url in found {
                        guard let st = FileStamp.read(url) else { continue }
                        let t = Double(st.sec) + Double(st.nsec) / 1_000_000_000
                        if t >= cutoff {
                            allOld = false
                            stamped.append((url,st,t))
                        }
                    }
                    if allOld { break outer }
                }
            }
        }
        stamped.sort { $0.2 > $1.2 }
        var found = [String:Quota]()
        let marker = Data("\"rate_limits\"".utf8)
        let cache = UsageCache.shared
        for (url,st,time) in stamped {
            let key = url.path
            cache.lock.lock()
            let cached = cache.codexRollouts[key]
            let cachedCreator = cache.codexCreators[key]
            cache.lock.unlock()
            if let cached, cached.stamp == st {
                if cached.observed > (found[cached.creator]?.observed ?? 0) {
                    found[cached.creator] = Quota(name:"Codex",meters:cached.meters.map { $0.meter(now:now) },
                                                  observed:cached.observed,plan:cached.plan,note:cached.note,
                                                  account:cached.creator,label:cached.label)
                }
                continue
            }
            let account: String
            if let cachedCreator, cachedCreator.stamp == st {
                account = cachedCreator.creator
            } else {
                account = creator(url)
                cache.lock.lock()
                if cache.codexCreators.count > 1000 { cache.codexCreators.removeAll(keepingCapacity:true) }
                cache.codexCreators[key] = (st,account)
                cache.lock.unlock()
            }
            if let have = found[account], have.observed > time { continue }
            var observed = 0.0
            var rawMeters = [RawMeter]()
            var plan = ""
            var note = ""
            for line in tail(url).reversed() where line.range(of:marker) != nil {
                guard let item = json(line), let payload = item["payload"] as? [String:Any],
                      let limits = payload["rate_limits"] as? [String:Any] else { continue }
                observed = epoch(item["timestamp"])
                let parsed = rawCodexMeters(limits)
                rawMeters = parsed.0
                plan = parsed.1
                note = parsed.2
                break
            }
            let label = [plan,String(account.prefix(8))].filter { !$0.isEmpty }.joined(separator:" · ")
            let entry = RawCodexRollout(stamp:st,creator:account,observed:observed,meters:rawMeters,
                                        plan:plan,note:note,label:label)
            cache.lock.lock()
            if cache.codexRollouts.count > 1000 { cache.codexRollouts.removeAll(keepingCapacity:true) }
            cache.codexRollouts[key] = entry
            cache.lock.unlock()
            if observed > (found[account]?.observed ?? 0) {
                found[account] = Quota(name:"Codex",meters:rawMeters.map { $0.meter(now:now) },
                                       observed:observed,plan:plan,note:note,account:account,label:label)
            }
        }
        // ID のない古い記録は、ID のあるアカウントが一つもないときだけ使う
        if found.count > 1 { found[""] = nil }
        return found.values.sorted { $0.observed > $1.observed }
    }

    /// rollout の先頭行（session_meta）からアカウントを読む
    static func creator(_ url: URL) -> String {
        guard let handle = try? FileHandle(forReadingFrom:url) else { return "" }
        defer { try? handle.close() }
        var data = Data()
        while data.count < 1_048_576, let chunk = try? handle.read(upToCount:65536), !chunk.isEmpty {
            if let end = chunk.firstIndex(of:0x0A) { data += chunk[..<end]; break }
            data += chunk
        }
        let payload = json(data)?["payload"] as? [String:Any]
        return payload?["creator_account_id"] as? String ?? ""
    }

    static func codexQuota(_ limits: [String:Any], account: String, observed: Double, now: Double) -> Quota {
        let meters = orderedMeters(["primary","secondary"].compactMap { limits[$0] as? [String:Any] }.map {
            meter(windowName(($0["window_minutes"] as? NSNumber)?.doubleValue),$0["used_percent"],$0["resets_at"],now:now,
                  window:($0["window_minutes"] as? NSNumber)?.doubleValue ?? 0)
        })
        var note = ""
        if let credits = limits["credits"] as? [String:Any], let balance = credits["balance"], !(balance is NSNull) {
            let text = "\(balance)"
            if !text.isEmpty && text != "0" { note = "クレジット " + text }
        }
        if let reached = limits["rate_limit_reached_type"], !(reached is NSNull) { note = "上限到達" }
        let plan = limits["plan_type"] as? String ?? ""
        let label = [plan,String(account.prefix(8))].filter { !$0.isEmpty }.joined(separator:" · ")
        return Quota(name:"Codex",meters:meters,observed:observed,plan:plan,note:note,account:account,label:label)
    }

    static func claudeMeters(_ limits: [String:Any], now: Double) -> [Meter] {
        var meters = [Meter]()
        for (key,name) in [("five_hour","5時間"),("seven_day","週"),("seven_day_opus","週 Opus"),("seven_day_sonnet","週 Sonnet")] {
            guard let w = limits[key] as? [String:Any], let used = w["used_percentage"] ?? w["utilization"],
                  !(used is NSNull) else { continue }
            meters.append(meter(name,used,w["resets_at"],now:now))
        }
        return meters
    }

    static func claude(home: URL, now: Double, cache: URL) -> [Quota] {
        var quotas = [Quota]()
        if let data = try? Data(contentsOf:cache), let saved = json(data) {
            if let accounts = saved["accounts"] as? [String:Any] {
                for (account,value) in accounts {
                    guard let entry = value as? [String:Any] else { continue }
                    let seen = (entry["saved"] as? NSNumber)?.doubleValue ?? 0
                    guard seen >= now - days*86400 else { continue }
                    quotas.append(Quota(name:"Claude",meters:claudeMeters(entry["rate_limits"] as? [String:Any] ?? [:],now:now),
                                        observed:seen,plan:entry["plan"] as? String ?? "",account:account,
                                        label:entry["label"] as? String ?? "",workspace:entry["workspace"] as? String ?? ""))
                }
            } else {
                // アカウント別になる前の形式
                quotas.append(Quota(name:"Claude",meters:claudeMeters(saved["rate_limits"] as? [String:Any] ?? [:],now:now),
                                    observed:(saved["saved"] as? NSNumber)?.doubleValue ?? 0))
            }
        }
        quotas.sort { $0.observed > $1.observed }
        // 会話ログの上限到達は、アカウントを特定できない記録として扱う
        var blocked = 0.0
        let info = Data("\"rate_limit_info\"".utf8), rejected = Data("\"rejected\"".utf8)
        let cacheStore = UsageCache.shared
        for folder in children(home.appendingPathComponent(".claude/projects")) {
            for file in children(folder) where file.pathExtension == "jsonl" {
                guard let st = FileStamp.read(file),
                      Double(st.sec) + Double(st.nsec) / 1_000_000_000 > now - 18000 else { continue }
                cacheStore.lock.lock()
                let hit = cacheStore.claudeBlocks[file.path]
                cacheStore.lock.unlock()
                if let hit, hit.stamp == st {
                    blocked = max(blocked,hit.blocked)
                    continue
                }
                var fileBlocked = 0.0
                for line in tail(file,size:131072) where line.range(of:info) != nil && line.range(of:rejected) != nil {
                    guard let item = json(line) else { continue }
                    let detail = item["rate_limit_info"] as? [String:Any]
                        ?? (item["message"] as? [String:Any])?["rate_limit_info"] as? [String:Any] ?? [:]
                    fileBlocked = max(fileBlocked,epoch(detail["resetsAt"]))
                }
                cacheStore.lock.lock()
                if cacheStore.claudeBlocks.count > 400 { cacheStore.claudeBlocks.removeAll(keepingCapacity:true) }
                cacheStore.claudeBlocks[file.path] = (st,fileBlocked)
                cacheStore.lock.unlock()
                blocked = max(blocked,fileBlocked)
            }
        }
        if blocked > now {
            let index = quotas.firstIndex { $0.account.isEmpty } ?? quotas.endIndex
            if index == quotas.endIndex {
                quotas.append(Quota(name:"Claude",meters:[],observed:0))
            }
            cacheStore.lock.lock()
            let clockText = cacheStore.hhmm.string(from:Date(timeIntervalSince1970:blocked))
            cacheStore.lock.unlock()
            quotas[index].blockedUntil = blocked
            quotas[index].note = "上限到達  " + clockText + " に解除"
        }
        return quotas.filter { !$0.meters.isEmpty || !$0.note.isEmpty }
    }

    struct Identity: Codable, Equatable, Sendable {
        var email = ""
        var workspace = ""
        var plan = ""
    }

    /// ~/.codex/auth.json の id_token から、ログイン中のアカウントのメール・ワークスペース・プランだけを読む。
    /// トークン自体は保存も送信もしない。署名は検証しないので、表示名にだけ使う
    private static func codexTokenClaims(_ value: Any?) -> Object {
        let raw = value as? String ?? (value as? Object)?["raw_jwt"] as? String ?? ""
        let parts = raw.split(separator:".")
        guard parts.count >= 2 else { return [:] }
        var body = parts[1].replacingOccurrences(of:"-",with:"+").replacingOccurrences(of:"_",with:"/")
        body += String(repeating:"=",count:(4 - body.count % 4) % 4)
        return Data(base64Encoded:body).flatMap(json) ?? [:]
    }

    static func codexIdentity(directory: URL) -> (String,Identity)? {
        let file = directory.appendingPathComponent("auth.json")
        let stamp = FileStamp.read(file)
        let cache = UsageCache.shared
        cache.lock.lock()
        if let entry = cache.codexAuth[file.path], entry.stamp == stamp {
            cache.lock.unlock()
            return entry.value
        }
        cache.lock.unlock()
        var parsed: (String,Identity)?
        if let data = try? Data(contentsOf:file),
           let tokens = json(data)?["tokens"] as? Object {
            let claims = codexTokenClaims(tokens["id_token"])
            let namespace = "https://api.openai.com/auth"
            let login = claims[namespace] as? Object ?? [:]
            let access = codexTokenClaims(tokens["access_token"])[namespace] as? Object ?? [:]
            let loginAccount = (login["chatgpt_account_id"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            let accessAccount = (access["chatgpt_account_id"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            let selected = (tokens["account_id"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            if let account = accessAccount ?? loginAccount, selected == nil || selected == account {
                let metadata = loginAccount == account ? login : access
                let orgs = metadata["organizations"] as? [Object] ?? []
                let org = orgs.first { $0["is_default"] as? Bool == true } ?? orgs.first
                parsed = (account,Identity(email:claims["email"] as? String ?? "",workspace:org?["title"] as? String ?? "",
                                           plan:access["chatgpt_plan_type"] as? String ?? metadata["chatgpt_plan_type"] as? String ?? ""))
            }
        }
        cache.lock.lock()
        cache.codexAuth[file.path] = (stamp,parsed)
        cache.lock.unlock()
        return parsed
    }

    /// CodexBar から移行するときに一度だけ、アカウントのメールとワークスペース名を取り込む。
    /// 読むのはトークンを含まない一覧だけで、取り込んだ後は CodexBar がなくても名前が残る
    static func codexBarNames(home: URL) -> [String:Identity] {
        let base = home.appendingPathComponent("Library/Application Support/CodexBar")
        func load(_ name: String) -> [String:Any] {
            (try? Data(contentsOf:base.appendingPathComponent(name))).flatMap(json) ?? [:]
        }
        var found = [String:Identity]()
        let labels = load("codex-openai-workspaces.json")["labelsByWorkspaceAccountID"] as? [String:String] ?? [:]
        for record in load("codex-account-snapshots.json")["records"] as? [[String:Any]] ?? [] {
            let identity = record["accountIdentity"] as? [String:Any] ?? [:]
            let snapshot = record["snapshot"] as? [String:Any] ?? [:]
            guard let account = identity["workspaceAccountID"] as? String, !account.isEmpty else { continue }
            found[account] = Identity(email:snapshot["accountEmail"] as? String ?? "",workspace:labels[account] ?? "",
                                      plan:(snapshot["planObservation"] as? [String:Any])?["rawPlan"] as? String ?? "")
        }
        for item in load("managed-codex-accounts.json")["accounts"] as? [[String:Any]] ?? [] {
            guard let account = (item["workspaceAccountID"] ?? item["providerAccountID"]) as? String, !account.isEmpty else { continue }
            var identity = found[account] ?? Identity()
            if let email = item["email"] as? String, !email.isEmpty { identity.email = email }
            if let label = item["workspaceLabel"] as? String, !label.isEmpty { identity.workspace = label }
            else if let label = labels[account] { identity.workspace = label }
            found[account] = identity
        }
        return found
    }

    /// 見たことのある Codex アカウントの名前。アカウントを切り替えるたびに増える
    static func codexIdentities(home: URL, store: UserDefaults = .standard) -> [String:Identity] {
        var known = (try? JSONDecoder().decode([String:Identity].self,from:store.data(forKey:"codexIdentities") ?? Data())) ?? [:]
        let before = known
        if !store.bool(forKey:"codexBarImported") {
            let imported = codexBarNames(home:home)
            for (account,identity) in imported where known[account] == nil { known[account] = identity }
            if !imported.isEmpty { store.set(true,forKey:"codexBarImported") }
        }
        if let (account,identity) = codexIdentity(directory:home.appendingPathComponent(".codex")) {
            var merged = known[account] ?? Identity()
            if !identity.email.isEmpty { merged.email = identity.email }
            if !identity.plan.isEmpty { merged.plan = identity.plan }
            // トークンの組織名は実際のワークスペース名と違うことがあるので、名前がないときだけ使う
            if merged.workspace.isEmpty { merged.workspace = identity.workspace }
            known[account] = merged
        }
        if known != before { store.set(try? JSONEncoder().encode(known),forKey:"codexIdentities") }
        return known
    }

    static func scan(home: URL = FileManager.default.homeDirectoryForCurrentUser, now: Double = Date().timeIntervalSince1970,
                     cache: URL? = nil, store: UserDefaults = .standard) -> [Quota] {
        let names = codexIdentities(home:home,store:store)
        let standard = home.appendingPathComponent(".codex")
        let records = codex(directory:standard,now:now)
        var byAccount = Dictionary(uniqueKeysWithValues:records.map { ($0.account,$0) })
        let managed = AccountProfile.managedCodexHomes(home)
        let extra = AccountProfile.extraCodexHomes(home,managed:managed)
        for directory in extra {
            for q in codex(directory:directory,now:now) where !q.account.isEmpty && q.observed > (byAccount[q.account]?.observed ?? 0) {
                byAccount[q.account] = q
            }
        }
        let profiles = AccountProfile.codexAccounts(home:home,known:Set(names.keys).union(byAccount.keys),
                                                    managed:managed,extra:extra)
        for profile in profiles {
            var row = byAccount[profile.account] ?? Quota(name:"Codex",meters:[],observed:0,account:profile.account)
            row.profile = profile
            if !profile.label.isEmpty { row.label = profile.label }
            row.workspace = profile.workspace
            byAccount[profile.account] = row
        }
        let codex = byAccount.values.sorted { ($0.observed,$0.account) > ($1.observed,$1.account) }.map { q in
            guard let identity = names[q.account] else { return q }
            var named = q
            if !identity.email.isEmpty { named.label = identity.email }
            if !identity.workspace.isEmpty { named.workspace = identity.workspace }
            if named.plan.isEmpty { named.plan = identity.plan }
            return named
        }
        var claudeRows = claude(home:home,now:now,cache:cache ?? Usage.cache(home:home))
        if let (id,email,org) = AccountProfile.claudeIdentity(home.appendingPathComponent(".claude.json")),
           !claudeRows.contains(where:{ $0.account == id }) {
            claudeRows.append(Quota(name:"Claude",meters:[],observed:0,account:id,label:email,workspace:org))
        }
        for i in claudeRows.indices {
            claudeRows[i].profile = AccountProfile.resolve(.claude,account:claudeRows[i].account,home:home)
        }
        return codex + claudeRows
    }

    static func until(_ stamp: Double, now: Double = Date().timeIntervalSince1970) -> String {
        let gap = stamp - now
        if gap <= 0 { return "" }
        if gap < 3600 { return "\(max(1,Int(gap)/60))分後" }
        if gap < 86400 { return String(format:"%d時間%02d分後",Int(gap)/3600,Int(gap)%3600/60) }
        let cache = UsageCache.shared
        cache.lock.lock()
        defer { cache.lock.unlock() }
        return cache.mmddhhmm.string(from:Date(timeIntervalSince1970:stamp))
    }

    /// 枠の経過に対する使い方。経過が5%未満や、リセット時刻のない枠は判定しない
    static func pace(_ m: Meter, now: Double = Date().timeIntervalSince1970) -> Pace? {
        guard let used = m.used, m.resets > now, m.minutes > 0 else { return nil }
        let length = m.minutes*60, start = m.resets - length
        let elapsed = min(max(now - start,0),length)
        guard elapsed >= length*0.05 else { return nil }
        let expected = elapsed/length*100
        var out: Double?
        if used >= 100 { out = now }
        else if used > 0 {
            let at = now + (100-used)/(used/elapsed)
            if at < m.resets { out = at }
        }
        return Pace(expected:expected,delta:used-expected,runsOut:out)
    }

    /// 均等に使う場合との差と、上限に達する見込みを表示する
    static func paceText(_ m: Meter, now: Double = Date().timeIntervalSince1970) -> String {
        guard let p = pace(m,now:now) else { return "" }
        if let out = p.runsOut, out <= now { return "上限に到達" }
        let head = switch p.direction {
        case .faster: "\(Int(p.delta.rounded()))ポイント速い"
        case .steady: "標準ペース"
        case .slower: "\(Int((-p.delta).rounded()))ポイント余裕"
        }
        guard let out = p.runsOut else { return head + " · 持つ見込み" }
        return head + " · " + clock(out,now:now) + " に上限見込み"
    }

    /// 「18:30」または「12/16 18:30」
    static func clock(_ stamp: Double, now: Double = Date().timeIntervalSince1970) -> String {
        let target = Date(timeIntervalSince1970:stamp)
        let sameDay = Calendar.current.isDate(target,inSameDayAs:Date(timeIntervalSince1970:now))
        let cache = UsageCache.shared
        cache.lock.lock()
        defer { cache.lock.unlock() }
        return (sameDay ? cache.hhmm : cache.mdhhmm).string(from:target)
    }

    /// 上部の表示用の短い残り時間。「29分」「2時間13分」「4日15時間」
    static func shortLeft(_ m: Meter, now: Double = Date().timeIntervalSince1970) -> String {
        let gap = m.resets - now
        guard gap > 0 else { return "" }
        let d = Int(gap)/86400, h = Int(gap)%86400/3600, mi = max(1,Int(gap)%3600/60)
        return d > 0 ? "\(d)日\(h)時間" : h > 0 ? "\(h)時間\(mi)分" : "\(mi)分"
    }

    /// 「あと 2時間13分 · 18:30」
    static func resetText(_ m: Meter, now: Double = Date().timeIntervalSince1970) -> String {
        let gap = m.resets - now
        guard gap > 0 else { return m.resets > 0 ? "リセット済み" : "" }
        let d = Int(gap)/86400, h = Int(gap)%86400/3600, mi = max(1,Int(gap)%3600/60)
        let span = d > 0 ? "\(d)日\(h)時間" : h > 0 ? "\(h)時間\(mi)分" : "\(mi)分"
        return "あと " + span + " · " + clock(m.resets,now:now)
    }

    static func percent(_ used: Double?) -> String { used.map { "\(Int($0.rounded()))%" } ?? "—" }

    /// 利用者が付けたアカウント名。UserDefaults の usageNames に保存する
    static func names() -> [String:String] {
        UserDefaults.standard.dictionary(forKey:"usageNames") as? [String:String] ?? [:]
    }

    static func rename(_ q: Quota, _ name: String) {
        var all = names()
        let trimmed = name.trimmingCharacters(in:.whitespacesAndNewlines)
        all[q.id] = trimmed.isEmpty ? nil : trimmed
        UserDefaults.standard.set(all,forKey:"usageNames")
    }

    /// 表示するアカウント名
    static func accountName(_ q: Quota, names: [String:String] = names()) -> String {
        if let name = names[q.id] { return name }
        if !q.label.isEmpty { return q.label }
        return q.account.isEmpty ? "アカウント不明" : String(q.account.prefix(8))
    }

    /// 通知やメニューに出す「Codex · 名前」
    static func displayName(_ q: Quota) -> String { q.name + " · " + accountName(q) }

    /// 各サービスで最後に使ったアカウント。メニューバーの使用率に使う
    static func current(_ quotas: [Quota]) -> [Quota] {
        var seen = Set<String>()
        return quotas.sorted { $0.observed > $1.observed }.filter { seen.insert($0.name).inserted }
            .sorted { $0.name == "Codex" && $1.name != "Codex" }
    }

    /// 小さい表示に載せる枠。詳細にはすべての枠を表示する
    static func compactMeters(_ q: Quota) -> [Meter] {
        if q.name == "Cursor" { return Array(q.meters.prefix(1)) }
        return ["5時間","週"].compactMap { name in
            // Claude は 5 時間枠が記録に無い間も、枠そのものは見せる
            q.meters.first { $0.name == name }
                ?? (q.name == "Claude" && name == "5時間" && !q.meters.isEmpty ? Meter(name:name,used:nil,resets:0,window:300) : nil)
        }
    }

    /// メニューやツールチップに出す1行
    static func headline(_ q: Quota) -> String {
        displayName(q) + "   " + orderedMeters(q.meters).map { $0.name + " " + percent($0.used) }.joined(separator:"  ·  ")
            + (q.note.isEmpty ? "" : "   " + q.note)
    }

    /// 80% と 100% を超えたときに一度だけ通知するための段階。リセットで 0 に戻る
    static func mark(_ used: Double?) -> Int {
        guard let used else { return 0 }
        return used >= 100 ? 100 : used >= 80 ? 80 : 0
    }
}

extension Usage {
    // 同一サービス内で最も余裕の少ない枠を比較。同率なら表示中を優先。
    static func recommended(_ quotas: [Quota], service: String, current: String?, now: Double) -> Quota? {
        eligibleRecommendations(quotas,now:now).filter { q in
            q.name == service && !q.account.isEmpty && q.profile?.ready == true
        }.min { a,b in
            if a.peak != b.peak { return (a.peak ?? 100) < (b.peak ?? 100) }
            if (a.id == current) != (b.id == current) { return a.id == current }
            return a.observed > b.observed
        }
    }

    static func recommendedOverall(codex: Quota?, claude: Quota?, external: [Quota], now: Double) -> Quota? {
        let accounts = [codex,claude].compactMap { $0 }
        return eligibleRecommendations(accounts + external,now:now).min {
            ($0.peak ?? 100) < ($1.peak ?? 100)
        }
    }

    private static func eligibleRecommendations(_ quotas: [Quota], now: Double) -> [Quota] {
        quotas.filter { q in
            !q.note.hasPrefix("上限到達") && q.observed >= now - 86400 &&
            (q.peak ?? 100) < 100 && q.meters.allSatisfy { $0.used != nil && ($0.resets == 0 || $0.resets > now) }
        }
    }

    // 切り替え先は別サービスを優先し、同じサービスの別ログインは予備にする。
    static func alternative(for source: Quota, in quotas: [Quota], now: Double, requiresLimit: Bool = true) -> Quota? {
        guard !requiresLimit || source.exhausted(at:now) else { return nil }
        let blocked = Set(quotas.filter { $0.account.isEmpty && $0.exhausted(at:now) }.map(\.name))
        let candidates = eligibleRecommendations(quotas,now:now).filter { q in
            guard source.id != q.id, !blocked.contains(q.name) else { return false }
            switch q.name {
            case "Codex","Claude": return !q.account.isEmpty && q.profile?.ready == true
            case "Antigravity","Cursor": return q.observed >= now - 600
            default: return false
            }
        }
        return candidates.min { a,b in
            if (a.name == source.name) != (b.name == source.name) { return b.name == source.name }
            if a.peak != b.peak { return (a.peak ?? 100) < (b.peak ?? 100) }
            if a.observed != b.observed { return a.observed > b.observed }
            return a.id < b.id
        }
    }

    static func recommendationName(_ quota: Quota, names: [String:String]) -> String {
        if quota.account.isEmpty && quota.label.isEmpty { return quota.name }
        return quota.name + " · " + accountName(quota,names:names)
    }

    static func externalQuota(_ data: Data, name: String, now: Double) -> Quota? {
        guard let rows = try? JSONSerialization.jsonObject(with:data) as? [[String:Any]],
              let usage = rows.first?["usage"] as? [String:Any] else { return nil }
        var meters = [Meter]()
        func add(_ window: [String:Any], _ title: String) {
            guard window["usageKnown"] as? Bool != false else { return }
            let m = meter(title,window["usedPercent"],window["resetsAt"],now:now)
            if m.used != nil && !meters.contains(where:{ $0.name == title }) { meters.append(m) }
        }
        for (key,title) in [("primary","使用"),("secondary","第2枠"),("tertiary","第3枠")] {
            if let window = usage[key] as? [String:Any] { add(window,window["label"] as? String ?? title) }
        }
        for item in usage["extraRateWindows"] as? [[String:Any]] ?? [] {
            if item["usageKnown"] as? Bool != false, let window = item["window"] as? [String:Any],
               let title = item["title"] as? String { add(window,title) }
        }
        guard !meters.isEmpty else { return nil }
        let identity = usage["identity"] as? [String:Any]
        return Quota(name:name,meters:orderedMeters(meters),
                     observed:now,label:identity?["accountEmail"] as? String ?? "")
    }
}
