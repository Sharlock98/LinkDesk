import AppKit

private final class GameLabel: NSView {
    private let text = NSTextField(labelWithString:"")
    init(_ size:CGFloat) {
        super.init(frame:.zero)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.withAlphaComponent(0.73).cgColor
        layer?.cornerRadius = 9
        text.textColor = .white
        text.font = .monospacedDigitSystemFont(ofSize:size,weight:.medium)
        text.maximumNumberOfLines = 2
        addSubview(text)
    }
    required init?(coder:NSCoder) { fatalError() }
    override func hitTest(_ point:NSPoint) -> NSView? { nil }
    func show(_ string:String) {
        text.stringValue = string
        text.sizeToFit()
        text.setFrameOrigin(NSPoint(x:12,y:8))
        setFrameSize(NSSize(width:text.frame.width+24,height:text.frame.height+16))
        superview?.needsLayout = true
    }
}

final class GameScreen: NSView {
    let renderer: GameRenderer
#if LINKDESK_GAME_MONITOR
    let input = GameInput { _ in }
#else
    let input = GameInput()
#endif
    private let pad = GamePad()
    private let hud = GameLabel(12)
    private let note = GameLabel(13)
    private let shortcuts: GameShortcutBar
    private var resumeCapture = false
    private var hintID = 0
    private var captured = false
    private var running = false
    private var relative: Bool
    private var smoothing: Bool
    private var videoSize: CGSize
    private var codec = ""
    private var audioFailed = false
    private var poor = false
    private var gapSeconds = 0
    private var noVideo = 0
    private(set) var report = GamePlaybackReport()
    var onSample: ((GameSample) -> Void)?
    var onEnd: ((String) -> Void)?
    var lowerRate: (() -> Void)?
    var onToggle: ((Bool,Bool,Bool) -> Void)?

    init(_ renderer:GameRenderer, _ profile:GameProfile, defaults:UserDefaults = .standard) {
        self.renderer = renderer
        shortcuts = GameShortcutBar(defaults:defaults)
        relative = profile.relativeMouse
        smoothing = profile.smoothing
        renderer.setSmoothing(smoothing)
        videoSize = CGSize(width:profile.size.width,height:profile.size.rawValue)
        super.init(frame:.zero)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        layer?.addSublayer(renderer.layer)
        addSubview(hud)
        addSubview(note)
        addSubview(shortcuts)
        hud.isHidden = !profile.stats
        note.isHidden = true
        autoresizingMask = [.width,.height]
    }
    required init?(coder:NSCoder) { fatalError() }
    override var acceptsFirstResponder: Bool { true }
    override var isFlipped: Bool { true }
    override func layout() {
        super.layout()
        let scale = min(bounds.width/videoSize.width,bounds.height/videoSize.height)
        let rect = CGRect(x:(bounds.width-videoSize.width*scale)/2,y:(bounds.height-videoSize.height*scale)/2,
                          width:videoSize.width*scale,height:videoSize.height*scale)
        if renderer.layer.frame != rect { renderer.layer.frame = rect }
        if renderer.layer.drawableSize != videoSize { renderer.layer.drawableSize = videoSize }
        hud.setFrameOrigin(.init(x:15,y:15))
        note.setFrameOrigin(.init(x:max(8,(bounds.width-note.frame.width)/2),
                                  y:bounds.height-note.frame.height-22))
        if !shortcuts.isHidden { positionShortcuts() }
    }
    private func positionShortcuts() {
        shortcuts.update(locked:resumeCapture,stats:!hud.isHidden,smooth:smoothing,
                         fullscreen:window?.styleMask.contains(.fullScreen) == true)
        shortcuts.place(in:bounds,video:renderer.layer.frame)
    }
    private func showShortcuts(_ show:Bool) {
        guard show == shortcuts.isHidden else { return }
        if show {
            resumeCapture = captured
            unlockMouse()
            note.isHidden = true
            positionShortcuts()
            shortcuts.reveal()
        } else {
            shortcuts.dismiss()
            if resumeCapture { lockMouse(silent:true) }
            resumeCapture = false
        }
    }
    func format(_ value:String, width:Int, height:Int) {
        codec = value
        videoSize = CGSize(width:width,height:height)
        needsLayout = true
    }
    func showHint(_ text:String, seconds:Double = 4) {
        guard shortcuts.isHidden else { return }
        hintID += 1
        let id = hintID
        note.show(text)
        note.isHidden = false
        DispatchQueue.main.asyncAfter(deadline:.now()+seconds) { [weak self] in
            if self?.hintID == id { self?.note.isHidden = true }
        }
    }

    func start() {
        running = true
        _ = renderer.counters.sample()
        updateVisibility()
#if LINKDESK_GAME_MONITOR
        window?.ignoresMouseEvents = true
#else
        if window?.isKeyWindow == true { pad.activate() }
#endif
        showHint((relative ? "点按画面锁定鼠标" : "当前使用桌面指针") + "   ·   按住 ⌘ 查看快捷键，可拖动提示条",seconds:4)
    }
    func stop() {
        release()
        pad.release()
        running = false
        renderer.setVisible(false)
    }
    func updateVisibility() {
        renderer.setVisible(running && window?.occlusionState.contains(.visible) == true)
    }
    func setPoor(_ value:Bool) { poor = value }
    func setAudioError() { audioFailed = true }
    func tick() {
        guard running else { return }
#if !LINKDESK_GAME_MONITOR
        if window?.isKeyWindow == true { pad.check() }
#endif
        let s = renderer.counters.sample()
        onSample?(s)
        report.observe(s,visible:window?.occlusionState.contains(.visible) == true)
        let delayed = poor || s.gaps > 0.02
        gapSeconds = delayed ? gapSeconds+1 : 0
        if gapSeconds == 3 || gapSeconds == 20 {
            showHint("网络波动较大   ·   ⇧⌘L 降低码率并重连",seconds:6)
        }
        if window?.occlusionState.contains(.visible) == true {
            // When the window is being captured the compositor may stop
            // reporting presentations, even though it consumes the drawables.
            noVideo = s.submitted == 0 && s.displayed == 0 ? noVideo+1 : 0
            if noVideo == 8 {
                onEnd?(s.decoded > 0 ? "视频已解码，Metal 未能显示画面。请重新连接。" :
                    "没有收到可显示的画面。请检查 Windows 本机桌面与显示器，或切换到 H.264。")
                return
            }
        } else { noVideo = 0 }
        updateHUD(s)
    }
    func updateHUD(_ s:GameSample) {
        guard !hud.isHidden else { return }
        var rtt:UInt32 = 0, jitter:UInt32 = 0
        let net = LiGetEstimatedRttInfo(&rtt,&jitter) ? "RTT \(rtt) ms  ±\(jitter)" : "RTT –"
        let pacing = smoothing ? "平滑 \(renderer.bufferMs) ms" : "低延迟"
        let decoded = Int((Double(s.decoded)/s.elapsed).rounded())
        let submitted = Int((Double(s.submitted)/s.elapsed).rounded())
        let header = "\(codec)  \(Int(videoSize.height))p    接收 \(s.incoming)   解码 \(decoded)   提交 \(submitted)   显示 \(s.fps) FPS    \(net)    \(pacing)"
        let detail = String(format:"%.1f Mbps    解码 %.1f ms    到屏 %.1f ms    缺帧 %.1f%%    最长收帧间隔 %.0f ms",
                            s.mbps,s.averageDecode,s.averageWait,s.gaps*100,s.longestArrivalMs)
        hud.show(header + "\n" + detail + (audioFailed ? "   音频不可用" : ""))
    }

    func release() {
        resumeCapture = false
        shortcuts.dismiss()
        input.release()
        pad.suspend()
        unlockMouse()
    }
    private func unlockMouse() {
        if captured {
            CGAssociateMouseAndMouseCursorPosition(1)
            NSCursor.unhide()
            captured = false
        }
    }
    private func lockMouse(silent:Bool = false) {
        guard !captured, shortcuts.isHidden, running, window?.isKeyWindow == true else { return }
        guard CGAssociateMouseAndMouseCursorPosition(0) == .success else {
            relative = false
            showHint("无法锁定鼠标，已切换为桌面指针。")
            return
        }
        NSCursor.hide()
        captured = true
        if !silent { showHint("已锁定鼠标   ·   ⇧⌘M 释放",seconds:2) }
    }
    override func resignFirstResponder() -> Bool { release(); return true }
    override func viewWillMove(toWindow newWindow:NSWindow?) {
        if newWindow == nil { release() }
        super.viewWillMove(toWindow:newWindow)
    }

    func toggleMouse() {
        if !shortcuts.isHidden {
            resumeCapture.toggle()
            relative = resumeCapture
            positionShortcuts()
        } else if captured {
            release()
            relative = false
            showHint("桌面指针   ·   ⇧⌘M 锁定鼠标")
        } else {
            relative = true
            lockMouse()
        }
        onToggle?(!hud.isHidden,relative,smoothing)
    }
    func toggleHUD() {
        hud.isHidden.toggle()
        if !shortcuts.isHidden { positionShortcuts() }
        onToggle?(!hud.isHidden,relative,smoothing)
    }
    func toggleSmoothing() {
        smoothing.toggle()
        renderer.setSmoothing(smoothing)
        if !shortcuts.isHidden { positionShortcuts() }
        showHint(smoothing ? "已开启平滑缓冲，按网络抖动调整   ·   ⇧⌘B 切回低延迟" :
                            "已关闭平滑缓冲，优先响应操作   ·   ⇧⌘B 开启平滑")
        onToggle?(!hud.isHidden,relative,smoothing)
    }
    override func performKeyEquivalent(with event:NSEvent) -> Bool {
        guard running, window?.isKeyWindow == true, event.modifierFlags.contains(.command) else { return false }
        if event.modifierFlags.contains(.shift) {
            switch event.keyCode {
            case 46: if !event.isARepeat { toggleMouse() }; return true
            case 34: if !event.isARepeat { toggleHUD() }; return true
            case 37: if !event.isARepeat { lowerRate?() }; return true
            case 11: if !event.isARepeat { toggleSmoothing() }; return true
            default: break
            }
        }
        if event.keyCode == 13 { onEnd?(""); return true }
        return super.performKeyEquivalent(with:event)
    }
    override func flagsChanged(with e:NSEvent) {
        guard running, window?.isKeyWindow == true else { return }
        input.modifiers(e)
        showShortcuts(e.modifierFlags.contains(.command))
    }
    override func keyDown(with e:NSEvent) {
        guard running, !e.isARepeat, !e.modifierFlags.contains(.command) else { return }
        input.key(e.keyCode,true)
    }
    override func keyUp(with e:NSEvent) { if running { input.key(e.keyCode,false) } }
    private func move(_ e:NSEvent, drag:Bool = false) {
        guard running, shortcuts.isHidden, window?.isKeyWindow == true else { return }
        if captured {
            input.move(x:e.cgEvent?.getDoubleValueField(.mouseEventDeltaX) ?? e.deltaX,
                       y:e.cgEvent?.getDoubleValueField(.mouseEventDeltaY) ?? e.deltaY)
        } else if !relative {
            let point = convert(e.locationInWindow,from:nil)
            if renderer.layer.frame.contains(point) || drag { input.locate(point,rect:renderer.layer.frame,size:videoSize) }
        }
    }
    override func mouseMoved(with e:NSEvent) { move(e) }
    override func mouseDragged(with e:NSEvent) { move(e,drag:true) }
    override func rightMouseDragged(with e:NSEvent) { mouseDragged(with:e) }
    override func otherMouseDragged(with e:NSEvent) { mouseDragged(with:e) }
    override func mouseDown(with e:NSEvent) {
        guard running, shortcuts.isHidden, captured || renderer.layer.frame.contains(convert(e.locationInWindow,from:nil)) else { return }
        window?.makeFirstResponder(self)
        if !captured && relative { lockMouse(); return }
        if !captured { move(e) }
        input.button(e.buttonNumber,true)
    }
    override func rightMouseDown(with e:NSEvent) { mouseDown(with:e) }
    override func otherMouseDown(with e:NSEvent) { mouseDown(with:e) }
    override func mouseUp(with e:NSEvent) { if running { input.button(e.buttonNumber,false) } }
    override func rightMouseUp(with e:NSEvent) { mouseUp(with:e) }
    override func otherMouseUp(with e:NSEvent) { mouseUp(with:e) }
    override func scrollWheel(with e:NSEvent) {
        guard running, shortcuts.isHidden, captured || (!relative && renderer.layer.frame.contains(convert(e.locationInWindow,from:nil))) else { return }
        input.scroll(e.scrollingDeltaY * (e.hasPreciseScrollingDeltas ? 3 : 120))
    }
}
