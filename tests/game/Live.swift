import AppKit
import QuartzCore

// Explicit opt-in. The host must already be paired and on its own console.
// Only start/continue the Desktop entry. Never close the remote application.
@main struct LiveCheck {
    @MainActor static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        Task { @MainActor in
            do { try await run(); exit(0) }
            catch { print("Live check failed: \(error.localizedDescription)"); exit(1) }
        }
        app.run()
    }

    @MainActor static func run() async throws {
        let args = CommandLine.arguments
        guard args.count == 5, let host = GameHost(args[1],"47989"),
              let mbps = Int(args[2]), (5...150).contains(mbps),
              ["h264","hevc"].contains(args[3]),
              let seconds = Int(args[4]), (3...90).contains(seconds) else {
            throw GameError("Usage: live <host> <Mbps> h264|hevc <seconds>")
        }
        let identity = try GameVault().load(host)
        let client = GameClient(host:host)
        guard let desktop = try await client.apps(identity).first(where:{ $0.name == "Desktop" }) else {
            throw GameError("Desktop missing in Sunshine.")
        }
        var profile = GameProfile()
        profile.mbps = mbps
        profile.codec = args[3] == "hevc" ? .hevc : .h264
        profile.sound = ProcessInfo.processInfo.environment["LINKDESK_TEST_SOUND"] == "1"
        let renderer = try GameRenderer()
        let env = ProcessInfo.processInfo.environment
        profile.smoothing = env["LINKDESK_TEST_SMOOTH"] != "0"
        if let sync = env["LINKDESK_TEST_SYNC"] { renderer.layer.displaySyncEnabled = sync != "0" }
        if let count = Int(env["LINKDESK_TEST_BUFFERS"] ?? ""), (2...3).contains(count) {
            renderer.layer.maximumDrawableCount = count
        }
        if let size = Int(env["LINKDESK_TEST_HEIGHT"] ?? ""), let mode = GameProfile.Size(rawValue:size) {
            profile.size = mode
        }
        let activity = ProcessInfo.processInfo.beginActivity(options:[.idleDisplaySleepDisabled,.userInitiated],reason:"LinkDesk game test")
        defer { ProcessInfo.processInfo.endActivity(activity) }
        let session = GameStream(counters:renderer.counters,signal:{ event in
            print(event)
            fflush(stdout)
        },output:{ frame,pts in renderer.submit(frame,pts:pts) })
        let launch = try await client.launch(identity,profile:profile,app:desktop.id,displayHz:NSScreen.main?.maximumFramesPerSecond ?? 60)
        print("Encrypted RTSP: \(launch.url.hasPrefix("rtspenc://"))")
        try await session.start(launch)
        let width: CGFloat = env["LINKDESK_TEST_LARGE"] == "1" ? min(1518,(NSScreen.main?.visibleFrame.width ?? 1000)*0.85) : 800
        // Use the production layout and HUD without calling start(), which
        // keeps input, controllers and mouse capture disabled for this test.
        let view = GameScreen(renderer,profile)
        view.frame = .init(x:0,y:0,width:width,height:width*9/16)
        view.format(profile.codec.rawValue,width:profile.size.width,height:profile.size.rawValue)
        let window = NSWindow(contentRect:view.frame,styleMask:[.titled,.resizable],backing:.buffered,defer:false)
        window.title = "LinkDesk · 串流测试 · 不转发键鼠"
        window.contentView = view
        window.isReleasedWhenClosed = false
        window.collectionBehavior = [.moveToActiveSpace,.fullScreenPrimary]
        window.ignoresMouseEvents = true
        window.center()
        window.orderFrontRegardless()
        if env["LINKDESK_TEST_FULLSCREEN"] == "1" { window.toggleFullScreen(nil) }
        print("Display Hz=\(window.screen?.maximumFramesPerSecond ?? 0) sync=\(renderer.layer.displaySyncEnabled) buffers=\(renderer.layer.maximumDrawableCount) width=\(width)")
        renderer.setVisible(true)
        var total = 0
        LiRequestIdrFrame()
        _ = session.counters.sample()
        for i in 1...seconds {
            try await Task.sleep(nanoseconds:1_000_000_000)
            let s = session.counters.sample()
            view.updateHUD(s)
            var rtt: UInt32 = 0, dev: UInt32 = 0
            _ = LiGetEstimatedRttInfo(&rtt,&dev)
            var rtp = RTP_VIDEO_STATS()
            LiGetRTPVideoStats(&rtp)
            var audio = RTP_AUDIO_STATS()
            LiGetRTPAudioStats(&audio)
            print(String(format:"tick=%d sec=%.3f input=%d decoded=%d displayed=%d gaps=%d Mbps=%.2f decode=%.2f present=%.2f host=%.2f rtt=%d dev=%d fec=%d failed=%d audio=%d arrivalMax=%.1f displayMax=%.1f arrivalStalls=%d displayStalls=%d submitted=%d",
                         i,s.elapsed,s.frames,s.decoded,s.displayed,s.skipped,s.mbps,s.averageDecode,s.averageWait,
                         s.hostMs/Double(max(s.hostFrames,1)),rtt,dev,rtp.packetCountFecRecovered,rtp.packetCountFecFailed,audio.packetCountAudio,
                         s.longestArrivalMs,s.longestDisplayMs,s.arrivalStalls,s.displayStalls,s.submitted) +
                  " buffer=\(renderer.bufferMs) samples=\(ld_audio_output_frames()) audioGaps=\(ld_audio_gap_frames())")
            fflush(stdout)
            total += s.displayed
        }
        renderer.setVisible(false)
        await session.stop()
        window.close()
        guard total > 0 else { throw GameError("No frames presented. Check occlusion, display and host.") }
        print("Stream stopped without cancelling the host application.")
    }
}
