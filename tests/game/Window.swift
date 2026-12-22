import AppKit
import QuartzCore

// Run the full UI lifecycle with throwaway preferences, no forwarded input,
// and an existing pairing. No access to an RDP password or the user's saved PCs.
@main struct WindowTest {
    @MainActor static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        Task { @MainActor in
            do { try await run(); exit(0) }
            catch { print("Window test failed: \(error.localizedDescription)"); exit(1) }
        }
        app.run()
    }

    @MainActor static func run() async throws {
        let args = CommandLine.arguments
        guard args.count == 3, let host = GameHost(args[1],"47989"),
              let seconds = Int(args[2]), (6...120).contains(seconds),
              GameVault().contains(host) else { throw GameError("Usage: window-test <paired-host> <seconds>") }
        let env = ProcessInfo.processInfo.environment
        let suite = "local.linkdesk.window.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName:suite)!
        defer { defaults.removePersistentDomain(forName:suite) }
        let model = Connections(defaults:defaults,passwords:LocalPasswords(root:FileManager.default.temporaryDirectory.appendingPathComponent(suite)))
        var pc = PC()
        pc.host = host.address
        model.select(pc)
        let workspace = Workspace(model)
        let mode = workspace.game
        workspace.window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps:true)
        mode.open(pc)
        if let value = env["LINKDESK_TEST_HZ"], let hz = Int(value),
           let panel = NSApp.windows.first(where:{ $0.title == "游戏模式 · LinkDesk" }),
           let display = NSScreen.screens.first(where:{ $0.maximumFramesPerSecond == hz }) {
            panel.setFrameOrigin(NSPoint(x:display.frame.midX-panel.frame.width/2,y:display.frame.midY-panel.frame.height/2))
        }
        defer { mode.stop(closing:true) }
        while mode.busy { try await Task.sleep(nanoseconds:50_000_000) }
        guard let desktop = mode.apps.first(where:{ $0.name == "Desktop" }),
              mode.hostInfo?.current == nil || mode.hostInfo?.current == desktop.id else {
            throw GameError(mode.error.isEmpty ? "Desktop unavailable" : mode.error)
        }
        mode.profile.appID = desktop.id
        mode.profile.sound = env["LINKDESK_TEST_SOUND"] == "1"
        mode.profile.fullscreen = env["LINKDESK_TEST_FULLSCREEN"] != "0"
        mode.profile.smoothing = env["LINKDESK_TEST_SMOOTH"] != "0"
        mode.profile.stats = env["LINKDESK_TEST_HUD"] != "0"
        if let rate = Int(env["LINKDESK_TEST_RATE"] ?? "") { mode.profile.mbps = rate }
        if let height = Int(env["LINKDESK_TEST_HEIGHT"] ?? ""), let size = GameProfile.Size(rawValue:height) { mode.profile.size = size }
        if env["LINKDESK_TEST_H264"] == "1" { mode.profile.codec = .h264 }
        guard mode.canStart else { throw GameError("Cannot start game mode") }
        mode.start()
        while mode.phase == .starting { try await Task.sleep(nanoseconds:50_000_000) }
        guard let screen = mode.screen, mode.phase == .playing else { throw GameError(mode.error) }
        let layer = screen.renderer.layer
        if let sync = env["LINKDESK_TEST_SYNC"] { layer.displaySyncEnabled = sync != "0" }
        if let count = Int(env["LINKDESK_TEST_BUFFERS"] ?? ""), (2...3).contains(count) { layer.maximumDrawableCount = count }
        var ticks = 0
        screen.onSample = { [weak screen] s in
            guard let screen else { return }
            ticks += 1
            if ticks == 2 {
                print("Screen \(screen.bounds.size) Hz=\(screen.window?.screen?.maximumFramesPerSecond ?? 0) drawable=\(layer.drawableSize) buffers=\(layer.maximumDrawableCount) sync=\(layer.displaySyncEnabled)")
            }
            print(String(format:"tick=%d sec=%.3f input=%d decoded=%d submitted=%d displayed=%d gaps=%d Mbps=%.2f decode=%.2f present=%.2f arrivalMax=%.1f displayMax=%.1f arrivalStalls=%d displayStalls=%d buffer=%d",ticks,s.elapsed,s.frames,s.decoded,s.submitted,s.displayed,s.skipped,s.mbps,s.averageDecode,s.averageWait,s.longestArrivalMs,s.longestDisplayMs,s.arrivalStalls,s.displayStalls,screen.renderer.bufferMs) +
                  " samples=\(ld_audio_output_frames()) audioGaps=\(ld_audio_gap_frames())")
            fflush(stdout)
        }
        while mode.phase == .playing && ticks < seconds { try await Task.sleep(nanoseconds:80_000_000) }
        mode.stop()
        while mode.busy { try await Task.sleep(nanoseconds:50_000_000) }
        print(mode.status)
        guard screen.report.displayed > 0 && ticks >= seconds && model.streamingHost == nil else { throw GameError("Incomplete stream") }
        withExtendedLifetime(workspace) {}
    }
}
