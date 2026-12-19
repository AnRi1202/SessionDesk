import SwiftUI
import ImageIO

@main struct Preview {
    @MainActor
    static func main() async throws {
        let idle = CommandLine.arguments.contains("--idle")
        let fallback = CommandLine.arguments.contains("--fallback")
        let defaults = UserDefaults(suiteName:"SessionDesk.Preview." + UUID().uuidString)!
        let demoSSH = SSHDestination(host:"lab-box")!
        if CommandLine.arguments.contains("--ssh-settings") {
            let app = NSApplication.shared
            app.setActivationPolicy(.prohibited)
            SSHRegistry.save([demoSSH,SSHDestination(host:"dev@build-box",port:"2222")!],active:demoSSH,to:defaults)
            let desk = Desk(restoreSSH:true,stateDefaults:defaults)
            desk.remoteTime = Date()
            let host = NSHostingView(rootView:SSHSettings(desk:desk).background(Color(nsColor:.windowBackgroundColor)))
            let size = host.fittingSize
            let window = NSWindow(contentRect:NSRect(origin:.zero,size:size),styleMask:.borderless,backing:.buffered,defer:false)
            window.contentView = host
            window.layoutIfNeeded()
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for:.milliseconds(200))
            let bitmap = host.bitmapImageRepForCachingDisplay(in:host.bounds)!
            host.cacheDisplay(in:host.bounds,to:bitmap)
            try bitmap.representation(using:.png,properties:[:])!.write(to:URL(fileURLWithPath:CommandLine.arguments[1]))
            return
        }
        let d = Desk(ssh:demoSSH,stateDefaults:defaults,
                     modelAvailability:{ fallback ? .unavailable(.modelNotReady) : .available },
                     generateReport:{ _ in
                         "Macではアプリの実装、lab-boxでは評価ボードの測定条件の検討が進んでいます。合成結果の比較は基準クロックの指定を待っています。"
                     },launchSession:{ _, _ in true },generateAnswer:{ _, _, _ in
                         "合成結果の比較に使う基準クロックを先に決めると、待ち状態の作業を再開できます。評価ボードの検討は並行して進んでいます。"
                     })
        let now = Date()
        d.updated = now
        d.remoteTime = now
        d.snapshot.sessions = [
            Session(channel:.codex,key:"demo1",title:"セッション管理アプリの実装",detail:"複数のサービスの実行状況を集約しています。",updated:now,status:.working,folder:"/dev/SessionDesk",accountID:"workspace-1cf849"),
            Session(channel:.grok,key:"demo2",title:"論文ウォッチ",detail:"定期実行を有効にするための承認が必要です。",updated:now.addingTimeInterval(-130),status:.waiting,remote:true,ssh:demoSSH,awaitingApproval:true),
            Session(channel:.codex,key:"demo3",title:"合成結果の比較",detail:"比較に使う基準クロックをどちらにしますか？",updated:now.addingTimeInterval(-2400),status:.waiting,folder:"/dev/synthesis",awaitingAnswer:true,accountID:"workspace-1cf849"),
            Session(channel:.codex,key:"demo4",title:"評価ボードのシミュレーション",detail:"入力周波数を変えて測定条件を確認しています。",updated:now.addingTimeInterval(-180),status:.working,folder:"/dev/bench",remote:true,ssh:demoSSH,accountID:"workspace-db33a7"),
            Session(channel:.codex,key:"00000000-0000-4000-8000-000000000005",title:"スライドの構成確認",detail:"発表時間に合わせて実験条件を1ページにまとめました。\n\n冒頭に評価の目的を置き、次にクロック条件と測定手順を並べています。各条件で取る指標は、スループットと消費電力です。\n\n計測が終わったら、3枚目のグラフを実測値に差し替えてください。",updated:now.addingTimeInterval(-3600),status:.unread,folder:"/dev/slides",request:"発表が5分なので、実験条件を1枚で説明できる構成にしてください。測定値を入れる場所も残してください。",remote:true,ssh:demoSSH,completionAt:now.addingTimeInterval(-3600)),
            Session(channel:.code,key:"demo6",title:"合成条件を確認",detail:"ライブラリの指定を確認してください。",updated:now.addingTimeInterval(-4200),status:.check,folder:"/dev/synthesis")
        ]
        d.snapshot.sessions.append(Session(channel:.cursor,key:"demo-cursor",title:"変更した回路のテストを実行",detail:"テストを確認中",updated:now.addingTimeInterval(-45),status:.working,folder:"/dev/circuit"))
        if idle {
            d.snapshot.sessions.removeAll()
        }
        if !idle {
            let working = d.snapshot.sessions.filter { $0.status == .working }
            let ids = working.map(\.id)
            let refreshed = Array(working.reversed())
            precondition(Board.workingRows(refreshed,previous:ids).map(\.id) == ids)
            if var incoming = d.snapshot.sessions.first(where:{ $0.status == .waiting }) {
                incoming.status = .working
                precondition(Board.workingRows([incoming] + refreshed,previous:ids).map(\.id) == [incoming.id] + ids)
            }
        }
        if CommandLine.arguments.contains("--opened-session"),
           let item = d.snapshot.sessions.first(where:{ $0.key == "demo3" }) {
            d.open(item.app,item)
        }
        d.updateMonitor(at:now.addingTimeInterval(-700))
        d.updateMonitor(at:now)
        if !idle && !fallback && CommandLine.arguments.contains("--chat") {
            d.askMonitor("今、先に確認することは？")
            while d.answering { await Task.yield() }
        }
        let time = now.timeIntervalSince1970
        d.cursorUsage = Quota(name:"Cursor",meters:[Meter(name:"プラン",used:38,resets:time+1_468_800,window:44_640)],observed:time)
        d.usage = [
            Quota(name:"Codex",meters:[
                Meter(name:"5時間",used:42,resets:time+9_000),
                Meter(name:"週",used:68,resets:time+259_200)
            ],observed:time,account:"preview-codex",label:"研究用"),
            Quota(name:"Codex",meters:[
                Meter(name:"5時間",used:50,resets:time+9_000),
                Meter(name:"週",used:18,resets:time+352_800)
            ],observed:time-600,account:"preview-codex-personal",label:"個人用",workspace:"Personal"),
            Quota(name:"Codex",meters:[
                Meter(name:"週",used:24,resets:time+352_800)
            ],observed:time-900,account:"preview-codex-test",label:"テスト用",workspace:"Personal"),
            Quota(name:"Claude",meters:[
                Meter(name:"5時間",used:nil,resets:time-120),
                Meter(name:"週",used:92,resets:time+172_800),
                Meter(name:"週 Sonnet",used:36,resets:time+172_800)
            ],observed:time,account:"preview-claude",label:"個人用")
        ]
        for i in d.usage.indices {
            let quota = d.usage[i]
            d.usage[i].profile = AccountProfile(provider:quota.name == "Codex" ? .codex : .claude,
                                                 account:quota.account,directory:URL(fileURLWithPath:"/preview"),ready:true)
        }
        let quotaResponse = Data(#"{"status":"SUCCESS","response":"Gemini Models\tWeekly Limit Remaining\t94%\t2099-12-20T06:50:50Z\nGemini Models\tFive Hour Limit Remaining\t80%\t2099-12-14T07:11:31Z\nClaude and GPT models\tWeekly Limit Remaining\t70%\t\nClaude and GPT models\tFive Hour Limit Remaining\t100%\t\nInvalid\tWeekly Limit Remaining\t120%\t"}"#.utf8)
        let menuUsage = MenuBarUsage(defaults:defaults,loadAntigravity:{ AntigravityUsage.quotas(quotaResponse) })
        if CommandLine.arguments.contains("--menu-bar") {
            let statusItem = DeskStatusItem(desk:d,menuBarUsage:menuUsage,openWindow:{ _ in })
            await settleStatusItem(statusItem,contains:"週枠、30%")
            let buttons = [statusItem.button] + MenuBarService.allCases.map { statusItem.button(for:$0) }
            let images = buttons.compactMap { $0?.image }
            precondition(images.count == 5)
            let strip = HStack(spacing:4) {
                ForEach(images.indices,id:\.self) { i in Image(nsImage:images[i]) }
            }.padding(5).background(Color(white:0.15)).environment(\.colorScheme,.dark)
            let renderer = ImageRenderer(content:strip)
            renderer.scale = 3
            guard let image = renderer.cgImage else { fatalError("Menu bar render failed") }
            let url = URL(fileURLWithPath:CommandLine.arguments[1])
            let dest = CGImageDestinationCreateWithURL(url as CFURL,"public.png" as CFString,1,nil)!
            CGImageDestinationAddImage(dest,image,nil)
            precondition(CGImageDestinationFinalize(dest))
            return
        }
        if CommandLine.arguments.contains("--check-status-item") {
            let statusItem = DeskStatusItem(desk:d,menuBarUsage:menuUsage,openWindow:{ _ in })
            precondition(statusItem.button?.image?.accessibilityDescription?.contains("42%") == true)
            await settleStatusItem(statusItem,contains:"週枠、30%")
            precondition(statusItem.button?.image?.accessibilityDescription?.contains("5時間枠、20%") == true)
            precondition(menuUsage.antigravity?.map(\.label) == ["Gemini Models","Claude and GPT models"])
            precondition(statusItem.button?.image?.accessibilityDescription?.contains("Cursor、プラン枠、38%") == true)
            let overview = menuIcon(menuUsage.summary(d.usageSummary),selected:nil,names:d.usageNames,agents:d.menuAgents)
            precondition(overview.image.size.width <= 205,"four services fit in a compact status item")
            precondition(overview.target(atX:1) == nil,"the Session Desk icon opens the overview")
            precondition(overview.targets.map(\.service) == MenuBarService.allCases)
            for target in overview.targets {
                let range = target.horizontalRange
                precondition(overview.target(atX:(range.lowerBound + range.upperBound)/2)?.service == target.service)
            }
            precondition(DeskMenu(desk:d,menuBarUsage:menuUsage,service:.codex).visibleServices == [.codex])
            precondition(DeskMenu(desk:d,menuBarUsage:menuUsage,service:.claude).visibleServices == [.claude])
            for service in MenuBarService.allCases {
                guard let button = statusItem.button(for:service), service.brandImage != nil else {
                    preconditionFailure("Missing native button or service symbol for \(service)")
                }
                button.performClick(nil)
                precondition(statusItem.shownService == service)
                button.performClick(nil)
                precondition(statusItem.shownService == nil)
            }
            for _ in 0..<5 {
                for service in MenuBarService.allCases {
                    statusItem.button(for:service)?.performClick(nil)
                    precondition(statusItem.shownService == service)
                }
                statusItem.button?.performClick(nil)
                precondition(statusItem.shownService == nil)
            }
            statusItem.button?.performClick(nil)
            let selectedIcon = menuIcon(menuUsage.summary(d.usageSummary),selected:d.usage[0].id,
                                        names:[d.usage[0].id:"Long account name"],agents:d.menuAgents)
            precondition(selectedIcon.image.size.width == overview.image.size.width)
            menuUsage.visible.subtract([.antigravity,.cursor])
            for _ in 0..<50 {
                if statusItem.button?.image?.accessibilityDescription?.contains("Cursor") == false { break }
                try? await Task.sleep(for:.milliseconds(10))
            }
            precondition(statusItem.button?.image?.accessibilityDescription?.contains("Cursor") == false)
            precondition(statusItem.button?.image?.accessibilityDescription?.contains("Antigravity") == false)
            precondition(MenuBarUsage(defaults:defaults).visible == [.codex,.claude])
            menuUsage.visible.insert(.cursor)
            await settleStatusItem(statusItem,contains:"Cursor、プラン枠、38%")
            d.selectedUsageAccountID = d.usage[1].id
            await settleStatusItem(statusItem,contains:"Codex · 個人用")
            precondition(statusItem.button?.image?.accessibilityDescription?.contains("50%") == true)
            precondition(statusItem.button?.image?.accessibilityDescription?.contains("92%") == true)
            d.usage[1].meters[0].used = 71
            await settleStatusItem(statusItem,contains:"71%")
            d.selectedUsageAccountID = nil
            await settleStatusItem(statusItem,contains:"42%")
            print("macOS status item updates its image on account selection, usage refresh, and reset")
            print("Antigravity and Cursor quotas honor persistent menu bar display settings")
            print("Compact service icons route clicks to their own accounts")
            return
        }
        if CommandLine.arguments.contains("--selected-account") {
            d.selectedUsageAccountID = d.usage[1].id
        }
        do {
            menuUsage.refresh(dashboard:true)
            while menuUsage.antigravity == nil { await Task.yield() }
        }
        let previewService = CommandLine.arguments.firstIndex(of:"--service").flatMap { i in
            i + 1 < CommandLine.arguments.count ? MenuBarService(rawValue:CommandLine.arguments[i+1]) : nil
        }
        let view = Group {
            if CommandLine.arguments.contains("--detail"), let item = d.snapshot.sessions.first(where:{ $0.key == "00000000-0000-4000-8000-000000000005" }) {
                DetailView(desk:d,item:item,showing:.constant(true)).background(Color.paper)
            } else if CommandLine.arguments.contains("--usage") {
                VStack(spacing:0) {
                    Image(nsImage:menuIcon(menuUsage.summary(d.usageSummary),selected:d.selectedUsageAccountID,
                                           names:d.usageNames,agents:d.menuAgents).image)
                        .frame(height:28).frame(maxWidth:.infinity)
                        .background(Color.panel)
                    DeskMenu(desk:d,menuBarUsage:menuUsage,service:previewService)
                }.fixedSize(horizontal:false,vertical:true).background(Color.paper)
            } else {
                Board(desk:d,menuBarUsage:menuUsage).frame(width:idle ? 920 : 1120,height:idle ? 630 : 765)
            }
        }
            .environment(\.colorScheme,CommandLine.arguments.contains("--dark") ? .dark : .light)
        let renderer = ImageRenderer(content:view)
        if let image = renderer.cgImage {
            let path = URL(fileURLWithPath:CommandLine.arguments[1])
            let dest = CGImageDestinationCreateWithURL(path as CFURL,"public.png" as CFString,1,nil)!
            CGImageDestinationAddImage(dest,image,nil)
            precondition(CGImageDestinationFinalize(dest))
        } else { fatalError("render failed") }
    }

    @MainActor
    private static func settleStatusItem(_ item: DeskStatusItem, contains text: String) async {
        for _ in 0..<50 {
            if item.button?.image?.accessibilityDescription?.contains(text) == true { return }
            try? await Task.sleep(for:.milliseconds(10))
        }
        preconditionFailure("Status item image did not update to include \(text)")
    }
}
