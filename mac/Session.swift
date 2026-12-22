import AppKit

enum AudioOutput: String, Codable {
    case mac, windows, off

    var mode: DeskAudio {
        switch self {
        case .mac: return DESK_AUDIO_MAC
        case .windows: return DESK_AUDIO_WINDOWS
        case .off: return DESK_AUDIO_OFF
        }
    }
}

enum DisconnectPower: String, CaseIterable, Codable {
    case keep, sleep, delayedSleep, hibernate

    var title: String {
        switch self {
        case .keep: return "保持运行"
        case .sleep: return "立即睡眠"
        case .delayedSleep: return "5 分钟后睡眠"
        case .hibernate: return "立即休眠"
        }
    }

    // Ctrl+Alt+Shift+F9/F10/F11. Only send the preconfigured shortcut,
    // never type a shell command into an unknown foreground application.
    var shortcut: [Int32] {
        let key: Int32
        switch self {
        case .keep: return []
        case .sleep: key = 0x43
        case .delayedSleep: key = 0x44
        case .hibernate: key = 0x57
        }
        return [0x1d, 0x38, 0x2a, key]
    }
}

struct PC: Identifiable, Codable, Equatable {
    var id = UUID()
    var host = "" { didSet { if host != oldValue { power = nil } } }
    var port = "3389" { didSet { if port != oldValue { power = nil } } }
    var user = "" { didSet { if user != oldValue { power = nil } } }
    var alias = ""
    var resolution = 1, quality = 0, clipboard = true, fullscreen = false
    // Old profiles have no wallpaper preference. Show it in every mode by default.
    private var wallpaper: Bool?
    var showWallpaper: Bool {
        get { wallpaper ?? true }
        set { wallpaper = newValue }
    }
    private var audio: AudioOutput?
    var audioOutput: AudioOutput {
        get { audio ?? .mac }
        set { audio = newValue }
    }
    private var power: DisconnectPower?
    var disconnectPower: DisconnectPower {
        get { power ?? .keep }
        set { power = newValue == .keep ? nil : newValue }
    }
    var title: String { alias.isEmpty ? host : alias }
    // Append presets only. Older profiles store their index.
    static let sizes = [(1280,720), (1920,1080), (2560,1440), (3840,2160), (1920,1200), (2560,1600),
                        (2880,1800), (3840,2400)]
    static let matchDisplay = -1
    var valid: Bool {
        guard let number = UInt16(port), number > 0, !host.isEmpty, !user.isEmpty else { return false }
        return host.rangeOfCharacter(from: .whitespacesAndNewlines) == nil &&
            !host.contains("/") && !host.contains("\\") && !user.hasSuffix("\\")
    }
}

struct DisplayRequest: Equatable {
    let width, height, scale: Int
    static let tabHeight: CGFloat = 44

    init(_ pc: PC, screen: NSScreen? = NSScreen.main) {
        guard pc.resolution == PC.matchDisplay, let screen else {
            let index = PC.sizes.indices.contains(pc.resolution) ? pc.resolution : 1
            let size = PC.sizes[index]
            self.init(width:size.0, height:size.1, scale:100)
            return
        }
        let points: CGSize
        if pc.fullscreen {
            points = CGSize(width:screen.frame.width,
                            height:screen.frame.height-screen.safeAreaInsets.top-Self.tabHeight)
        } else {
            let area = screen.visibleFrame.size
            points = CGSize(width:max(758,floor(area.width*0.92)),
                            height:max(608,floor(area.height-72-Self.tabHeight)))
        }
        self.init(points:points, backing:screen.backingScaleFactor)
    }

    private init(width: Int, height: Int, scale: Int) {
        self.width = width
        self.height = height
        self.scale = scale
    }

    init(points: CGSize, backing: CGFloat) {
        // Bound the allocation for very large displays and request even dimensions.
        let factor = min(backing,8192/points.width,8192/points.height,
                         sqrt(16777216/(points.width*points.height)))
        width = max(200,Int(points.width*factor) & ~1)
        height = max(200,Int(points.height*factor) & ~1)
        scale = min(200,max(100,Int((factor*4).rounded())*25))
    }
}

private func lookup(_ p: UnsafeMutableRawPointer?) -> Session {
    Unmanaged<Session>.fromOpaque(p!).takeUnretainedValue()
}

final class Session: NSObject, Identifiable {
    let id = UUID()
    let pc: PC
    let display: DisplayRequest
    let frames = Frames()
    var didShow = false
    var handle: OpaquePointer?
    private(set) var isActive = false
    var desktop: Desktop?
    private var timer: Timer?
    private var last = 0.0
    private var lastDisplay: DisplayRequest
    private var candidate: DisplayRequest?
    private var changedAt = 0.0
    private var retryDisplayAt: TimeInterval?
    private let pasteboard: NSPasteboard
    private var pasteID = -1
    private var deferredPaste = false
    var clipboardPaused = false {
        didSet {
            // Don't replay a password or path copied while the transfer window was active.
            if oldValue && !clipboardPaused && pc.clipboard && pasteID != pasteboard.changeCount {
                pasteID = pasteboard.changeCount
                deferredPaste = true
            }
        }
    }
    private var closed = false
    private var certDecision: Int32?
    private var canSaveCertificate = false
    var waiting: ((Date?) -> Void)?
    var started: (() -> Void)?
    var finished: ((String) -> Void)?

    init(_ pc: PC, pasteboard: NSPasteboard = .general) {
        self.pc = pc
        display = DisplayRequest(pc)
        lastDisplay = display
        self.pasteboard = pasteboard
        super.init()
    }
    deinit { if let h = handle { desk_free(h) } }

    func start(_ password: String, shareInitialClipboard: Bool) {
        var cb = DeskCallbacks()
        cb.owner = Unmanaged.passUnretained(self).toOpaque()
        cb.waiting = { p, remaining in
            let s = lookup(p)
            let deadline = remaining > 0 ? Date().addingTimeInterval(Double(remaining)/1000) : nil
            DispatchQueue.main.async {
                if !s.closed { s.waiting?(deadline) }
            }
        }
        cb.verify = { p, host, fp, old in
            guard let host, let fp else { return 0 }
            let session = lookup(p)
            return DispatchQueue.main.sync {
                if session.closed { return 0 }
                let alert = NSAlert()
                alert.alertStyle = .warning
                alert.messageText = old == nil ? "确认远程电脑的身份" : "远程电脑的证书已更改"
                let prior = old.map { "\n\n原指纹\n" + String(cString:$0) } ?? ""
                alert.informativeText = "无法自动验证 \(String(cString:host)) 的证书。请在 Windows 上核对证书指纹，确认一致后再继续。\n\n当前指纹\n\(String(cString:fp))" + prior
                alert.addButton(withTitle:"取消")
                alert.addButton(withTitle:"仅本次连接")
                if session.canSaveCertificate {
                    alert.addButton(withTitle:"信任并记住")
                } else {
                    alert.informativeText += "\n\nLinkDesk 证书目录不可写，本次无法记住证书。"
                }
                let decision: Int32
                switch alert.runModal() {
                case .alertSecondButtonReturn: decision = 2
                case .alertThirdButtonReturn: decision = 1
                default: decision = 0
                }
                session.certDecision = decision
                return decision
            }
        }
        cb.connected = { p in
            let s = lookup(p)
            DispatchQueue.main.async { s.showDesktop() }
        }
        cb.frame = { p, bytes, w, h, row, update in
            if let bytes { lookup(p).frames.submit(bytes, Int(w), Int(h), Int(row), update) }
        }
        cb.clipboard = { p, units, n in
            guard let units else { return }
            let s = lookup(p)
            let text = String(decoding: UnsafeBufferPointer(start: units, count: Int(n)).prefix { $0 != 0 }, as: UTF16.self)
            DispatchQueue.main.async { s.receiveClipboard(text) }
        }
        cb.cursor = { p, bytes, w, h, x, y in
            let s = lookup(p)
            let image = bytes.map { Data(bytes:$0, count:Int(w*h*4)) }
            DispatchQueue.main.async { s.desktop?.changeCursor(image,Int(w),Int(h),Int(x),Int(y)) }
        }
        handle = desk_new(cb)
        guard let handle else { finished?("无法启动 RDP 引擎。"); return }
        let files = FileManager.default
        guard let base = files.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            finished?("无法定位应用支持目录。")
            return
        }
        // FreeRDP otherwise stores trusted certificates under ~/.config, which can be read-only.
        let config = base.appendingPathComponent("LinkDesk", isDirectory:true)
        let server = config.appendingPathComponent("server", isDirectory:true)
        guard desk_set_config_path(handle, config.path) != 0 else {
            finished?("无法设置 LinkDesk 证书目录。")
            return
        }
        do {
            try files.createDirectory(at:server, withIntermediateDirectories:true,
                                      attributes:[.posixPermissions:0o700])
            canSaveCertificate = files.isWritableFile(atPath:server.path)
        } catch {
            canSaveCertificate = false
        }
        if shareInitialClipboard && pc.clipboard { pollClipboard(force:true, excluding:password) }
        let parts = pc.user.components(separatedBy:"\\")
        let domain = parts.count > 1 ? parts[0] : ""
        let username = parts.last!
        DispatchQueue.global(qos:.userInteractive).async { [self] in
            let result = desk_run(self.handle, pc.host, Int32(pc.port)!, username, domain, password,
                                  Int32(display.width), Int32(display.height), Int32(display.scale),
                                  Int32(pc.quality), pc.clipboard ? 1 : 0,
                                  pc.showWallpaper ? 1 : 0, pc.audioOutput.mode)
            DispatchQueue.main.async { self.end(result) }
        }
    }

    private func showDesktop() {
        guard !closed else { return }
        desktop = Desktop(self)
        started?()
        started = nil
    }

    func deactivate() {
        desktop?.releaseAll()
        isActive = false
        timer?.invalidate()
        timer = nil
    }

    func activate() {
        guard !closed, !isActive else { return }
        isActive = true
        // Never automatically send text copied in another tab. An explicit paste
        // may still transfer it, or a new local copy will replace it.
        if pc.clipboard {
            let count = pasteboard.changeCount
            if pasteID != count { deferredPaste = true; pasteID = count }
        }
        _ = frames.sample()
        last = ProcessInfo.processInfo.systemUptime
        let t = Timer(timeInterval:0.18,repeats:true) { [weak self] _ in self?.tick() }
        RunLoop.main.add(t, forMode:.common)
        timer = t
    }

    // Ignore intermediate sizes from full-screen transitions, live resizing and tab switches.
    private func matchDisplay(_ now: TimeInterval) {
        guard pc.resolution == PC.matchDisplay, let view = desktop, let window = view.window,
              !window.isMiniaturized, !view.inLiveResize, !view.bounds.isEmpty,
              let handle, !closed, isActive else { candidate = nil; return }
        let target = DisplayRequest(points:view.bounds.size,backing:window.backingScaleFactor)
        if target == lastDisplay {
            candidate = nil
            // Windows can ignore a layout while the logon screen is active.
            // Retry once after startup, never loop on an unsupported desktop.
            if view.size == CGSize(width:target.width,height:target.height) {
                retryDisplayAt = nil
                return
            }
            guard let deadline = retryDisplayAt, now >= deadline else { return }
            retryDisplayAt = nil
        } else {
            guard candidate == target else { candidate = target; changedAt = now; return }
            guard now-changedAt >= 0.5 else { return }
            lastDisplay = target
            candidate = nil
            retryDisplayAt = now + 3
        }
        desk_display(handle,Int32(target.width),Int32(target.height),Int32(target.scale))
    }

    private func tick() {
        pollClipboard()
        let now = ProcessInfo.processInfo.systemUptime
        matchDisplay(now)
        guard let view = desktop, now-last >= 1 else { return }
        let sample = frames.sample()
        let fps = Int((Double(sample.shown)/(now-last)).rounded())
        let updates = Int((Double(sample.received)/(now-last)).rounded())
        let merged = Int((Double(sample.merged)/(now-last)).rounded())
        let dropped = Int((Double(sample.discarded)/(now-last)).rounded())
        last = now
        var status = fps > 0 || updates > 0 ? "更新 \(updates)/s  显示 \(fps) FPS" : "等待画面更新"
        if view.window?.occlusionState.contains(.visible) != true {
            status = "后台 · 更新 \(updates)/s"
        } else if merged + dropped > 0 {
            status += "  合并 \(merged)/s  未呈现 \(dropped)/s"
        }
        let match = view.pixelMatched ? "  1∶1" : ""
        let size = "\(Int(view.size.width)) × \(Int(view.size.height))\(match)"
        view.window?.title = [pc.title, size, sample.codec, status].compactMap { $0 }.joined(separator:"   ·   ")
    }

    func pasteClipboard() {
        pollClipboard(force:deferredPaste)
    }

    private func pollClipboard(force: Bool = false, excluding: String? = nil) {
        guard !closed, pc.clipboard, !clipboardPaused, isActive || excluding != nil, let handle else { return }
        let pb = pasteboard
        guard force || pasteID != pb.changeCount else { return }
        pasteID = pb.changeCount
        deferredPaste = false
        let hidden = pb.types?.contains { $0.rawValue == "org.nspasteboard.ConcealedType" } ?? false
        let value = hidden ? "" : (pb.string(forType:.string) ?? "")
        if value == excluding { desk_text(handle,nil,0); return }
        let text = value.replacingOccurrences(of:"\r\n", with:"\n").replacingOccurrences(of:"\n", with:"\r\n")
        guard text.utf16.count <= 1048576 else { desk_text(handle,nil,0); return }
        Array(text.utf16).withUnsafeBufferPointer { desk_text(handle,$0.baseAddress,Int32($0.count)) }
    }
    func receiveClipboard(_ text: String) {
        guard !closed, isActive, pc.clipboard, !clipboardPaused, !text.isEmpty else { return }
        let pb = pasteboard
        guard pasteID == pb.changeCount else { pollClipboard(); return }
        pb.clearContents()
        pb.setString(text.replacingOccurrences(of:"\r\n",with:"\n"),forType:.string)
        pasteID = pb.changeCount
        deferredPaste = false
    }

    // User-initiated disconnects only. Cancellation, network errors and
    // application cleanup must never send a power shortcut.
    func disconnect() {
        guard !closed else { return }
        let keys = pc.disconnectPower.shortcut
        guard let handle, desktop != nil, !keys.isEmpty else { stop(); return }
        deactivate()
        closed = true
        for key in keys { desk_key(handle,key,1,0) }
        for key in keys.reversed() { desk_key(handle,key,0,0) }
        desk_close_after_input(handle)
    }

    func stop() {
        guard !closed else { return }
        deactivate()
        closed = true
        if let h = handle { desk_close(h) }
    }
    private func end(_ code: Int32) {
        let cancelled = closed
        deactivate()
        closed = true
        desktop = nil
        var reason = ""
        if !cancelled && code != 0 {
            switch code {
            case 0x20004,0x20005: reason = "找不到电脑，请检查主机名或使用局域网 IP。"
            case 0x20009,0x20014,0x20015,0x2001b: reason = "登录失败。请使用 Windows 账户密码，不能使用 PIN。"
            case 0x2000a,0x20016,0x2001a: reason = "此账户没有远程桌面登录权限。"
            case 0x20008:
                switch certDecision {
                case 0: reason = "已取消证书确认，未登录远程电脑。"
                case 1: reason = "记住证书时连接失败。核对指纹后可试“仅本次连接”。"
                case 2: reason = "已确认本次证书，但 TLS 握手未完成。"
                default: reason = "未能建立 TLS 连接，尚未进入账户登录。"
                }
            case 0x2000c: reason = "无法协商安全连接，请检查 Windows 网络级别身份验证设置。"
            case 0x20006:
                reason = "无法连接 \(pc.host):\(pc.port)。请确认电脑已唤醒、地址未变，且远程桌面端口可达。"
            case 0x2000d: reason = "远程桌面传输中断，请检查网络和远程桌面服务。"
            default: reason = String(cString:desk_error(code))
            }
            reason += String(format:"  (0x%08X)",code)
        }
        started = nil
        finished?(reason)
    }
}
