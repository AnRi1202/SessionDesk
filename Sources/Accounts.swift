import Foundation

/// このMacで履歴やログイン状態をアカウントに対応づけられる起動先。
struct AccountProfile: Equatable, Sendable {
    let provider: Provider
    let account: String
    let directory: URL
    let ready: Bool
    var label = ""
    var workspace = ""

    static func support(_ home: URL) -> URL {
        home.appendingPathComponent("Library/Application Support/Session Desk/Accounts")
    }

    private static func object(_ file: URL) -> [String:Any] {
        guard let data = try? Data(contentsOf:file) else { return [:] }
        return (try? JSONSerialization.jsonObject(with:data)) as? [String:Any] ?? [:]
    }

    static func managedCodexHomes(_ home: URL) -> [String:URL] {
        let base = home.appendingPathComponent("Library/Application Support/CodexBar")
        let registry = base.appendingPathComponent("managed-codex-accounts.json")
        if let cached = Usage.cachedManagedHomes(for:registry) { return cached }
        let root = base.appendingPathComponent("managed-codex-homes").resolvingSymlinksInPath()
        let records = object(registry)["accounts"] as? [[String:Any]] ?? []
        var homes = [String:URL]()
        for record in records {
            guard let id = (record["workspaceAccountID"] ?? record["providerAccountID"]) as? String,
                  UUID(uuidString:id) != nil, let path = record["managedHomePath"] as? String,
                  path.hasPrefix("/") else { continue }
            let url = URL(fileURLWithPath:path).resolvingSymlinksInPath().standardizedFileURL
            guard UUID(uuidString:url.lastPathComponent) != nil,
                  url.deletingLastPathComponent().path == root.path else { continue }
            homes[id] = url
        }
        Usage.storeManagedHomes(homes,for:registry)
        return homes
    }

    static func claudeIdentity(_ file: URL) -> (String,String,String)? {
        if let cached = Usage.cachedClaudeIdentity(for:file) { return cached }
        let result: (String,String,String)?
        if let info = object(file)["oauthAccount"] as? [String:Any],
           let id = info["accountUuid"] as? String, UUID(uuidString:id) != nil {
            result = (id,info["emailAddress"] as? String ?? "",info["organizationName"] as? String ?? "")
        } else {
            result = nil
        }
        Usage.storeClaudeIdentity(result,for:file)
        return result
    }

    static func codexProfile(directory: URL) -> Self? {
        guard let (account, identity) = Usage.codexIdentity(directory:directory),
              UUID(uuidString:account) != nil else { return nil }
        return Self(provider:.codex,account:account,directory:directory,ready:true,
                    label:identity.email,workspace:identity.workspace)
    }

    static func resolve(_ provider: Provider, account: String, home: URL,
                        managed: [String:URL]? = nil) -> Self? {
        guard UUID(uuidString:account) != nil, provider == .codex || provider == .claude else { return nil }
        let own = support(home).appendingPathComponent(provider.rawValue).appendingPathComponent(account)
        if provider == .codex {
            let candidates = [own,home.appendingPathComponent(".codex"),(managed ?? managedCodexHomes(home))[account]]
            for dir in candidates.compactMap({ $0 }) + extraCodexHomes(home,managed:managed) {
                if let profile = codexProfile(directory:dir), profile.account == account { return profile }
            }
        } else {
            for (file,dir) in [(home.appendingPathComponent(".claude.json"),home.appendingPathComponent(".claude")),
                               (own.appendingPathComponent(".claude.json"),own)] {
                if let (id,email,org) = claudeIdentity(file), id == account {
                    return Self(provider:provider,account:account,directory:dir,ready:true,label:email,workspace:org)
                }
            }
        }
        return Self(provider:provider,account:account,directory:own,ready:false)
    }

    /// 履歴を作った保存先は、通常起動で優先されるログイン先と異なることがある。
    static func extraCodexHomes(_ home: URL, managed: [String:URL]? = nil) -> [URL] {
        let privateRoot = support(home).appendingPathComponent("Codex")
        let managedRoot = home.appendingPathComponent("Library/Application Support/CodexBar/managed-codex-homes")
            .resolvingSymlinksInPath()
        let directories = [privateRoot,managedRoot].flatMap { root in
            let children = (try? FileManager.default.contentsOfDirectory(at:root,
                includingPropertiesForKeys:[.isDirectoryKey,.isSymbolicLinkKey],options:.skipsHiddenFiles)) ?? []
            return children.filter { url in
                guard UUID(uuidString:url.lastPathComponent) != nil,
                      let info = try? url.resourceValues(forKeys:[.isDirectoryKey,.isSymbolicLinkKey]),
                      info.isDirectory == true, info.isSymbolicLink == false else { return false }
                return url.resolvingSymlinksInPath().path == url.path
            }
        }
        let registered = managed ?? managedCodexHomes(home)
        return Set(directories).union(registered.values).sorted { $0.path < $1.path }
    }

    static func codexAccounts(home: URL, known: Set<String>, managed: [String:URL]? = nil, extra: [URL]? = nil) -> [Self] {
        let managed = managed ?? managedCodexHomes(home)
        let dbURL = home.appendingPathComponent(".codex/state_5.sqlite")
        let dbIDs: [String]
        if let cached = Usage.cachedCodexDBAccounts(for:dbURL) {
            dbIDs = cached
        } else {
            let db = try? Database(dbURL)
            let rows = (try? db?.rows("SELECT DISTINCT creator_account_id FROM threads WHERE creator_account_id IS NOT NULL")) ?? []
            dbIDs = rows.compactMap(\.first)
            Usage.storeCodexDBAccounts(dbIDs,for:dbURL)
        }
        let ownRoot = support(home).appendingPathComponent("Codex").path
        let extra = extra ?? extraCodexHomes(home,managed:managed)
        let privateIDs = extra.filter {
            $0.deletingLastPathComponent().path == ownRoot
        }
        let signedInIDs = extra.compactMap { codexProfile(directory:$0)?.account }
        return known.union(managed.keys).union(signedInIDs).union(privateIDs.map(\.lastPathComponent)).union(dbIDs).sorted().compactMap {
            resolve(.codex,account:$0,home:home,managed:managed)
        }
    }

    func validate(resume: String?, home: URL) throws {
        let target = Self.resolve(provider,account:account,home:home)
        let isSelected = target?.directory.path == directory.path && target?.ready == ready
        let registeredHome = directory.path == home.appendingPathComponent(".codex").path
            || Self.extraCodexHomes(home).contains { $0.path == directory.path }
        let isResume = registeredHome && Self.codexProfile(directory:directory)?.account == account
        guard resume == nil ? isSelected : isResume else {
            throw OpenError.profile
        }
    }

    func launch(folder: String? = nil, resume: String? = nil,
                home: URL = FileManager.default.homeDirectoryForCurrentUser) throws {
        try validate(resume:resume,home:home)
        if !ready {
            try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true,
                                                   attributes:[.posixPermissions:0o700])
        }
        try TerminalLaunch(profile:self,folder:folder,resume:resume,home:home.path).run()
    }
}
