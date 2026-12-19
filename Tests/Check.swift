import Foundation
import SQLite3
import FoundationModels

func exec(_ file: URL,_ sql:String) throws {
    var db: OpaquePointer?
    guard sqlite3_open(file.path,&db) == SQLITE_OK else { throw ReadError.database }
    defer { sqlite3_close(db) }
    guard sqlite3_exec(db,sql,nil,nil,nil) == SQLITE_OK else { throw ReadError.database }
}

func check(_ ok: Bool, _ message: String) {
    precondition(ok,message)
    print("PASS",message)
}

@main struct Check {
    private static func measureScanner(in root: URL) async throws {
        let directory = root.appendingPathComponent("Library/Application Support/Claude/claude-code-sessions/org/user")
        try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true)
        let count = 750
        for index in 0..<count {
            let id = String(format:"local_00000000-0000-4000-8000-%012d",index)
            let data = Data("""
                {"sessionId":"\(id)","title":"Session \(index)","lastActivityAt":1797129920000}
                """.utf8)
            try data.write(to:directory.appendingPathComponent("\(id).json"))
        }

        let clock = ContinuousClock()
        let now = Date(timeIntervalSince1970:1_797_130_000)
        var cold = [Double]()
        var warm = [Double]()
        for _ in 0..<5 {
            let scanner = Scanner(home:root,readGrokSidebar:{ GrokSidebar(access:.unavailable) })
            for pass in 0..<2 {
                let start = clock.now
                let result = await scanner.scan(now:now)
                let elapsed = start.duration(to:clock.now).components
                let milliseconds = Double(elapsed.seconds)*1000 + Double(elapsed.attoseconds)/1e15
                guard result.sessions.count == count else {
                    throw NSError(domain:"SessionDeskPerformance",code:1,
                        userInfo:[NSLocalizedDescriptionKey:"Expected \(count) sessions, got \(result.sessions.count)"])
                }
                if pass == 0 { cold.append(milliseconds) }
                else { warm.append(milliseconds) }
            }
        }
        print("cold_scan_ms\t\(cold.sorted()[cold.count/2])")
        print("warm_scan_ms\t\(warm.sorted()[warm.count/2])")
    }

    static func main() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("desk-test-"+UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        if CommandLine.arguments.contains("--performance") {
            try await measureScanner(in:root)
            return
        }
        try slackChecks(root.appendingPathComponent("slack"))
        try handoffChecks(root:root)
        try gitAndLoopChecks(root:root)
        quotaPresentationChecks(root:root)
        func file(_ path: String) throws -> URL {
            let url = root.appendingPathComponent(path)
            try FileManager.default.createDirectory(at:url.deletingLastPathComponent(),withIntermediateDirectories:true)
            return url
        }
        let source = root.appendingPathComponent("Development folder/Session Desk.app")
        let exe = try file("Development folder/Session Desk.app/Contents/MacOS/SessionDesk")
        try Data("test".utf8).write(to:exe)
        try FileManager.default.setAttributes([.posixPermissions:0o755],ofItemAtPath:exe.path)
        let link = AppLink(source:source,directory:root.appendingPathComponent("Applications"))
        check(link.shouldOffer,"offer installation for a development build")
        try link.register()
        try link.register()
        check(link.registered && !link.shouldOffer,"idempotent Raycast link in a temporary Applications folder")
        let otherLink = AppLink(source:source,directory:root.appendingPathComponent("Conflicting"))
        let conflict = try file("Conflicting/Session Desk.app")
        try Data("existing".utf8).write(to:conflict)
        do { try otherLink.register(); fatalError("replaced file") }
        catch AppLinkError.conflict {
            check(try Data(contentsOf:conflict) == Data("existing".utf8),"do not replace another application")
        }
        let broken = AppLink(source:source,directory:root.appendingPathComponent("Old"))
        let placeholder = try file("Old/Session Desk.app")
        try FileManager.default.createSymbolicLink(atPath:placeholder.path,withDestinationPath:"no-longer-present")
        do { try broken.register(); fatalError("replaced link") }
        catch AppLinkError.conflict {
            check(try FileManager.default.destinationOfSymbolicLink(atPath:placeholder.path) == "no-longer-present","do not replace broken links")
        }
        let now = Date(timeIntervalSince1970:1797130000)
        let id = "12345678-1234-4321-aaaa-000000000000"
        let other = "12345678-1234-4321-aaaa-000000000001"
        let local = "local_" + id
        let lab = SSHDestination(host:"lab-box")!
        try await sshChecks(root:root,now:now,id:id)
        try await bodySearchChecks(root:root,now:now,id:id,file:file)

        try await cursorHistoryChecks(root:root,now:now,id:id,other:other,file:file)
        try codexLaunchChecks(now:now,id:id)
        try await terminalTitleChecks(now:now,id:id)
        do {
            var item = Session(channel:.codex,key:id,title:"回路の検証",detail:"**合成**を実行しますか？\ntoken=redacted",
                               updated:now,status:.waiting,folder:"/tmp/fpu",request:"テストを追加",awaitingApproval:true,codexCLI:true)
            let banner = SessionBanner(SessionAlert(item:item,kind:.waiting),privateView:false)
            check(banner.title == "承認待ち · 回路の検証" && banner.subtitle == "Codex CLI · Mac · fpu" &&
                  banner.body == "合成を実行しますか？ •••","通知の先頭に状態・会話名を置き、承認内容を整形して機密値を隠す")
            let hidden = SessionBanner(SessionAlert(item:item,kind:.waiting),privateView:true)
            check(hidden.title == "承認待ち" && hidden.body == "プレビューは非表示です" &&
                  hidden.subtitle == "Codex CLI · Mac · 000000","プレビュー非表示時は会話名・本文・フォルダを通知に含めない")
            let reminder = MonitorTrigger(id:"test",kind:.waitingReminder,label:"承認待ち継続",
                notificationTitle:"承認待ちが5分以上続いています",summary:"test",item:item,at:now,shouldNotify:true)
            let again = SessionBanner(reminder,privateView:false)
            check(again.title.contains("5分") && again.body == banner.body,"再通知にも要求内容を表示する")
            item.remote = true
            item.ssh = lab
            item.detail = ""
            let reply = SessionBanner(SessionAlert(item:item,kind:.reply,finishedWork:true,remainingWorking:2),privateView:false)
            check(reply.title.contains("完了") && reply.subtitle.contains("lab-box · 残り 2 件") &&
                  reply.body == "元の依頼　テストを追加","詳細がないときは元の依頼と明記し、残りの件数を保持する")
            let info = NotificationTarget(item).userInfo
            check(info.count == 5 && info["title"] == nil && info["folder"] == nil &&
                  NotificationTarget(info)?.codexCLI == true,"通知の遷移情報に会話名やパスを保存しない")
            var local = item
            local.remote = false
            check(NotificationTarget(info)?.match(in:[local,item]) == item &&
                  NotificationTarget(["channel":"Codex","key":"invalid","remote":false]) == nil,
                  "MacとSSHを区別し、不正な通知のセッションIDを拒否する")
        }
        do {
            var alerts = SessionAlerts()
            func item(_ status: StateTag, _ offset: Double, key: String = id, remote: Bool = false,
                      waitingSince: Double? = nil, completed: Double? = nil) -> Session {
                Session(channel:.codex,key:key,title:"Demo",detail:"",updated:now.addingTimeInterval(offset),
                        status:status,remote:remote,waitingSince:waitingSince,
                        completionAt:completed.map { now.addingTimeInterval($0) })
            }
            func observe(_ items: [Session], _ offset: Double, remote: Bool = false,
                         available: Set<Provider> = [.codex]) -> [SessionAlert] {
                alerts.observe(items,remote:remote,available:available,at:now.addingTimeInterval(offset))
            }
            check(observe([item(.working,0),item(.replied,-900,key:other)],0).isEmpty,"startup does not replay session alerts")
            check(observe([item(.replied,0),item(.replied,-900,key:other)],15).map(\.kind) == [.reply],
                  "a running session can reply within the same timestamp")
            check(observe([item(.replied,0),item(.replied,-900,key:other)],30).isEmpty,"unchanged replies are silent")
            check(observe([item(.check,31),item(.failed,35,key:other)],45).map(\.kind) == [.failed,.review],
                  "review and failure alerts are sent when the provider reports new activity")
            check(observe([item(.waiting,45,waitingSince:47)],60).map(\.kind) == [.waiting] &&
                  observe([item(.waiting,70,waitingSince:47)],75).isEmpty &&
                  observe([item(.waiting,70,waitingSince:72)],90).map(\.kind) == [.waiting],
                  "an unchanged request is silent and a new request in the same turn alerts")
            check(observe([item(.replied,-900,key:other)],105).isEmpty &&
                  observe([item(.failed,108)],120).map(\.kind) == [.failed],
                  "new rows can alert when fresh and old rows returning to view stay silent")
            check(observe([item(.working,120,remote:true)],120,remote:true).isEmpty &&
                  observe([],135,remote:true,available:[]).isEmpty &&
                  observe([item(.replied,120,remote:true)],140,remote:true).first?.item.remote == true,
                  "SSH has an independent baseline that survives a provider read failure")
            alerts.removeRemote()
            check(observe([item(.failed,140,remote:true)],155,remote:true).isEmpty,
                  "re-enabling SSH starts with a fresh baseline")
            check(observe([item(.unread,120,completed:124)],130).map(\.kind) == [.reply] &&
                  observe([item(.replied,134)],145).isEmpty &&
                  observe([item(.unread,149,completed:148)],160).map(\.kind) == [.reply],
                  "a completion is sent once across read receipts and a later turn can alert again")
            check(observe([item(.check,149)],175).map(\.kind) == [.review] &&
                  observe([item(.unread,149,completed:148)],190).isEmpty &&
                  observe([item(.check,149)],200).isEmpty,
                  "a late attention marker alerts once even as the source changes displayed status")
        }
        try await notificationChecks(root:root,now:now,file:file)
        let state = try file(".codex/state_5.sqlite")
        let log = try file(".codex/thread_history_1.sqlite")
        try exec(state,"""
        CREATE TABLE threads(id TEXT, title TEXT, name TEXT, preview TEXT, cwd TEXT, updated_at INT,
            archived INT, attached_thread_parent_id TEXT, source TEXT);
        INSERT INTO threads VALUES
        ('\(id)','initial','FPU データパスの検証','preview','/dev/fpu',1797130000,0,NULL,'vscode'),
        ('\(other)','other','hidden','preview','/dev/fpu',1797130000,1,NULL,'cli'),
        ('\(other)','child','hidden','preview','/dev/fpu',1797130000,0,NULL,'subagent');
        ALTER TABLE threads ADD COLUMN creator_account_id TEXT;
        UPDATE threads SET creator_account_id='workspace-demo' WHERE id='\(id)';
        """)
        try exec(log,"""
        CREATE TABLE thread_turns(thread_id TEXT,turn_id TEXT,rollout_ordinal INT,status TEXT);
        CREATE TABLE thread_items(thread_id TEXT,turn_id TEXT,rollout_ordinal INT,item_type TEXT,item_json TEXT);
        INSERT INTO thread_turns VALUES ('\(id)','a',1,'completed'),('\(id)','b',2,'inProgress');
        INSERT INTO thread_items VALUES ('\(id)','a',1,'agentMessage','{"text":"stale"}'),
            ('\(id)','b',3,'userMessage','{"content":[{"text":"run tests"}]}'),
            ('\(id)','b',4,'agentMessage','{"text":"running"}');
        """)
        let ag = try file(".gemini/antigravity-cli/conversation_summaries.db")
        try exec(ag,"""
        CREATE TABLE conversation_summaries(conversation_id TEXT,title TEXT,preview TEXT,last_modified_time DATETIME,
            workspace_uris TEXT,status TEXT,not_fully_idle INT,killed INT,parent_conversation_id TEXT);
        INSERT INTO conversation_summaries VALUES
            ('\(id)','FPU データパスの修正','ok','2026-12-13T02:30:00Z','["file:///tmp/space%20name"]','IDLE',0,0,''),
            ('\(other)','child','ok','2026-12-13T02:30:00Z','[]','IDLE',0,0,'\(id)');
        """)
        let priorID = UUID().uuidString.lowercased(), desktopID = UUID().uuidString.lowercased()
        let cc = try file("Library/Application Support/Claude/claude-code-sessions/org/user/\(local).json")
        try Data("""
        {"sessionId":"\(local)","cliSessionId":"\(other)","priorRemoteCliSessionIds":["\(priorID)"],"title":"スライドを整理","lastActivityAt":1797129920000,
        "interruptedAwaitingPerson":true,
        "postTurnSummary":{"status_category":"blocked","needs_action":"check slides","status_detail":"waiting"}}
        """.utf8).write(to:cc)
        let jsonl = try file(".claude/projects/demo/\(other).jsonl")
        let cli = try file(".claude/projects/demo/\(id).jsonl")
        let cliData = Data("""
        {"type":"user","cwd":"/tmp/space name","message":{"content":"論文の確認"}}
        {"type":"assistant","message":{"stop_reason":"end_turn","content":[{"type":"text","text":"done"}]}}
        """.utf8)
        try cliData.write(to:jsonl)
        try cliData.write(to:cli)
        // Desktopの会話の過去ID、Desktopが記録した会話はClaude CLIの行にしない
        try cliData.write(to:try file(".claude/projects/demo/\(priorID).jsonl"))
        try Data("""
        {"type":"user","entrypoint":"claude-desktop","cwd":"/tmp","message":{"content":"desktop"}}
        """.utf8).write(to:try file(".claude/projects/demo/\(desktopID).jsonl"))
        let roster = try file("Library/Application Support/Grok Bot/sand-client-persistence/orsxg5boojxxg5dfoixgyyltoqwxe33torsxe.blob")
        try Data("""
        {"value":{"rows":[{"name":"News","id":"\(id)","hasUnread":true,"lastActivityAt":1797129000000,"lastEntry":{"text":"new"}},
            {"name":"removed","id":"\(other)","isRemovedFromSidebar":true}]}}
        """.utf8).write(to:roster)
        let sidebarLabels = try file("grok-sidebar.txt")
        let reader = Scanner(home:root,readGrokSidebar:{
            let labels = (try? String(contentsOf:sidebarLabels,encoding:.utf8)) ?? ""
            return GrokSidebar(access:.available,labels:Set(labels.components(separatedBy:"\n")))
        })
        do {
            let sample = root.appendingPathComponent("claude-sync")
            let wrapper = try file("claude-sync/Library/Application Support/Claude/claude-code-sessions/org/user/\(local).json")
            try Data(#"{"sessionId":"\#(local)","cliSessionId":"\#(id)","title":"Imported Claude session","lastActivityAt":1797130000000,"fromCliTranscript":true}"#.utf8).write(to:wrapper)
            let transcript = try file("claude-sync/.claude/projects/demo/\(id).jsonl")
            try Data("""
            {"type":"user","entrypoint":"claude-desktop","message":{"content":"fixture"}}
            {"type":"assistant","timestamp":1797130000,"message":{"stop_reason":"end_turn","content":[{"type":"text","text":"done"}]}}
            """.utf8).write(to:transcript)
            let claudeReader = Scanner(home:sample)
            let imported = await claudeReader.scan(now:now).sessions
            check(imported.count == 1 && imported.first?.channel == .code && imported.first?.status == .replied &&
                  imported.first?.completionAt == now,"an imported Claude Desktop reply is recovered from its linked transcript")
            check(imported.first?.resumeCommand == "claude --resume " + id,
                  "Claude Desktop Code copies the linked CLI transcript ID")
            var withoutTranscript = imported.first!
            withoutTranscript.hasLocalClaudeTranscript = false
            check(withoutTranscript.resumeCommand == "open 'claude://claude.ai/epitaxy/" + local + "'",
                  "Claude Desktop Code without a local CLI transcript opens the original desktop conversation")
            let pid = ProcessInfo.processInfo.processIdentifier
            let process = try file("claude-sync/.claude/sessions/\(pid).json")
            try Data(#"{"pid":\#(pid),"sessionId":"\#(id)","status":"waiting","statusUpdatedAt":1797129999000}"#.utf8).write(to:process)
            let lateWaiting = await claudeReader.scan(now:now).sessions
            check(lateWaiting.first?.status == .replied,"an earlier Claude waiting signal does not hide a newer reply")
            try Data(#"{"pid":\#(pid),"sessionId":"\#(id)","status":"waiting","statusUpdatedAt":1797130001000}"#.utf8).write(to:process)
            let waiting = await claudeReader.scan(now:now).sessions
            check(waiting.count == 1 && waiting.first?.status == .waiting && waiting.first?.completionAt == nil,
                  "a live Claude waiting process takes the session out of completed results")
        }
        do {
            let pid = ProcessInfo.processInfo.processIdentifier
            let process = try file(".claude/sessions/\(pid).json")
            try Data(#"{"pid":\#(pid),"sessionId":"\#(id)","status":"waiting","statusUpdatedAt":1797130001000}"#.utf8).write(to:process)
            let finishedTranscript = Data(String(decoding:cliData,as:UTF8.self)
                .replacingOccurrences(of:#"{"type":"assistant","#,with:#"{"type":"assistant","timestamp":1797130000,"#).utf8)
            try finishedTranscript.write(to:cli)
            let waiting = await reader.scan(now:now).sessions.first { $0.channel == .cli }
            check(waiting?.status == .waiting && waiting?.waitingSince == 1797130001,
                  "Claude CLI displays a live input wait")
            let prompt = #"{"type":"user","timestamp":1797130002,"message":{"content":[{"type":"text","text":"Follow up"}]}}"#
            try (finishedTranscript + Data(("\n" + prompt).utf8)).write(to:cli)
            let resumed = await reader.scan(now:now).sessions.first { $0.channel == .cli }
            check(resumed?.status == .working && resumed?.waitingSince == nil && resumed?.completionAt == nil &&
                  resumed?.request == "Follow up","a new Claude CLI prompt supersedes the previous wait")
            try FileManager.default.removeItem(at:process)
            try cliData.write(to:cli)
        }
        let snap = await reader.scan(now:now)
        let items = snap.sessions
        check(snap.issues.isEmpty && items.count == 5,"four providers, skip archived, hidden, duplicate CLI and child sessions")
        let codex = items.first { $0.channel == .codex }!
        check(codex.status == .working && codex.request == "run tests" && codex.detail == "running","latest Codex turn")
        check(codex.current(at:now.addingTimeInterval(1801)).status == .history,"expire stale running indicators")
        let rollout = try file(".codex/sessions/2026/12/13/rollout-fixture-\(id).jsonl")
        try exec(state,"ALTER TABLE threads ADD COLUMN rollout_path TEXT; UPDATE threads SET rollout_path='\(rollout.path)' WHERE id='\(id)';")
        let completedEvent = #"{"timestamp":1797130001,"type":"event_msg","payload":{"type":"task_complete","turn_id":"b","last_agent_message":"Tests passed.\n\nTwo logs were saved."}}"#
        try Data(completedEvent.utf8).write(to:rollout)
        let caughtUp = await reader.scan(now:now).sessions.first { $0.channel == .codex }
        check(caughtUp?.status == .replied && caughtUp?.completionAt == now.addingTimeInterval(1),
              "a matching Codex end event clears a stale inProgress projection")
        check(caughtUp?.detail == "Tests passed.\n\nTwo logs were saved.",
              "the latest Codex response appears with paragraphs while the database is catching up")
        let largeOutput = String(repeating:"x",count:300_000)
        try Data((completedEvent + "\n" + "{\"type\":\"other\",\"data\":\"" + largeOutput + "\"}\n").utf8).write(to:rollout)
        let afterOutput = await reader.scan(now:now).sessions.first { $0.channel == .codex }
        check(afterOutput?.status == .replied,"Codex completion survives more than 256 KiB of trailing output")
        let newerStart = #"{"timestamp":1797130002,"type":"event_msg","payload":{"type":"task_started","turn_id":"c"}}"#
        try Data((completedEvent + "\n" + newerStart).utf8).write(to:rollout)
        let stillRunning = await reader.scan(now:now).sessions.first { $0.channel == .codex }
        check(stillRunning?.status == .working,"an old Codex completion does not hide a newer start")
        try exec(log,"UPDATE thread_turns SET status='completed' WHERE turn_id='b';")
        let resumedCodex = await reader.scan(now:now).sessions.first { $0.channel == .codex }
        check(resumedCodex?.status == .working && resumedCodex?.completionAt == nil,
              "a new Codex start supersedes an old completed database projection")
        try Data((completedEvent + "\n" + newerStart + "\n" + completedEvent).utf8).write(to:rollout)
        let late = await reader.scan(now:now).sessions.first { $0.channel == .codex }
        check(late?.status == .working,"a late end event for the previous turn cannot hide the running turn")
        let newerEnd = #"{"timestamp":1797130003,"type":"event_msg","payload":{"type":"task_complete","turn_id":"c","last_agent_message":"New response."}}"#
        try Data((completedEvent + "\n" + newerStart + "\n" + newerEnd).utf8).write(to:rollout)
        let finished = await reader.scan(now:now).sessions.first { $0.channel == .codex }
        check(finished?.status == .replied && finished?.completionAt == now.addingTimeInterval(3) && finished?.detail == "New response.",
              "a newer completed turn reaches the board before the database catches up")
        try exec(log,"INSERT INTO thread_turns VALUES ('\(id)','c',3,'completed');")
        let projected = await reader.scan(now:now).sessions.first { $0.channel == .codex }
        check(projected?.status == .replied && projected?.detail == "New response.",
              "a projected completion with missing message text uses the response from the same turn")
        try exec(log,"DELETE FROM thread_turns WHERE thread_id='\(id)';")
        try Data(newerStart.utf8).write(to:rollout)
        let firstTurn = await reader.scan(now:now).sessions.first { $0.channel == .codex }
        check(firstTurn?.status == .working && firstTurn?.completionAt == nil,
              "the execution log supplies running state before the first history row")
        try exec(log,"INSERT INTO thread_turns VALUES ('\(id)','a',1,'completed'),('\(id)','b',2,'inProgress');")
        try exec(state,"UPDATE threads SET updated_at=1797126400 WHERE id='\(id)';")
        try Data(#"{"timestamp":1797126400,"type":"event_msg","payload":{"type":"task_started","turn_id":"b"}}"#.utf8).write(to:rollout)
        let longTurn = await reader.scan(now:now).sessions.first { $0.channel == .codex }
        check(longTurn?.status == .working && (longTurn?.updated ?? .distantPast) >= now,
              "fresh rollout activity keeps an older Codex turn running")
        try exec(state,"UPDATE threads SET updated_at=1797130000 WHERE id='\(id)';")
        try Data(#"{"timestamp":1797130001,"type":"event_msg","payload":{"type":"turn_aborted","turn_id":"b"}}"#.utf8).write(to:rollout)
        let interrupted = await reader.scan(now:now).sessions.first { $0.channel == .codex }
        check(interrupted?.status == .interrupted,"a matching Codex abort clears a stale inProgress projection")
        try Data().write(to:rollout)
        try exec(state,"ALTER TABLE threads ADD COLUMN originator TEXT;")
        try exec(state,"UPDATE threads SET source='vscode',originator='codex-tui',title='',name='',preview='',updated_at=0 WHERE id='\(id)';")
        try exec(log,"DELETE FROM thread_turns WHERE thread_id='\(id)';")
        try Data(newerStart.utf8).write(to:rollout)
        let runningCLI = await reader.scan(now:now).sessions.first { $0.channel == .codex }
        check(runningCLI?.sourceLabel == "Codex CLI" && runningCLI?.status == .working &&
              runningCLI.map { AgentSection($0,at:now) == .working } == true,
              "a shared-server Codex TUI rollout enters the running board before its thread index has a title")
        try Data((newerStart + "\n" + newerEnd).utf8).write(to:rollout)
        let finishedCLI = await reader.scan(now:now).sessions.first { $0.channel == .codex }
        check(finishedCLI?.status == .replied && finishedCLI?.completionAt != nil,
              "a finished CLI turn exits the running board")
        let waitStart = #"{"timestamp":1797130004,"type":"event_msg","payload":{"type":"task_started","turn_id":"d"}}"#
        let inputRequest = #"{"timestamp":1797130005,"type":"response_item","payload":{"type":"function_call","name":"request_user_input","call_id":"question"}}"#
        let approvalRequest = #"{"timestamp":1797130006,"type":"response_item","payload":{"type":"function_call","name":"request_permissions","call_id":"approval","arguments":{"reason":"検証結果を保存してよいですか？"}}}"#
        let approvalResponse = #"{"timestamp":1797130007,"type":"response_item","payload":{"type":"function_call_output","call_id":"approval"}}"#
        let inputResponse = #"{"timestamp":1797130008,"type":"response_item","payload":{"type":"function_call_output","call_id":"question"}}"#
        let waitEnd = #"{"timestamp":1797130009,"type":"event_msg","payload":{"type":"task_complete","turn_id":"d"}}"#
        let followUp = #"{"timestamp":1797130010,"type":"event_msg","payload":{"type":"task_started","turn_id":"e"}}"#
        try exec(log,"INSERT INTO thread_turns VALUES ('\(id)','c',3,'completed');")
        try exec(state,"UPDATE threads SET updated_at=1797130004 WHERE id='\(id)';")
        let asking = [newerStart,newerEnd,waitStart,inputRequest,approvalRequest]
        try Data(asking.joined(separator:"\n").utf8).write(to:rollout)
        let waitingCLI = await reader.scan(now:now).sessions.first { $0.channel == .codex }
        check(waitingCLI?.status == .waiting && waitingCLI?.awaitingApproval == true &&
              waitingCLI?.waitingSince == 1797130006 && waitingCLI?.completionAt == nil &&
              waitingCLI.map { AgentSection($0,at:now) == .waiting } == true,
              "Codex CLI can enter the waiting board even when the thread index advances first")
        check(waitingCLI.map { SessionBanner(SessionAlert(item:$0,kind:.waiting),privateView:false).body }
              == "検証結果を保存してよいですか？","Codexの権限要求から承認理由を通知本文に表示する")
        try Data((asking + [approvalResponse]).joined(separator:"\n").utf8).write(to:rollout)
        let inputWait = await reader.scan(now:now).sessions.first { $0.channel == .codex }
        check(inputWait?.status == .waiting && inputWait?.awaitingApproval == false &&
              inputWait?.waitingSince == 1797130005,"handling one request keeps the other one visible")
        try Data((asking + [approvalResponse,inputResponse]).joined(separator:"\n").utf8).write(to:rollout)
        let handled = await reader.scan(now:now).sessions.first { $0.channel == .codex }
        check(handled?.status == .working && handled?.waitingSince == nil,
              "handling the CLI requests returns the turn to working")
        try exec(log,"INSERT INTO thread_turns VALUES ('\(id)','d',4,'completed');")
        try exec(state,"UPDATE threads SET updated_at=1797130010 WHERE id='\(id)';")
        try Data((asking + [waitEnd,followUp]).joined(separator:"\n").utf8).write(to:rollout)
        let followedUp = await reader.scan(now:now).sessions.first { $0.channel == .codex }
        check(followedUp?.status == .working && followedUp?.waitingSince == nil && followedUp?.completionAt == nil,
              "a Codex CLI follow-up supersedes the completed turn and its old requests")
        try exec(log,"DELETE FROM thread_turns WHERE thread_id='\(id)';")
        let asyncAsk = #"{"timestamp":1797130005,"type":"response_item","payload":{"type":"function_call","name":"request_user_input_async","call_id":"call_question","arguments":"{\"questions\":[{\"title\":\"対象を選んでください\"},{\"title\":\"実行時期を選んでください\"}]}"}}"#
        let asyncAccepted = #"{"timestamp":1797130006,"type":"response_item","payload":{"type":"function_call_output","call_id":"call_question","output":"{\"accepted\":true}"}}"#
        let asyncAnswer = #"{"timestamp":1797130007,"type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"<send_user_message_question_reply>\n[{\"questionItemId\":\"[\\\"request_user_input_async\\\",\\\"call_question\\\",0]\",\"answer\":\"A\"}]\n</send_user_message_question_reply>"}]}}"#
        let asyncLastAnswer = asyncAnswer.replacingOccurrences(of:",0]",with:",1]")
        try Data(waitStart.utf8).write(to:rollout)
        let beforeAsync = await reader.scan(now:now)
        var asyncAlerts = SessionAlerts()
        _ = asyncAlerts.observe(beforeAsync.sessions,remote:false,available:[.codex],at:now)
        let asyncRows = [waitStart,asyncAsk,asyncAccepted]
        try Data(asyncRows.joined(separator:"\n").utf8).write(to:rollout)
        let asyncPending = await reader.scan(now:now)
        let asyncWaiting = asyncPending.sessions.first { $0.channel == .codex }
        check(asyncWaiting?.status == .waiting && asyncWaiting?.waitingSince == 1797130005 &&
              asyncWaiting?.detail == "対象を選んでください\n実行時期を選んでください",
              "Codex keeps the question pending after asynchronous acceptance")
        let questionBanner = SessionBanner(SessionAlert(item:asyncWaiting!,kind:.waiting),privateView:false)
        check(questionBanner.title.hasPrefix("回答待ち · ") && questionBanner.body == "対象を選んでください 実行時期を選んでください",
              "非同期の質問は回答待ちとして質問文をそのまま通知する")
        check(asyncAlerts.observe(asyncPending.sessions,remote:false,available:[.codex],at:now).map(\.kind) == [.waiting],
              "Codex async question raises an attention notification")
        try Data((asyncRows + [waitEnd]).joined(separator:"\n").utf8).write(to:rollout)
        let afterTurnEnd = await reader.scan(now:now).sessions.first { $0.channel == .codex }
        check(afterTurnEnd?.status == .waiting && afterTurnEnd?.completionAt == nil,
              "a completed Codex turn keeps an unanswered async question visible")
        try Data((asyncRows + [asyncAnswer]).joined(separator:"\n").utf8).write(to:rollout)
        let partialAnswer = await reader.scan(now:now).sessions.first { $0.channel == .codex }
        check(partialAnswer?.status == .waiting && partialAnswer?.detail == "実行時期を選んでください",
              "answering one Codex question leaves the other visible")
        try Data((asyncRows + [asyncAnswer,asyncLastAnswer,waitEnd]).joined(separator:"\n").utf8).write(to:rollout)
        let answeredAsync = await reader.scan(now:now).sessions.first { $0.channel == .codex }
        check(answeredAsync?.status == .replied && answeredAsync?.waitingSince == nil,
              "Codex clears the async request after the actual replies arrive")
        var terminalSession = runningCLI!
        terminalSession.folder = "/dev/fpu"
        do {
            let suite = "SessionDesk.Tests." + UUID().uuidString
            let prefs = UserDefaults(suiteName:suite)!
            defer { prefs.removePersistentDomain(forName:suite) }
            prefs.set(false,forKey:"ai")
            var opened: Session?
            let cold = Desk(scanner:reader,stateDefaults:prefs,launchSession:{ _, item in opened = item; return true },clock:{ now })
            let old = NotificationTarget(["channel":"Codex","key":id,"remote":false])!
            try await cold.openNotification(old)
            check(opened?.codexCLI == true && opened?.codexProfileDirectory == runningCLI?.codexProfileDirectory &&
                  opened?.id == runningCLI?.id && cold.lastOpenedSessionID == opened?.id,
                  "起動直後に旧通知を開いてもCLIと保存先を履歴から復元する")
            var remote = terminalSession
            remote.remote = true
            remote.ssh = lab
            let remoteDesk = Desk(scanner:reader,ssh:lab,stateDefaults:prefs,launchSession:{ _, item in opened = item; return true },
                                  fetchRemoteSnapshot:{ _,_ in throw RemoteError.offline })
            remoteDesk.snapshot.sessions = [remote]
            try await remoteDesk.openNotification(NotificationTarget(remote))
            check(opened?.remote == true && opened?.codexCLI == true && opened?.key == id,
                  "リモートのCLI通知を同じIDのMacアプリに転送しない")
            opened = nil
            do {
                try await cold.openNotification(NotificationTarget(["channel":"Codex","key":UUID().uuidString,"remote":false])!)
                fatalError("missing notification launched a session")
            } catch OpenError.historyMissing {
                check(opened == nil,"履歴のない通知から別のセッションを起動しない")
            }
        }
        let cliLaunch = try TerminalLaunch(session:terminalSession,home:"/demo",exists:{ _ in true })
        check(cliLaunch.arguments.starts(with:["start","--new-tab","--cwd","/dev/fpu","--"]) &&
              Array(cliLaunch.arguments.suffix(4)) == ["CODEX_HOME=/demo/.codex","/demo/.local/bin/codex","resume",id] &&
              Launcher.sessionURL(terminalSession) == nil,"Codex CLI resumes in a new tab in its original working directory")
        check(terminalSession.resumeCommand == "cd '/dev/fpu' && codex resume " + id,
              "a Codex session can copy a paste-ready resume command")
        var desktopResume = terminalSession
        desktopResume.codexCLI = false
        desktopResume.folder = ""
        check(desktopResume.resumeCommand == "codex resume " + id,
              "a Codex desktop session can resume in the CLI")
        desktopResume.codexProfileDirectory = "/tmp/Work Account"
        desktopResume.folder = "/tmp/It's a project"
        check(desktopResume.resumeCommand ==
              #"cd '/tmp/It'"'"'s a project' && env -u CODEX_SQLITE_HOME CODEX_HOME='/tmp/Work Account' codex resume "# + id,
              "copied commands quote paths and select the original Codex home")
        desktopResume.folder = ""
        desktopResume.remote = true
        desktopResume.ssh = lab
        check(desktopResume.resumeCommand ==
              #"ssh -t lab-box 'env "PATH=$HOME/.local/bin:$PATH" codex resume "# + id + "'",
              "copied commands for SSH resume on the correct host")
        desktopResume.folder = "/tmp/line\nbreak"
        check(desktopResume.resumeCommand == nil,"copied commands reject control characters in paths")
        for (source, origin, isCLI) in [
            ("cli","NULL",true), ("exec","NULL",true), ("vscode","'codex_exec'",true),
            ("cli","'Codex Desktop'",false), ("vscode","'Codex Desktop'",false), ("vscode","'codex_vscode'",false),
        ] {
            try exec(state,"UPDATE threads SET source='\(source)',originator=\(origin),title='initial',name='FPU データパスの検証',preview='preview',updated_at=1797130000 WHERE id='\(id)';")
            let item = await reader.scan(now:now).sessions.first { $0.channel == .codex }
            check(item?.codexCLI == isCLI && item.flatMap(Launcher.sessionURL) ==
                  (isCLI ? nil : Channel.codex.url(id)),"Codex routing for source \(source), originator \(origin)")
        }
        try exec(state,"UPDATE threads SET source='vscode',originator=NULL WHERE id='\(id)';")
        try exec(log,"INSERT INTO thread_turns VALUES ('\(id)','a',1,'completed'),('\(id)','b',2,'inProgress');")
        try Data().write(to:rollout)
        check(items.first { $0.channel == .code }?.status == .waiting,"Claude Desktop blocked on a user action")
        check(items.first { $0.channel == .cli }?.detail == "done","Claude CLI response")
        check(items.first { $0.channel == .grok }?.status == .unread,"Grok Bot unread")
        let agents = items.filter { Filter.agents.includes($0,pins:[],now:now) }
        check(Set(agents.map(\.channel)) == [.codex,.grok,.code],"agent view includes working, waiting and recent unread sessions")
        check(AgentSection.allCases.filter { section in agents.contains { AgentSection($0,at:now) == section } } ==
              [.waiting,.working,.attention],"agent order is waiting, working, recent unread")
        var result = items.first { $0.channel == .grok }!
        check(AgentSection(result,at:now) == .attention,"recent unread result belongs in the 24-hour section")
        result.status = .working
        check(AgentSection(result,at:now) == .working,"a resumed result moves to the running section")
        result.status = .check
        check(AgentSection(result,at:now)?.rawValue == "要確認・エラー","review needs belong in their own section")
        result.status = .failed
        check(AgentSection(result,at:now)?.rawValue == "要確認・エラー","errors belong in the review section")
        check(codex.accountID == "workspace-demo" && items.first { $0.channel == .code }?.accountID == "org/user",
              "providers expose workspace and profile metadata for account filtering")
        let agedUnread = items.first { $0.channel == .grok }!
        check(!Filter.agents.includes(agedUnread,pins:[],now:now.addingTimeInterval(86401)) &&
              Filter.all.includes(agedUnread,pins:[]),"old unread and finished work stay outside the default board")
        let pid = ProcessInfo.processInfo.processIdentifier
        let processRecord = try file(".claude/sessions/\(pid).json")
        try Data(#"{"pid":\#(pid),"sessionId":"\#(id)","status":"busy"}"#.utf8).write(to:processRecord)
        let later = await reader.scan(now:now.addingTimeInterval(7200))
        check(later.sessions.first { $0.channel == .cli }?.liveProcess == true &&
              later.sessions.first { $0.channel == .cli }?.status == .working,
              "a running Claude process overrides an old completed transcript")
        try Data(#"{"pid":\#(pid),"sessionId":"\#(id)","status":"idle"}"#.utf8).write(to:processRecord)
        let idle = await reader.scan(now:now)
        check(idle.sessions.first { $0.channel == .cli }?.status == .replied,"Claude leaves the running lane when its process idles")
        let lastReply = idle.sessions.first { $0.channel == .cli }!.completionAt!.timeIntervalSince1970
        try Data(#"{"pid":\#(pid),"sessionId":"\#(id)","status":"busy","statusUpdatedAt":\#(Int((lastReply-1)*1000))}"#.utf8).write(to:processRecord)
        let staleBusy = await reader.scan(now:now).sessions.first { $0.channel == .cli }
        check(staleBusy?.status == .replied && staleBusy?.liveProcess == false,
              "a completed Claude turn overrides an older busy record")
        try Data(#"{"pid":\#(pid),"sessionId":"\#(id)","status":"busy","statusUpdatedAt":\#(Int((lastReply+1)*1000))}"#.utf8).write(to:processRecord)
        let resumed = await reader.scan(now:now).sessions.first { $0.channel == .cli }
        check(resumed?.status == .working && resumed?.liveProcess == true,"a newer Claude busy record still shows as working")
        try Data(#"{"pid":\#(pid),"sessionId":"\#(id)","status":"idle"}"#.utf8).write(to:processRecord)
        let originalRoster = try Data(contentsOf:roster)
        let approvalRoster = """
        {"value":{"rows":[{"id":"\(id)","name":"News","lastActivityAt":1797129000000,
        "hasUnread":true,"awaitingUserResponse":{"tabId":"test","reason":"approval","since":1797130000000}}]}}
        """
        try Data(approvalRoster.utf8).write(to:roster)
        let awaitingGrok = await reader.scan(now:now)
        let approval = awaitingGrok.sessions.first { $0.channel == .grok }!
        check(approval.statusLabel == "承認を待ってる","Grok approval has a distinct status label")
        try Data(approvalRoster.replacingOccurrences(of:"\"approval\"",with:"\"input\"").utf8).write(to:roster)
        let awaitingInput = await reader.scan(now:now)
        check(awaitingInput.pendingRequests.first { $0.channel == .grok }?.statusLabel == "操作待ち",
              "Grok input keeps the generic waiting label")
        try Data(approvalRoster.utf8).write(to:roster)
        let remoteWaiting = """
        {"kind":"grok","key":"\(id)","title":"News","detail":"","request":"","status":"操作待ち","folder":"","updated":1797130000}
        """
        let remoteApproval = String(remoteWaiting.dropLast()) + ",\"awaitingApproval\":true}"
        let decoder = JSONDecoder()
        check(try decoder.decode(RemoteSnapshot.Row.self,from:Data(remoteApproval.utf8)).session?.statusLabel == "承認を待ってる" &&
              decoder.decode(RemoteSnapshot.Row.self,from:Data(remoteWaiting.utf8)).session?.statusLabel == "操作待ち",
              "SSH preserves approval labels and accepts older exports")
        check(Filter.agents.includes(approval,pins:[],now:now) && Filter.attention.includes(approval,pins:[]),
              "an outstanding approval stays in the working and attention lists")
        check(approval.current(at:now.addingTimeInterval(86400)).status == .waiting && !approval.status.canAcknowledge,
              "a pending request cannot age out or be marked seen")
        try Data("News, Main Bot, Working".utf8).write(to:sidebarLabels)
        let conflictingApproval = await reader.scan(now:now.addingTimeInterval(86400))
        check(conflictingApproval.pendingRequests.contains(approval),"a live working marker does not hide a cached approval")
        let waitingDesk = Desk(scanner:reader)
        await waitingDesk.refresh()
        try Data("{".utf8).write(to:roster)
        await waitingDesk.refresh()
        check(waitingDesk.snapshot.issues[.grok] != nil && waitingDesk.snapshot.pendingRequests.contains(approval) &&
              waitingDesk.menuAgents.contains(approval) && waitingDesk.matches(approval,filter:.agents),
              "a temporary read failure keeps the pending approval in the agent view and menu")
        try originalRoster.write(to:roster)
        await waitingDesk.refresh()
        check(!waitingDesk.snapshot.pendingRequests.contains { $0.id == approval.id },
              "the pending approval clears when the provider reports it resolved")
        waitingDesk.stop()
        try Data("News, Main Bot, Unread activity, Working".utf8).write(to:sidebarLabels)
        let workingGrok = await reader.scan(now:now.addingTimeInterval(3600))
        check(workingGrok.sessions.contains { $0.channel == .grok && $0.status == .working },
              "Grok sidebar marks a bot active even with an old last message")
        try Data("News".utf8).write(to:sidebarLabels)
        let idleGrok = await reader.scan(now:now)
        check(idleGrok.sessions.first { $0.channel == .grok }?.status == .unread,"Grok Bot returns to unread when it stops working")
        let conflicting = GrokSidebar(access:.available,labels:["News, Working","News, Needs attention"])
        check(conflicting.statuses(for:["News"]) == ["News":.waiting] &&
              conflicting.statuses(for:["News","News"]).isEmpty,"Grok attention and duplicate names")
        let gravity = items.first { $0.channel == .gravity }!
        check(gravity.folder == "/tmp/space name" && gravity.updated.timeIntervalSince1970 == 1797129000 &&
              gravity.gravityCLI && gravity.sourceLabel == "Antigravity CLI","Antigravity CLI timestamp, workspace and label")
        let args = try TerminalLaunch(session:gravity,exists:{ _ in true }).arguments
        check(args == ["start","--new-tab","--cwd","/tmp/space name","--","/opt/homebrew/bin/agy","--conversation",id] ||
              args == ["start","--new-tab","--cwd","/tmp/space name","--",NSHomeDirectory()+"/.local/bin/agy","--conversation",id],"Antigravity resume without shell")
        check(gravity.resumeCommand == "cd '/tmp/space name' && agy --conversation " + id,
              "Antigravity CLI copies the conversation ID in the original workspace")
        let agyUUID = UUID(uuidString:id)!
        check(AntigravityDesktop.conversationID(from:URL(string:"http://127.0.0.1:52822/c/\(id)")!) == agyUUID &&
              AntigravityDesktop.conversationID(from:URL(string:"http://127.0.0.1:52822/c/\(id.uppercased())/?tab=chat")!) == agyUUID &&
              AntigravityDesktop.conversationID(from:URL(string:"http://127.0.0.1:52822/")!) == nil &&
              AntigravityDesktop.conversationID(from:URL(string:"http://127.0.0.1:52822/customizations")!) == nil &&
              AntigravityDesktop.conversationID(from:URL(string:"http://127.0.0.1:52822/c/not-a-uuid")!) == nil &&
              AntigravityDesktop.conversationID(from:URL(string:"http://127.0.0.1:52822/c/\(id)/extra")!) == nil,
              "Antigravity Desktop sidebar link URL parsing")
        do {
            let desktopRoot = root.appendingPathComponent("gravity-desktop")
            let desktopDB = try file("gravity-desktop/.gemini/antigravity/conversation_summaries.db")
            let runID = UUID().uuidString.lowercased()
            let doneID = UUID().uuidString.lowercased()
            let waitID = UUID().uuidString.lowercased()
            let failID = UUID().uuidString.lowercased()
            let archID = UUID().uuidString.lowercased()
            let liveNow = Date()
            let fmt = ISO8601DateFormatter()
            fmt.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            func agyTime(_ offset: TimeInterval) -> String {
                fmt.string(from:liveNow.addingTimeInterval(offset))
                    .replacingOccurrences(of:"T",with:" ")
                    .replacingOccurrences(of:"Z",with:"+00:00")
            }
            try exec(desktopDB,"""
            CREATE TABLE conversation_summaries(conversation_id TEXT,title TEXT,preview TEXT,step_count INT,
                last_modified_time DATETIME,workspace_uris TEXT,status TEXT,not_fully_idle INT,killed INT,parent_conversation_id TEXT);
            CREATE TABLE conversations_fts(conversation_id TEXT,chunk_index INT,archived INT,user_body TEXT,agent_body TEXT);
            INSERT INTO conversation_summaries VALUES
                ('\(runID)','Active Task','Active Task',5,'\(agyTime(-10))','','CASCADE_RUN_STATUS_RUNNING',1,0,''),
                ('\(doneID)','Finished Task','Finished Task',12,'\(agyTime(-60))','','CASCADE_RUN_STATUS_IDLE',0,0,''),
                ('\(waitID)','Needs Input','Needs Input',4,'\(agyTime(-120))','','CASCADE_RUN_STATUS_WAITING_FOR_USER',0,0,''),
                ('\(failID)','Broken Task','Broken Task',3,'\(agyTime(-180))','','CASCADE_RUN_STATUS_ERROR',0,0,''),
                ('\(archID)','Old Archived','Old Archived',8,'\(agyTime(-240))','','CASCADE_RUN_STATUS_IDLE',0,0,'');
            INSERT INTO conversations_fts VALUES
                ('\(runID)',-1,0,'',''),
                ('\(runID)',0,0,'fix antigravity detection','\n\n'),
                ('\(doneID)',-1,0,'',''),
                ('\(doneID)',0,0,'check memory usage','\n\n\nMemory pressure is high.'),
                ('\(archID)',-1,1,'',''),
                ('\(archID)',0,0,'old prompt','old reply');
            """)
            let desktopScanner = Scanner(home:desktopRoot)
            let desktopSnap = await desktopScanner.scan(now:liveNow)
            let byKey = Dictionary(uniqueKeysWithValues:desktopSnap.sessions.map { ($0.key,$0) })
            let gravityIndex = SearchIndex(home:desktopRoot)
            try await gravityIndex.update(desktopSnap.sessions) { _,_ in }
            check(try gravityIndex.search("pressure",previews:true)[byKey[doneID]!.id]?.match == "pressure" &&
                  gravityIndex.search("old prompt",previews:true).isEmpty,"Antigravity の親会話の本文を索引する")
            check(desktopSnap.issues[.gravity] == nil && byKey.count == 4 && byKey[archID] == nil,
                  "Antigravity Desktop reads summaries DB and skips archived sessions")
            check(byKey[runID]?.status == .working && byKey[runID]?.sourceLabel == "Antigravity" &&
                  byKey[runID]?.gravityCLI == false && byKey[runID]?.request == "fix antigravity detection" &&
                  byKey[runID]?.detail == "","Antigravity Desktop running session extracts user prompt without duplicating title")
            check(byKey[doneID]?.status == .replied && byKey[doneID]?.completionAt != nil &&
                  byKey[doneID]?.detail == "Memory pressure is high." && byKey[doneID]?.request == "check memory usage",
                  "Antigravity Desktop completed session extracts reply text and completion timestamp")
            check(byKey[waitID]?.status == .waiting && byKey[failID]?.status == .failed &&
                  Provider.gravity.bundle == "com.google.antigravity",
                  "Antigravity Desktop maps waiting/error statuses and registers its app bundle ID")
            var rejectedDesktopCLI = false
            do { _ = try TerminalLaunch(session:byKey[runID],exists:{ _ in true }) }
            catch OpenError.invalid { rejectedDesktopCLI = true }
            check(rejectedDesktopCLI,"Antigravity Desktop sessions do not route through agy CLI")
            let route = AntigravityDesktop.resumeURL(runID)!
            check(byKey[runID]?.resumeCommand == "open '" + route.absoluteString + "'" &&
                  AntigravityDesktop.resumeTarget(route)?.match(in:desktopSnap.sessions) == byKey[runID] &&
                  AntigravityDesktop.resumeTarget(URL(string:route.absoluteString + "?extra=1")!) == nil,
                  "Antigravity Desktop copies a command that resolves to the exact local conversation")
            let gravitySuite = "SessionDesk.Tests.Gravity." + UUID().uuidString
            let gravityDefaults = UserDefaults(suiteName:gravitySuite)!
            defer { gravityDefaults.removePersistentDomain(forName:gravitySuite) }
            let gravityDesk = Desk(scanner:desktopScanner,stateDefaults:gravityDefaults,clock:{ liveNow })
            await gravityDesk.refresh()
            check(gravityDesk.snapshot.sessions.first { $0.key == doneID }?.status == .unread &&
                  gravityDesk.boardSections(at:liveNow)[.working]?.contains { $0.key == runID } == true &&
                  gravityDesk.boardSections(at:liveNow)[.attention]?.contains { $0.key == doneID } == true,
                  "Antigravity Desktop running and completed sessions appear in the active dashboard")
            let reply = "前回の記録では実行中でした。処理は完了しました。"
            try exec(desktopDB,"""
                UPDATE conversation_summaries SET status='CASCADE_RUN_STATUS_IDLE',not_fully_idle=0,
                    last_modified_time='\(agyTime(0))' WHERE conversation_id='\(runID)';
                INSERT INTO conversations_fts VALUES ('\(runID)',1,0,'','\(reply)');
                """)
            await gravityDesk.refresh()
            let sections = gravityDesk.boardSections(at:liveNow)
            let finished = sections[.attention]?.first { $0.key == runID }
            check(finished?.statusLabel == "未読" && finished?.detail == reply &&
                  sections[.working]?.contains { $0.key == runID } != true,
                  "Antigravity shows an unread result after the running session completes")
            gravityDesk.stop()
        }
        let cliArgs = try TerminalLaunch(session:items.first { $0.channel == .cli },exists:{ _ in true }).arguments
        check(Array(cliArgs.suffix(2)) == ["--resume",id],"Claude CLI resume")
        check(Channel.code.url(local)?.absoluteString == "claude://claude.ai/epitaxy/\(local)" &&
              Channel.cowork.url(local)?.absoluteString == "claude://claude.ai/cowork/\(local)" &&
              Channel.grok.url(id)?.absoluteString == "grokbot://app/v1/agent?id=\(id)" &&
              Channel.codex.url(id)?.absoluteString == "codex://threads/\(id)","desktop routes")
        check(Channel.grok.url(id+"&action=delete") == nil && Channel.code.url(id) == nil,"reject malformed IDs")
        check(Bookmark(title:"chat",link:"https://claude.ai/chat/\(id)?ignore=1")?.channel == .claudeChat &&
              Bookmark(title:"chat",link:"https://chatgpt.com/c/\(id)")?.channel == .chat &&
              Bookmark(title:"chat",link:"https://claude.ai.evil.example/chat/\(id)") == nil,"allowlisted bookmarks")
        check(!cleaned("password=example123").contains("example123"),"redact common secrets")
        let excerpt = sessionExcerpt("Result\n\npassword=example123\n" + String(repeating:"x",count:1800))
        check(excerpt.hasPrefix("Result\n\n•••\n") && excerpt.count == 1601 && excerpt.hasSuffix("…"),
              "session previews preserve paragraphs, mask secrets and bound long text")
        check(Filter.attention.includes(items.first { $0.channel == .grok }!,pins:[],now:now) &&
              Filter.pinned.includes(codex,pins:[codex.id]),"attention and pin filters")
        let topics = Topics(items)
        check(topics.related(to:codex.id).first?.id == gravity.id,"related topics across apps")
        var remoteWork = gravity
        remoteWork.remote = true
        remoteWork.status = .working
        let context = MonitorContext([remoteWork,approval],privateView:true)
        check(context.targets.map(\.id) == [approval.id,remoteWork.id] &&
              context.targets.allSatisfy { $0.detail.isEmpty && $0.request.isEmpty } &&
              context.targets.last?.origin.contains("SSH") == true,
              "monitor reports prioritize pending requests and omit excerpts in privacy mode")
        var activity = MonitorActivity()
        activity.observe([codex,remoteWork],at:now) { _ in nil }
        activity.observe([codex,remoteWork],at:now) { _ in nil }
        check(activity.events.count == 2,"unchanged scans do not repeat monitor events")
        var reply = codex
        reply.status = .replied
        let flow = MonitorContext([remoteWork,approval,reply],privateView:false,now:now)
        check(flow.overview?.contains("進行中") == true &&
              flow.overview?.contains("承認待ち") == true &&
              flow.overview?.contains(reply.title) == true &&
              flow.overview?.contains("並行作業が進む間に") == true,
              "monitor describes parallel work, recent responses, and how to proceed while waiting")
        check(flow.overview?.components(separatedBy:"\n").first?.contains("承認待ち") == true &&
              context.overview?.contains(approval.detail) != true,
              "monitor leads with a separate actionable line and hides private excerpts")
        check(flow.softwareAnswer(MonitorContext.nextQuestion).contains("承認待ち") &&
              flow.softwareAnswer(MonitorContext.resultsQuestion).contains(reply.title) &&
              flow.softwareAnswer(MonitorContext.progressQuestion).contains(remoteWork.title),
              "monitor shortcuts use the latest observed status")
        let linkedFlow = MonitorContext([remoteWork,reply],privateView:false,now:now)
        check(linkedFlow.overview?.contains("照らすと") == true,
              "monitor uses related responses to suggest how to continue ongoing work")
        check(MonitorContext([reply],privateView:false,now:now).overview?.contains(reply.title) == true &&
              MonitorContext([reply],privateView:false,now:now.addingTimeInterval(86401)).overview == nil,
              "monitor reports on recent replies after activity ends and drops expired replies")
        activity.observe([remoteWork],at:now) { $0 == reply.id ? reply : nil }
        check(activity.events.first?.label == "作業完了・応答あり","monitor observes an active session replying")
        activity.observe([approval],at:now) { _ in nil }
        check(activity.events.contains { $0.item.id == remoteWork.id && $0.label == "監視対象外" },
              "missing sources are recorded without inferring completion")
        activity.observe([],at:now) { _ in nil }
        check(activity.events.isEmpty,"monitor returns to idle when the last active session leaves")
        let timed = CommandLine.arguments.contains("--timer")
        let defaultsName = "SessionDesk.Tests." + UUID().uuidString
        let stateDefaults = UserDefaults(suiteName:defaultsName)!
        defer { stateDefaults.removePersistentDomain(forName:defaultsName) }
        @MainActor func waitFor(_ condition: () -> Bool) async throws {
            for _ in 0..<100 {
                if condition() { return }
                try await Task.sleep(for:.milliseconds(10))
            }
            preconditionFailure("timed out waiting for the monitoring task")
        }
        do {
            let claudeArgs = ExternalMonitorModel.commandArguments(for:.claude,instructions:"要約",claudeModel:"haiku")
            check(claudeArgs.contains("-p") && claudeArgs.contains("--no-session-persistence") &&
                  claudeArgs.contains("--strict-mcp-config") && claudeArgs.contains("--disable-slash-commands") &&
                  claudeArgs.contains("--setting-sources") && claudeArgs.contains("--tools") &&
                  claudeArgs.contains("haiku"),
                  "claude monitor CLI runs non-interactively without session persistence, tools, or MCP overhead")
            let codexArgs = ExternalMonitorModel.commandArguments(for:.codex,instructions:"要約",outputPath:"/tmp/out.txt")
            check(codexArgs.first == "exec" && codexArgs.contains("--ephemeral") &&
                  codexArgs.contains("--skip-git-repo-check") && codexArgs.contains("read-only") &&
                  codexArgs.contains("notify=[]") && codexArgs.contains("mcp_servers={}") &&
                  codexArgs.contains("/tmp/out.txt"),
                  "codex monitor CLI runs ephemerally in read-only mode without notifications or MCP overhead")

            let serviceDefaultsName = defaultsName + ".monitorService"
            let serviceDefaults = UserDefaults(suiteName:serviceDefaultsName)!
            defer { serviceDefaults.removePersistentDomain(forName:serviceDefaultsName) }
            let switcher = Desk(scanner:reader,stateDefaults:serviceDefaults,modelAvailability:{ .available },
                                generateReport:{ _ in "ok" })
            switcher.monitorService = .codex
            let reloaded = Desk(scanner:reader,stateDefaults:serviceDefaults,modelAvailability:{ .available },
                                generateReport:{ _ in "ok" })
            check(reloaded.monitorService == .codex,"monitor AI service selection persists across launches")
            switcher.stop()
            reloaded.stop()
        }
        @MainActor func automaticMonitorChecks() async throws {
            let monDefaultsName = defaultsName + ".monitorAuto"
            let monDefaults = UserDefaults(suiteName:monDefaultsName)!
            defer { monDefaults.removePersistentDomain(forName:monDefaultsName) }
            var availability = SystemLanguageModel.Availability.unavailable(.modelNotReady)
            var requests: [MonitorContext] = []
            var response: CheckedContinuation<String, any Error>?
            var currentClock = now
            let monitoring = Desk(scanner:reader,stateDefaults:monDefaults,modelAvailability:{ availability },
                                  generateReport:{ context in
                                      requests.append(context)
                                      return try await withCheckedThrowingContinuation { response = $0 }
                                  },clock:{ currentClock })
            check(!monitoring.useModel,"external AI stays off until enabled")
            monitoring.useModel = true
            let firstScan = now
            monitoring.snapshot.sessions = [remoteWork]
            monitoring.updateMonitor(at:firstScan)
            check(!monitoring.modelReady && !monitoring.reporting && monitoring.monitorNarrative?.contains("進行中") == true,
                  "monitor displays a narrative immediately without requesting an unready model")
            availability = .available
            monitoring.updateMonitor(at:firstScan)
            try await waitFor { requests.count == 1 }
            check(monitoring.reporting,"monitor starts as soon as the model is ready")
            var issue = remoteWork
            issue.status = .failed
            issue.updated = Date()
            monitoring.snapshot.sessions = [issue,approval,reply]
            check(monitoring.monitorPriorities.map(\.id) == [approval.id,issue.id],
                  "monitor lists current requests ahead of issues and excludes read results")
            monitoring.snapshot.issues[approval.app] = "offline"
            check(!monitoring.monitorPriorities.contains(where:{ $0.id == approval.id }),
                  "monitor does not prompt for actions on stale sources")
            monitoring.snapshot.issues.removeAll()
            let stalledAt = firstScan.addingTimeInterval(MonitorActivity.stallThreshold)
            let longRun = Session(channel:.gravity,key:"monitor-stalled",title:"長時間の作業",detail:"",
                                  updated:firstScan,status:.working,remote:true)
            var unopened = reply
            unopened.status = .unread
            unopened.openedResult = false
            let interrupted = Session(channel:.cursor,key:"monitor-interrupted",title:"中断した作業",detail:"",
                                      updated:firstScan,status:.interrupted)
            monitoring.snapshot.sessions = [longRun,unopened,approval,issue,interrupted]
            let overview = monitoring.monitorOverview(at:stalledAt)
            check(overview.waiting.map(\.id) == [approval.id] && Set(overview.review.map(\.id)) == [issue.id,interrupted.id] &&
                  overview.results.map(\.id) == [unopened.id] && overview.stalled.map(\.id) == [longRun.id],
                  "monitor overview shows pending actions, unread results and work that stopped updating")
            monitoring.snapshot.sessions[0].updated = stalledAt
            monitoring.snapshot.issues[approval.app] = "offline"
            let recovered = monitoring.monitorOverview(at:stalledAt)
            check(recovered.stalled.isEmpty && recovered.waiting.isEmpty,
                  "fresh updates clear a stall and unverified sources do not show pending actions")
            monitoring.snapshot.issues.removeAll()
            monitoring.snapshot.sessions = [approval]
            currentClock = firstScan.addingTimeInterval(1)
            monitoring.updateMonitor(at:currentClock)
            check(monitoring.reporting && requests.count == 1,
                  "a scope change leaves the in-flight request running until it returns")
            response?.resume(returning:"Stale report")
            try await waitFor { requests.count == 2 }
            check(monitoring.monitorReport == nil && requests.last?.targets.map(\.id) == [approval.id],
                  "monitor discards an obsolete result and prompts for the new scope immediately")
            currentClock = firstScan.addingTimeInterval(2)
            response?.resume(throwing:CancellationError())
            try await waitFor { monitoring.reportFailed && !monitoring.reporting }
            let failedAt = currentClock
            currentClock = failedAt.addingTimeInterval(20)
            monitoring.updateMonitor(at:currentClock)
            check(!monitoring.reporting,"monitor waits before retrying a failed report")
            let retryAt = failedAt.addingTimeInterval(31)
            currentClock = retryAt
            monitoring.updateMonitor(at:retryAt)
            try await waitFor { requests.count == 3 }
            response?.resume(returning:"操作待ちのセッションが1件あります。")
            try await waitFor { monitoring.monitorReport != nil }
            check(!monitoring.reporting,"monitor retries a failed report and displays the result")
            // Status change within 5-minute cooldown updates software narrative immediately without calling external AI
            var recentReply = reply
            recentReply.updated = firstScan
            monitoring.snapshot.sessions = [recentReply]
            currentClock = retryAt.addingTimeInterval(60)
            monitoring.updateMonitor(at:currentClock)
            check(monitoring.monitorReport == nil && !monitoring.reporting && requests.count == 3 &&
                  monitoring.monitorNarrative?.contains(recentReply.title) == true,
                  "a scope change within the 5-minute cooldown updates narrative without calling external AI")

            // After 5-minute cooldown elapses, auto-report triggers for the changed status
            let afterCooldown = retryAt.addingTimeInterval(Desk.autoReportInterval + 1)
            currentClock = afterCooldown
            monitoring.updateMonitor(at:afterCooldown)
            try await waitFor { requests.count == 4 }
            response?.resume(returning:"最近の応答を確認し、続ける作業を整理できそうです。")
            try await waitFor { monitoring.monitorReport != nil }

            // Detail-only change on the same status does not trigger another auto-report even after 10 minutes
            var updatedReply = recentReply
            updatedReply.detail = "細かい追記だけが変わりました。"
            monitoring.snapshot.sessions = [updatedReply]
            currentClock = afterCooldown.addingTimeInterval(600)
            monitoring.updateMonitor(at:currentClock)
            check(!monitoring.reporting && requests.count == 4,
                  "detail changes without a status change do not trigger extra external AI calls")

            // Manual force refresh bypasses the cooldown immediately
            currentClock = afterCooldown.addingTimeInterval(10)
            monitoring.updateMonitor(force:true,at:currentClock)
            try await waitFor { requests.count == 5 }
            response?.resume(returning:"手動確認の報告です。")
            try await waitFor { monitoring.monitorReport?.text == "手動確認の報告です。" }
            monitoring.stop()
        }
        try await automaticMonitorChecks()
        @MainActor func monitorConversationChecks() async throws {
            let chatDefaultsName = defaultsName + ".monitorConversation"
            let chatDefaults = UserDefaults(suiteName:chatDefaultsName)!
            defer { chatDefaults.removePersistentDomain(forName:chatDefaultsName) }
            var turns: [(context:MonitorContext,question:String,history:[MonitorMessage])] = []
            var answer: CheckedContinuation<String,any Error>?
            let monitoring = Desk(scanner:reader,stateDefaults:chatDefaults,modelAvailability:{ .available },
                                  generateReport:{ _ in "基準クロックの指定を待っています。" },
                                  generateAnswer:{ context, question, history in
                                      turns.append((context,question,history))
                                      return try await withCheckedThrowingContinuation { answer = $0 }
                                  })
            monitoring.useModel = true
            monitoring.snapshot.sessions = [approval]
            monitoring.updateMonitor()
            try await waitFor { monitoring.monitorMessages.last?.role == .report }
            check(monitoring.askMonitor("  何を確認すればいい？  ") && !monitoring.askMonitor("重複送信"),
                  "monitor accepts a question and blocks another during generation")
            check(monitoring.monitorMessages.map(\.role) == [.report,.question,.answer] &&
                  monitoring.monitorMessages.last?.author == "スマート監視 · 即時" && monitoring.answering,
                  "monitor shows the software answer at once while the AI answer is generated")
            try await waitFor { turns.count == 1 }
            check(turns[0].question == "何を確認すればいい？" && turns[0].history.map(\.role) == [.report] &&
                  turns[0].context.targets.map(\.id) == [approval.id],
                  "monitor answers from the latest session snapshot and the report in the thread")
            answer?.resume(returning:"クロック条件を確認してください。")
            try await waitFor { !monitoring.answering }
            check(monitoring.monitorMessages.map(\.role) == [.report,.question,.answer,.answer] &&
                  monitoring.monitorMessages.last?.author == "スマート監視 · \(monitoring.monitorService.label)",
                  "monitor keeps reports, questions, instant and AI replies in chronological order")
            let originalThread = monitoring.selectedMonitorThread.id
            monitoring.updateMonitor(force:true)
            try await waitFor { monitoring.monitorThreads.count == 2 }
            let newThread = monitoring.monitorThreads[1].id
            check(monitoring.selectedMonitorThread.id == originalThread &&
                  monitoring.monitorMessages.last?.role == .answer,
                  "new reports do not interrupt the open reply thread")
            monitoring.selectMonitorThread(newThread)
            check(monitoring.monitorMessages.map(\.role) == [.report],
                  "a new report has a separate reply thread")
            monitoring.selectMonitorThread(originalThread)
            check(monitoring.askMonitor("どの条件？"),"monitor accepts a follow-up")
            try await waitFor { turns.count == 2 }
            check(turns[1].history.map(\.role) == [.report,.question,.answer],
                  "monitor includes the previous exchange when answering a follow-up")
            monitoring.privateView = true
            answer?.resume(returning:"以前のプレビューに由来する回答")
            try await waitFor { monitoring.monitorMessages.last?.role == .report }
            check(monitoring.monitorMessages.map(\.role) == [.report] && !monitoring.answering &&
                  monitoring.monitorThreads.count == 1,
                  "privacy changes clear the conversation and discard an in-flight answer")
            check(monitoring.askMonitor("今の状況は？"),"monitor still accepts questions in private view")
            try await waitFor { turns.count == 3 }
            check(turns[2].context.targets.allSatisfy { $0.request.isEmpty && $0.detail.isEmpty },
                  "monitor questions in private view omit session excerpts")
            answer?.resume(throwing:CancellationError())
            try await waitFor { monitoring.monitorMessages.last?.role == .failure }
            check(monitoring.canAskMonitor,"an answer failure leaves the thread ready to try again")
            let shortcutTurns = turns.count
            check(monitoring.askMonitor(MonitorContext.nextQuestion) &&
                  monitoring.monitorMessages.last?.text.contains(approval.title) == true,
                  "suggested questions get the instant list first")
            try await waitFor { turns.count == shortcutTurns + 1 }
            answer?.resume(returning:"承認を先に済ませると後続が進みます。")
            try await waitFor { !monitoring.answering }
            check(monitoring.monitorMessages.suffix(2).map(\.role) == [.answer,.answer],
                  "suggested questions also get an AI follow-up when AI is available")
            monitoring.useModel = false
            let turnsBeforeSoftware = turns.count
            check(monitoring.askMonitor("待ち事項は？") && turns.count == turnsBeforeSoftware &&
                  monitoring.monitorMessages.last?.role == .answer &&
                  monitoring.monitorMessages.last?.text.contains(approval.title) == true,
                  "monitor answers immediately via software logic without calling an LLM when AI is off")
            check(monitoring.monitorMessages.last?.author == "スマート監視",
                  "software-only answers are not labeled as instant replies")
            monitoring.stop()
        }
        try await monitorConversationChecks()
        @MainActor func monitorAlertChecks() async throws {
            // バナーと同じ通知を、スマート監視の会話にも流す
            let noticeDefaultsName = defaultsName + ".monitorNotices"
            let noticeDefaults = UserDefaults(suiteName:noticeDefaultsName)!
            defer { noticeDefaults.removePersistentDomain(forName:noticeDefaultsName) }
            let t0 = Date(timeIntervalSince1970:1_797_300_000)
            var clockNow = t0
            let notices = Desk(scanner:reader,ssh:lab,stateDefaults:noticeDefaults,modelAvailability:{ .available },
                               generateReport:{ _ in "通知テストの報告" },clock:{ clockNow })
            notices.useModel = false
            var bannerCount = 0
            notices.sessionAlertsChanged = { bannerCount += $0.count }
            let runA = Session(channel:.codex,key:"na",title:"通知テストA",detail:"実行中",updated:t0,status:.working)
            let runB = Session(channel:.codex,key:"nb",title:"通知テストB",detail:"実行中",updated:t0,status:.working)
            notices.snapshot.sessions = [runA,runB]
            notices.updateMonitor(at:t0)
            var finishedA = runA
            finishedA.status = .unread
            finishedA.completionAt = t0.addingTimeInterval(60)
            finishedA.updated = t0.addingTimeInterval(60)
            var finishedB = runB
            finishedB.status = .unread
            finishedB.completionAt = t0.addingTimeInterval(60)
            finishedB.updated = t0.addingTimeInterval(60)
            clockNow = t0.addingTimeInterval(60)
            notices.snapshot.sessions = [finishedA,finishedB]
            notices.updateMonitor(at:clockNow)
            let allClear = notices.monitorMessages.filter { $0.role == .notice }
            check(allClear.count == 1 && allClear[0].text.contains("すべて完了") && allClear[0].author == "通知",
                  "an all-clear trigger also appears in the monitor conversation")
            check(!notices.selectedMonitorThread.hasQuestion && notices.selectedMonitorThread.report == nil,
                  "notice-only threads stay the current overview")
            let remoteKey = "7d3f9a10-2b4c-4e5f-8a6b-1c2d3e4f5a60"
            func remote(_ revision: Character, status: StateTag, at time: Date) throws -> RemoteSnapshot {
                var row: [String:Any] = ["kind":"codex","key":remoteKey,"title":"通知テストR","detail":"",
                                         "request":"","folder":"","status":status.rawValue,
                                         "updated":time.timeIntervalSince1970]
                if status == .replied { row["completionAt"] = time.timeIntervalSince1970 }
                let data = try JSONSerialization.data(withJSONObject:["version":1,"unchanged":false,"issues":[],
                    "revision":String(repeating:revision,count:64),"sessions":[row]])
                return try JSONDecoder().decode(RemoteSnapshot.self,from:data)
            }
            notices.applyRemote(try remote("a",status:.working,at:t0),observedAt:t0)
            notices.applyRemote(try remote("b",status:.replied,at:t0.addingTimeInterval(60)),
                                observedAt:t0.addingTimeInterval(60))
            let finishedNotice = notices.monitorMessages.last
            check(bannerCount == 1 && finishedNotice?.role == .notice && finishedNotice?.item?.key == remoteKey &&
                  finishedNotice?.text.contains("通知テストR") == true,
                  "a session completion banner is mirrored into the conversation with its session")
            notices.askMonitor("作業は終わりましたか？")
            notices.startMonitorThread()
            check(notices.monitorNotices.count == 2 && notices.monitorNotices.last?.item?.key == remoteKey,
                  "opening a different conversation keeps the monitor notification history")
            notices.privateView = true
            check(notices.monitorNotices.isEmpty,"privacy changes discard previously displayed notifications")
            notices.applyRemote(try remote("c",status:.working,at:t0.addingTimeInterval(120)),
                                observedAt:t0.addingTimeInterval(120))
            notices.applyRemote(try remote("d",status:.replied,at:t0.addingTimeInterval(180)),
                                observedAt:t0.addingTimeInterval(180))
            check(bannerCount == 2 && notices.monitorMessages.last?.role == .notice &&
                  notices.monitorMessages.last?.text.contains("通知テストR") == false &&
                  notices.monitorNotices.last?.text.contains("通知テストR") == false,
                  "notices hide session names in private view")
            notices.stop()
        }
        try await monitorAlertChecks()
        @MainActor func hookEventChecks() async throws {
            // フックの受け口: 必要な項目だけを抜き、本文は伏せて短くする
            let hookRoot = root.appendingPathComponent("hooks-home")
            let claudeID = UUID().uuidString.lowercased()
            let notice = #"{"session_id":"\#(claudeID)","transcript_path":"/Users/x/.claude/projects/demo/\#(claudeID).jsonl","cwd":"/tmp/demo","hook_event_name":"Notification","message":"Claude needs your permission token=abc123secret \#(String(repeating:"x",count:400))","notification_type":"permission_prompt","prompt":"秘密の依頼"}"#
            let parsed = HookEvents.parse(arguments:["claude"],input:Data(notice.utf8))
            check(parsed?.source == "claude" && parsed?.event == "Notification" && parsed?.session == claudeID &&
                  parsed?.kind == "permission_prompt" && parsed?.cwd == "/tmp/demo" &&
                  parsed?.message?.contains("abc123secret") == false && (parsed?.message?.count ?? 0) <= HookEvents.textLimit + 1,
                  "hook receiver keeps only the needed fields and redacts the message")
            let encoded = parsed.flatMap { try? JSONEncoder().encode($0) }.map { String(decoding:$0,as:UTF8.self) } ?? ""
            check(!encoded.contains("秘密の依頼"),"hook receiver does not store the prompt")
            let threadID = UUID().uuidString.lowercased()
            let notify = HookEvents.parse(arguments:["codex-notify",#"{"type":"agent-turn-complete","thread-id":"\#(threadID)","turn-id":"t1","cwd":"/tmp","input-messages":["x"],"last-assistant-message":"完了しました"}"#],input:Data())
            check(notify?.source == "codex" && notify?.event == "agent-turn-complete" && notify?.session == threadID &&
                  notify?.message == "完了しました","Codex notify payload from the last argument")
            let imported = HookEvents.parse(arguments:["claude"],input:Data(#"{"session_id":"\#(threadID)","transcript_path":"/Users/x/.codex/sessions/2026/12/14/rollout-2026-12-14T01-02-03-\#(threadID).jsonl","hook_event_name":"Stop","turn_id":"t"}"#.utf8))
            check(imported?.source == "codex","the transcript location decides the source when Codex runs an imported Claude hook")
            check(HookEvents.parse(arguments:["claude"],input:Data("not json".utf8)) == nil &&
                  HookEvents.parse(arguments:["claude"],input:Data(#"{"hook_event_name":"Stop"}"#.utf8)) == nil,
                  "hook receiver ignores input without a session")
            check(HookEvents.fileName(for:Date(timeIntervalSince1970:0)) == "events-1970-01-01.jsonl","one UTC file per day")

            // 追記・増分の読み込み・7日での掃除
            let current = Date()
            let directory = HookEvents.directory(home:hookRoot)
            func event(_ name: String, _ session: String, at: Date, source: String = "claude", kind: String? = nil,
                       message: String? = nil, tool: String? = nil) -> HookEvent {
                HookEvent(source:source,event:name,session:session,at:at.timeIntervalSince1970,message:message,tool:tool,kind:kind)
            }
            let old = directory.appendingPathComponent(HookEvents.fileName(for:current.addingTimeInterval(-8 * 86400)))
            let recent = directory.appendingPathComponent(HookEvents.fileName(for:current.addingTimeInterval(-6 * 86400)))
            let unrelated = directory.appendingPathComponent("notes.txt")
            check(HookEvents.append(event("SessionStart",claudeID,at:current),to:directory),"append a hook event")
            for file in [old,recent,unrelated] { try Data().write(to:file) }
            var log = HookLog(home:hookRoot)
            log.read(now:current)
            let fm = FileManager.default
            check(!fm.fileExists(atPath:old.path) && fm.fileExists(atPath:recent.path) && fm.fileExists(atPath:unrelated.path),
                  "hook event files older than 7 days are removed")
            check(log.latest.isEmpty,"session start does not change the state")
            let today = directory.appendingPathComponent(HookEvents.fileName(for:current))
            let partial = try FileHandle(forWritingTo:today)
            try partial.seekToEnd()
            try partial.write(contentsOf:Data(#"{"source":"claude","event":"Stop""#.utf8))
            try partial.close()
            log.read(now:current)
            check(log.latest.isEmpty,"a line still being written is read later")

            // Claude CLI の推定（ツール実行中）にフックの承認待ちと完了を重ねる
            let transcript = hookRoot.appendingPathComponent(".claude/projects/demo/\(claudeID).jsonl")
            try fm.createDirectory(at:transcript.deletingLastPathComponent(),withIntermediateDirectories:true)
            try Data("""
            {"type":"user","cwd":"/tmp/demo","timestamp":"2026-12-14T00:00:00Z","message":{"content":"テストを直す"}}
            {"type":"assistant","message":{"stop_reason":"tool_use","content":[{"type":"text","text":"実行します"}]}}
            """.utf8).write(to:transcript)
            try fm.setAttributes([.modificationDate:current.addingTimeInterval(-60)],ofItemAtPath:transcript.path)
            let hookScanner = Scanner(home:hookRoot)
            var hookAlerts = SessionAlerts()
            let before = await hookScanner.scan(now:current).sessions.first { $0.key == claudeID }
            check(before?.status == .working && before?.hookAt == nil,"without hook events the transcript inference stays")
            let hookDefaultsName = defaultsName + ".hookNotices"
            let hookDefaults = UserDefaults(suiteName:hookDefaultsName)!
            defer { hookDefaults.removePersistentDomain(forName:hookDefaultsName) }
            let hookDesk = Desk(scanner:hookScanner,stateDefaults:hookDefaults)
            hookDesk.useModel = false
            await hookDesk.refresh(manual:false)
            _ = hookAlerts.observe(before.map { [$0] } ?? [],remote:false,available:[.claude],at:current)
            HookEvents.append(event("Notification",claudeID,at:current.addingTimeInterval(-10),kind:"permission_prompt",
                                    message:"Claude needs your permission to use Bash"),to:directory)
            let waiting = await hookScanner.scan(now:current).sessions.first { $0.key == claudeID }
            check(waiting?.status == .waiting && waiting?.awaitingApproval == true && waiting?.hookAt != nil &&
                  waiting?.detail == "Claude needs your permission to use Bash" &&
                  waiting?.waitingSince == current.addingTimeInterval(-10).timeIntervalSince1970,
                  "a Notification hook shows the question as an approval wait")
            let raised = hookAlerts.observe(waiting.map { [$0] } ?? [],remote:false,available:[.claude],at:current)
            check(raised.map(\.kind) == [.waiting],"a hook wait goes through the usual waiting notification")
            HookEvents.append(event("Notification",claudeID,at:current.addingTimeInterval(-9),kind:"idle_prompt",
                                    message:"Claude is waiting for your input"),to:directory)
            let idle = await hookScanner.scan(now:current).sessions.first { $0.key == claudeID }
            check(idle?.status == .waiting,"an idle reminder does not replace the approval wait")
            HookEvents.append(event("Stop",claudeID,at:current.addingTimeInterval(-5),message:"直しました"),to:directory)
            HookEvents.append(event("SessionEnd",claudeID,at:current.addingTimeInterval(-4)),to:directory)
            let done = await hookScanner.scan(now:current).sessions.first { $0.key == claudeID }
            check(done?.status == .replied && abs((done?.completionAt ?? .distantPast).timeIntervalSince(current) + 5) < 0.01 &&
                  done?.detail == "直しました" && done?.waitingSince == nil && done?.awaitingApproval == false,
                  "a Stop hook marks the turn complete even when SessionEnd arrives before a scan")
            await hookDesk.refresh(manual:false)
            check(hookDesk.monitorMessages.contains { $0.role == .notice && $0.item?.key == claudeID &&
                  $0.text.contains("直しました") },
                  "a hook completion reaches the monitor conversation through the regular session alert")
            try fm.setAttributes([.modificationDate:current],ofItemAtPath:transcript.path)
            let newer = await hookScanner.scan(now:current).sessions.first { $0.key == claudeID }
            check(newer?.status == .working && newer?.hookAt == nil,"a newer transcript update wins over an older hook event")

            // Codex・Claude Desktop・SSH の照合と有効期限
            let codex = Session(channel:.codex,key:threadID,title:"codex",detail:"",updated:current.addingTimeInterval(-100),status:.history)
            let desktop = Session(channel:.code,key:"local_" + UUID().uuidString.lowercased(),title:"desktop",detail:"",
                                  updated:current.addingTimeInterval(-100),status:.history,cliSessionID:claudeID)
            var remoteRow = Session(channel:.cli,key:claudeID,title:"remote",detail:"",updated:current.addingTimeInterval(-100),status:.history)
            remoteRow.remote = true
            var overlay = HookLog(home:root.appendingPathComponent("hooks-empty"))
            overlay.ingest(event("UserPromptSubmit",threadID,at:current.addingTimeInterval(-20),source:"codex"))
            overlay.ingest(event("PermissionRequest",claudeID,at:current.addingTimeInterval(-20),tool:"Bash"))
            let applied = overlay.apply(to:[codex,desktop,remoteRow],now:current)
            check(applied[0].status == .working && applied[1].status == .waiting && applied[1].detail == "Bash の実行許可を待っています" &&
                  applied[2] == remoteRow,"hook events match Codex threads and Claude Desktop sessions, not SSH rows")
            check(overlay.apply(to:[codex],now:current.addingTimeInterval(1900))[0].status == .history,
                  "a stale running hook falls back to the inference")
            overlay.ingest(event("agent-turn-complete",threadID,at:current.addingTimeInterval(-10),source:"codex"))
            overlay.ingest(event("SessionEnd",claudeID,at:current.addingTimeInterval(-10),kind:"prompt_input_exit"))
            let finished = overlay.apply(to:[codex,desktop],now:current)
            check(finished[0].status == .replied && finished[1].status == .history,"turn completion and session end from hooks")
        }
        try await hookEventChecks()
        do {
            let hookHome = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            let claudeDir = hookHome.appendingPathComponent(".claude")
            let settings = claudeDir.appendingPathComponent("settings.json")
            let target = hookHome.appendingPathComponent("linked-settings.json")
            try FileManager.default.createDirectory(at:claudeDir,withIntermediateDirectories:true)
            defer { try? FileManager.default.removeItem(at:hookHome) }
            let original = Data(#"{"otherSetting":true,"hooks":{"Stop":[{"hooks":[{"type":"command","command":"echo sessiondesk-hook"}]}]}}"#.utf8)
            try original.write(to:target)
            try FileManager.default.createSymbolicLink(atPath:settings.path,withDestinationPath:"../linked-settings.json")
            let helperPath = "/A Folder/Session's Desk.app/Contents/MacOS/sessiondesk-hook"
            let installer = HookInstaller(home:hookHome,receiver:helperPath)
            let changes = try installer.plan(install:true)
            let backups = try installer.apply(changes)
            let backup = try Data(contentsOf:backups[0])
            let link = try FileManager.default.destinationOfSymbolicLink(atPath:settings.path)
            check(backups.count == 1 && backup == original && link == "../linked-settings.json",
                  "hook setup backs up original data and preserves a relative settings symlink")
            let setupAgain = try installer.plan(install:true)
            check(installer.statusLabel() == "Claude 7/7・Codex 6/6" && setupAgain.isEmpty,
                  "hook setup recognizes installed entries and does not duplicate them")
            let moved = HookInstaller(home:hookHome,receiver:"/New Location/Session Desk.app/Contents/MacOS/sessiondesk-hook")
            let movedPlan = try moved.plan(install:true)
            _ = try moved.apply(movedPlan)
            check(moved.statusLabel() == "Claude 7/7・Codex 6/6" && installer.statusLabel() == "Claude 0/7・Codex 0/6",
                  "moving the app updates managed hook paths")
            let uninstall = try moved.plan(install:false)
            _ = try moved.apply(uninstall)
            let restored = try JSONSerialization.jsonObject(with:Data(contentsOf:target)) as! NSDictionary
            let expected = try JSONSerialization.jsonObject(with:original) as! NSDictionary
            check(restored == expected && moved.statusLabel() == "Claude 0/7・Codex 0/6",
                  "uninstall preserves settings and unrelated hooks that mention the helper name")
            do {
                let stale = try moved.plan(install:true)
                try Data(#"{"externalEdit":true}"#.utf8).write(to:target)
                _ = try moved.apply(stale)
                check(false,"hook setup refuses a stale plan")
            } catch HookInstaller.Failure.changed {
                check(true,"hook setup refuses a stale plan")
            }
        }
        do {
            // ソフトウェア監視のトリガー（完了・全完了・10分停滞・5分待ち再通知・中断）を検証
            var activity = MonitorActivity()
            let t0 = Date(timeIntervalSince1970:1_797_200_000)
            let work = Session(channel:.codex,key:"tr1",title:"長時間ビルド",detail:"ビルド中",updated:t0,status:.working)
            let wait = Session(channel:.code,key:"tr2",title:"承認テスト",detail:"実行許可を待機",updated:t0,status:.waiting,waitingSince:t0.timeIntervalSince1970,awaitingApproval:true)
            let initialNotify = activity.evaluate([work,wait],privateView:false,at:t0)
            check(initialNotify.isEmpty,"initial monitor baseline does not spam notifications")

            let at5m = activity.evaluate([work,wait],privateView:false,at:t0.addingTimeInterval(310))
            check(at5m.contains { $0.kind == .waitingReminder && $0.item?.id == wait.id },
                  "waiting reminder trigger fires once after 5 minutes")
            let at6m = activity.evaluate([work,wait],privateView:false,at:t0.addingTimeInterval(360))
            check(!at6m.contains { $0.kind == .waitingReminder },
                  "waiting reminder does not repeat for the same wait")

            let at11m = activity.evaluate([work,wait],privateView:false,at:t0.addingTimeInterval(660))
            check(at11m.contains { $0.kind == .stalled && $0.item?.id == work.id },
                  "stalled trigger fires when a working session has no updates for 10+ minutes")

            var doneWork = work
            doneWork.status = .unread
            doneWork.completionAt = t0.addingTimeInterval(700)
            doneWork.updated = t0.addingTimeInterval(700)
            let singleFinished = activity.evaluate([doneWork],privateView:false,at:t0.addingTimeInterval(700))
            check(!singleFinished.contains { $0.kind == .allClear } &&
                  activity.triggers.contains { $0.kind == .allClear } &&
                  activity.triggers.contains { $0.kind == .completed && $0.item?.id == work.id },
                  "single working task completion records all-clear in UI without double-notifying")

            for status in [StateTag.waiting,.interrupted] {
                var stopped = MonitorActivity()
                stopped.evaluate([work],privateView:false,at:t0)
                var transitioned = work
                transitioned.status = status
                stopped.evaluate([transitioned],privateView:false,at:t0.addingTimeInterval(60))
                check(!stopped.triggers.contains { $0.kind == .allClear },
                      "a working session that requires attention is not counted as complete")
            }

            // 複数タスク並列稼働 → 1件完了（残り1件表示）→ 全完了トリガー通知
            var parallel = MonitorActivity()
            let workA = Session(channel:.codex,key:"pa",title:"作業A",detail:"実行中",updated:t0,status:.working)
            let workB = Session(channel:.codex,key:"pb",title:"作業B",detail:"実行中",updated:t0,status:.working)
            _ = parallel.evaluate([workA,workB],privateView:false,at:t0)
            var doneA = workA
            doneA.status = .unread
            doneA.completionAt = t0.addingTimeInterval(60)
            doneA.updated = t0.addingTimeInterval(60)
            var doneB = workB
            doneB.status = .unread
            doneB.completionAt = t0.addingTimeInterval(60)
            doneB.updated = t0.addingTimeInterval(60)
            let batchFinished = parallel.evaluate([doneA,doneB],privateView:false,at:t0.addingTimeInterval(60))
            check(batchFinished.contains { $0.kind == .allClear && $0.shouldNotify },
                  "completing multiple parallel working sessions notifies all-clear")

            var alerts = SessionAlerts()
            _ = alerts.observe([workA,workB],remote:false,available:[.codex],at:t0)
            let firstDone = alerts.observe([doneA,workB],remote:false,available:[.codex],at:t0.addingTimeInterval(60))
            check(firstDone.first?.finishedWork == true && firstDone.first?.remainingWorking == 1 &&
                  firstDone.first?.notificationTitle == "作業が完了しました（残り 1 件実行中）",
                  "partial completion notification reports how many tasks remain running")
            let secondDone = alerts.observe([doneA,doneB],remote:false,available:[.codex],at:t0.addingTimeInterval(120))
            check(secondDone.first?.finishedWork == true && secondDone.first?.remainingWorking == 0 &&
                  secondDone.first?.notificationTitle == "作業が完了しました",
                  "final completion notification uses clean work-completed title")
        }
        do {
            let feed = Desk(scanner:reader,stateDefaults:stateDefaults,modelAvailability:{ .available },
                            generateReport:{ _ in "状況のまとめ" })
            feed.useModel = true
            feed.snapshot.sessions = [approval]
            feed.updateMonitor()
            try await waitFor { feed.latestMonitorReportID != nil }
            let first = feed.selectedMonitorThread.id
            feed.updateMonitor(force:true)
            try await waitFor { feed.monitorThreads.count == 2 }
            check(feed.selectedMonitorThread.id != first && feed.selectedMonitorThread.id == feed.latestMonitorReportID,
                  "monitor follows new reports until a conversation is selected")
            feed.selectMonitorThread(first)
            feed.updateMonitor(force:true)
            try await waitFor { feed.monitorThreads.count == 3 }
            check(feed.selectedMonitorThread.id == first && feed.latestMonitorReportID != first,
                  "reading an earlier report is not interrupted")
            feed.selectMonitorThread(feed.latestMonitorReportID!)
            feed.snapshot.sessions.removeAll()
            feed.updateMonitor()
            check(feed.latestMonitorReportID == nil && feed.monitorMessages.isEmpty,
                  "idle view does not keep showing an obsolete report")
            feed.stop()
        }
        let desk = Desk(scanner:reader,stateDefaults:stateDefaults,launchSession:{ _, session in
            if session?.folder == "/missing" { throw OpenError.directory }
            return session?.folder != "/invisible"
        },clock:{ now })
        if timed {
            desk.start()
            try await Task.sleep(for:.seconds(1))
            check(desk.updated != nil && desk.snapshot.sessions.count == 5,"initial app load")
            try Data("News, Working".utf8).write(to:sidebarLabels)
        }
        try exec(log,"UPDATE thread_turns SET status='completed' WHERE turn_id='b';")
        let completedDesktop = """
        {"sessionId":"\(local)","cliSessionId":"\(other)","priorRemoteCliSessionIds":["\(priorID)"],"title":"スライドを整理",
        "lastActivityAt":1797130000000,"latestUserFrameAt":1797129999000,
        "lastTurnEdgeAt":1797130000000,"completedTurns":1}
        """
        try Data(completedDesktop.utf8).write(to:cc)
        await desk.refresh(manual:false)
        let completed = desk.snapshot.sessions.filter { [.codex,.code,.cli].contains($0.channel) }
        check(completed.count == 3 && completed.allSatisfy {
            $0.status == .unread && Filter.attention.includes($0,pins:[],now:now) && Filter.agents.includes($0,pins:[],now:now)
        },
              "completed Codex and Claude Code turns appear as unread")
        let board = desk.boardSections(at:now)
        check(Set(completed.map(\.id)).isSubset(of:Set(board[.attention,default:[]].map(\.id))) &&
              !board[.working,default:[]].contains { item in completed.contains { $0.id == item.id } },
              "completed turns move from running to the main board's review section")
        let completedCodex = completed.first { $0.channel == .codex }!
        let deadline = completedCodex.completionAt!.addingTimeInterval(86400)
        check(desk.unreadHours == 24 && desk.boardSections(at:deadline.addingTimeInterval(-1))[.attention,default:[]].contains(completedCodex) &&
              !desk.boardSections(at:deadline)[.attention,default:[]].contains(completedCodex) &&
              !desk.matches(completedCodex,filter:.attention,at:deadline.addingTimeInterval(1)) &&
              desk.matches(completedCodex,filter:.all),"unread completions expire from both lists after 24 hours and keep history")
        desk.setUnreadHours(48)
        check(desk.boardSections(at:deadline.addingTimeInterval(1))[.attention,default:[]].contains(completedCodex) &&
              desk.matches(completedCodex,filter:.attention,at:deadline.addingTimeInterval(1)),
              "the configured duration applies to both unread lists")
        desk.combine(at:deadline.addingTimeInterval(86401))
        check(desk.snapshot.sessions.first { $0.id == completedCodex.id }?.status == .replied,
              "an expired completion loses the unread marker but stays in history")
        desk.combine()
        var unavailable = completedCodex
        unavailable.folder = "/missing"
        do {
            try await desk.launch(unavailable.app,session:unavailable)
            preconditionFailure("expected launch to fail")
        } catch OpenError.directory {
            check(desk.boardSections(at:now)[.attention,default:[]].contains(completedCodex),
                  "failed launch keeps the response unread")
        }
        unavailable.folder = "/invisible"
        try await desk.launch(unavailable.app,session:unavailable)
        check(desk.snapshot.sessions.contains(completedCodex) && stateDefaults.dictionary(forKey:"openedResults")?[completedCodex.resultKey] == nil,
              "accepted launch without a visible conversation stays unread")
        check(!ResultVisibility.matches(completedCodex,title:completedCodex.title,document:nil,unique:false), "ambiguous title stays unread")
        check(!ResultVisibility.matches(completedCodex,title:completedCodex.title,document:"codex://threads/\(UUID())",unique:true), "wrong thread stays unread")
        check(ResultVisibility.matches(completedCodex,title:nil,document:"codex://threads/\(completedCodex.key)",unique:false),
              "visible document identifies the target without a window title")
        check(!ResultVisibility.matches(completedCodex,title:"Other",document:nil,unique:true,receiptCleared:true),
              "a receipt cannot override another conversation title")
        let gravityDesktop = Session(channel:.gravity,key:UUID().uuidString.lowercased(),
                                     title:"Antigravity in Session Desk",detail:"",updated:now,status:.unread)
        check(ResultVisibility.matches(gravityDesktop,title:"Antigravity in Session De...",document:"",unique:true),
              "truncated Antigravity Desktop window title matches its unique conversation")
        check(!ResultVisibility.matches(gravityDesktop,title:"Antigravity in Session De...",document:"",unique:false),
              "truncated title stays unread when ambiguous")
        check(!ResultVisibility.matches(gravityDesktop,title:"Anti...",document:"",unique:true),
              "very short truncated title does not falsely match")
        var previousEvent = completedCodex
        previousEvent.status = .working
        previousEvent.completionAt = nil
        try await desk.launch(previousEvent.app,session:previousEvent)
        let opened = desk.snapshot.sessions.first { $0.id == completedCodex.id }!
        check(desk.boardSections(at:now)[.attention,default:[]].contains { $0.id == opened.id } &&
              desk.monitorOverview(at:now).results.contains(opened) &&
              opened.status == .replied && !desk.matches(opened,filter:.attention) && desk.matches(opened,filter:.all),
              "opening clears the unread marker and keeps the result in the board and monitor")
        let reopened = Desk(scanner:reader,stateDefaults:stateDefaults,clock:{ now })
        await reopened.refresh(manual:false)
        check(reopened.boardSections(at:now)[.attention,default:[]].contains(opened) &&
              AgentSection(opened,at:deadline) == nil,"read results persist and expire at the deadline")
        let completedCLI = completed.first { $0.channel == .cli }!
        try await desk.launch(completedCLI.app,session:completedCLI)
        check(desk.boardSections(at:now)[.attention,default:[]].contains { $0.id == completedCLI.id && $0.status == .replied },
              "opening a terminal session clears its unread marker and keeps the result")
        for item in desk.monitorOverview(at:now).results where completed.contains(where:{ $0.id == item.id }) {
            desk.acknowledge(item)
        }
        check(!desk.boardSections(at:now)[.attention,default:[]].contains { item in completed.contains { $0.id == item.id } },
              "acknowledging a result removes it from the main board immediately")
        check(!desk.monitorOverview(at:now).results.contains { item in completed.contains { $0.id == item.id } },
              "archiving a result from the monitor removes it from the monitor immediately")
        let restarted = Desk(scanner:reader,stateDefaults:stateDefaults,clock:{ now })
        await restarted.refresh(manual:false)
        check(restarted.unreadHours == 48 && restarted.snapshot.sessions.filter { [.codex,.code,.cli].contains($0.channel) }
            .allSatisfy { $0.status == .replied } &&
              !restarted.boardSections(at:now)[.attention,default:[]].contains { $0.id == completedCodex.id },
              "the configured duration and explicit acknowledgements survive app restart")
        try exec(state,"""
        CREATE TABLE thread_read_receipts(thread_id TEXT PRIMARY KEY, first_unread_turn TEXT, last_published_turn TEXT);
        INSERT INTO thread_read_receipts VALUES ('\(id)',NULL,'b');
        """)
        let nativeRead = await reader.scan(now:now).sessions.first { $0.channel == .codex }
        check(nativeRead?.status == .replied && nativeRead?.completionAt == now,
              "Codex native read receipts leave the completion timestamp available to Session Desk")
        try exec(log,"""
        ALTER TABLE thread_turns ADD COLUMN completed_at INTEGER;
        INSERT INTO thread_turns VALUES ('\(id)','c',5,'completed',1797130002);
        """)
        await restarted.refresh(manual:false)
        check(restarted.monitorOverview(at:now.addingTimeInterval(2)).results
            .contains { $0.id == completedCodex.id && $0.status == .unread },
              "a new Codex completion becomes unread with an unchanged thread timestamp and stale receipt")
        try exec(state,"UPDATE thread_read_receipts SET first_unread_turn='c',last_published_turn='c';")
        let nativeUnread = await reader.scan(now:now).sessions.first { $0.channel == .codex }
        let receiptTarget = ResultVisibility.receiptTarget(nativeUnread!,home:root)
        check(ResultVisibility.unreadReceipt(receiptTarget) == true,"read the target thread receipt")
        check(nativeUnread?.status == .unread,"display a Codex native unread completion")
        try exec(state,"UPDATE thread_read_receipts SET first_unread_turn=NULL;")
        check(ResultVisibility.unreadReceipt(receiptTarget) == false,"observe the cleared thread receipt")
        await restarted.refresh(manual:false)
        check(restarted.snapshot.sessions.contains { $0.id == completedCodex.id && $0.status == .unread },
              "reading a new response in Codex leaves it unread in Session Desk")
        if !timed {
            let grok = restarted.snapshot.sessions.first { $0.channel == .grok }!
            check(grok.status == .unread,"observe the source's unread Grok result")
            let readRoster = String(decoding:originalRoster,as:UTF8.self).replacingOccurrences(of:"\"hasUnread\":true",with:"\"hasUnread\":false")
            try Data(readRoster.utf8).write(to:roster)
            let grokRestarted = Desk(scanner:reader,stateDefaults:stateDefaults,clock:{ now })
            await grokRestarted.refresh(manual:false)
            check(grokRestarted.snapshot.sessions.contains { $0.id == grok.id && $0.status == .unread },
                  "a Grok result remains unread after opening it and restarting Session Desk")
            grokRestarted.acknowledge(grok)
            check(grokRestarted.snapshot.sessions.contains { $0.id == grok.id && $0.status == .history },
                  "explicit acknowledgement clears the remembered Grok badge")
            try originalRoster.write(to:roster)
        }
        try Data("{\"sessionId\":\"\(local)\",\"cliSessionId\":\"\(other)\",\"priorRemoteCliSessionIds\":[\"\(priorID)\"],\"isArchived\":true}".utf8).write(to:cc)
        try FileManager.default.setAttributes([.modificationDate:Date().addingTimeInterval(10)],ofItemAtPath:cc.path)
        let next = await reader.scan(now:now)
        check(next.sessions.first { $0.channel == .codex }?.status == .replied &&
              next.sessions.count == 4 && next.sessions.allSatisfy { $0.channel != .code },"refresh reflects state changes and archives")
        do {
            _ = try Database(state).rows("DELETE FROM threads")
            fatalError("unexpected write")
        } catch { check(true,"read-only database") }
        if timed {
            let stamp = desk.updated
            try await Task.sleep(for:.seconds(16))
            check(desk.updated != stamp && desk.snapshot.sessions.count == 4 &&
                  desk.snapshot.sessions.contains { $0.channel == .codex && $0.status == .unread } &&
                  desk.snapshot.sessions.contains { $0.channel == .grok && $0.status == .working },
                  "15 second polling updates displayed sessions and Grok Bot activity")
            desk.stop()
        }
        try Data("malformed".utf8).write(to:roster)
        let partial = await reader.scan(now:now)
        check(partial.issues[.grok] != nil && partial.sessions.count == 3,"one corrupt provider does not break the others")
        try originalRoster.write(to:roster)
        var counterpart = codex
        counterpart.remote = true
        counterpart.ssh = lab
        check(counterpart.id != codex.id && counterpart.searchable.contains("lab-box"), "distinct machine keys and searchable host")
        let remoteCodexLink = Launcher.sessionURL(counterpart).flatMap {
            URLComponents(url:$0,resolvingAgainstBaseURL:false)
        }
        check(remoteCodexLink?.path == "/" + id && remoteCodexLink?.queryItems == [
            URLQueryItem(name:"hostId",value:"remote-ssh-discovered:lab-box")
        ], "SSH Codex opens the original thread through the Mac app's SSH host")
        check(Launcher.sessionURL(codex) == Channel.codex.url(id), "Mac Codex still opens its local thread")
        check(try Remote.openCommand(counterpart).hasSuffix("--open codex " + id),"remote opens pass a provider and ID only")
        let unsafe = Session(channel:.cli,key:id+";echo",title:"",detail:"",updated:now,status:.history,remote:true)
        do { _ = try Remote.openCommand(unsafe); fatalError("unsafe argument") }
        catch RemoteError.invalid { check(true,"reject non UUID remote arguments") }
        do {
            let syncState = UserDefaults(suiteName:defaultsName + ".sync")!
            defer { syncState.removePersistentDomain(forName:defaultsName + ".sync") }
            syncState.set(false,forKey:"ai")
            var revisions: [String?] = []
            var replies: [CheckedContinuation<RemoteSnapshot, any Error>] = []
            let sync = Desk(scanner:reader,ssh:lab,stateDefaults:syncState,clock:{ now },
                            fetchRemoteSnapshot:{ revision,_ in
                revisions.append(revision)
                return try await withCheckedThrowingContinuation { replies.append($0) }
            })
            func reply(_ revision: Character, status: StateTag, title: String = "Fixture") throws -> RemoteSnapshot {
                let items: [[String:Any]] = [(id,status),(other,.replied)].map { key, state in
                    var row: [String:Any] = ["kind":"codex","key":key,"title":title,"detail":"",
                                             "request":"","folder":"","status":state.rawValue,
                                             "updated":now.timeIntervalSince1970]
                    if state == .replied { row["completionAt"] = now.timeIntervalSince1970 }
                    return row
                }
                let data = try JSONSerialization.data(withJSONObject:["version":1,"unchanged":false,"issues":[],
                    "revision":String(repeating:revision,count:64),"sessions":items])
                return try JSONDecoder().decode(RemoteSnapshot.self,from:data)
            }
            let initial = try reply("a",status:.working)
            let current = try reply("b",status:.replied)
            sync.applyRemote(initial)
            sync.combine()
            let acknowledgedID = sync.snapshot.sessions.first { $0.remote && $0.key == other }!
            sync.acknowledge(acknowledgedID)
            sync.fetchRemote()
            for _ in 0..<100 where replies.count < 1 { try await Task.sleep(for:.milliseconds(10)) }
            check(revisions == [initial.revision],"normal sync uses the previous remote revision")
            let resetting = Task { await sync.resetSync() }
            for _ in 0..<100 where replies.count < 2 { try await Task.sleep(for:.milliseconds(10)) }
            check(revisions == [initial.revision,nil] && sync.syncOperation == .reset,"reset requests a full remote snapshot")
            replies[1].resume(returning:current)
            await resetting.value
            replies[0].resume(returning:initial)
            await Task.yield()
            check(sync.boardSections()[.attention,default:[]].contains { $0.remote && $0.key == id } &&
                  !sync.menuAgents.contains { $0.remote && $0.key == id } &&
                  sync.snapshot.sessions.first { $0.id == acknowledgedID.id }?.status == .replied &&
                  sync.syncOperation == nil && sync.syncFeedback?.message == "同期リセット完了",
                  "reset ignores an obsolete reply, preserves acknowledged results and shows completion")

            sync.fetchRemote()
            try await waitFor { replies.count == 3 }
            let manualRefresh = Task { await sync.refresh() }
            await Task.yield()
            replies[2].resume(returning:current)
            for _ in 0..<100 where replies.count < 4 { try await Task.sleep(for:.milliseconds(10)) }
            check(revisions.count == 4 && revisions.last == current.revision,
                  "manual refresh fetches again after an automatic request already in flight")
            let later = try reply("c",status:.working,title:"手動更新後")
            replies[3].resume(returning:later)
            await manualRefresh.value
            check(sync.snapshot.sessions.contains { $0.remote && $0.key == id && $0.title == "手動更新後" } &&
                  sync.syncFeedback?.message == "更新完了",
                  "manual refresh completes after applying the new remote response")

            let repeatedRefresh = Task { await sync.refresh() }
            try await waitFor { replies.count == 5 }
            check(sync.syncOperation == .refresh && sync.syncFeedback == nil,"manual refresh shows its in-progress state")
            replies[4].resume(returning:later)
            await repeatedRefresh.value
            check(sync.syncFeedback?.message == "更新完了 · 差分なし","manual refresh distinguishes unchanged sessions from a failed fetch")

            let failedRefresh = Task { await sync.refresh() }
            try await waitFor { replies.count == 6 }
            replies[5].resume(throwing:RemoteError.offline)
            await failedRefresh.value
            check(sync.syncFeedback?.message == "lab-boxで取得エラー" && sync.syncFeedback?.failures.first?.contains("未接続") == true,
                  "manual refresh identifies the failed device")
            sync.stop()

            var contexts: [MonitorContext] = []
            var reports: [CheckedContinuation<String, any Error>] = []
            var remoteReplies: [CheckedContinuation<RemoteSnapshot, any Error>] = []
            let monitor = Desk(scanner:reader,ssh:lab,stateDefaults:stateDefaults,modelAvailability:{ .available },
                               generateReport:{ context in
                contexts.append(context)
                return try await withCheckedThrowingContinuation { reports.append($0) }
            },clock:{ now },fetchRemoteSnapshot:{ _,_ in
                try await withCheckedThrowingContinuation { remoteReplies.append($0) }
            })
            monitor.useModel = true
            let old = try reply("c",status:.waiting,title:"前の状態")
            let fresh = try reply("d",status:.waiting,title:"最新の状態")
            monitor.applyRemote(old)
            monitor.combine()
            try await waitFor { reports.count == 1 }

            let manual = Task { await monitor.refreshMonitor() }
            try await waitFor { remoteReplies.count == 1 }
            await monitor.refreshMonitor()
            remoteReplies[0].resume(returning:fresh)
            try await waitFor { monitor.snapshot.sessions.contains { $0.remote && $0.title == "最新の状態" } }
            check(monitor.monitorRefreshPhase == .collecting && reports.count == 1 && monitor.monitorReport == nil,
                  "manual monitor refresh coalesces clicks and waits for the previous generation to stop")
            reports[0].resume(returning:"古い報告")
            try await waitFor { reports.count == 2 }
            check(monitor.monitorRefreshPhase == .generating && monitor.updated != nil && monitor.monitorReport == nil &&
                  contexts.last?.targets.contains { $0.machine == "lab-box" && $0.title == "最新の状態" } == true,
                  "manual monitor uses the refreshed Mac and SSH snapshot and discards the cancelled report")
            reports[1].resume(returning:"最新の報告")
            await manual.value
            check(monitor.monitorReport?.text == "最新の報告" && monitor.monitorRefreshPhase == nil,
                  "manual monitor publishes the result and re-enables the button")

            let repeated = Task { await monitor.refreshMonitor() }
            try await waitFor { remoteReplies.count == 2 }
            remoteReplies[1].resume(returning:fresh)
            try await waitFor { reports.count == 3 }
            check(contexts[1] == contexts[2],"manual monitor regenerates even when the observed context is identical")
            reports[2].resume(returning:"再確認の報告")
            await repeated.value
            monitor.stop()
        }
        if let index = CommandLine.arguments.firstIndex(of:"--ssh") {
            guard let raw = CommandLine.arguments.dropFirst(index+1).first,
                  let destination = SSHDestination(id:raw) else { throw RemoteError.invalid }
            let combined = Desk(ssh:destination,stateDefaults:stateDefaults)
            await combined.refresh()
            for _ in 0..<220 {
                if combined.remoteTime != nil || combined.remoteProblem != nil { break }
                try await Task.sleep(for:.milliseconds(100))
            }
            guard combined.remoteTime != nil else { throw RemoteError.offline }
            let merged = combined.scoped
            combined.machine = "Mac"
            let local = combined.scoped
            combined.machine = destination.label
            let remote = combined.scoped
            print("Mac", local.count, "SSH", remote.count, "merged", merged.count)
            print("remote by app", Dictionary(grouping:remote,by: { $0.app.rawValue }).mapValues(\.count))
            check(remote.allSatisfy { $0.ssh == destination } && local.count + remote.count == merged.count, "live combined model and machine filtering")
            check(merged.map(\.updated) == merged.map(\.updated).sorted(by:>), "combined chronological order")
            check(merged.count == Set(merged.map(\.id)).count, "unique merged IDs")
            check(remote.allSatisfy { (try? Remote.openCommand($0)) != nil }, "all SSH rows have safe remote routes")
            let full = try await Remote.fetch(nil,destination:destination)
            check(full.sessions.count == full.sessions.compactMap(\.session).count, "all incoming rows decoded")
            let delta = try await Remote.fetch(full.revision,destination:destination)
            combined.applyRemote(full)
            combined.applyRemote(delta)
            combined.combine()
            check(combined.scoped.count == (delta.unchanged ? full.sessions.count : delta.sessions.count), "remote conditional refresh")
            print("remote unchanged",delta.unchanged, "transferred rows",delta.sessions.count)
            combined.remoteProblem = "未接続"
            combined.combine()
            check(!combined.scoped.contains { $0.status == .working }, "offline snapshot does not claim active work")
            combined.stop()
        }
        try accountUsageChecks(root:root,file:file)
        try await subagentChecks(root:root)
        keepAwakeChecks()

        // ActivityLog・日報・週報・AI_TODO のテスト（すべて一時ディレクトリ内で実行）
        try await reportAndTodoChecks(root:root)
        if CommandLine.arguments.contains("--live") {
            print("On-device model",SystemLanguageModel.default.availability)
            for q in Usage.scan() { print("usage",Usage.headline(q)) }
            let reader = Scanner()
            for _ in 1...2 {
                let start = Date()
                let result = await reader.scan()
                print("scan",Date().timeIntervalSince(start),"seconds")
                print("issues",result.issues)
                print("Grok sidebar",String(describing:result.grokAccess))
                for app in Provider.allCases {
                    let items = result.sessions.filter { $0.app == app }
                    print(app.rawValue,items.count,Dictionary(grouping:items,by: { $0.status.rawValue }).mapValues(\.count))
                }
                print("channels",Dictionary(grouping:result.sessions,by: { $0.channel.rawValue }).mapValues(\.count))
                check(Set(result.sessions.map(\.id)).count == result.sessions.count,"unique real sessions")
                check(result.sessions.allSatisfy { !$0.title.isEmpty && ([.cli,.gravity,.cursor].contains($0.channel) || $0.channel.url($0.key) != nil) },"real titles and route syntax")
            }
        }
    }
}

/// Slack 連携。実際の Slack や WezTerm には接続せず、解析・照合・組み立てだけを確かめる。
private func slackChecks(_ root: URL) throws {
    func inbound(_ json: String) -> SlackInbound? { SlackInbound.parse(Data(json.utf8)) }
    check(inbound(#"{"type":"hello","num_connections":1}"#) == .hello,"Slack hello を解析する")
    check(inbound(#"{"type":"disconnect","reason":"refresh_requested"}"#) == .disconnect("refresh_requested"),
          "Slack の再接続要求を解析する")
    let dm = inbound("""
        {"envelope_id":"e1","type":"events_api","accepts_response_payload":false,
         "payload":{"type":"event_callback","event":{"type":"message","channel":"D0ABC","user":"U0ME","text":"状況",
         "ts":"1.2","channel_type":"im"}}}
        """)
    guard case .message(let envelope,let event)? = dm else { fatalError("DM のイベントを解析できない") }
    check(envelope == "e1" && event.text == "状況" && !event.automated && dm?.envelopeID == "e1","DM のイベントを解析する")
    check(SlackInbound.acknowledgement("e1") == #"{"envelope_id":"e1"}"#,"受け取り確認は envelope_id だけを返す")
    check(SlackGate.accepts(event,userID:"U0ME"),"設定したユーザーの DM を受け付ける")
    check(!SlackGate.accepts(event,userID:"U0OTHER"),"別のユーザーの DM は受け付けない")
    let channelEvent = SlackMessageEvent(user:"U0ME",channel:"C0ABC",channelType:"channel",text:"状況",ts:"1",threadTS:nil,automated:false)
    check(!SlackGate.accepts(channelEvent,userID:"U0ME"),"DM 以外のチャンネルは受け付けない")
    if case .message(_,let bot)? = inbound("""
        {"envelope_id":"e2","type":"events_api","payload":{"event":{"type":"message","channel":"D0ABC","bot_id":"B1",
         "user":"U0ME","text":"x","ts":"1.3","channel_type":"im"}}}
        """) {
        check(bot.automated && !SlackGate.accepts(bot,userID:"U0ME"),"ボットの投稿には反応しない")
    } else { fatalError("ボットの投稿を解析できない") }
    check(!SlackGate.validUserID("") && !SlackGate.validUserID("u0me") && SlackGate.validUserID("U0ME"),"ユーザー ID の形式を確かめる")

    let button = inbound("""
        {"envelope_id":"e3","type":"interactive","accepts_response_payload":false,"payload":{"type":"block_actions",
         "user":{"id":"U0ME"},"channel":{"id":"D0ABC"},"container":{"type":"message","message_ts":"5.1","channel_id":"D0ABC"},
         "message":{"ts":"5.1","thread_ts":"4.0"},"trigger_id":"t1",
         "actions":[{"action_id":"sd_approve","block_id":"b","value":"Codex/x\\nwaiting/approval/1.000","type":"button"}]}}
        """)
    guard case .action(_,let action)? = button else { fatalError("ボタン操作を解析できない") }
    check(action.actionID == "sd_approve" && action.threadTS == "4.0" && action.triggerID == "t1" &&
          SlackRemote.parseValue(action.value)?.stamp == "waiting/approval/1.000","ボタン操作と送り先を解析する")
    check(SlackGate.accepts(action,userID:"U0ME",dmChannel:"D0ABC") && !SlackGate.accepts(action,userID:"U0ME",dmChannel:"D0XYZ") &&
          !SlackGate.accepts(action,userID:"U0OTHER",dmChannel:"D0ABC") &&
          !SlackGate.accepts(action,userID:"U0ME",dmChannel:nil),"ボタンは設定したユーザーと DM だけ受け付ける")
    let form = inbound("""
        {"envelope_id":"e4","type":"interactive","accepts_response_payload":true,"payload":{"type":"view_submission",
         "user":{"id":"U0ME"},"view":{"callback_id":"sd_reply_modal","private_metadata":"{}",
         "state":{"values":{"reply":{"text":{"type":"plain_text_input","value":"続けて"}}}}}}}
        """)
    guard case .submission(_,let submission)? = form else { fatalError("返信フォームを解析できない") }
    check(submission.text == "続けて" && SlackGate.accepts(submission,userID:"U0ME") &&
          !SlackGate.accepts(submission,userID:"U0OTHER"),"返信フォームの本文と送り主を確かめる")

    let id = UUID().uuidString
    let now = Date()
    var approval = Session(channel:.codex,key:id,title:"Deploy <prod> & check",detail:"Allow network?",updated:now,
                           status:.waiting,folder:"/demo/app",waitingSince:now.timeIntervalSince1970,awaitingApproval:true)
    approval.codexCLI = true
    let approvalPost = SlackMessages.json(SlackMessages.waiting(approval,redact:false).blocks)
    check(approvalPost.contains("sd_approve") && approvalPost.contains("sd_deny") && approvalPost.contains("\"confirm\"") &&
          approvalPost.contains("Deploy &lt;prod&gt; &amp; check"),"Codex CLI の権限要求は承認・拒否を確認付きで出し、本文を escape する")
    check(SlackRemote.keys(.approve,for:approval) == "\r" && SlackRemote.keys(.deny,for:approval) == "\u{1b}",
          "承認は Enter、拒否は Esc を送る")
    let hidden = SlackMessages.json(SlackMessages.waiting(approval,redact:true).blocks)
    check(!hidden.contains("Deploy") && !hidden.contains("Allow network") && !hidden.contains("/demo") &&
          hidden.contains("プレビューは非表示です") && hidden.contains(String(id.suffix(6))),"プレビュー非表示では会話名と本文を伏せる")
    let claude = Session(channel:.cli,key:UUID().uuidString,title:"Claude",detail:"Which file?",updated:now,status:.waiting)
    let claudePost = SlackMessages.json(SlackMessages.waiting(claude,redact:false).blocks)
    check(!claudePost.contains("sd_approve") && !claudePost.contains("sd_reply") && claudePost.contains("Mac で開いて"),
          "承認キーを確かめていない待ちにはキーを送るボタンを出さない")
    var finished = claude
    finished.status = .unread
    finished.completionAt = now
    check(SlackRemote.capability(finished).reply && SlackMessages.json(SlackMessages.completion(finished,redact:false).blocks).contains("sd_reply"),
          "入力欄に戻った CLI には返信できる")
    var interrupted = finished
    interrupted.status = .interrupted
    var unknownResult = finished
    unknownResult.completionAt = nil
    check(!SlackRemote.capability(interrupted).reply && !SlackRemote.capability(unknownResult).reply,
          "中断または完了を確認できない CLI には返信を送らない")
    var remote = approval
    remote.remote = true
    check(!SlackRemote.capability(remote).approve && SlackRemote.capability(remote).reason.contains("SSH"),
          "SSH のセッションには送らない")
    let desktop = Session(channel:.code,key:"local_" + UUID().uuidString,title:"Desktop",detail:"",updated:now,status:.waiting)
    check(!SlackRemote.capability(desktop).approve && !SlackRemote.capability(desktop).reply,"デスクトップアプリには送らない")

    let stamp = SlackRemote.stamp(approval)
    check(SlackRemote.refusal(approval,kind:.approve,stamp:stamp) == nil,"同じ待ちなら送る")
    var moved = approval
    moved.status = .working
    check(SlackRemote.refusal(moved,kind:.approve,stamp:stamp)?.contains("状態が変わった") == true,"状態が変わったら送らない")
    var again = approval
    again.waitingSince = now.timeIntervalSince1970 + 30
    check(SlackRemote.refusal(again,kind:.approve,stamp:stamp) != nil,"別の待ちに変わったら送らない")
    check(SlackRemote.refusal(nil,kind:.reply,stamp:stamp) != nil,"消えたセッションには送らない")
    check(SlackRemote.refusal(approval,kind:.reply,stamp:stamp) != nil,"選択式の待ちには文字を送らない")
    var opened = finished
    opened.status = .replied
    check(SlackRemote.refusal(opened,kind:.reply,stamp:SlackRemote.stamp(finished)) == nil,"Mac で結果を既読にしても返信できる")

    check(SlackRemote.sanitize("a\u{1b}[31mb\nc\r\u{7f}d") == "a[31mb c d","返信から制御文字を除き改行を空白にする")
    check(SlackRemote.sendTextArguments(pane:7,text:"-n hi") ==
          ["cli","--no-auto-start","send-text","--pane-id","7","--no-paste","--","-n hi"],
          "send-text は引数の配列で渡し、本文をオプションと解釈させない")

    var limiter = SlackRateLimiter()
    let t0 = Date(timeIntervalSince1970:1000)
    check(limiter.delay(at:t0,topLevel:true) == 0,"最初の投稿はすぐ送る")
    limiter.record(at:t0,topLevel:true)
    check(limiter.delay(at:t0.addingTimeInterval(0.5),topLevel:false) > 0.5,"続けての投稿は間隔を空ける")
    for index in 1..<6 { limiter.record(at:t0.addingTimeInterval(Double(index) * 2),topLevel:true) }
    check(limiter.delay(at:t0.addingTimeInterval(13),topLevel:true) > 40 && limiter.delay(at:t0.addingTimeInterval(13),topLevel:false) == 0,
          "新規投稿は 1 分あたりの件数を超えたら待ち、スレッドへの続報は止めない")
    check(limiter.delay(at:t0.addingTimeInterval(61),topLevel:true) == 0,"1 分経てば新規投稿を再開する")

    var tracker = SlackTracker()
    var old = claude
    old.waitingSince = now.timeIntervalSince1970 - 3600
    check(tracker.jobs([old,finished],completions:true,now:now).isEmpty,"起動時の古い待ちと既存の結果は投稿しない")
    check(tracker.jobs([old,approval],completions:true,now:now) == [.waiting(id:approval.id,thread:nil)],"新しい待ちを投稿する")
    check(tracker.jobs([old,approval],completions:true,now:now) == [.waiting(id:approval.id,thread:nil)],"投稿に失敗した待ちは次に再試行する")
    tracker.markWaiting(approval,ts:"9.1",channel:"D0ABC",headline:"h",now:now)
    check(tracker.jobs([old,approval],completions:true,now:now).isEmpty,"投稿済みの待ちは繰り返さない")
    check(tracker.jobs([old,again],completions:true,now:now) == [.resolve(id:approval.id),.waiting(id:approval.id,thread:"9.1")],
          "同じセッションの次の待ちは元の投稿を解消済みにしてスレッドに続ける")
    tracker.markResolved(approval.id)
    tracker.markWaiting(again,ts:"9.5",channel:"D0ABC",headline:"h",now:now)
    check(tracker.entries[approval.id]?.parentTS == "9.1" && tracker.entries[approval.id]?.activeTS == "9.5","スレッドの親を保つ")
    var done = Session(channel:.cli,key:UUID().uuidString,title:"Done",detail:"",updated:now,status:.unread)
    done.completionAt = now.addingTimeInterval(5)
    check(tracker.jobs([again,done],completions:false,now:now).isEmpty,"完了通知がオフなら完了を送らない")
    var later = done
    later.completionAt = now.addingTimeInterval(9)
    check(tracker.jobs([again,later],completions:true,now:now) == [.completion(id:later.id,thread:nil)],"完了通知がオンなら新しい完了を送る")
    check(tracker.jobs([later],completions:true,now:now).first == .resolve(id:approval.id),"待ちが消えたら解消済みにする")

    let log = RemoteActionLog(url:root.appendingPathComponent("remote-actions.jsonl"))
    log.append(RemoteActionRecord(at:"2026-12-14T00:00:00Z",session:approval.id,source:"Codex CLI",machine:"Mac",
                                  action:"approve",sent:RemoteActionLog.describe("\r"),result:"sent"))
    log.append(RemoteActionRecord(at:"2026-12-14T00:00:01Z",session:approval.id,source:"Codex CLI",machine:"Mac",
                                  action:"reply",sent:"続けて + Enter",result:"refused: test"))
    let lines = try String(contentsOf:log.url,encoding:.utf8).split(separator:"\n")
    let mode = try FileManager.default.attributesOfItem(atPath:log.url.path)[.posixPermissions] as? Int
    check(lines.count == 2 && lines[0].contains("\"sent\":\"Enter\"") && mode == 0o600,"リモート操作を JSON Lines で本人だけ読める形で残す")

    let list = SlackMessages.status([approval,claude,finished],redact:true)
    check(list.text == "操作待ち 2 · 実行中 0 · 未読 1" && !SlackMessages.json(list.blocks).contains("Deploy"),
          "状況の一覧を返し、プレビュー非表示では件名を伏せる")
}
