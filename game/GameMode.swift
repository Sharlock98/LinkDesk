import SwiftUI

@MainActor
final class GameMode: NSObject, NSWindowDelegate, ObservableObject {
    enum Phase { case ready, checking, pairing, starting, playing, stopping }
    @Published var address = "" { didSet { if address != oldValue { changedHost() } } }
    @Published var port = "47989" { didSet { if port != oldValue { changedHost() } } }
    @Published var profile = GameProfile()
    @Published var showingHelp = false
    @Published private(set) var phase = Phase.ready
    @Published private(set) var hostInfo: GameServer?
    @Published private(set) var apps: [GameApplication] = []
    @Published private(set) var paired = false
    @Published private(set) var pin = ""
    @Published private(set) var status = ""
    @Published private(set) var error = ""
    let model: Connections
    private let vault: GameVault
    private var operation: Task<Void,Never>?
    private var generation = UUID()
    private var setupWindow: NSWindow?
    private var playWindow: NSWindow?
    private(set) var screen: GameScreen?
    private var stream: GameStream?
    private var timer: Timer?
    private var activity: NSObjectProtocol?
    private var afterStop: (() -> Void)?
    private var closingSetup = false
    // The stream can be the last visible window while the RDP window is closed.
    // During teardown AppKit must not turn that transition into an app quit.
    var returningToSetup: Bool {
        phase == .stopping && setupWindow != nil && !closingSetup && afterStop == nil
    }
    var isKey: Bool { playWindow?.isKeyWindow == true || setupWindow?.isKeyWindow == true }
    var host: GameHost? { GameHost(address,port) }
    var busy: Bool { phase != .ready }
    var rdp: Session? { model.sessions.first { $0.pc.host.lowercased() == host?.address } }
    var canStart: Bool {
        host != nil && !busy && rdp == nil && !model.busy && !model.disconnectingAll &&
        profile.valid && apps.contains { $0.id == profile.appID }
    }

    init(_ model:Connections, vault:GameVault = GameVault()) {
        self.model = model
        self.vault = vault
    }
    func open(_ pc:PC) {
        closingSetup = false
        if let playWindow { playWindow.makeKeyAndOrderFront(nil); return }
        if setupWindow == nil {
            let panel = NSWindow(contentRect:NSRect(x:0,y:0,width:640,height:552),
                                 styleMask:[.titled,.closable,.miniaturizable],backing:.buffered,defer:false)
            panel.title = "游戏模式 · LinkDesk"
            panel.tabbingMode = .disallowed
            panel.isReleasedWhenClosed = false
            panel.delegate = self
            let content = NSHostingView(rootView:GamePanel(game:self,connections:model))
            content.sizingOptions = []
            panel.contentView = content
            panel.center()
            setupWindow = panel
        }
        if !busy {
            if !pc.host.isEmpty {
                select(pc.host)
            } else if address.isEmpty, let previous = model.defaults.string(forKey:"Game.lastAddress") {
                select(previous)
            }
        }
        setupWindow?.makeKeyAndOrderFront(nil)
    }

    func select(_ name:String) {
        guard !busy else { return }
        address = name
        port = model.defaults.string(forKey:"Game.port.\(name.lowercased())") ?? "47989"
        changedHost()
        if paired { check() }
    }
    private func changedHost() {
        apps = []
        hostInfo = nil
        pin = ""
        error = ""
        status = ""
        if let host {
            paired = vault.contains(host)
            profile = .load(host,in:model.defaults)
        } else { paired = false }
    }

    func check(recovering:Bool = false) {
        guard let host, !busy else { return }
        guard !recovering || vault.contains(host) else { return }
        let token = UUID()
        generation = token
        error = ""
        pin = ""
        apps = []
        hostInfo = nil
        phase = .checking
        status = recovering ? "串流中断，正在检查 Sunshine 是否已恢复…" : "正在连接 Sunshine…"
        let client = GameClient(host:host)
        operation = Task { [self] in
            do {
                let identity: GameIdentity
                if recovering || vault.contains(host) {
                    identity = try vault.load(host)
                } else {
                    phase = .pairing
                    identity = try await client.pair { [weak self] code in
                        Task { @MainActor [weak self] in
                            guard let self, self.generation == token, self.phase == .pairing else { return }
                            self.pin = code
                            self.status = "在 Windows 的 Sunshine 管理页打开「PIN」，确认 LinkDesk 的请求。"
                        }
                    }
                    try vault.save(identity,for:host)
                    guard generation == token else { return }
                    paired = true
                    pin = ""
                    phase = .checking
                }
                // Retry only authenticated, read-only discovery. Never re-pair,
                // launch an app or resume screen sharing without a user action.
                let (info,entries) = try await Self.readHost(recovering:recovering) {
                    let info = try await client.server(identity)
                    return (info,try await client.apps(identity))
                } waiting: { [weak self] in
                    guard let self, self.generation == token else { return }
                    self.status = "正在等待 Sunshine 响应。Windows 解锁或切换桌面后可能需要几十秒。"
                }
                guard generation == token else { return }
                hostInfo = info
                apps = entries
                if let id = info.current {
                    guard entries.contains(where:{ $0.id == id }) else {
                        throw GameError("Sunshine 有未列出的应用正在运行。请在主机确认后刷新。")
                    }
                    profile.appID = id
                } else if !entries.contains(where:{ $0.id == profile.appID }) {
                    profile.appID = (entries.first { $0.name.lowercased() == "desktop" } ?? entries.first)?.id
                }
                remember(host)
                status = recovering ? "主机已恢复连接，点右侧按钮重新串流。" :
                    "主机已连接 · " + (info.hevc ? "支持 HEVC 和 H.264" : "支持 H.264")
            } catch {
                guard generation == token else { return }
                status = ""
                self.error = error.localizedDescription
                apps = []
                hostInfo = nil
            }
            guard generation == token else { return }
            phase = .ready
            operation = nil
            pin = ""
        }
    }

    static func readHost<T>(recovering:Bool, retryDelay:Duration = .seconds(3),
                            read:() async throws -> T, waiting:() -> Void) async throws -> T {
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(42)
        var remaining = recovering ? 14 : 0
        while true {
            try Task.checkCancellation()
            do { return try await read() }
            catch let error as GameHostUnavailable {
                guard remaining > 0, clock.now < deadline else { throw error }
                remaining -= 1
                waiting()
                try await Task.sleep(for:retryDelay)
            }
        }
    }

    private func remember(_ host:GameHost) {
        model.defaults.set(host.address,forKey:"Game.lastAddress")
        model.defaults.set(String(host.port),forKey:"Game.port.\(host.address)")
        profile.save(host,in:model.defaults)
    }

    func forget() {
        guard let host, !busy, paired else { return }
        let alert = NSAlert()
        alert.messageText = "移除这台 Mac 与 \(host.address) 的配对？"
        alert.informativeText = "这会删除本机配对证书。要撤销主机端授权，请在 Sunshine 的设备列表中删除这台 Mac。远程桌面密码不受影响。"
        alert.addButton(withTitle:"取消")
        alert.addButton(withTitle:"移除本机配对")
        guard alert.runModal() == .alertSecondButtonReturn else { return }
        do {
            try vault.forget(host)
            changedHost()
        } catch { self.error = "移除失败，请检查本机数据目录权限。" }
    }

    func endRDP() {
        guard let rdp, !busy else { return }
        let alert = NSAlert()
        alert.messageText = "仅断开 \(rdp.pc.title) 的远程桌面？"
        alert.informativeText = "不会发送睡眠或关机指令。RDP 断开后 Windows 本机屏幕可能仍然锁定，请确认可以在主机上解锁。"
        alert.addButton(withTitle:"取消")
        alert.addButton(withTitle:"仅断开远程桌面")
        if alert.runModal() == .alertSecondButtonReturn { rdp.stop() }
    }

    func start() {
        guard canStart, let host, let app = profile.appID else { return }
        let token = UUID()
        generation = token
        remember(host)
        model.streamingHost = host.address
        let settings = profile
        phase = .starting
        status = "正在准备低延迟视频…"
        error = ""
        operation = Task { [self] in
            do {
                let renderer = try GameRenderer()
                let view = GameScreen(renderer,settings,defaults:model.defaults)
                screen = view
                let hz = setupWindow?.screen?.maximumFramesPerSecond ?? 60
                let launch = try await GameClient(host:host).launch(vault.load(host),profile:settings,app:app,displayHz:hz)
                guard generation == token else { return }
                let session = GameStream(counters:renderer.counters,signal:{ [weak self] event in
                    Task { @MainActor [weak self] in
                        guard let self, self.generation == token else { return }
                        self.signal(event)
                    }
                },output:{ renderer.submit($0,pts:$1) })
                stream = session
                try await session.start(launch)
                guard generation == token else { return }
                operation = nil
                phase = .playing
                present(view,host:host)
            } catch {
                guard generation == token else { return }
                stop(message:error.localizedDescription)
            }
        }
    }

    private func signal(_ event:GameSignal) {
        switch event {
        case .stage(let s):
            if phase == .starting { status = s < 5 ? "正在协商加密串流…" : "正在启动视频、音频和输入…" }
        case let .format(codec,w,h): screen?.format(codec,width:w,height:h)
        case .poorNetwork(let poor): screen?.setPoor(poor)
        case .audioError: screen?.setAudioError()
        case .ended(let code):
            switch code {
            case 0: stop(refreshHost:true)
            case -100,-101: stop(message:"没有收到视频，请检查 Windows 显示器与局域网 UDP 连接。")
            case -103: stop(message:"主机报告当前内容无法采集。")
            default: stop(message:"串流中断（\(code)）。可以重新连接以继续当前应用。",refreshHost:true)
            }
        }
    }

    private func present(_ view:GameScreen,host:GameHost) {
        let area = setupWindow?.screen?.visibleFrame ?? NSRect(x:0,y:0,width:1440,height:900)
        let w = min(area.width*0.85,(area.height-50)*0.85*16/9,CGFloat(profile.size.width))
        let rect = NSRect(x:area.midX-w/2,y:area.midY-w*9/32,width:w,height:w*9/16)
        let window = NSWindow(contentRect:rect,styleMask:[.titled,.closable,.resizable,.miniaturizable],
                              backing:.buffered,defer:false)
        window.title = "\(host.address)  ·  游戏模式  ·  按住 ⌘ 查看快捷键"
        window.contentMinSize = NSSize(width:640,height:360)
        window.isReleasedWhenClosed = false
        window.tabbingMode = .disallowed
        window.collectionBehavior = [.fullScreenPrimary]
        window.backgroundColor = .black
        window.acceptsMouseMovedEvents = true
        view.onEnd = { [weak self] reason in self?.stop(message:reason) }
        view.lowerRate = { [weak self] in self?.reduceBitrate() }
        view.onToggle = { [weak self] stats, relative, smoothing in
            guard let self else { return }
            self.profile.stats = stats
            self.profile.relativeMouse = relative
            self.profile.smoothing = smoothing
            self.remember(host)
        }
        playWindow = window
        window.delegate = self
        // The setup panel may have been moved across displays. AppKit can
        // constrain the initial content rectangle to the original screen.
        window.setFrameOrigin(rect.origin)
        window.contentView = view
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(view)
        setupWindow?.orderOut(nil)
        view.start()
        activity = ProcessInfo.processInfo.beginActivity(options:[.idleDisplaySleepDisabled,.userInitiated],
                                                          reason:"LinkDesk game streaming")
        let tick = Timer(timeInterval:1,repeats:true) { [weak view] _ in
            MainActor.assumeIsolated { view?.tick() }
        }
        RunLoop.main.add(tick,forMode:.common)
        timer = tick
        if profile.fullscreen { window.toggleFullScreen(nil) }
    }

    func reduceBitrate() {
        guard phase == .playing else { return }
        guard profile.mbps > 5 else { screen?.showHint("已经是最低码率"); return }
        let new = max(5,profile.mbps * 3 / 4)
        profile.mbps = new
        stop(restart:true)
    }

    func stop(message:String = "", restart:Bool = false, closing:Bool = false, refreshHost:Bool = false) {
        guard busy, phase != .stopping else { return }
        if closing { closingSetup = true }
        let token = UUID()
        generation = token
        let before = phase
        phase = .stopping
        let work = operation
        work?.cancel()
        pin = ""
        status = "正在断开…"
        timer?.invalidate()
        timer = nil
        let summary = screen?.report.summary
        screen?.stop()
        if let activity { ProcessInfo.processInfo.endActivity(activity); self.activity = nil }
        playWindow?.delegate = nil
        if playWindow?.isKeyWindow == true { model.transferFocused = false }
        if returningToSetup && playWindow != nil { setupWindow?.orderFront(nil) }
        playWindow?.close()
        playWindow = nil
        screen = nil
        let ending = stream
        stream = nil
        operation = Task {
            if let ending { await ending.stop() }
            await work?.value
            guard generation == token else { return }
            operation = nil
            phase = .ready
            model.streamingHost = nil
            paired = host.map { vault.contains($0) } ?? false
            error = message
            status = before == .playing ? "串流已断开，Windows 上的应用保持运行。" +
                (summary.map { "\n" + $0 } ?? "") : ""
            if let done = afterStop { afterStop = nil; done(); return }
            guard !closing, !closingSetup else { return }
            setupWindow?.makeKeyAndOrderFront(nil)
            if restart && canStart { start() }
            else if refreshHost && before == .playing && paired { check(recovering:true) }
        }
    }

    func stopForQuit(_ completion:@escaping () -> Void) -> Bool {
        guard busy else { return false }
        afterStop = completion
        stop(closing:true)
        return true
    }
    func windowShouldClose(_ sender:NSWindow) -> Bool {
        if sender === playWindow { stop(); return false }
        if sender === setupWindow { closingSetup = true; stop(closing:true) }
        return true
    }
    func windowDidBecomeKey(_ note:Notification) { model.transferFocused = true }
    func windowDidResignKey(_ note:Notification) {
        if note.object as? NSWindow === playWindow { screen?.release() }
        model.transferFocused = false
    }
    func windowDidChangeOcclusionState(_ note:Notification) {
        if note.object as? NSWindow === playWindow { screen?.updateVisibility() }
    }
}
