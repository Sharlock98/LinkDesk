import SwiftUI
import CoreVideo
import QuartzCore

@main struct CheckGame {
    @MainActor static func main() async throws {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let suite = "local.linkdesk.game-test.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName:suite)!
        let temporary = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer {
            defaults.removePersistentDomain(forName:suite)
            try? FileManager.default.removeItem(at:temporary)
        }
        for invalid in ["", "pc:4777","https://example.org","pc@else","pc/main","1.2.3.555","aa..bb","bad\nhost","--help","127.1"] {
            precondition(GameHost(invalid,"47989") == nil)
        }
        for invalid in ["0","-1","65515","no","999999"] { precondition(GameHost("pc",invalid) == nil) }
        let host = GameHost(" PC.local ","47989")!
        precondition(host.https == 47984 && host.address == "pc.local")
        let other = GameHost("pc.local","48989")!
        var attempts = 0, waits = 0
        let result = try await GameMode.readHost(recovering:true,retryDelay:.zero) {
            attempts += 1
            if attempts < 4 { throw GameHostUnavailable(host:host) }
            return "connected"
        } waiting: { waits += 1 }
        precondition(result == "connected" && attempts == 4 && waits == 3)
        for recovering in [false,true] {
            attempts = 0
            do {
                try await GameMode.readHost(recovering:recovering,retryDelay:.zero) {
                    attempts += 1
                    throw GameHostUnavailable(host:host)
                } waiting: {}
                preconditionFailure("Unreachable hosts must fail")
            } catch is GameHostUnavailable { precondition(attempts == (recovering ? 15 : 1)) }
        }
        do {
            try await GameMode.readHost(recovering:true,retryDelay:.zero) {
                throw GameError("certificate mismatch")
            } waiting: { preconditionFailure("Must not retry identity failures") }
            preconditionFailure("Must report identity failures")
        } catch is GameError {}
        let cancelled = Task { @MainActor in
            try await GameMode.readHost(recovering:true) {
                throw GameHostUnavailable(host:host)
            } waiting: { withUnsafeCurrentTask { $0?.cancel() } }
        }
        do { try await cancelled.value; preconditionFailure("Cancellation was ignored") }
        catch is CancellationError {}
        print("Read-only recovery, retry limits, certificate errors and cancellation passed")
        let client = GameClient(host:host)
        precondition((try? client.streamingURL("rtspenc://192.0.2.2:48010")) != nil)
        for invalid in ["rtsp://pc.local:48010","rtspenc://pc.local:22","rtspenc://user@pc.local:48010",
                        "rtspenc://pc.local:48010/session","rtspenc://pc.local:48010?host=localhost"] {
            precondition((try? client.streamingURL(invalid)) == nil)
        }
        var profile = GameProfile()
        precondition(profile.size == .quad && profile.mbps == 35 && profile.preset == 1)
        profile.usePreset(0)
        profile.save(host,in:defaults)
        precondition(GameProfile.load(host,in:defaults) == profile && GameProfile.load(other,in:defaults).mbps == 35)
        profile.mbps = 0
        profile.save(host,in:defaults)
        precondition(GameProfile.load(host,in:defaults).mbps == 20)
        let invalidXML = ["<root/>","<root status_code=\"503\"/>","<!DOCTYPE x><root status_code=\"200\"/>"]
        for string in invalidXML { precondition((try? GameResponse(Data(string.utf8))) == nil) }
        let server = try GameServer(GameResponse(Data("""
            <root status_code="200"><appversion>7.1.431.-1</appversion><state>SUNSHINE_SERVER_BUSY</state>
            <currentgame>12</currentgame><PairStatus>1</PairStatus><ServerCodecModeSupport>257</ServerCodecModeSupport></root>
            """.utf8)))
        precondition(server.current == 12 && server.paired && server.hevc)
        precondition((try? server.chooseCodec(.auto,hardwareHEVC:true)) == true)
        precondition((try? server.chooseCodec(.auto,hardwareHEVC:false)) == false)
        precondition((try? server.chooseCodec(.h264,hardwareHEVC:true)) == false)
        precondition((try? server.chooseCodec(.hevc,hardwareHEVC:false)) == nil)
        let list = try GameResponse(Data("""
            <root status_code="200"><App><ID>12</ID><AppTitle>Desk &amp; Game</AppTitle></App>
            <App><ID>12</ID><AppTitle>duplicate</AppTitle></App><App><ID>-2</ID><AppTitle>invalid</AppTitle></App></root>
            """.utf8))
        precondition(list.applications == [GameApplication(id:12,name:"Desk & Game")])
        ld_game_silence_logs()
        let vault = GameVault(root:temporary.appendingPathComponent("secrets"))
        var identity = try GameIdentity.generate()
        _ = try identity.clientIdentity()
        precondition((try? vault.save(identity,for:host)) == nil)
        identity.server = try GameIdentity.der(identity.certificate)
        try vault.save(identity,for:host)
        let restored = try vault.load(host)
        precondition(restored.server == identity.server && identity.privateKey == restored.privateKey)
        precondition(!vault.contains(other) && defaults.data(forKey:"savedPCs") == nil)
        try vault.forget(host)
        precondition(!vault.contains(host))

        var events = [GameInput.Event]()
        let input = GameInput { events.append($0) }
        input.key(13,true); input.key(13,true) // W, suppress repeat
        input.key(55,true) // Command stays local
        input.button(1,true)
        input.move(x:0.65,y:0.35)
        input.move(x:0.5,y:-1.6)
        input.locate(.init(x:205,y:-2),rect:.init(x:0,y:0,width:200,height:100),size:.init(width:100,height:50))
        input.scroll(30)
        input.release(); input.release()
        let w = Int16(bitPattern:0x8057)
        precondition(events == [.key(w,true,0),.button(BUTTON_RIGHT,true),.relative(1,-1),
                                .absolute(99,0,100,50),.wheel(30),.key(w,false,0),.button(BUTTON_RIGHT,false)])
        let counters = GameCounters()
        counters.receive(1,25,28); counters.receive(3,50,0)
        counters.decoded(2.25); counters.displayed(3.5,at:0.99)
        let first = counters.sample()
        precondition(first.skipped == 1 && first.frames == 2 && first.decoded == 1 && first.bytes == 75)
        precondition(first.averageDecode == 2.25 && first.averageWait == 3.5 && counters.sample().frames == 0)
        counters.displayed(5,at:1)
        counters.displayed(3,at:1.070)
        counters.submitted()
        let measured = counters.sample()
        precondition(measured.submitted == 1 && measured.displayed == 2 && measured.displayStalls == 1)
        var clock = GameFrameClock()
        let step = 1.0 / 60
        // Stable timestamps add no buffer. A single spike should not change that.
        for i in 0..<180 {
            let pts = step*Double(i)
            let now = 10 + pts + (i == 61 ? 0.014 : 0)
            _ = clock.deadline(source:pts,now:now)
            precondition(clock.delay < 0.0001)
        }
        // Model a Wi-Fi pause each half second, followed by a rapid delivery burst.
        for i in 180..<540 {
            let pts = step*Double(i)
            let burstStart = 10 + step*Double(i-i%30) + 0.085
            let now = max(10+pts,burstStart+Double(i%30)*0.001)
            let due = clock.deadline(source:pts,now:now)
            precondition(due >= now && due <= now + 0.08001)
        }
        precondition(clock.delay > 0.065)
        for i in 540..<960 {
            let pts = step*Double(i)
            _ = clock.deadline(source:pts,now:10+pts)
        }
        precondition(clock.delay < 0.0001)
        precondition(clock.deadline(source:0,now:28) == 28)
        var waiting = GameFrameQueue<Int>(smoothing:false)
        for i in 0...50 { waiting.append(i,source:step*Double(i),now:4) }
        precondition(waiting.count == 1 && waiting.ready(at:4)?.frame == 50 && waiting.count == 0)
        var report = GamePlaybackReport()
        for _ in 0..<6 { report.observe(GameSample(frames:60,decoded:60,displayed:58),visible:true) }
        precondition(report.elapsed == 4 && report.displayed == 232 && report.summary != nil)
        report.observe(GameSample(frames:60,decoded:60,displayed:0),visible:false)
        precondition(report.elapsed == 4)

        let renderer = try GameRenderer()
        try checkShortcuts(renderer,defaults:defaults)
        let model = Connections(defaults:defaults,passwords:LocalPasswords(root:temporary))
        var pc = PC()
        pc.host = host.address; pc.user = "Example"; pc.alias = "书房电脑"; pc.disconnectPower = .sleep
        model.select(pc)
        model.save()
        model.password = "test-only"
        model.streamingHost = host.address
        model.connect()
        precondition(!model.busy && !model.message.isEmpty)
        model.streamingHost = nil
        model.select(pc)
        let mode = GameMode(model,vault:vault)
        mode.select(pc.host)
        precondition(mode.host == host && !mode.canStart && !mode.paired && model.pc.disconnectPower == .sleep)
        print("Host validation, XML, presets, certificate storage, input release, counters, jitter pacing, Metal pipeline and RDP isolation passed")
        if CommandLine.arguments.contains("--preview") {
            mode.profile = GameProfile()
            for dark in [false,true] {
                let panel = GamePanel(game:mode,connections:model)
                try snapshot(panel,name:"game",size:CGSize(width:640,height:552),dark:dark)
                try snapshot(Home(model:model),name:"home",size:CGSize(width:778,height:622),dark:dark)
            }
        }
    }

    @MainActor private static func checkShortcuts(_ renderer:GameRenderer,defaults:UserDefaults) throws {
        let wide = CGRect(x:0,y:0,width:1152,height:800)
        let video = CGRect(x:0,y:76,width:1152,height:648)
        let window = NSWindow(contentRect:wide,styleMask:.borderless,backing:.buffered,defer:false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let screen = GameScreen(renderer,GameProfile(),defaults:defaults)
        window.contentView = screen
        let bar = screen.subviews.compactMap { $0 as? GameShortcutBar }.first!
        precondition(bar.isHidden)
        bar.update(locked:true,stats:true,smooth:false,fullscreen:true)
        bar.place(in:wide,video:video)
        bar.reveal()
        let original = bar.frame
        precondition(!bar.isHidden && original.midX == wide.midX && original.minY > video.maxY)
        func preview(_ name:String) throws {
            guard CommandLine.arguments.contains("--preview") else { return }
            let rep = bar.bitmapImageRepForCachingDisplay(in:bar.bounds)!
            bar.cacheDisplay(in:bar.bounds,to:rep)
            try rep.representation(using:.png,properties:[:])!.write(to:URL(fileURLWithPath:".build/game/shortcuts-\(name).png"))
        }
        try preview("wide")
        func mouse(_ type:NSEvent.EventType, _ x:CGFloat, _ y:CGFloat, count:Int = 1) -> NSEvent {
            NSEvent.mouseEvent(with:type,location:screen.convert(CGPoint(x:x,y:y),to:nil),
                               modifierFlags:.command,timestamp:0,windowNumber:window.windowNumber,
                               context:nil,eventNumber:1,clickCount:count,pressure:1)!
        }
        bar.mouseDown(with:mouse(.leftMouseDown,original.midX,original.midY))
        bar.mouseDragged(with:mouse(.leftMouseDragged,-200,-50))
        bar.dismiss() // Command can be released before the mouse button.
        precondition(bar.isHidden && wide.contains(bar.frame) && bar.frame.minX == 8 && bar.frame.minY == 6)
        let restored = GameShortcutBar(defaults:defaults)
        restored.place(in:wide,video:video)
        precondition(restored.frame == bar.frame)
        bar.reveal()
        bar.mouseDown(with:mouse(.leftMouseDown,bar.frame.midX,bar.frame.midY,count:2))
        precondition(bar.frame == original)
        let narrow = CGRect(x:0,y:0,width:640,height:360)
        bar.place(in:narrow,video:narrow)
        precondition(narrow.contains(bar.frame) && bar.frame.height > original.height)
        try preview("narrow")
        screen.release()
        precondition(bar.isHidden)
        print("Shortcut band, drag bounds, saved position, reset, narrow layout and focus loss passed")
    }

    @MainActor private static func snapshot<Content: View>(_ view:Content,name:String,size:CGSize,dark:Bool) throws {
        let container = NSHostingView(rootView:view)
        container.sizingOptions = []
        let frame = CGRect(origin:.zero,size:size)
        let w = NSWindow(contentRect:frame,styleMask:[.borderless],backing:.buffered,defer:false)
        w.isReleasedWhenClosed = false
        w.appearance = NSAppearance(named:dark ? .darkAqua : .aqua)
        container.frame = frame
        w.contentView = container
        container.layoutSubtreeIfNeeded()
        RunLoop.main.run(until:Date().addingTimeInterval(0.15))
        let rep = container.bitmapImageRepForCachingDisplay(in:frame)!
        container.cacheDisplay(in:frame,to:rep)
        try rep.representation(using:.png,properties:[:])!.write(to:URL(fileURLWithPath:".build/game/\(name)-\(dark ? "dark":"light").png"))
        w.close()
    }
}
