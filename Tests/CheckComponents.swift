import Foundation

@MainActor
extension Check {
    static func handoffChecks(root: URL) throws {
        let id = "118076c8-7d7f-4c4c-9ec9-e263966f2e07"
        let folder = root.appendingPathComponent("demo work").path
        let now = Date(timeIntervalSince1970:1_797_130_000)
        let item = Session(channel:.codex,key:id,title:"検索機能",detail:"検索条件の回答待ち",
                           updated:now,status:.waiting,folder:folder,request:"最新の依頼",codexCLI:true)
        let history = root.appendingPathComponent("handoff-fixture",isDirectory:true)
        try FileManager.default.createDirectory(at:history,withIntermediateDirectories:true)
        let transcript = history.appendingPathComponent("rollout.jsonl")
        let first = #"{"type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"検索を追加して"}]}}"#
        let padding = String(repeating:#"{"type":"event_msg","payload":{"type":"token_count"}}"# + "\n",count:3000)
        let last = """
            {"type":"response_item","payload":{"type":"message","role":"assistant","content":[{"type":"output_text","text":"一覧に検索欄を追加しました"}]}}
            {"type":"response_item","payload":{"type":"custom_tool_call_output","output":"Success. Updated the following files:\\nM Sources/Search.swift"}}
            {"type":"response_item","payload":{"type":"custom_tool_call_output","output":"Error. Could not change ignored.swift"}}
            {"type":
            """
        try Data((first + "\n" + padding + last).utf8).write(to:transcript)
        let excerpt = Handoff.excerpt(from:transcript,under:history,channel:.codex)
        let memo = Handoff.markdown(item,excerpt:excerpt)
        check(excerpt.request == "検索を追加して" && excerpt.files == ["Sources/Search.swift"] &&
              ["検索を追加して","一覧に検索欄を追加しました","未完了のこと","検索条件の回答待ち","次にやること",folder,"Codex CLI",id]
                .allSatisfy { memo.contains($0) },"引き継ぎメモを元の依頼・直近の記録・成功した編集から生成する")
        let empty = Handoff.excerpt(from:transcript,under:history.appendingPathComponent("another"),channel:.codex)
        check(empty.request.isEmpty && empty.messages.isEmpty,"引き継ぎに履歴の保存先の外を使わない")
        let file = try Handoff.save(memo,for:item,home:root,now:now)
        let collision = try Handoff.save("別のメモ",for:item,home:root,now:now)
        check(file.deletingLastPathComponent().path == root.appendingPathComponent("Library/Application Support/Session Desk/Handoffs").path &&
              file.lastPathComponent.hasSuffix("-\(id).md") && collision != file &&
              (try? String(contentsOf:file,encoding:.utf8)) == memo,"メモの保存先を固定し同時刻のメモを上書きしない")
        let unsafe = Session(channel:.codex,key:"../other",title:"",detail:"",updated:now,status:.working,folder:folder)
        check((try? Handoff.save(memo,for:unsafe,home:root)) == nil,"元の ID にパスを含むメモを保存しない")

        var known = item
        known.accountID = id
        let quota = Quota(name:"Codex",meters:[],observed:0,account:id)
        var remote = known
        remote.remote = true
        check(Handoff.matches(known,source:quota) && !Handoff.matches(item,source:quota) &&
              !Handoff.matches(remote,source:quota),"アカウント固有の上限と元の端末にセッションを照合する")
        check(Handoff.markdown(item,excerpt:Handoff.Excerpt(request:"token=secret-value")).contains("•••"),
              "引き継ぎメモの既定値は認証情報を伏せる")
        check((try FileManager.default.attributesOfItem(atPath:file.path)[.posixPermissions] as? NSNumber)?.intValue == 0o600,
              "引き継ぎメモは所有者のみが読み書きできる")
        for (provider,cli) in [(Provider.codex,"codex"),(.claude,"claude"),(.cursor,"cursor-agent"),(.gravity,"agy")] {
            var quota = Quota(name:provider.rawValue,meters:[],observed:0)
            if provider == .codex || provider == .claude {
                quota.profile = AccountProfile(provider:provider,account:id,directory:root,ready:true)
            }
            let launch = try Handoff.terminal(for:quota,folder:folder,home:root,exists:{ _ in true })
            check(launch.executable == TerminalLaunch.wezterm && launch.arguments.prefix(5) == ["start","--new-tab","--cwd",folder,"--"] &&
                  launch.arguments.contains(root.path + "/.local/bin/" + cli) && !launch.arguments.contains("resume"),
                  "\(cli) は元の作業フォルダで新しい会話を開く")
        }
    }

    static func gitAndLoopChecks(root: URL) throws {
        let repo = root.appendingPathComponent("sample")
        try FileManager.default.createDirectory(at:repo,withIntermediateDirectories:true)
        func git(_ args: String...) {
            check(GitInsight.run(repo.path,args) != nil,"Git " + args[0])
        }
        git("init","-b","sample")
        let file = repo.appendingPathComponent("note.txt")
        try Data("old\n".utf8).write(to:file)
        git("add","note.txt")
        git("-c","user.name=Test","-c","user.email=test@example.invalid","-c","commit.gpgsign=false","-c","core.hooksPath=/dev/null","commit","-m","sample")
        git("branch","base")
        git("branch","--set-upstream-to=base")
        try Data("new\nsecond\n".utf8).write(to:file)
        var result = GitInsight.inspect(repo.path)
        check(result.branch == "sample" && result.delta == "1件 +2/-1" && result.files == ["note.txt"] &&
              result.upstream == "↑0 ↓0","Git の変更行数と追跡先")
        result.applyPR(Data(#"{"number":7,"state":"OPEN","isDraft":true,"statusCheckRollup":[{"conclusion":"FAILURE"}]}"#.utf8))
        check(result.failed && result.pr == "#7 draft CI fail","PR と CI 失敗")
        let log = repo.appendingPathComponent("sample.jsonl")
        let line = #"{"message":{"id":"one","usage":{"input_tokens":20,"output_tokens":5,"cache_read_input_tokens":7}}}"# + "\n"
        try Data((line + line).utf8).write(to:log)
        var detector = LoopDetector()
        detector.update(log)
        detector.update(log)
        check(detector.usage == TokenUsage(input:20,output:5,cached:7),"Claude の重複メッセージを除く")
        let handle = try FileHandle(forWritingTo:log)
        try handle.seekToEnd()
        try handle.write(contentsOf:Data(line.replacingOccurrences(of:"one",with:"two").utf8))
        try handle.close()
        detector.update(log)
        check(detector.usage?.input == 40,"追記分の集計")
        detector = LoopDetector()
        func tokens(_ amount: Int) -> Object {
            let totals = ["input_tokens":amount,"output_tokens":8,"cached_input_tokens":3]
            let payload: Object = ["type":"token_count","info":["total_token_usage":totals]]
            return ["payload":payload]
        }
        detector.consume(tokens(10))
        check(detector.observe(result) == 0 && detector.usage?.cached == 3,"Codex の累積値")
        detector.consume(tokens(10 + LoopDetector.growthLimit))
        check(detector.observe(result) == 1,"差分が変わらないトークン増加")
        let call = ["payload":["type":"function_call","name":"exec_command","arguments":#"{"cmd":"test"}"#]]
        for _ in 1..<LoopDetector.warning { detector.consume(call) }
        check(detector.level == 0,"反復の閾値未満")
        detector.consume(call)
        check(detector.level == 1,"同一コマンドはバッジのみ")
        for _ in 0..<LoopDetector.errorLimit {
            detector.consume(["payload":["type":"function_call_output","output":"Exit code: 1\nOutput:\ntest result: FAILED."]])
        }
        check(detector.level == 2 && detector.testFailed,"反復エラーとテスト失敗")
        var monitor = MonitorActivity()
        let now = Date()
        var session = Session(channel:.codex,key:"loop",title:"例",detail:"",updated:now,status:.working)
        monitor.evaluate([session],privateView:true,at:now)
        session.loopLevel = detector.level
        check(monitor.evaluate([session],privateView:true,at:now).first?.kind == .loop &&
              monitor.evaluate([session],privateView:true,at:now).isEmpty,"空回りの通知は遷移時だけ")
    }

    static func quotaPresentationChecks(root: URL) {
        func candidate(_ id:String, _ short:Double, _ week:Double) -> Quota {
            Quota(name:"Codex",meters:[Meter(name:"5時間",used:short,resets:200000),
                Meter(name:"週",used:week,resets:200000)],observed:99000,account:id,
                profile:AccountProfile(provider:.codex,account:id,directory:root,ready:true))
        }
        let a = candidate("a",2,95), b = candidate("b",40,50)
        var stale = candidate("c",1,1)
        stale.observed = 1
        check(Usage.recommended([a,b,stale],service:"Codex",current:a.id,now:100000) == b,"週枠と鮮度を含む継続候補")
        check(Usage.recommended([candidate("d",100,2)],service:"Codex",current:nil,now:100000) == nil,"上限到達は推奨しない")
        let claude = Quota(name:"Claude",meters:[Meter(name:"週",used:35,resets:200000)],
                           observed:99000,account:"claude")
        let antigravity = Quota(name:"Antigravity",meters:[Meter(name:"週",used:20,resets:200000)],
                                observed:99000,account:"Gemini Models",label:"Gemini Models")
        let expiredCursor = Quota(name:"Cursor",meters:[Meter(name:"使用",used:1,resets:90000)],
                                   observed:99000)
        check(Usage.recommendedOverall(codex:b,claude:claude,external:[antigravity,expiredCursor],now:100000) == antigravity,
              "全体の推奨はモデルグループも比較しリセット済みの枠は除外する")
        check(Usage.recommendedOverall(codex:b,claude:claude,external:[expiredCursor],now:100000) == claude,
              "外部サービスの有効な使用量がなければ利用できるアカウントを比較する")
        check(Usage.recommendedOverall(codex:nil,claude:nil,external:[expiredCursor],now:100000) == nil,
              "使用量が有効な候補がなければ全体の推奨は空になる")
        let limits = Desk(stateDefaults:UserDefaults(suiteName:"desk-alerts-"+UUID().uuidString)!)
        var notices: [UsageAlert] = []
        limits.notify = { notices.append($0) }
        let full = candidate("a",100,100)
        check(Usage.alternative(for:a,in:[a,b],now:100000) == nil &&
              Usage.alternative(for:a,in:[a,b],now:100000,requiresLimit:false) == b,
              "通知の上限条件を保ち、行からの手動切り替えには通常時も候補を出す")
        let rejection = Quota(name:"Claude",meters:[],observed:0,note:"上限到達",blockedUntil:100030)
        var cursorQuota = Quota(name:"Cursor",meters:[Meter(name:"プラン",used:12,resets:0)],observed:100000)
        var group = antigravity
        group.observed = 100000
        limits.applyUsage([full,b],now:100000)
        limits.applyCursorUsage(cursorQuota,now:100000)
        limits.applyAntigravityUsage([group],now:100000)
        check(notices.isEmpty,"初回取得では過去の上限を通知しない")
        limits.applyUsage([a,b],now:100001)
        limits.applyUsage([full,b],now:100002)
        limits.applyUsage([full,b],now:100003)
        check(notices.count == 1 && notices.first?.sourceID == full.id && notices.first?.body.contains("Cursor（残り88%）") == true,
              "複数枠が同時に上限に達したら最も余裕のある別サービスを一度だけ通知")
        cursorQuota.meters[0].used = 100
        limits.applyCursorUsage(cursorQuota,now:100004)
        check(notices.count == 2 && limits.alternative(for:full.id,now:100004) == group,
              "通知後に上限に達した候補は除外して再計算")
        group.meters[0].used = 100
        limits.applyAntigravityUsage([group],now:100005)
        check(notices.count == 3 && limits.alternative(for:full.id,now:100005) == b,
              "別サービスに空きがなければログイン済みの別アカウントを推奨")
        limits.applyUsage([a,b,rejection],now:100006)
        limits.applyUsage([a,b,rejection],now:100007)
        check(notices.count == 4 && notices.last?.sourceID == rejection.id &&
              limits.alternative(for:rejection.id,now:100030) == nil && limits.alternative(for:full.id,now:100006) == nil,
              "使用率のない拒否も通知し、解除後は古い通知から開かない")
        limits.alertUsage = false
        limits.applyUsage([full,b],now:100008)
        limits.alertUsage = true
        limits.applyUsage([full,b],now:100009)
        check(notices.count == 4,"通知オフ中に到達した上限は遡って通知しない")
        var codexNote = a
        codexNote.note = "上限到達"
        limits.applyUsage([a],now:100010)
        limits.applyUsage([codexNote],now:100011)
        check(notices.count == 5 && notices.last?.body.contains("ありません") == true,
              "使用率が100%未満でも明示された上限を通知し、候補がなければ起動しない")
        check(Usage.alternative(for:full,in:[full,stale,claude,antigravity,expiredCursor],now:100000) == nil,
              "ログイン未確認・古い取得・リセット済みの候補には切り替えない")
        let sample = #"[{"usage":{"extraRateWindows":[{"title":"Offline","usageKnown":false,"window":{"usedPercent":0}},{"title":"Model","window":{"usedPercent":64}}]}}]"#
        check(Usage.externalQuota(Data(sample.utf8),name:"Antigravity",now:100000)?.meters.map(\.used) == [64],"不明な使用率を除外")
        let cursor = #"[{"usage":{"primary":{"usedPercent":32}}}]"#
        check(Usage.externalQuota(Data(cursor.utf8),name:"Cursor",now:100000)?.peak == 32,"Cursor 使用率")
        let cursorScreen = """
        Monthly plan and on-demand usage
            Included        \u{1b}[1m20% used\u{1b}[0m  █░░
              Auto          0% used   ░░░
              API           91% used  ██░
            On-Demand       Disabled  ───
        """
        check(ExtraUsage.cliUsage(Data(cursorScreen.utf8),now:100000)?.peak == 20,"Cursor CLI のプラン全体の使用率")
        let zeroCursor = cursorScreen.replacingOccurrences(of:"20%",with:"0%")
        check(ExtraUsage.cliUsage(Data(zeroCursor.utf8),now:100000)?.peak == 0,"Cursor CLI の未使用枠")
        let unavailableCursor = cursorScreen.replacingOccurrences(of:"20% used",with:"Unavailable")
        check(ExtraUsage.cliUsage(Data(unavailableCursor.utf8),now:100000) == nil,"内訳だけではプラン全体の使用率を作らない")
        let december = Calendar.current.date(from:DateComponents(year:2026,month:12,day:14,hour:15))!.timeIntervalSince1970
        let newYear = Calendar.current.date(from:DateComponents(year:2027,month:1,day:1))!.timeIntervalSince1970
        let cycle = ExtraUsage.cursorCycle(" Usage • Team      Resets Jan 1\n",now:december)
        check(cycle?.resets == newYear && cycle?.window == 31*1440,"Cursor のリセット日を年をまたいで読む")
        let cycled = ExtraUsage.cliUsage(Data((" Usage • Team   Resets Jan 1\n" + cursorScreen).utf8),now:december)?.meters.first
        check(cycled?.resets == newYear && Usage.pace(cycled!,now:december) != nil,"Cursor のプラン枠にリセットとペースを付ける")
        let claudeOnlyWeek = Quota(name:"Claude",meters:[Meter(name:"週",used:38,resets:0)],observed:100000)
        check(Usage.compactMeters(claudeOnlyWeek).map(\.name) == ["5時間","週"],"Claude は 5 時間枠の記録が無くても枠を出す")
        let agResponse = Data(#"{"status":"SUCCESS","response":"Gemini Models\tWeekly Limit Remaining\t94%\t2099-12-20T06:50:50Z\nGemini Models\tFive Hour Limit Remaining\t80%\t2099-12-14T07:11:31Z\nClaude and GPT models\tWeekly Limit Remaining\t70%\t\nClaude and GPT models\tFive Hour Limit Remaining\t100%\t"}"#.utf8)
        let agGroups = AntigravityUsage.quotas(agResponse,now:100000)
        check(agGroups.count == 2 && agGroups.allSatisfy { $0.meters.map(\.name) == ["5時間","週"] },
              "Antigravity の使用量も5時間枠が上、週枠が下の順に統一される")
        let mixedMeters = [
            Meter(name:"週 Sonnet",used:20,resets:200000),
            Meter(name:"週",used:50,resets:200000),
            Meter(name:"5時間",used:10,resets:200000)
        ]
        check(Usage.orderedMeters(mixedMeters).map(\.name) == ["5時間","週","週 Sonnet"],
              "使用量メーターの並び順を5時間→週→モデル別週枠で統一する")
    }

    static func bodySearchChecks(root: URL, now: Date, id: String, file: (String) throws -> URL) async throws {
        let workspace = root.appendingPathComponent("body-search")
        let transcript = try file("body-search/history.jsonl")
        var item = Session(channel:.cli,key:id,title:"索引テスト",detail:"",updated:now,status:.history)
        item.bodySources = [transcript]
        var remote = item
        remote.remote = true
        let index = SearchIndex(home:workspace)
        let lines = """
        {"type":"user","message":{"content":"前半の会話を全文検索します。token=fictional-value"}}
        {"type":"assistant","message":{"content":[{"type":"tool_use","text":"架空ツール出力"},{"type":"text","text":"完了率は70%です"}]}}
        """
        let partial = #"{"type":"response_item","payload":{"type":"message","role":"assistant","content":[{"type":"output_text","text":""#
        try Data((lines + "\n" + partial).utf8).write(to:transcript)
        try await index.update([item,remote]) { _,_ in }
        let hit = try index.search("全文検索",previews:true)
        check(hit.count == 1 && hit[item.id]?.match == "全文検索" && hit[item.id]?.after.contains("•••") == true,"日本語の部分一致とマスク済みの抜粋")
        check(try index.search("fictional",previews:true).isEmpty && index.search("架空ツール",previews:true).isEmpty,"秘密値とツール出力は索引に入らない")
        check(try index.search("%",previews:true)[item.id]?.match == "%" && index.search("_",previews:true).isEmpty,"短い検索語の LIKE は記号を文字として扱う")
        let hidden = try index.search("会話",previews:false)[item.id]
        check(hidden?.before == "" && hidden?.match == "" && hidden?.after == "","プレビュー非表示でも一致した会話が返る")
        let append = try FileHandle(forWritingTo:transcript)
        try append.seekToEnd()
        try append.write(contentsOf:Data("追記した応答\"}]}}\n".utf8))
        try append.close()
        try await index.update([item]) { _,_ in }
        try await index.update([item]) { _,_ in }
        check(try index.search("した応答",previews:true)[item.id] != nil &&
              Database(index.url).rows("SELECT count(*) FROM body").first == ["3"],"途中の行を追記後に一度だけ索引する")
        try Data(#"{"role":"user","message":{"content":[{"type":"text","text":"置換した会話"}]}}"#.utf8).write(to:transcript,options:.atomic)
        try await index.update([item]) { _,_ in }
        check(try index.search("全文検索",previews:true).isEmpty && index.search("置換",previews:true).count == 1,"置換したファイルは古い本文を取り除く")
        try index.rebuild()
        check(try index.search("置換",previews:true).isEmpty,"再作成で索引とオフセットを消去する")

        let database = try file("body-search/agy.sqlite")
        try exec(database,"""
            CREATE TABLE conversations_fts(conversation_id TEXT, chunk_index INT, user_body TEXT, agent_body TEXT);
            INSERT INTO conversations_fts VALUES ('\(id)',-1,'除外行','');
            INSERT INTO conversations_fts VALUES ('\(id)',0,'データベースの質問','データベースの回答');
            """)
        var agy = Session(channel:.gravity,key:id,title:"DB 索引テスト",detail:"",updated:now,status:.history)
        agy.bodySources = [database]
        try await index.update([agy]) { _,_ in }
        try await index.update([agy]) { _,_ in }
        check(try index.search("質問",previews:true)[agy.id] != nil &&
              index.search("回答",previews:true)[agy.id] != nil &&
              index.search("除外行",previews:true).isEmpty &&
              Database(index.url).rows("SELECT count(*) FROM body").first == ["2"],
              "SQLite 履歴を行単位で索引し、変更がなければ重複登録しない")
    }

    static func cursorHistoryChecks(root: URL, now: Date, id: String, other: String, file: (String) throws -> URL) async throws {
        let workspace = root.appendingPathComponent("cursor-sync")
        let meta = try file("cursor-sync/.cursor/chats/workspace/\(id)/meta.json")
        let empty = try file("cursor-sync/.cursor/chats/workspace/\(other)/meta.json")
        let transcript = try file("cursor-sync/.cursor/projects/workspace/agent-transcripts/\(id)/\(id).jsonl")
        let fixture = """
        {"role":"user","message":{"content":[{"type":"text","text":"同期の確認"}]}}
        {"role":"assistant","message":{"content":[{"type":"tool_use","name":"read"},{"type":"text","text":"確認しています"}]}}
        """
        try Data(#"{"title":"Cursor のテスト","cwd":"/demo/work space","updatedAtMs":1797130000000,"hasConversation":true}"#.utf8).write(to:meta)
        try Data(#"{"title":"空の会話","hasConversation":false}"#.utf8).write(to:empty)
        func write(_ text: String, at time: Date, to path: URL) throws {
            try Data(text.utf8).write(to:path,options:.atomic)
            try FileManager.default.setAttributes([.modificationDate:time],ofItemAtPath:path.path)
        }
        try write(fixture + "\n{\"type\":",at:now,to:transcript)
        let cursorScanner = Scanner(home:workspace)
        let running = await cursorScanner.scan(now:now)
        guard let item = running.sessions.first else { fatalError("missing Cursor fixture") }
        check(running.sessions.count == 1 && item.channel == .cursor && item.app == .cursor &&
              item.title == "Cursor のテスト" && item.folder == "/demo/work space" &&
              item.request == "同期の確認" && item.detail == "確認しています" &&
              AgentSection(item,at:now) == .working,"Cursor joins metadata and a running transcript, ignoring an unfinished JSON line")
        let cursorIndex = SearchIndex(home:workspace)
        try await cursorIndex.update(running.sessions) { _,_ in }
        check(try cursorIndex.search("しています",previews:true)[item.id]?.match == "しています","Cursor の履歴に本文の一致箇所を関連付ける")
        let stale = await cursorScanner.scan(now:now.addingTimeInterval(1801))
        check(stale.sessions.first?.status == .history,"Cursor drops stale runs from the board")


        let askAt = now.addingTimeInterval(4)
        let store = try file("cursor-sync/.cursor/chats/workspace/\(id)/store.db")
        func varint(_ number: UInt64) -> [UInt8] {
            var result: [UInt8] = []
            var remaining = number
            while remaining >= 128 {
                result.append(UInt8(remaining & 127) | 128)
                remaining >>= 7
            }
            result.append(UInt8(remaining))
            return result
        }
        func bytes(_ field: UInt64, _ value: [UInt8]) -> [UInt8] {
            varint(field << 3 | 2) + varint(UInt64(value.count)) + value
        }
        func hex(_ value: [UInt8]) -> String { value.map { String(format:"%02x",$0) }.joined() }
        let rootRef = [UInt8](repeating:1,count:32)
        let turnRef = [UInt8](repeating:2,count:32)
        let stepRef = [UInt8](repeating:3,count:32)
        let rootHex = hex(rootRef)
        let metadata = #"{"agentId":"\#(id)","latestRootBlobId":"\#(rootHex)"}"#
        let turnBlob = bytes(1,bytes(2,stepRef))
        let question = bytes(1,bytes(2,bytes(2,Array("サイズを選んでください".utf8))))
        let started = varint(59 << 3) + varint(UInt64(askAt.timeIntervalSince1970 * 1000))
        let pending = bytes(2,bytes(23,question) + started)
        try exec(store,"""
        CREATE TABLE meta(key TEXT PRIMARY KEY,value TEXT);
        CREATE TABLE blobs(id TEXT PRIMARY KEY,data BLOB);
        INSERT INTO meta VALUES ('0','\(hex(Array(metadata.utf8)))');
        INSERT INTO blobs VALUES ('\(rootHex)',X'\(hex(bytes(8,turnRef)))'),
                                 ('\(hex(turnRef))',X'\(hex(turnBlob))'),
                                 ('\(hex(stepRef))',X'\(hex(pending))');
        """)
        var alerts = SessionAlerts()
        _ = alerts.observe(running.sessions,remote:false,available:[.cursor],at:now)
        let waiting = await cursorScanner.scan(now:askAt)
        let waitingRow = waiting.sessions.first
        check(waitingRow?.status == .waiting && waitingRow?.waitingSince == askAt.timeIntervalSince1970 &&
              waitingRow?.detail == "サイズを選んでください" && waitingRow?.request == "同期の確認",
              "Cursor shows AskQuestion while it is still absent from the transcript")
        check(alerts.observe(waiting.sessions,remote:false,available:[.cursor],at:askAt).map(\.kind) == [.waiting],
              "Cursor AskQuestion raises an attention notification")
        try write(fixture + "\n{",at:askAt.addingTimeInterval(1),to:transcript)
        let sameQuestion = await cursorScanner.scan(now:askAt.addingTimeInterval(1))
        check(sameQuestion.sessions.first?.waitingSince == waitingRow?.waitingSince &&
              alerts.observe(sameQuestion.sessions,remote:false,available:[.cursor],at:askAt.addingTimeInterval(1)).isEmpty,
              "a transcript append does not notify again for the same Cursor question")
        let answered = bytes(2,bytes(23,question + bytes(2,[])) + started)
        try exec(store,"UPDATE blobs SET data=X'\(hex(answered))' WHERE id='\(hex(stepRef))';")
        let logged = #"{"role":"assistant","message":{"content":[{"type":"tool_use","name":"AskQuestion"}]}}"#
        try write(fixture + "\n" + logged,at:askAt.addingTimeInterval(2),to:transcript)
        let afterAnswer = await cursorScanner.scan(now:askAt.addingTimeInterval(2))
        check(afterAnswer.sessions.first?.status == .working && afterAnswer.sessions.first?.waitingSince == nil,
              "Cursor clears a question when the store has its result, even if it just entered the transcript")

        let end = now.addingTimeInterval(16)
        let completed = fixture + "\n" + #"{"type":"turn_ended","status":"success"}"#
        try write(completed,at:end,to:transcript)
        let result = await cursorScanner.scan(now:end)
        check(result.sessions.first?.status == .replied && result.sessions.first?.completionAt == end,
              "Cursor switches from working to a completed result on refresh")
        let next = end.addingTimeInterval(16)
        let reopened = completed + "\n" + #"{"role":"user","message":{"content":[{"type":"text","text":"続けて"}]}}"#
        try write(reopened,at:next,to:transcript)
        let resumed = await cursorScanner.scan(now:next)
        check(resumed.sessions.first?.id == item.id && resumed.sessions.first?.status == .working &&
              resumed.sessions.first?.request == "続けて" && resumed.sessions.first?.completionAt == nil,
              "a new Cursor prompt resets the previous result under the same session ID")

        var launchable = item
        launchable.status = .replied
        let launch = try TerminalLaunch(session:launchable,home:"/demo",exists:{ _ in true })
        check(launch.arguments == ["start","--new-tab","--cwd","/demo/work space","--",
                                   "/demo/.local/bin/cursor-agent","--resume",id],
              "Cursor resumes exactly the selected chat in its original working directory")
        check(launchable.resumeCommand == "cd '/demo/work space' && agent --resume " + id,
              "Cursor copies the selected chat ID with the agent executable")
        let pane = try RunningTerminal.pane(for:launchable,home:workspace.path,output:{ command, args in
            if command == TerminalLaunch.wezterm {
                return Data(#"[{"pane_id":12,"tty_name":"/dev/ttys025"}]"#.utf8)
            }
            check(command == "/usr/sbin/lsof","Cursor identifies the owning terminal by the chat database")
            if args.contains("-Fp") {
                let inspected = args.last.map { URL(fileURLWithPath:$0).resolvingSymlinksInPath().path }
                check(inspected == store.resolvingSymlinksInPath().path,"Cursor checks the selected chat's database")
                return Data("p45\n".utf8)
            }
            return Data("p45\nf0\nn/dev/ttys025\n".utf8)
        })
        check(pane?.pane_id == 12,"Cursor reuses the terminal of a chat that is still open")
        var waitingCursor = launchable
        waitingCursor.status = .waiting
        waitingCursor.awaitingAnswer = true
        waitingCursor.detail = "どちらの方法で統合するか選んでください。\n追加の質問"
        func duplicateCursor(_ command: String, _ args: [String]) throws -> Data {
            if command == TerminalLaunch.wezterm {
                switch args[2] {
                case "list":
                    return Data(#"[{"pane_id":12,"tty_name":"/dev/ttys025"},{"pane_id":15,"tty_name":"/dev/ttys026"}]"#.utf8)
                case "get-text":
                    return Data((args.last == "12" ? "どちらの方法で統合するか\n選んでください。\n" : "入力待ち\n").utf8)
                case "list-clients":
                    return Data(#"[{"pid":100,"focused_pane_id":15}]"#.utf8)
                default:
                    fatalError("unexpected terminal command")
                }
            }
            if command == "/bin/ps" { return Data("45 45\n".utf8) }
            if args.contains("-Fp") { return Data("p45\np46\n".utf8) }
            return Data((args.contains("45") ? "p45\nf0\nn/dev/ttys025\n" : "p46\nf0\nn/dev/ttys026\n").utf8)
        }
        check((try? RunningTerminal.pane(for:waitingCursor,home:workspace.path,output:duplicateCursor))?.pane_id == 12,
              "opening a duplicate Cursor chat prefers the pane showing its pending question")
        check((try? RunningTerminal.pane(for:launchable,home:workspace.path,output:duplicateCursor))?.pane_id == 15,
              "opening a duplicate Cursor chat without a question reuses the focused copy")
        check(RunningTerminal.focusedPanes(pid:100,output:duplicateCursor) == [15] &&
              RunningTerminal.focusedPanes(pid:101,output:duplicateCursor).isEmpty,
              "WezTerm focus is confirmed against the frontmost GUI client's PID")
        do {
            _ = try RunningTerminal.pane(for:waitingCursor,requireTTY:true,home:workspace.path,output:duplicateCursor)
            fatalError("sending terminal input still requires an unambiguous pane")
        } catch OpenError.terminalUnavailable {
            check(true,"duplicate Cursor chats cannot receive automated terminal input")
        }
        let nonTerminalPane = try RunningTerminal.pane(for:launchable,home:workspace.path,output:{ command, args in
            if command == TerminalLaunch.wezterm {
                fatalError("non-terminal store readers should not query WezTerm")
            }
            if args.contains("-Fp") { return Data("p88\n".utf8) }
            return Data("p88\nf0\nn->0x1234\n".utf8)
        })
        check(nonTerminalPane == nil,"Cursor ignores non-terminal readers of store.db so closed chats can resume")
        do {
            _ = try RunningTerminal.pane(for:launchable,home:workspace.path,output:{ command, args in
                if command == TerminalLaunch.wezterm { return Data("[]".utf8) }
                if args.contains("-Fp") { return Data("p45\n".utf8) }
                return Data("p45\nf0\nn/dev/ttys025\n".utf8)
            })
            fatalError("Cursor session running in another terminal should report terminalUnavailable")
        } catch OpenError.terminalUnavailable {
            check(true,"Cursor session running outside WezTerm still reports terminalUnavailable")
        }
        let detachedStatement: Database.Statement = try {
            let db = try Database(store)
            return try db.prepare("SELECT value FROM meta WHERE key = ?")
        }()
        check(try detachedStatement.firstRow("0") != nil,
              "Database.Statement retains its Database so sqlite3_close_v2 does not leak handles")
    }

    static func codexLaunchChecks(now: Date, id: String) throws {
        var session = Session(channel:.codex,key:id,title:"Animate session reordering",detail:"",updated:now,
                              status:.replied,folder:"/demo/work space",codexProfileDirectory:"/demo/other account",
                              codexCLI:true)
        let lock = "/demo/other account/thread-writer-locks/\(id).lock"
        let panes = Data("""
            [{"pane_id":3,"tty_name":"/dev/ttys001"},
             {"pane_id":7,"tty_name":"/dev/ttys005","title":"\(id) | Codex"}]
            """.utf8)
        func locate(_ item: Session, owner: String, tty: String, paneList: Data? = nil, requireTTY: Bool = false, foreground: Bool = true) throws -> UInt64? {
            let pane = try RunningTerminal.pane(for:item,requireTTY:requireTTY,home:"/demo",exists:{ $0 == lock }) { command, args in
                switch command {
                case "/usr/sbin/lsof":
                    check(args.last == lock,"look for the writer in the selected Codex profile")
                    return Data(owner.utf8)
                case "/bin/ps":
                    if args.contains("tpgid=") { return Data((foreground ? "98 98\n" : "98 12\n").utf8) }
                    return Data(tty.utf8)
                case TerminalLaunch.wezterm: return paneList ?? panes
                default: fatalError("unexpected terminal lookup command")
                }
            }
            return pane?.pane_id
        }
        check(try locate(session,owner:"p98\n",tty:"ttys005\n") == 7,
              "an idle but open Codex session reuses the exact WezTerm pane")
        check(try locate(session,owner:"",tty:"") == nil,
              "a stale writer lock file does not prevent resuming closed history")
        check(try locate(session,owner:"p98\n",tty:"??\n") == 7,
              "a shared server can resolve a full session ID in a pane title")
        check(try locate(session,owner:"p98\n",tty:"ttys005\n",requireTTY:true) == 7,
              "terminal input accepts a live session with an exact TTY match")
        check(try locate(session,owner:"p98\n",tty:"ttys005\n",requireTTY:true,foreground:false) == nil,
              "terminal input rejects a suspended or background CLI even when the TTY matches")
        do {
            _ = try locate(session,owner:"p98\n",tty:"??\n",requireTTY:true)
            fatalError("terminal input should require a TTY even if the pane title contains a matching ID")
        } catch OpenError.terminalUnavailable {
            check(true,"terminal input rejects a target identified only by the pane title")
        }
        let namedPane = #"{"pane_id":9,"title":"⠋ Animate session reordering | Codex","cwd":"file:///demo/work%20space/"}"#
        let outsidePane = #"{"pane_id":5,"title":"Animate session reordering","cwd":"file:///demo/elsewhere/"}"#
        check(try locate(session,owner:"p98\n",tty:"??\n",paneList:Data("[\(namedPane),\(outsidePane)]".utf8)) == 9,
              "a shared server can resolve a unique session title in its original directory")
        let otherNamedPane = #"{"pane_id":10,"title":"Animate session reordering","cwd":"file:///demo/work%20space/"}"#
        do {
            _ = try locate(session,owner:"p98\n",tty:"??\n",paneList:Data("[\(namedPane),\(otherNamedPane)]".utf8))
            fatalError("an ambiguous session title should not select a pane")
        } catch OpenError.terminalUnavailable {
            check(true,"same-title panes in the same directory are ambiguous")
        }
        do {
            _ = try locate(session,owner:"p98\n",tty:"??\n",paneList:Data("[]".utf8))
            fatalError("a live writer should prevent a competing resume")
        } catch OpenError.terminalUnavailable {
            check(true,"an unidentifiable writer does not launch a competing terminal")
        }
        session.remote = true
        check(try locate(session,owner:"p98\n",tty:"ttys005") == nil,
              "remote CLI does not match a local pane")
        let gravityID = "9aea2cbf-c53b-40ce-b71b-07f6f9025345"
        let gravityLock = "/demo/.gemini/antigravity-cli/presence/\(gravityID).lock"
        var gravitySession = Session(channel:.gravity,key:gravityID,title:"Demo UI Improvements",detail:"",
                                     updated:now,status:.replied,folder:"/demo/work space",gravityCLI:true)
        let gravityPane = try RunningTerminal.pane(for:gravitySession,home:"/demo",exists:{ $0 == gravityLock }) { command, args in
            switch command {
            case "/usr/sbin/lsof":
                check(args.last == gravityLock,"look for the Antigravity CLI presence lock")
                return Data("p198\n".utf8)
            case "/bin/ps": return Data("ttys001\n".utf8)
            case TerminalLaunch.wezterm: return panes
            default: fatalError("unexpected terminal lookup command")
            }
        }
        check(gravityPane?.pane_id == 3,"an open Antigravity CLI session reuses its WezTerm pane")
        gravitySession.gravityCLI = false
        check(try RunningTerminal.pane(for:gravitySession,home:"/demo",exists:{ $0 == gravityLock }) { _, _ in
            fatalError("desktop Antigravity should not look up a terminal pane")
        } == nil,"desktop Antigravity does not match a terminal pane")
    }

    static func terminalTitleChecks(now: Date, id: String) async throws {
        // WezTerm のタブ名を Session Desk の会話名にそろえる。
        let claudeID = "8af27339-108c-4906-81a5-f84d1986894a"
        let gravityID = "9aea2cbf-c53b-40ce-b71b-07f6f9025345"
        let resumedID = "37e5d7e4-d07a-4909-8ede-dbe8fad38253"
        let cursorID = "5d65ee77-a7e2-4b7f-ad26-651d73743f0b"
        let table = """
          101 ttys000  /demo/.local/bin/claude
          102 ttys002  /opt/homebrew/Caskroom/antigravity-cli/1.5/antigravity
          103 ttys014  /opt/homebrew/Caskroom/antigravity-cli/1.5/antigravity --conversation \(resumedID.uppercased())
          104 ttys003  /demo/.local/bin/agent --use-system-ca /demo/.local/share/cursor-agent/versions/1/index.js
          105 ??       /Applications/Claude.app/Contents/MacOS/claude --output-format stream-json
          106 ttys009  -fish
        """
        let processes = TerminalTitles.processes(table)
        check(processes.map(\.pid) == [101,102,103,104],"only CLIs attached to a terminal get tab titles")
        let gravityOpen = TerminalTitles.openConversations("""
            p102
            n/demo/.gemini/antigravity-cli/presence
            n/demo/.gemini/antigravity-cli/presence/\(gravityID).lock
            p103
            n/demo/.gemini/antigravity-cli/presence
            """,kind:.gravity)
        check(gravityOpen == [102:gravityID],"agy is tied to the conversation whose presence lock it holds")
        let cursorOpen = TerminalTitles.openConversations("p104\nn/demo/.cursor/chats/abc/\(cursorID)/store.db\n",kind:.cursor)
        check(cursorOpen == [104:cursorID],"Cursor CLI is tied to the chat database it has open")
        check(TerminalTitles.argument(after:"--conversation",in:["agy","--conversation=\(resumedID.uppercased())"]) == resumedID,
              "equals-joined --conversation=<UUID> flag is parsed")
        let owners = TerminalTitles.owners(processes,claude:[101:claudeID],open:gravityOpen)
        check(owners["/dev/ttys000"] == .init(kind:.claude,id:claudeID) &&
              owners["/dev/ttys002"] == .init(kind:.gravity,id:gravityID) &&
              owners["/dev/ttys014"] == .init(kind:.gravity,id:resumedID) &&
              owners["/dev/ttys003"] == .init(kind:.cursor,id:nil),
              "each terminal resolves its CLI and conversation, falling back to the resume argument")

        let sessions = [
            Session(channel:.cli,key:claudeID,title:"Claude・agy・agentのセッション名",detail:"",updated:now,
                    status:.working,folder:"/Users/demo"),
            Session(channel:.gravity,key:gravityID,title:"Demo UI Improvements",detail:"",updated:now,
                    status:.replied,folder:"/Users/demo/dev/app",gravityCLI:true),
            Session(channel:.gravity,key:resumedID,title:"Desktop conversation",detail:"",updated:now,
                    status:.replied,folder:"/Users/demo"),
            Session(channel:.cursor,key:cursorID,title:"Session Desk Feedback",detail:"",updated:now,
                    status:.replied,folder:"/Users/demo"),
        ]
        let panes = try JSONDecoder().decode([RunningTerminal.Pane].self,from:Data("""
            [{"pane_id":1,"tab_id":10,"tty_name":"/dev/ttys000","title":"✳ Claude Code"},
             {"pane_id":2,"tab_id":11,"tty_name":"/dev/ttys002","title":"agy ~"},
             {"pane_id":3,"tab_id":12,"tty_name":"/dev/ttys014","title":"antigravity"},
             {"pane_id":4,"tab_id":13,"tty_name":"/dev/ttys003","title":"Session Desk Feedback","cwd":"file:///Users/demo/"},
             {"pane_id":5,"tab_id":14,"tty_name":"/dev/ttys009","title":"~"},
             {"pane_id":6,"tab_id":14,"tty_name":"/dev/ttys000","title":"✳ Claude Code"}]
            """.utf8))
        let plan = TerminalTitles.plan(panes:panes,owners:owners,sessions:sessions)
        check(plan == [.init(pane:1,tty:"/dev/ttys000"):"Claude・agy・agentのセッション名 | demo",
                       .init(pane:6,tty:"/dev/ttys000"):"Claude・agy・agentのセッション名 | demo",
                       .init(pane:2,tty:"/dev/ttys002"):"Demo UI Improvements | app",
                       .init(pane:4,tty:"/dev/ttys003"):"Session Desk Feedback | demo"],
              "panes get the Session Desk name and folder like Codex, skipping desktop history")
        var remote = sessions[0]
        remote.remote = true
        check(TerminalTitles.plan(panes:panes,owners:owners,sessions:[remote]).isEmpty,
              "a myDesktop session never names a local tab")
        let encoded = String(decoding:TerminalTitles.sequence("会話 | demo"),as:UTF8.self)
        check(encoded == "\u{1b}]1337;SetUserVar=desk_title=\(Data("会話 | demo".utf8).base64EncodedString())\u{07}",
              "the name is sent as a WezTerm user variable")

        final class Calls: @unchecked Sendable {
            let lock = NSLock()
            var sent: [String] = []
            var table = ""
        }
        let calls = Calls()
        calls.table = "  102 ttys002  /opt/homebrew/Caskroom/antigravity-cli/1.5/antigravity\n"
        let sync = TerminalTitleSync(home:URL(fileURLWithPath:"/demo"),enabled:{ true },run:{ command, args in
            switch command {
            case TerminalLaunch.wezterm:
                return Data(#"[{"pane_id":2,"tab_id":11,"tty_name":"/dev/ttys002","title":"agy ~"}]"#.utf8)
            case "/bin/ps": return Data(calls.lock.withLock { calls.table }.utf8)
            case "/usr/sbin/lsof": return Data("p102\nn/demo/.gemini/antigravity-cli/presence/\(gravityID).lock\n".utf8)
            default: fatalError("unexpected command \(command)")
            }
        },send:{ data, tty in
            calls.lock.withLock { calls.sent.append(tty + " " + String(decoding:data,as:UTF8.self)) }
            return true
        })
        await sync.sync(sessions,now:now)
        await sync.sync(sessions,now:now.addingTimeInterval(3))
        let named = "/dev/ttys002 " + String(decoding:TerminalTitles.sequence("Demo UI Improvements | app"),as:UTF8.self)
        check(calls.lock.withLock { calls.sent } == [named],
              "the name is written once and not rewritten while it is unchanged")
        calls.lock.withLock { calls.table = "" }
        await sync.sync(sessions,now:now.addingTimeInterval(6))
        let cleared = "/dev/ttys002 " + String(decoding:TerminalTitles.sequence(""),as:UTF8.self)
        check(calls.lock.withLock { calls.sent }.last == cleared,"the name is cleared after the CLI exits")
    }

    static func notificationChecks(root: URL, now: Date, file: (String) throws -> URL) async throws {
        // 非 Codex エージェント（Antigravity / Cowork / Cursor CLI）の通知同期と偽再通知防止
        let agHome = root.appendingPathComponent("agent-notify-sync")
        let cliID = UUID().uuidString.lowercased()
        let guiID = UUID().uuidString.lowercased()
        let agGUI = try file("agent-notify-sync/.gemini/antigravity/conversation_summaries.db")
        let agCLI = try file("agent-notify-sync/.gemini/antigravity-cli/conversation_summaries.db")
        let agSchema = """
        CREATE TABLE conversation_summaries(
            conversation_id TEXT, title TEXT, preview TEXT, step_count INT, last_modified_time DATETIME,
            workspace_uris TEXT, status TEXT, source TEXT, project_id TEXT,
            parent_conversation_id TEXT, not_fully_idle INT, killed INT, app_data_dir TEXT
        );
        """
        try exec(agGUI, agSchema + """
        INSERT INTO conversation_summaries VALUES
            ('\(cliID)','Demo UI Improvements','mirror idle',219,'2026-12-14 09:36:36+00:00','["file:///tmp/sd"]','CASCADE_RUN_STATUS_IDLE','CORTEX_TRAJECTORY_SOURCE_CLI','default-cli-project','',0,0,'antigravity-cli'),
            ('\(guiID)','GUI Task','done',12,'2026-12-14 09:35:00+00:00','["file:///tmp/gui"]','CASCADE_RUN_STATUS_IDLE','','outside-of-project','',0,0,'antigravity');
        """)
        try exec(agCLI, agSchema + """
        INSERT INTO conversation_summaries VALUES
            ('\(cliID)','Demo UI Improvements','running',213,'2026-12-14 09:35:52+00:00','["file:///tmp/sd"]','CASCADE_RUN_STATUS_RUNNING','','default-cli-project','',1,0,'antigravity-cli'),
            ('\(guiID)','GUI Task','stale mirror',10,'2026-12-14 09:36:50+00:00','["file:///tmp/gui"]','','','outside-of-project','',0,0,'antigravity');
        """)
        let coworkID = "local_" + UUID().uuidString.lowercased()
        let coworkFile = try file("agent-notify-sync/Library/Application Support/Claude/local-agent-mode-sessions/org/user/\(coworkID).json")
        try Data("""
        {"sessionId":"\(coworkID)","title":"Cowork Demo","lastActivityAt":1797240900000,"lastTurnEdgeAt":1797240840000,
         "postTurnSummary":{"status_category":"completed","status_detail":"Cowork finished"}}
        """.utf8).write(to:coworkFile)
        let cursorID = UUID().uuidString.lowercased()
        let cursorMeta = try file("agent-notify-sync/.cursor/chats/ws/\(cursorID)/meta.json")
        try Data(#"{"title":"Cursor Sync","cwd":"/tmp/ws","hasConversation":true,"updatedAtMs":1797240840000}"#.utf8).write(to:cursorMeta)
        let cursorLog = try file("agent-notify-sync/.cursor/projects/ws/agent-transcripts/\(cursorID)/\(cursorID).jsonl")
        let cursorLines = """
        {"role":"user","message":{"content":[{"type":"text","text":"Fix tests"}]}}
        {"role":"assistant","message":{"content":[{"type":"text","text":"All green"}]}}
        {"type":"turn_ended","status":"success"}
        """
        try Data(cursorLines.utf8).write(to:cursorLog)

        let syncScanner = Scanner(home:agHome)
        let first = await syncScanner.scan(now:now)
        let cliItem = first.sessions.first { $0.key == cliID }
        let guiItem = first.sessions.first { $0.key == guiID }
        let coworkItem = first.sessions.first { $0.channel == .cowork }
        let cursorItem = first.sessions.first { $0.channel == .cursor }
        check(cliItem?.status == .working && cliItem?.gravityCLI == true,
              "Antigravity CLI の実行中状態は GUI DB の古い IDLE ミラーで上書きされない")
        check(guiItem?.status == .replied && guiItem?.gravityCLI == false,
              "Antigravity GUI の一次ソースは CLI DB の空ステータスミラーより優先される")
        check(coworkItem?.status == .replied && coworkItem?.completionAt == Date(timeIntervalSince1970:1797240840),
              "Claude Cowork も完了時刻を保持して通知の重複を防ぐ")
        check(cursorItem?.status == .replied && cursorItem?.completionAt != nil,
              "Cursor CLI の完了時刻を保持する")
        let agTargetInfo = NotificationTarget(cliItem!).userInfo
        check(NotificationTarget(agTargetInfo)?.gravityCLI == true,
              "Antigravity CLI の通知遷移情報に gravityCLI を保持する")

        var syncAlerts = SessionAlerts()
        _ = syncAlerts.observe(first.sessions,remote:false,available:[.gravity,.claude,.cursor],at:now)
        // GUI ミラー DB の last_modified_time だけが進んでも偽の完了通知は出ない
        try exec(agGUI,"UPDATE conversation_summaries SET last_modified_time='2026-12-14 09:37:10+00:00', step_count=225 WHERE conversation_id='\(cliID)';")
        // Cursor の transcript が同じ応答のまま再保存されて mtime が進んでも再通知しない
        let later = now.addingTimeInterval(30)
        try Data((cursorLines + "\n").utf8).write(to:cursorLog)
        try FileManager.default.setAttributes([.modificationDate:later],ofItemAtPath:cursorLog.path)
        let second = await syncScanner.scan(now:later)
        check(syncAlerts.observe(second.sessions,remote:false,available:[.gravity,.claude,.cursor],at:later).isEmpty,
              "ミラー DB の更新や同一応答の mtime 更新では再通知しない")

        // 非 Codex のメタデータ微更新ガードと通知センターの解決同期
        let agDone1 = Session(channel:.gravity,key:guiID,title:"GUI Task",detail:"done",
                              updated:now.addingTimeInterval(40),status:.replied,request:"ask",
                              completionAt:now.addingTimeInterval(40),gravityCLI:false)
        let agDone2 = Session(channel:.gravity,key:guiID,title:"GUI Task",detail:"done",
                              updated:now.addingTimeInterval(55),status:.replied,request:"ask",
                              completionAt:now.addingTimeInterval(55),gravityCLI:false)
        var metaAlerts = SessionAlerts()
        _ = metaAlerts.observe([agDone1],remote:false,available:[.gravity],at:now.addingTimeInterval(40))
        check(metaAlerts.observe([agDone2],remote:false,available:[.gravity],at:now.addingTimeInterval(55)).isEmpty,
              "非 Codex は同一の依頼・応答のまま時刻だけ更新されても再通知しない")

        var tracker = SessionNotificationTracker()
        var unreadItem = agDone1
        unreadItem.status = .unread
        tracker.track(sessionID:unreadItem.id,status:.unread)
        check(tracker.resolvedNotificationIDs(for:[unreadItem]).isEmpty,"未読のままなら通知を残す")
        var readItem = unreadItem
        readItem.status = .replied
        check(tracker.resolvedNotificationIDs(for:[readItem]) == ["session/" + unreadItem.id,"completed/" + unreadItem.id],
              "既読になったセッションの通知を通知センターから取り消す")
        tracker.track(sessionID:unreadItem.id,status:.unread)
        var resumedItem = unreadItem
        resumedItem.status = .working
        check(tracker.resolvedNotificationIDs(for:[resumedItem]) == ["session/" + unreadItem.id,"completed/" + unreadItem.id],
              "実行中に戻ったセッションの古い応答通知を取り消す")
    }
}
