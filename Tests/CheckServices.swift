import Foundation

@MainActor
extension Check {
    static func accountUsageChecks(root: URL, file: (String) throws -> URL) throws {
        let t = 1797130000.0
        func rollout(_ day: String, _ name: String, _ account: String, _ used: Double, _ plan: String, at: String) throws {
            let url = try file(".codex/sessions/2026/12/\(day)/rollout-\(name).jsonl")
            let lines = [#"{"timestamp":"\#(at)","type":"session_meta","payload":{"id":"x","creator_account_id":"\#(account)"}}"#,
                         #"{"timestamp":"\#(at)","type":"event_msg","payload":{"type":"token_count","rate_limits":{"primary":{"used_percent":\#(used),"window_minutes":300,"resets_at":\#(Int(t)+7200)},"secondary":{"used_percent":19.0,"window_minutes":10080,"resets_at":\#(Int(t)+400000)},"credits":{"balance":null},"plan_type":"\#(plan)","rate_limit_reached_type":null}}}"#]
            try Data((lines.joined(separator:"\n") + "\n").utf8).write(to:url)
            let stamp = Date(timeIntervalSince1970:Usage.epoch(at))
            try FileManager.default.setAttributes([.modificationDate:stamp],ofItemAtPath:url.path)
        }
        try rollout("13","a","acct-personal",34,"plus",at:"2026-12-13T01:00:00.000Z")
        try rollout("12","b","acct-team",61,"team",at:"2026-12-12T01:00:00.000Z")
        try rollout("11","c","acct-personal",90,"plus",at:"2026-12-11T01:00:00.000Z")
        let saved = try file(".cache/session-desk/claude-rate-limits.json")
        try Data(#"{"accounts":{"uuid-main":{"saved":\#(t-60),"label":"main","plan":"claude_pro","rate_limits":{"five_hour":{"used_percentage":85,"resets_at":\#(Int(t)+3000)},"seven_day":{"used_percentage":40,"resets_at":\#(Int(t)-10)}}},"uuid-old":{"saved":\#(t-30*86400),"rate_limits":{"five_hour":{"used_percentage":5}}}}}"#.utf8).write(to:saved)
        let blocked = try file(".claude/projects/-dev/limit.jsonl")
        try Data(#"{"type":"assistant","rate_limit_info":{"status":"rejected","resetsAt":\#(Int(Date().timeIntervalSince1970)+1800)}}"#.utf8).write(to:blocked)
        let names = UserDefaults(suiteName:"desk-usage-"+UUID().uuidString)!
        let quotas = Usage.scan(home:root,now:t,cache:saved,store:names)
        let codex = quotas.filter { $0.name == "Codex" }, claude = quotas.filter { $0.name == "Claude" && !$0.account.isEmpty }
        check(codex.map(\.account) == ["acct-personal","acct-team"],"one Codex quota per account, newest first")
        check(codex[0].meters.map(\.name) == ["5時間","週"] && codex[0].meters[0].used == 34 && codex[0].plan == "plus","Codex uses each account's newest rollout")
        check(codex[1].label == "team · acct-tea","Codex default label from plan and account id")
        check(claude.count == 1 && claude[0].account == "uuid-main" && claude[0].label == "main","Claude quota per account, skip stale accounts")
        check(claude[0].meters[0].used == 85 && claude[0].meters[1].used == nil,"Claude statusline cache and expired window")
        let live = Usage.scan(home:root,cache:saved,store:names)
        check(live.contains { $0.name == "Claude" && $0.account.isEmpty && $0.note.hasPrefix("上限到達") }
              && live.first { $0.account == "uuid-main" }?.note.isEmpty == true,
              "Claude rejection without an account is kept separate")
        check(Usage.until(t+5400,now:t) == "1時間30分後" && Usage.windowName(10080) == "週","reset and window labels")
        check(Usage.current(quotas).map(\.account) == ["acct-personal","uuid-main"],"menu bar uses the latest account of each service")
        let usageDesk = Desk(stateDefaults:names)
        usageDesk.usage = quotas
        usageDesk.selectedUsageAccountID = codex[1].id
        check(usageDesk.usageSummary.map(\.account) == ["acct-team","uuid-main"] &&
              usageDesk.usageSummary[0].meters.first?.used == 61,
              "toolbar uses the selected account's meters and the other service's latest meters")
        var updatedQuotas = quotas
        let teamIndex = updatedQuotas.firstIndex { $0.id == codex[1].id }!
        updatedQuotas[teamIndex].meters[0].used = 72
        usageDesk.usage = updatedQuotas
        check(usageDesk.usageSummary[0].meters.first?.used == 72,"toolbar selection survives usage refreshes")
        usageDesk.selectedUsageAccountID = nil
        check(usageDesk.usageSummary == Usage.current(quotas),"all accounts restores the latest account of each service")
        usageDesk.selectedUsageAccountID = codex[1].id
        usageDesk.usage = quotas.filter { $0.id != codex[1].id }
        check(usageDesk.selectedUsageAccountID == nil && usageDesk.usageSummary == Usage.current(quotas),
              "removing the selected account restores default usage")
        check(Usage.accountName(codex[1],names:[codex[1].id:"研究室"]) == "研究室","user-defined account names")
        // ログイン中のアカウントの名前を id_token から覚え、ログアウト後も使う
        let claims = #"{"email":"lab@example.com","https://api.openai.com/auth":{"chatgpt_account_id":"acct-team","chatgpt_plan_type":"team","organizations":[{"title":"Other","is_default":false},{"title":"Example Lab","is_default":true}]}}"#
        let payload = Data(claims.utf8).base64EncodedString().replacingOccurrences(of:"=",with:"")
            .replacingOccurrences(of:"+",with:"-").replacingOccurrences(of:"/",with:"_")
        let auth = try file(".codex/auth.json")
        try Data(#"{"tokens":{"id_token":"e30.\#(payload).sig","access_token":"secret"}}"#.utf8).write(to:auth)
        let named = Usage.scan(home:root,now:t,cache:saved,store:names).first { $0.account == "acct-team" }!
        check(named.label == "lab@example.com" && named.workspace == "Example Lab","Codex email and workspace from the id_token")
        try FileManager.default.removeItem(at:auth)
        // CodexBar の一覧から一度だけ取り込む。既に知っている名前は上書きしない
        let bar = try file("Library/Application Support/CodexBar/managed-codex-accounts.json")
        try Data(#"{"accounts":[{"workspaceAccountID":"acct-personal","email":"me@example.com","workspaceLabel":"Personal"},{"workspaceAccountID":"acct-team","email":"other@example.com","workspaceLabel":"Lab Workspace"}]}"#.utf8).write(to:bar)
        let imported = Usage.scan(home:root,now:t,cache:saved,store:names)
        check(imported.first { $0.account == "acct-personal" }?.label == "me@example.com" && imported.first { $0.account == "acct-personal" }?.workspace == "Personal","import names from CodexBar once")
        check(imported.first { $0.account == "acct-team" }?.label == "lab@example.com","keep names learned from the id_token")
        try FileManager.default.removeItem(at:bar)
        check(Usage.scan(home:root,now:t,cache:saved,store:names).first { $0.account == "acct-personal" }?.workspace == "Personal","imported names stay after CodexBar is removed")
        let remembered = Usage.scan(home:root,now:t,cache:saved,store:names).first { $0.account == "acct-team" }!
        check(remembered.label == "lab@example.com" && !(String(data:names.data(forKey:"codexIdentities") ?? Data(),encoding:.utf8) ?? "").contains("secret"),"remember names without storing tokens")
        // 同プランの別アカウントと使用量のないアカウントにも独立した起動先を与える。
        let managedID = UUID().uuidString.lowercased(), historyID = UUID().uuidString.lowercased()
        let managedFile = try file("Library/Application Support/CodexBar/managed-codex-homes/" + UUID().uuidString + "/auth.json")
        let managedDir = managedFile.deletingLastPathComponent()
        let managedClaims = claims.replacingOccurrences(of:"acct-team",with:managedID)
        let encoded = Data(managedClaims.utf8).base64EncodedString().replacingOccurrences(of:"=",with:"")
        let login = Data(#"{"tokens":{"id_token":"e30.\#(encoded).sig","account_id":"\#(managedID)"}}"#.utf8)
        try login.write(to:managedFile)
        let registry: [String:Any] = ["accounts":[["workspaceAccountID":managedID,"managedHomePath":managedDir.path],
                                                 ["workspaceAccountID":historyID,"managedHomePath":root.path]]]
        try JSONSerialization.data(withJSONObject:registry).write(to:bar)
        let managedProfile = AccountProfile.resolve(.codex,account:managedID,home:root)!
        check(managedProfile.ready && managedProfile.directory.path == managedDir.path,"saved workspace resolves to its verified login")
        let noUsage = Usage.scan(home:root,now:t,cache:saved,store:names).first { $0.account == managedID }
        check(noUsage?.profile == managedProfile && noUsage?.meters.isEmpty == true,"launchable account appears without recent usage")
        let isolated = try TerminalLaunch(profile:managedProfile,home:root.path,exists:{ _ in true })
        check(isolated.arguments.starts(with:["start","--new-tab","--cwd",root.path,"--"])
              && isolated.arguments.contains("CODEX_HOME=" + managedDir.path) && isolated.arguments.contains("--no-daemon")
              && isolated.arguments.contains("forced_chatgpt_workspace_id=\"" + managedID + "\""),
              "a new CLI tab starts in the user's home directory with the selected workspace")
        let project = root.appendingPathComponent("project").path
        let resumed = try TerminalLaunch(profile:managedProfile,folder:project,resume:managedID,
                                        home:root.path,exists:{ _ in true })
        check(resumed.arguments.starts(with:["start","--new-tab","--cwd",project,"--"])
              && resumed.arguments.suffix(2).elementsEqual(["resume",managedID]),
              "an existing workspace's CLI session resumes in the specified directory")
        let pending = AccountProfile.resolve(.codex,account:historyID,home:root)!
        check(!pending.ready && pending.directory.path.hasPrefix(AccountProfile.support(root).path + "/"),
              "unverified account gets its own login directory")
        let normalDesktop = try CodexDesktop(profile:nil,home:root)
        let savedDesktop = try CodexDesktop(profile:managedProfile,home:root)
        let firstLogin = try CodexDesktop(profile:pending,home:root)
        check(normalDesktop.standard && !savedDesktop.standard && normalDesktop.userData != savedDesktop.userData
              && savedDesktop.directory == managedProfile.directory && savedDesktop.userData != firstLogin.userData,
              "desktop windows keep separate account history and Electron storage")
        try firstLogin.prepare(pending,home:root)
        try firstLogin.prepare(pending,home:root)
        let configured = try String(contentsOf:pending.directory.appendingPathComponent("config.toml"),encoding:.utf8)
        check(configured.contains(historyID) && !configured.contains(managedID),"first desktop login is restricted to the selected workspace")
        try FileManager.default.createSymbolicLink(atPath:firstLogin.userData.appendingPathComponent("SingletonLock").path,
                                                  withDestinationPath:"fixture-host-12345")
        check(firstLogin.ownerPID() == 12345 && normalDesktop.ownerPID() == nil,"desktop links target only the owning instance")
        try savedDesktop.prepare(managedProfile,home:root)
        try FileManager.default.createSymbolicLink(atPath:savedDesktop.userData.appendingPathComponent("SingletonLock").path,
                                                  withDestinationPath:"fixture-host-23456")
        let discovered = CodexDesktop.runningInstances(home:root,isRunning:{ [12345,23456].contains($0) })
        check(discovered.map(\.pid) == [12345,23456],"runningInstances discovers managed ChatGPT desktop instances")
        let recycleIdle = CodexDesktop.instancesToRecycle(running:discovered,target:savedDesktop,maxExtra:1,activeAccountIDs:[])
        check(recycleIdle.map(\.pid) == [12345],"opening another account recycles idle extra ChatGPT instances above limit")
        let protectActive = CodexDesktop.instancesToRecycle(running:discovered,target:savedDesktop,maxExtra:1,activeAccountIDs:[historyID])
        check(protectActive.isEmpty,"auto-recycle never terminates an instance with an active session")
        let loginArgs = try TerminalLaunch(profile:pending,folder:root.path,home:root.path,exists:{ _ in true }).arguments
        check(loginArgs.last == "login" && !loginArgs.contains("CODEX_HOME=" + root.path),"login never uses another workspace's home")
        try login.write(to:auth)
        check(AccountProfile.resolve(.codex,account:managedID,home:root)?.directory.path == root.appendingPathComponent(".codex").path,
              "current login has priority over an older saved copy")
        let installedHomes = AccountProfile.extraCodexHomes(root)
        check(installedHomes.contains { $0.path == managedDir.path } && !installedHomes.contains { $0.path == root.path },
              "managed history remains visible and registry paths stay within their root")
        let resumeID = UUID().uuidString.lowercased()
        let normalDB = root.appendingPathComponent(".codex/state_5.sqlite")
        let archiveDB = managedDir.appendingPathComponent("state_5.sqlite")
        let threadTable = "CREATE TABLE IF NOT EXISTS threads(id TEXT PRIMARY KEY, archived INT, creator_account_id TEXT);"
        try exec(archiveDB,threadTable + "INSERT INTO threads(id,archived,creator_account_id) VALUES ('\(resumeID)',0,'\(managedID)');")
        let oldLogin = UUID().uuidString.lowercased()
        let originalClaims = managedClaims.replacingOccurrences(of:managedID,with:oldLogin)
        let originalEncoded = Data(originalClaims.utf8).base64EncodedString().replacingOccurrences(of:"=",with:"")
        try Data(#"{"tokens":{"id_token":"e30.\#(originalEncoded).sig","account_id":"\#(oldLogin)"}}"#.utf8).write(to:auth)
        try exec(normalDB,threadTable + "INSERT INTO threads(id,archived,creator_account_id) VALUES ('\(resumeID)',0,'\(managedID)');")
        let pastSession = Session(channel:.codex,key:resumeID,title:"fixture",detail:"",updated:Date(),status:.history)
        let archivedCopy = try CodexResume(pastSession,home:root)
        check(archivedCopy.directory.path == managedDir.path && !archivedCopy.needsConfirmation,
              "Codex resume prefers the copy under the original login")
        try exec(archiveDB,"UPDATE threads SET archived=1 WHERE id='\(resumeID)';")
        let fallbackCopy = try CodexResume(pastSession,home:root)
        check(fallbackCopy.directory.path == normalDB.deletingLastPathComponent().path && fallbackCopy.needsConfirmation,
              "resuming with a different signed-in workspace requires confirmation")
        try login.write(to:auth)
        // 5時間枠の半分が経過して 80% 使用 → 予定より 30% 多く、残り時間内に上限
        let hot = Meter(name:"5時間",used:80,resets:t+9000,window:300)
        check(Usage.pace(hot,now:t)?.expected == 50 && Usage.pace(hot,now:t)?.direction == .faster
              && Usage.pace(hot,now:t)?.delta == 30 && Usage.pace(hot,now:t)!.runsOut! < hot.resets,
              "pace ahead, expected marker, and projected run-out")
        check(Usage.paceText(hot,now:t).hasPrefix("30ポイント速い · ") && Usage.paceText(hot,now:t).hasSuffix("に上限見込み"),"pace text for overuse")
        let calm = Meter(name:"週",used:10,resets:t+302400)
        check(Usage.pace(calm,now:t)?.direction == .slower && Usage.pace(calm,now:t)?.runsOut == nil
              && Usage.paceText(calm,now:t) == "40ポイント余裕 · 持つ見込み","pace reserve with window inferred from name")
        check(Usage.pace(Meter(name:"5時間",used:51,resets:t+9000),now:t)?.direction == .steady,
              "small pacing differences are shown as steady")
        let unknown = Usage.meter("5時間",NSNull(),t+9000,now:t)
        check(unknown.used == nil && Usage.pace(unknown,now:t) == nil
              && Usage.meter("5時間",0,t+9000,now:t).used == 0
              && Usage.meter("5時間",50,t,now:t).used == nil,
              "missing and expired readings stay unknown, distinct from a known zero")
        check(Usage.resetText(hot,now:t).hasPrefix("あと 2時間30分 · ") && hot.remaining == 20,"reset countdown and remaining")
        check(Usage.pace(Meter(name:"5時間",used:50,resets:t+17900,window:300),now:t) == nil,"no pace right after a window starts")
        let desk = Desk(scanner:Scanner(home:root))
        var sent = [String]()
        desk.notify = { sent.append($0.title) }
        desk.applyUsage(quotas,now:t)
        var raised = quotas
        raised[1].meters[0].used = 82
        raised[2].meters[0].used = 100
        desk.applyUsage(raised,now:t)
        desk.applyUsage(raised,now:t)
        check(sent == ["Codex · team · acct-tea の5時間枠が 82%","Claude · main の5時間枠が 100%"],"warn once per account when crossing 80% and 100%")
    }

    static func subagentChecks(root: URL) async throws {
        // サブエージェント（Codex と Claude Code）の親紐づけテスト
        let subRoot = root.appendingPathComponent("subagents-fixture")
        let now = Date()
        let nowEpoch = Int(now.timeIntervalSince1970)
        let codexDir = subRoot.appendingPathComponent(".codex")
        try FileManager.default.createDirectory(at:codexDir,withIntermediateDirectories:true)
        let stateDB = codexDir.appendingPathComponent("state_5.sqlite")
        let historyDB = codexDir.appendingPathComponent("thread_history_1.sqlite")
        let parentID = UUID().uuidString.lowercased()
        let child1ID = UUID().uuidString.lowercased()
        let child2ID = UUID().uuidString.lowercased()
        let grandID = UUID().uuidString.lowercased()
        let orphanID = UUID().uuidString.lowercased()
        let child1Source = #"{"subagent":{"thread_spawn":{"parent_thread_id":"\#(parentID)","depth":1,"agent_path":"/root/explorer","agent_nickname":"Franklin","agent_role":"explorer"}}}"#
        let grandSource = #"{"subagent":{"thread_spawn":{"parent_thread_id":"\#(child1ID)","depth":2,"agent_path":"/root/deep","agent_nickname":"Curie","agent_role":null}}}"#
        let orphanSource = #"{"subagent":{"other":"guardian"}}"#
        try exec(stateDB,"""
            CREATE TABLE threads(
                id TEXT PRIMARY KEY,
                name TEXT,
                title TEXT,
                preview TEXT,
                created_at INTEGER,
                updated_at INTEGER,
                cwd TEXT,
                archived INTEGER,
                source TEXT,
                originator TEXT,
                rollout_path TEXT,
                creator_account_id TEXT,
                agent_nickname TEXT,
                agent_role TEXT,
                agent_path TEXT,
                attached_thread_parent_id TEXT
            );
            INSERT INTO threads VALUES('\(parentID)','親タスク','親タスク','親の依頼',\(nowEpoch - 300),\(nowEpoch - 60),'/tmp/proj',0,'cli','codex-tui','','acct-1',NULL,NULL,NULL,NULL);
            INSERT INTO threads VALUES('\(child1ID)','','','探索中',\(nowEpoch - 120),\(nowEpoch - 10),'/tmp/proj',0,'\(child1Source)','codex-tui','','acct-1','Franklin','explorer','/root/explorer',NULL);
            INSERT INTO threads VALUES('\(child2ID)','補助確認','補助確認','ログ確認',\(nowEpoch - 200),\(nowEpoch - 50),'/tmp/proj',0,'vscode','codex-tui','','acct-1',NULL,NULL,NULL,'\(parentID)');
            INSERT INTO threads VALUES('\(grandID)','','','詳細調査',\(nowEpoch - 90),\(nowEpoch - 30),'/tmp/proj',0,'\(grandSource)','codex-tui','','acct-1','Curie',NULL,'/root/deep',NULL);
            INSERT INTO threads VALUES('\(orphanID)','','','内部処理',\(nowEpoch - 80),\(nowEpoch - 20),'/tmp/proj',0,'\(orphanSource)','codex-tui','','acct-1',NULL,NULL,NULL,NULL);
            CREATE TABLE thread_read_receipts(thread_id TEXT PRIMARY KEY, first_unread_turn TEXT);
            """)
        try exec(historyDB,"""
            CREATE TABLE thread_turns(thread_id TEXT, turn_id TEXT, status TEXT, started_at REAL, completed_at REAL, rollout_ordinal INTEGER);
            CREATE TABLE thread_items(thread_id TEXT, turn_id TEXT, item_type TEXT, item_json TEXT, rollout_ordinal INTEGER);
            INSERT INTO thread_turns VALUES('\(parentID)','t-p','completed',\(nowEpoch - 250),\(nowEpoch - 60),1);
            INSERT INTO thread_items VALUES('\(parentID)','t-p','agentMessage','{"text":"親の作業は完了しました"}',1);
            INSERT INTO thread_turns VALUES('\(child1ID)','t-c1','inProgress',\(nowEpoch - 120),0,1);
            INSERT INTO thread_items VALUES('\(child1ID)','t-c1','agentMessage','{"text":"呼び出し元を検索しています"}',1);
            INSERT INTO thread_turns VALUES('\(child2ID)','t-c2','completed',\(nowEpoch - 200),\(nowEpoch - 50),1);
            INSERT INTO thread_items VALUES('\(child2ID)','t-c2','agentMessage','{"text":"ログを確認しました"}',1);
            INSERT INTO thread_turns VALUES('\(grandID)','t-g','completed',\(nowEpoch - 90),\(nowEpoch - 30),1);
            INSERT INTO thread_items VALUES('\(grandID)','t-g','agentMessage','{"text":"孫の調査完了"}',1);
            """)

        let claudeProj = subRoot.appendingPathComponent(".claude/projects/sample-proj")
        try FileManager.default.createDirectory(at:claudeProj,withIntermediateDirectories:true)
        let claudeCLIID = UUID().uuidString.lowercased()
        let iso = ISO8601DateFormatter()
        let recentISO = iso.string(from:now.addingTimeInterval(-30))
        let startISO = iso.string(from:now.addingTimeInterval(-150))
        let staleISO = iso.string(from:now.addingTimeInterval(-7200))
        let cliTranscript = """
            {"type":"user","timestamp":"\(startISO)","cwd":"/tmp/proj","message":{"role":"user","content":"CLI の親依頼"}}
            {"type":"assistant","timestamp":"\(recentISO)","message":{"role":"assistant","stop_reason":"end_turn","content":[{"type":"text","text":"CLI の親応答"}]}}
            """
        try Data(cliTranscript.utf8).write(to:claudeProj.appendingPathComponent("\(claudeCLIID).jsonl"))
        let cliSubDir = claudeProj.appendingPathComponent("\(claudeCLIID)/subagents")
        try FileManager.default.createDirectory(at:cliSubDir,withIntermediateDirectories:true)
        try Data(#"{"agentType":"Explore","description":"Find callers","finished":false}"#.utf8)
            .write(to:cliSubDir.appendingPathComponent("agent-run1.meta.json"))
        let runSubJSONL = """
            {"type":"user","isSidechain":true,"timestamp":"\(startISO)","message":{"role":"user","content":"呼び出し元を探して"}}
            {"type":"assistant","isSidechain":true,"timestamp":"\(recentISO)","message":{"role":"assistant","stop_reason":"tool_use","content":[{"type":"text","text":"rg で調査中"}]}}
            """
        try Data(runSubJSONL.utf8).write(to:cliSubDir.appendingPathComponent("agent-run1.jsonl"))
        try Data(#"{"agentType":"general-purpose","description":"Write tests","finished":true}"#.utf8)
            .write(to:cliSubDir.appendingPathComponent("agent-done1.meta.json"))
        let doneSubJSONL = """
            {"type":"user","isSidechain":true,"timestamp":"\(startISO)","message":{"role":"user","content":"テストを書いて"}}
            {"type":"assistant","isSidechain":true,"timestamp":"\(recentISO)","message":{"role":"assistant","stop_reason":"tool_use","content":[{"type":"text","text":"単体テストを追加しました"}]}}
            """
        try Data(doneSubJSONL.utf8).write(to:cliSubDir.appendingPathComponent("agent-done1.jsonl"))
        try Data(#"{"agentType":"Explore","description":"Old scan"}"#.utf8)
            .write(to:cliSubDir.appendingPathComponent("agent-stale1.meta.json"))
        let staleSubJSONL = """
            {"type":"user","isSidechain":true,"timestamp":"\(staleISO)","message":{"role":"user","content":"古い調査"}}
            {"type":"assistant","isSidechain":true,"timestamp":"\(staleISO)","message":{"role":"assistant","stop_reason":"tool_use","content":[{"type":"text","text":"途中で停止"}]}}
            """
        let staleFile = cliSubDir.appendingPathComponent("agent-stale1.jsonl")
        try Data(staleSubJSONL.utf8).write(to:staleFile)
        let staleMeta = cliSubDir.appendingPathComponent("agent-stale1.meta.json")
        let staleDate = now.addingTimeInterval(-7200)
        try FileManager.default.setAttributes([.modificationDate:staleDate],ofItemAtPath:staleFile.path)
        try FileManager.default.setAttributes([.modificationDate:staleDate],ofItemAtPath:staleMeta.path)

        // Claude Desktop セッションにも cliSessionId 経由でサブエージェントが紐づくこと
        let desktopCliID = UUID().uuidString.lowercased()
        let desktopID = "local_" + UUID().uuidString.lowercased()
        let desktopDir = subRoot.appendingPathComponent("Library/Application Support/Claude/claude-code-sessions/org1/acct1")
        try FileManager.default.createDirectory(at:desktopDir,withIntermediateDirectories:true)
        let desktopJSON = """
            {"sessionId":"\(desktopID)","title":"Desktop 親","cliSessionId":"\(desktopCliID)","lastActivityAt":\(nowEpoch * 1000),"lastTurnEdgeAt":\(nowEpoch * 1000),"completedTurns":1,"cwd":"/tmp/proj"}
            """
        try Data(desktopJSON.utf8).write(to:desktopDir.appendingPathComponent("\(desktopID).json"))
        let deskSubDir = claudeProj.appendingPathComponent("\(desktopCliID)/subagents")
        try FileManager.default.createDirectory(at:deskSubDir,withIntermediateDirectories:true)
        try Data(#"{"agentType":"web-fetch","description":"Fetch docs","finished":true}"#.utf8)
            .write(to:deskSubDir.appendingPathComponent("agent-desk1.meta.json"))
        try Data(#"{"type":"assistant","isSidechain":true,"timestamp":"\#(recentISO)","message":{"role":"assistant","stop_reason":"end_turn","content":[{"type":"text","text":"仕様書を取得しました"}]}}"#.utf8)
            .write(to:deskSubDir.appendingPathComponent("agent-desk1.jsonl"))

        let remoteProj = claudeProj.deletingLastPathComponent().appendingPathComponent("ssh-" + desktopCliID)
        try FileManager.default.createDirectory(at:remoteProj,withIntermediateDirectories:true)
        try Data(#"{"type":"assistant","isSidechain":true,"timestamp":"\#(recentISO)","isApiErrorMessage":true,"error":"rate_limit","message":{"role":"assistant","stop_reason":"stop_sequence","content":[{"type":"text","text":"Usage limit reached"}]}}"#.utf8)
            .write(to:remoteProj.appendingPathComponent("agent-rate1.jsonl"))

        let subScanner = Scanner(home:subRoot)
        let subSnap = await subScanner.scan(now:now)
        let codexSessions = subSnap.sessions.filter { $0.channel == .codex }
        check(codexSessions.count == 1 && codexSessions[0].key == parentID,
              "Codex のサブエージェントと孤児スレッドは単独行に出さない")
        let codexParent = codexSessions[0]
        check(codexParent.status == .replied,
              "子が実行中でも親セッションの状態は推測で書き換えない")
        check(codexParent.subagents.count == 3 && codexParent.runningSubagentCount == 1
              && codexParent.subagentSummary == "サブエージェント 3（実行中 1）",
              "Codex の thread_spawn・attached・孫サブエージェントが親の下にまとまる")
        check(codexParent.subagents.first?.name == "Franklin（explorer）"
              && codexParent.subagents.first?.status == .working
              && codexParent.subagents.first?.detail.contains("呼び出し元") == true,
              "Codex の実行中サブエージェントが先頭に並び名前と抜粋を持つ")
        check(codexParent.subagents.contains { $0.name == "Curie" && $0.detail.contains("孫の調査") }
              && codexParent.subagents.contains { $0.name == "補助確認" && $0.status == .replied },
              "孫サブエージェントと attached 子スレッドの内容が取得できる")

        let claudeCLISessions = subSnap.sessions.filter { $0.channel == .cli }
        check(claudeCLISessions.count == 1 && claudeCLISessions[0].key == claudeCLIID,
              "Claude Code のサブエージェントは単独行に出さない")
        let claudeParent = claudeCLISessions[0]
        check(claudeParent.subagents.count == 3 && claudeParent.runningSubagentCount == 1
              && claudeParent.subagentSummary == "サブエージェント 3（実行中 1）",
              "Claude CLI のサブエージェントが親に紐づき実行中件数を集計できる")
        check(claudeParent.subagents.first?.name == "Find callers · Explore"
              && claudeParent.subagents.first?.status == .working
              && claudeParent.subagents.first?.detail.contains("rg") == true,
              "Claude Code の実行中サブエージェントの名前・状態・抜粋を取得できる")
        check(claudeParent.subagents.contains { $0.id == "done1" && $0.status == .replied && $0.detail.contains("単体テスト") }
              && claudeParent.subagents.contains { $0.id == "stale1" && $0.status == .history },
              "Claude Code の finished=true と30分超の古いサブエージェントを正しく判定する")
        let claudeDesktop = subSnap.sessions.first { $0.channel == .code && $0.key == desktopID }
        check(claudeDesktop?.subagents.count == 2 &&
              claudeDesktop?.subagents.contains { $0.name == "Fetch docs · web-fetch" && $0.status == .replied } == true &&
              claudeDesktop?.subagents.contains { $0.id == "rate1" && $0.status == .failed } == true,
              "Claude Desktop の同じ cliSessionId に通常の子と SSH の利用上限エラーを紐づける")
    }

    static func keepAwakeChecks() {
        // KeepAwake（スリープ防止・電源接続判定・猶予期間・終了時解除）のテスト
        var acquiredCount = 0
        var releasedCount = 0
        var onAC = true
        var fakeNow = Date(timeIntervalSince1970:1_700_000_000)
        let keeper = KeepAwake(
            enabled:true,
            onlyOnACPower:true,
            gracePeriod:120,
            clock:{ fakeNow },
            acquire:{ acquiredCount += 1; return true },
            release:{ releasedCount += 1 },
            isOnACPower:{ onAC },
            watchPowerChanges:false
        )
        let defaults = UserDefaults(suiteName:"desk-awake-" + UUID().uuidString)!
        let awakeDesk = Desk(stateDefaults:defaults,clock:{ fakeNow },keepAwake:keeper)
        check(awakeDesk.preventSleepWhileWorking && awakeDesk.preventSleepOnlyOnAC,
              "スリープ防止と電源接続時のみは既定でオン")

        keeper.update(macWorkingCount:0,now:fakeNow)
        check(acquiredCount == 0 && awakeDesk.sleepPreventionState == .inactive,
              "実行中 0 件ではスリープ防止を開始しない")

        keeper.update(macWorkingCount:2,now:fakeNow)
        check(acquiredCount == 1 && releasedCount == 0
              && awakeDesk.sleepPreventionState == .active(workingCount:2)
              && awakeDesk.sleepPreventionState.isPreventingSleep,
              "Mac で実行中が 1 件以上あるとスリープ防止を開始する")

        // バッテリー駆動へ切り替わると休止し、電源接続時のみをオフにするとバッテリーでも防止する
        onAC = false
        keeper.refreshPowerState(now:fakeNow)
        check(releasedCount == 1 && awakeDesk.sleepPreventionState == .pausedOnBattery
              && !awakeDesk.sleepPreventionState.isPreventingSleep,
              "電源接続時のみオンのときバッテリー駆動ではスリープ防止を解除する")

        awakeDesk.preventSleepOnlyOnAC = false
        check(acquiredCount == 2 && awakeDesk.sleepPreventionState == .active(workingCount:2),
              "電源接続時のみをオフにするとバッテリー駆動でもスリープ防止する")

        onAC = true
        awakeDesk.preventSleepOnlyOnAC = true
        check(acquiredCount == 2 && releasedCount == 1 && awakeDesk.sleepPreventionState == .active(workingCount:2),
              "AC 電源に戻しても防止状態をそのまま維持する")

        // 0 件になっても猶予期間（2分）は保持し、猶予中の再稼働で維持する
        keeper.update(macWorkingCount:0,now:fakeNow)
        check(releasedCount == 1 && awakeDesk.sleepPreventionState.isPreventingSleep,
              "実行中が 0 件になっても猶予期間中はスリープ防止を保持する")
        fakeNow = fakeNow.addingTimeInterval(60)
        keeper.update(macWorkingCount:0,now:fakeNow)
        check(releasedCount == 1 && awakeDesk.sleepPreventionState.isPreventingSleep,
              "猶予期間の途中（60秒）ではまだ解除しない")
        keeper.update(macWorkingCount:1,now:fakeNow)
        check(acquiredCount == 2 && releasedCount == 1 && awakeDesk.sleepPreventionState == .active(workingCount:1),
              "猶予中に再稼働したら解除せずそのまま維持する")

        // 0 件から猶予期間経過後に解除される
        keeper.update(macWorkingCount:0,now:fakeNow)
        fakeNow = fakeNow.addingTimeInterval(120)
        keeper.update(macWorkingCount:0,now:fakeNow)
        check(releasedCount == 2 && awakeDesk.sleepPreventionState == .inactive
              && !awakeDesk.sleepPreventionState.isPreventingSleep,
              "猶予期間（120秒）経過後にスリープ防止を解除する")

        // 設定オフおよび stop() で即解除される
        keeper.update(macWorkingCount:1,now:fakeNow)
        check(acquiredCount == 3 && awakeDesk.sleepPreventionState.isPreventingSleep,"再稼働で再度スリープ防止を開始")
        awakeDesk.preventSleepWhileWorking = false
        check(releasedCount == 3 && awakeDesk.sleepPreventionState == .disabled,
              "設定をオフにすると即座にスリープ防止を解除する")
        awakeDesk.preventSleepWhileWorking = true
        check(acquiredCount == 4 && awakeDesk.sleepPreventionState.isPreventingSleep,"設定をオンに戻すと再びスリープ防止する")
        awakeDesk.stop()
        check(releasedCount == 4 && !awakeDesk.sleepPreventionState.isPreventingSleep,
              "stop() 時に猶予を待たず即座にスリープ防止を解除する")

        // myDesktop の実行中セッションだけでは Mac のスリープ防止を作動させない
        let remotePayload = RemoteSnapshot(
            version:1,
            revision:String(repeating:"a",count:64),
            unchanged:false,
            issues:[],
            sessions:[
                RemoteSnapshot.Row(
                    kind:"codex",key:UUID().uuidString.lowercased(),title:"remote work",
                    detail:"",request:"",status:"実行中",folder:"/tmp",
                    updated:fakeNow.timeIntervalSince1970,waitingSince:nil,
                    awaitingApproval:nil,awaitingAnswer:nil,completionAt:nil,
                    accountID:nil,accountName:nil,liveProcess:true,codexCLI:true,gravityCLI:nil
                )
            ]
        )
        let remoteDefaults = UserDefaults(suiteName:"desk-awake-remote-" + UUID().uuidString)!
        var remoteAcquires = 0
        let remoteKeeper = KeepAwake(
            enabled:true,onlyOnACPower:true,gracePeriod:120,clock:{ fakeNow },
            acquire:{ remoteAcquires += 1; return true },release:{},isOnACPower:{ true },
            watchPowerChanges:false
        )
        let remoteDesk = Desk(remoteEnabled:true,stateDefaults:remoteDefaults,clock:{ fakeNow },keepAwake:remoteKeeper)
        remoteDesk.applyRemote(remotePayload,observedAt:fakeNow)
        remoteDesk.combine(at:fakeNow)
        check(remoteAcquires == 0 && !remoteDesk.sleepPreventionState.isPreventingSleep,
              "myDesktop の実行中セッションだけでは Mac のスリープ防止を作動させない")
    }

    static func reportAndTodoChecks(root: URL) async throws {
        let sandboxHome = root.appendingPathComponent("reports-todo-home",isDirectory:true)
        try FileManager.default.createDirectory(at:sandboxHome,withIntermediateDirectories:true)
        var cal = Calendar(identifier:.gregorian)
        cal.timeZone = TimeZone(identifier:"Asia/Tokyo")!

        // 1. ActivityLog: 状態変化の記録、本文を保存しないこと、90日保持
        let logURL = ActivityLog.defaultURL(home:sandboxHome)
        let log = ActivityLog(fileURL:logURL)
        let day1Morning = cal.date(from:DateComponents(year:2026,month:12,day:13,hour:10,minute:0))!
        let day1WaitStart = day1Morning.addingTimeInterval(600)
        let day1WaitEnd = day1WaitStart.addingTimeInterval(420)
        let day1Done = day1WaitEnd.addingTimeInterval(300)
        let secretBody = "BODY_TEXT_MUST_NOT_BE_SAVED"

        var tracker = ActivityTracker()
        let sMacWorking = Session(channel:.codex,key:"rep-1",title:"日報の集計ロジック実装",detail:secretBody,
                                  updated:day1Morning,status:.working,request:secretBody)
        let sRemoteWorking = Session(channel:.cli,key:"rep-2",title:"評価スクリプト実行",detail:secretBody,
                                     updated:day1Morning,status:.working,request:secretBody,remote:true)
        let initial = tracker.observeSessions([sMacWorking,sRemoteWorking],at:day1Morning,log:log)
        check(initial.isEmpty,"ActivityTracker does not log pre-existing state on first observation")

        var sMacWaiting = sMacWorking
        sMacWaiting.status = .waiting
        sMacWaiting.waitingSince = day1WaitStart.timeIntervalSince1970
        sMacWaiting.awaitingApproval = true
        sMacWaiting.updated = day1WaitStart
        let waitEvents = tracker.observeSessions([sMacWaiting,sRemoteWorking],at:day1WaitStart,log:log)
        check(waitEvents.count == 1 && waitEvents[0].status == StateTag.waiting.rawValue,"ActivityTracker logs transition into waiting")

        var sMacResumed = sMacWaiting
        sMacResumed.status = .working
        sMacResumed.waitingSince = nil
        sMacResumed.updated = day1WaitEnd
        let resumeEvents = tracker.observeSessions([sMacResumed,sRemoteWorking],at:day1WaitEnd,log:log)
        check(resumeEvents.count == 1 && Int((resumeEvents[0].waitingDuration ?? 0).rounded()) == 420,
              "ActivityTracker records waiting duration when leaving waiting state")

        var sMacDone = sMacResumed
        sMacDone.status = .unread
        sMacDone.completionAt = day1Done
        sMacDone.updated = day1Done
        let sRemoteFailed = Session(channel:.cli,key:"rep-3",title:"ビルド失敗の調査",detail:secretBody,
                                    updated:day1Done,status:.failed,request:secretBody,remote:true)
        _ = tracker.observeSessions([sMacDone,sRemoteWorking,sRemoteFailed],at:day1Done,log:log)

        let rawLogText = try String(contentsOf:logURL,encoding:.utf8)
        check(!rawLogText.contains(secretBody),"ActivityLog never writes request or detail body text")

        // 使用量推移の記録と90日超え行の自動削除
        let q1 = Quota(name:"Codex",meters:[Meter(name:"5時間",used:25,resets:day1Morning.timeIntervalSince1970 + 7200)],
                       observed:day1Morning.timeIntervalSince1970,account:"acct-1",label:"研究用")
        let q2 = Quota(name:"Codex",meters:[Meter(name:"5時間",used:62,resets:day1Done.timeIntervalSince1970 + 7200)],
                       observed:day1Done.timeIntervalSince1970,account:"acct-1",label:"研究用")
        _ = tracker.observeUsage([q1],names:[:],at:day1Morning,log:log)
        let dupUsage = tracker.observeUsage([q1],names:[:],at:day1Morning.addingTimeInterval(60),log:log)
        check(dupUsage.isEmpty,"ActivityTracker skips unchanged usage samples within minimum interval")
        _ = tracker.observeUsage([q2],names:[:],at:day1Done,log:log)

        let oldDate = day1Done.addingTimeInterval(-95 * 86_400)
        log.append([ActivityEntry(at:oldDate.timeIntervalSince1970,kind:.state,id:"old/1",title:"古い記録",
                                  status:StateTag.unread.rawValue,service:"Codex",machine:"Mac")],now:day1Done)
        let pruned = log.prune(now:day1Done)
        check(pruned == 1 && log.load().allSatisfy { $0.id != "old/1" },"ActivityLog prunes entries older than 90 days")

        // 2. 日報・週報の集計とソフトウェア版・AI版・安全なObsidian書き出し
        let dailyRange = PeriodRange.daily(for:day1Morning,calendar:cal)
        let loadedEntries = log.load(from:dailyRange.start,to:dailyRange.end)
        let summary = PeriodReportBuilder.summarize(
            range:dailyRange,
            sessions:[sMacDone,sRemoteWorking,sRemoteFailed],
            entries:loadedEntries,
            currentQuotas:[q2],
            now:day1Done.addingTimeInterval(600)
        )
        check(summary.completed.count == 1 && summary.completed[0].title == "日報の集計ロジック実装","daily summary counts completed sessions")
        check(summary.waitingCount == 1 && Int(summary.waitingTotalSeconds.rounded()) == 420,"daily summary tracks waiting count and total duration")
        check(summary.stillWorking.count == 1 && summary.stillWorking[0].machine == "myDesktop","daily summary tracks still-working sessions")
        check(summary.errors.count == 1 && summary.errors[0].title == "ビルド失敗の調査","daily summary includes errors")
        check(summary.usageTrends.count == 1 && summary.usageTrends[0].meters.first?.firstUsed == 25 && summary.usageTrends[0].meters.first?.lastUsed == 62,
              "daily summary tracks usage progression across period")

        let swMarkdown = PeriodReportBuilder.softwareMarkdown(kind:.daily,summary:summary)
        check(swMarkdown.contains("# 日報 2026-12-13") && swMarkdown.contains("25% → 62%") && !swMarkdown.contains(";"),
              "software report formats summary cleanly without semicolons")

        let exportDir = sandboxHome.appendingPathComponent("Documents/obsidian/planning/agent-reports",isDirectory:true)
        let firstExport = PeriodReportExporter.export(
            kind:.daily,range:dailyRange,body:swMarkdown,generatedAt:day1Done,usedAI:false,directory:exportDir
        )
        let exportedURL = exportDir.appendingPathComponent("2026-12-13.md")
        let exportedText = try String(contentsOf:exportedURL,encoding:.utf8)
        check(firstExport == .written(exportedURL.path) && PeriodReportExporter.hasGeneratedMarker(in:exportedText),
              "exporter writes YAML frontmatter with generated_by: session-desk")

        // 自動生成マーカー付きの既存ファイルは上書きできる
        let overwriteExport = PeriodReportExporter.export(
            kind:.daily,range:dailyRange,body:"# 日報 2026-12-13\n更新版",generatedAt:day1Done.addingTimeInterval(60),usedAI:true,directory:exportDir
        )
        let updatedText = try String(contentsOf:exportedURL,encoding:.utf8)
        check(overwriteExport == .written(exportedURL.path) && updatedText.contains("更新版") && updatedText.contains("ai_assisted: true"),
              "exporter overwrites file that has generated_by: session-desk marker")

        // 人が書いた既存ファイル（マーカーなし）は絶対に上書きしない
        let monday = cal.date(from:DateComponents(year:2026,month:12,day:14,hour:9,minute:0))!
        let prevWeek = PeriodRange.previousISOWeek(before:monday,calendar:cal)
        check(prevWeek.key == "2026-W50" && prevWeek.startDay == "2026-12-07" && prevWeek.endDay == "2026-12-13",
              "previous ISO week range resolves Monday through Sunday")
        let humanFile = exportDir.appendingPathComponent(prevWeek.filename)
        let humanContent = "# 手書きの週報\nここは絶対に残す内容\n"
        try Data(humanContent.utf8).write(to:humanFile)
        let blockedExport = PeriodReportExporter.export(
            kind:.weekly,range:prevWeek,body:"# 自動週報",generatedAt:monday,usedAI:false,directory:exportDir
        )
        let humanAfter = try String(contentsOf:humanFile,encoding:.utf8)
        check(blockedExport == .skippedHumanFile(humanFile.path) && humanAfter == humanContent,
              "exporter refuses to overwrite human-written file without generated_by marker")

        // 3. 自動生成タイミングと1日1回の外部AI制限
        let firstLaunchPlan = AutoReportPlanner.plan(
            now:day1Done,lastObservedDay:nil,lastAutoDailyKey:nil,lastAutoWeeklyKey:nil,lastAutoAIDate:nil,calendar:cal
        )
        check(firstLaunchPlan.jobs.isEmpty && firstLaunchPlan.todayKey == "2026-12-13",
              "auto report planner does not trigger immediately on first observation")

        let mondayRollover = AutoReportPlanner.plan(
            now:monday,lastObservedDay:"2026-12-13",lastAutoDailyKey:nil,lastAutoWeeklyKey:nil,lastAutoAIDate:nil,calendar:cal
        )
        check(mondayRollover.jobs.count == 2 && mondayRollover.jobs[0].kind == .daily && mondayRollover.jobs[1].kind == .weekly,
              "Monday date rollover schedules both yesterday daily and previous weekly reports")
        check(mondayRollover.jobs.filter(\.allowAI).count == 1,
              "auto report limits external AI invocation to once per day")

        // Desk 経由の AI フォールバックと自動生成
        let reportDefaults = UserDefaults(suiteName:"desk-reports-"+UUID().uuidString)!
        var aiCalls = 0
        let reportDesk = Desk(
            scanner:Scanner(home:sandboxHome),
            stateDefaults:reportDefaults,
            modelAvailability:{ .available },
            clock:{ monday },
            activityLogEnabled:true,
            autoReportsEnabled:true,
            generatePeriodReport:{ kind, _ in
                aiCalls += 1
                return "# AI \(kind.label)\n要約テスト"
            }
        )
        reportDesk.snapshot.sessions = [sMacDone,sRemoteWorking]
        reportDefaults.set("2026-12-13",forKey:"lastObservedReportDay")
        reportDefaults.set(true,forKey:"ai")
        let autoDesk = Desk(
            scanner:Scanner(home:sandboxHome),
            stateDefaults:reportDefaults,
            modelAvailability:{ .available },
            clock:{ monday },
            activityLogEnabled:true,
            autoReportsEnabled:true,
            generatePeriodReport:{ kind, _ in
                aiCalls += 1
                return "# AI \(kind.label)\n自動要約"
            }
        )
        autoDesk.snapshot.sessions = [sMacDone,sRemoteWorking]
        autoDesk.scheduleAutoReportsIfNeeded(at:monday,calendar:cal)
        await autoDesk.waitForAutoReports()
        check(aiCalls == 1 && autoDesk.dailyReport?.usedAI == true && autoDesk.weeklyReport?.usedAI == false,
              "Desk auto-generates daily and weekly on Monday rollover with at most one AI call")

        autoDesk.privateView = true
        check(autoDesk.dailyReport == nil && autoDesk.weeklyReport == nil,
              "プレビューを隠すと表示中の日報と週報を破棄する")
        let privateReport = await autoDesk.generatePeriodReport(kind:.daily,target:.previous,at:monday,calendar:cal)
        check(aiCalls == 1 && !privateReport.usedAI && !privateReport.markdown.contains(sMacDone.title)
              && privateReport.exportOutcome == .disabled,
              "プレビューを隠すと外部 AI を実行せず件名を伏せ、書き出しの既定はオフ")

        let fallbackDesk = Desk(
            scanner:Scanner(home:sandboxHome),
            stateDefaults:UserDefaults(suiteName:"desk-reports-fallback-"+UUID().uuidString)!,
            modelAvailability:{ .available },
            clock:{ monday },
            generatePeriodReport:{ _, _ in throw CocoaError(.executableLoad) }
        )
        fallbackDesk.useModel = true
        fallbackDesk.reportExportEnabled = false
        let fallbackReport = await fallbackDesk.generatePeriodReport(kind:.daily,target:.previous,at:monday,calendar:cal)
        check(!fallbackReport.usedAI && fallbackReport.markdown.contains("# 日報 2026-12-13") && fallbackReport.exportOutcome == .disabled,
              "failed AI generation falls back to software report and respects export toggle")

        // 4. AI_TODO.md の解析・セッション紐づけ・mtime変更検知（読み取り専用）
        let todoURL = sandboxHome.appendingPathComponent("Documents/obsidian/planning/AI_TODO.md")
        try FileManager.default.createDirectory(at:todoURL.deletingLastPathComponent(),withIntermediateDirectories:true)
        let resultFile1 = sandboxHome.appendingPathComponent("Documents/draft_one.md")
        try Data("draft".utf8).write(to:resultFile1)
        let todoFixture = """
        # AI_TODO.md

        ## ルール
        - [ ] ここはキュー外なので無視する

        ## キュー
        - [ ] T-20261214-01 | 評価ボードの測定手順をまとめる
          - 種類: 調査
          - 対象: ~/Documents/board/
          - 内容: 測定手順を整理する
          - 完了条件: メモを作成
        - [ ] T-20261214-02 | リリースノートの確認
          - 種類: 下書き
        - [x] T-20261213-01 | 論文メモの下書き作成
          - 種類: 下書き
          - 結果:
            - \(resultFile1.path)
            - ~/Documents/second_draft.md
        - [!] T-20261212-01 | 卒論本文の校正
          - 種類: 下書き
          - 理由: 対象がこのマシンに無い

        ## メモ
        - [ ] T-20261299-99 | キュー終了後の行は無視
        """
        try Data(todoFixture.utf8).write(to:todoURL)

        let parsedTasks = AITodoParser.parse(todoFixture,home:sandboxHome)
        check(parsedTasks.count == 4,"AITodoParser parses only tasks under ## キュー")
        check(parsedTasks[2].resultPaths.count == 2 && parsedTasks[2].resultPaths[0] == resultFile1.path
              && parsedTasks[2].resultPaths[1] == sandboxHome.appendingPathComponent("Documents/second_draft.md").path,
              "AITodoParser extracts multi-line results and expands tilde paths")
        check(parsedTasks[3].rawState == .blocked && parsedTasks[3].reason == "対象がこのマシンに無い",
              "AITodoParser parses blocked state and reason")

        let todoSessions = [
            Session(channel:.codex,key:"todo-s1",title:"タスク処理",detail:"T-20261214-01 の測定手順を調べています",
                    updated:monday,status:.working,request:"T-20261214-01 をお願い"),
            Session(channel:.cli,key:"todo-s2",title:"論文メモの下書き作成について",detail:"下書き完了",
                    updated:day1Done,status:.replied,remote:true)
        ]
        let matcher = AITodoMatcher()
        let linkedEntries = await matcher.link(tasks:parsedTasks,sessions:todoSessions)
        check(linkedEntries[0].status == .inProgress && linkedEntries[0].linkedSessionID == todoSessions[0].id,
              "pending AI_TODO linked to active session shows as 処理中")
        check(linkedEntries[1].status == .pending && linkedEntries[1].linkedSessionID == nil,
              "unlinked pending AI_TODO stays 待機")
        check(linkedEntries[2].status == .done && linkedEntries[2].linkedSessionMachine == "myDesktop",
              "completed AI_TODO links by title across myDesktop sessions")
        check(linkedEntries[3].status == .blocked,"blocked AI_TODO keeps できなかった status")

        var changedSessions = todoSessions
        changedSessions[0].status = .history
        let completedLinks = await matcher.link(tasks:parsedTasks,sessions:changedSessions)
        check(completedLinks[0].status == .pending && completedLinks[0].linkedSessionID == todoSessions[0].id,
              "照合のキャッシュを使ってもセッションの状態は更新する")
        changedSessions[0].request = ""
        changedSessions[0].detail = ""
        let editedLinks = await matcher.link(tasks:parsedTasks,sessions:changedSessions)
        check(editedLinks[0].linkedSessionID == nil,"依頼と本文が変化したセッションは再照合する")
        let accented = AITodoTask(id:"TODO-1",title:"Synthèse du travail",rawState:.pending)
        let decomposed = Session(channel:.cli,key:"accented",title:"Synthe\u{300}se du travail",
                                 detail:"",updated:monday,status:.working)
        let unicodeLinks = await matcher.link(tasks:[accented],sessions:[decomposed])
        check(unicodeLinks.first?.linkedSessionID == decomposed.id,"合成済み文字と結合文字を同じ題名として照合する")

        let todoDesk = Desk(scanner:Scanner(home:sandboxHome),
                            stateDefaults:UserDefaults(suiteName:"desk-todo-"+UUID().uuidString)!,
                            aiTodoURL:todoURL)
        todoDesk.snapshot.sessions = todoSessions
        todoDesk.refreshAITodo()
        todoDesk.snapshot.sessions = Array(todoSessions.dropFirst())
        todoDesk.refreshAITodo()
        for _ in 0..<100 {
            if todoDesk.aiTodo.entries.count == parsedTasks.count { break }
            try await Task.sleep(for:.milliseconds(10))
        }
        check(todoDesk.aiTodo.entries.count == parsedTasks.count && todoDesk.aiTodo.entries.first?.status == .pending &&
              todoDesk.aiTodo.entries[2].linkedSessionID == todoSessions[1].id,
              "非同期のタスク照合には最新のセッション一覧を反映する")
        todoDesk.refreshAITodo()
        todoDesk.privateView = true
        await Task.yield()
        check(todoDesk.aiTodo.entries.isEmpty,"プレビューを隠す設定で照合中のタスクも非表示にする")
        todoDesk.stop()

        // mtime 変更検知と AI_TODO.md 非書き換えの確認
        var todoReader = AITodoReader()
        let firstRead = todoReader.reloadIfNeeded(url:todoURL,home:sandboxHome)
        let secondRead = todoReader.reloadIfNeeded(url:todoURL,home:sandboxHome)
        check(firstRead.changed && !secondRead.changed && secondRead.tasks.count == 4,
              "AITodoReader skips re-parse when file stamp is unchanged")
        let updatedTodo = todoFixture.replacingOccurrences(of:"- [ ] T-20261214-02 |",with:"- [x] T-20261214-02 |")
        try Data(updatedTodo.utf8).write(to:todoURL)
        try FileManager.default.setAttributes([.modificationDate:monday.addingTimeInterval(10)],ofItemAtPath:todoURL.path)
        let thirdRead = todoReader.reloadIfNeeded(url:todoURL,home:sandboxHome)
        check(thirdRead.changed && thirdRead.tasks[1].rawState == .done,
              "AITodoReader reloads when AI_TODO.md changes")
        let todoAfter = try String(contentsOf:todoURL,encoding:.utf8)
        check(todoAfter == updatedTodo,
              "AI_TODO.md is strictly read-only")
        _ = reportDesk
    }
}
