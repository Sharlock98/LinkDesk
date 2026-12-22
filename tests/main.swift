import AppKit
import Metal

let app = NSApplication.shared
app.setActivationPolicy(.regular)
let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
let domain = "LinkDesk.Tests." + UUID().uuidString
let defaults = UserDefaults(suiteName:domain)!
let passwords = LocalPasswords(root:root)
var pc = PC()
pc.host = "127.0.0.1"
pc.port = CommandLine.arguments[1]
pc.user = "sample"
pc.clipboard = false
let oldRecord = try! JSONEncoder().encode([pc])
precondition(!String(decoding:oldRecord,as:UTF8.self).contains("wallpaper"))
precondition(!String(decoding:oldRecord,as:UTF8.self).contains("audio"))
defaults.set(oldRecord,forKey:"savedPCs")
var model = Connections(defaults:defaults,passwords:passwords)
var workspace = Workspace(model)
precondition(model.pc.showWallpaper && !model.hasPassword)
precondition(model.pc.audioOutput == .mac)
precondition(model.pc.disconnectPower == .keep && model.pc.disconnectPower.shortcut.isEmpty)
for (mode, key) in [(DisconnectPower.sleep,Int32(0x43)),(.delayedSleep,0x44),(.hibernate,0x57)] {
    var target = pc
    target.disconnectPower = mode
    let encoded = try! JSONEncoder().encode(target)
    let decoded = try! JSONDecoder().decode(PC.self,from:encoded)
    precondition(decoded.disconnectPower == mode && mode.shortcut == [0x1d,0x38,0x2a,key])
    target.host = "other"
    precondition(target.disconnectPower == .keep)
    target = decoded
    target.user = "other"
    precondition(target.disconnectPower == .keep)
}
print("Disconnect power preferences, migration and target isolation passed")
var rendered = false
var resized = false

func testHighResolution() {
    let retina = DisplayRequest(points:CGSize(width:1800,height:1058),backing:2)
    precondition(retina.width == 3600 && retina.height == 2116 && retina.scale == 200)
    let external = DisplayRequest(points:CGSize(width:2560,height:1396),backing:1)
    precondition(external.width == 2560 && external.height == 1396 && external.scale == 100)
    let huge = DisplayRequest(points:CGSize(width:5120,height:2880),backing:2)
    precondition(huge.width*huge.height <= 16777216 && huge.width%2 == 0 && huge.height%2 == 0)
    var matched = pc
    matched.resolution = PC.matchDisplay
    matched.quality = 1
    defaults.set(try! JSONEncoder().encode([matched]),forKey:"savedPCs")
    let loaded = Connections(defaults:defaults,passwords:passwords)
    precondition(loaded.pc == matched)
    defaults.set(oldRecord,forKey:"savedPCs")
    precondition(DisplayRequest(pc).width == 1920 && DisplayRequest(pc).height == 1080)
    let session = Session(matched)
    let desktop = Desktop(session)
    precondition(desktop.surface.colorspace?.name == CGColorSpace.sRGB)
    print("Screen matching, profile migration and SDR color space passed")
}

func testFrameDamage() {
    let device = Frames().device
    let w = 192, h = 108, row = 800
    var pixels = [UInt8](repeating:0,count:row*h)
    let pool = (0..<3).map { _ in device.makeBuffer(length:row*h, options:.storageModeShared)! }
    var previous = [Int?](repeating:nil,count:3)
    var damage = FrameDamage()
    // Simulate queued, superseded and out-of-order GPU completions.
    for i in 0..<120 {
        let index = i%13 < 10 ? i%2 : 2
        let x = (i*11)%(w-8), y = (i*7)%(h-8)
        for j in y..<y+8 {
            for n in (j*row+x*4)..<(j*row+(x+8)*4) { pixels[n] = UInt8(i+1) }
        }
        let update = DeskUpdate(x:Int32(x),y:Int32(y),width:8,height:8,codec:nil)
        let r = damage.record(update,width:w,height:h,stride:row,previous:previous[index])
        previous[index] = r.generation
        if i == 2 { precondition(r.region.width < 32 && r.region.height < 32) }
        pixels.withUnsafeBufferPointer { input in
            for rect in r.parts {
                FrameDamage.copy(rect,from:input.baseAddress!,to:pool[index],width:w,stride:row)
            }
            precondition(memcmp(pool[index].contents(),input.baseAddress!,pixels.count) == 0)
        }
    }
    var sparse = FrameDamage()
    let fullUpdate = DeskUpdate(x:0,y:0,width:192,height:108,codec:nil)
    _ = sparse.record(fullUpdate,width:w,height:h,stride:row,previous:nil)
    let rects = [DeskRect(x:0,y:0,width:8,height:8),DeskRect(x:184,y:100,width:8,height:8)]
    rects.withUnsafeBufferPointer { areas in
        var change = fullUpdate
        change.rects = areas.baseAddress
        change.count = Int32(areas.count)
        let r = sparse.record(change,width:w,height:h,stride:row,previous:1)
        precondition(r.parts.count == 2 && r.parts.reduce(0){ $0 + $1.width*$1.height } == 128)
        change.width = 191 // inconsistent bounds, use the original invalidation
        let safe = sparse.record(change,width:w,height:h,stride:row,previous:2)
        precondition(safe.parts == [CGRect(x:0,y:0,width:191,height:108)])
    }
    for _ in 0..<9 {
        _ = sparse.record(DeskUpdate(x:5,y:6,width:2,height:2,codec:nil),width:w,height:h,stride:row,previous:nil)
    }
    let stale = sparse.record(DeskUpdate(x:5,y:6,width:2,height:2,codec:nil),width:w,height:h,stride:row,previous:3)
    precondition(stale.parts == [CGRect(x:0,y:0,width:w,height:h)])
    print("Separate damage, inconsistent region fallback and stale history passed")
    let invalid = DeskUpdate(x:-1,y:0,width:8,height:8,codec:nil)
    let full = damage.record(invalid,width:w,height:h,stride:row,previous:120)
    precondition(full.region == CGRect(x:0,y:0,width:w,height:h))
    let resized = damage.record(DeskUpdate(x:0,y:0,width:1,height:1,codec:nil),
                                width:100,height:216,stride:400,previous:full.generation)
    precondition(resized.region == CGRect(x:0,y:0,width:100,height:216))
    print("120 partial frames matched full copies, including skipped buffers and padded rows")
}

func testClipboardFocus() {
    let pasteboard = NSPasteboard.withUniqueName()
    defer { pasteboard.releaseGlobally() }
    let first = Session(PC(),pasteboard:pasteboard)
    let second = Session(PC(),pasteboard:pasteboard)
    first.activate()
    first.receiveClipboard("第一台")
    second.receiveClipboard("后台")
    precondition(pasteboard.string(forType:.string) == "第一台")
    first.clipboardPaused = true
    first.receiveClipboard("暂停期间")
    precondition(pasteboard.string(forType:.string) == "第一台")
    first.clipboardPaused = false
    first.deactivate()
    second.activate()
    second.receiveClipboard("第二台")
    first.receiveClipboard("过期内容")
    precondition(pasteboard.string(forType:.string) == "第二台")
    second.deactivate()
    print("Inactive clipboard updates ignored on isolated pasteboard")
}

func finish(_ status: Int32) -> Never {
    defaults.removePersistentDomain(forName:domain)
    try? FileManager.default.removeItem(at:root)
    exit(status)
}
func testTabs(_ first: Session, cancelWait: Bool = true) {
    precondition(model.sessions == [first] && first.isActive)
    model.addTab()
    precondition(!first.isActive && first.desktop?.window == nil && model.active == nil)
    var second = PC()
    second.host = pc.host
    second.port = CommandLine.arguments[3]
    second.user = pc.user
    second.alias = "第二台电脑"
    second.clipboard = false
    second.audioOutput = .off
    second.resolution = 0
    model.select(second)
    model.password = "sample"
    model.connect()
    guard let other = model.pending else { finish(7) }
    let onStart = other.started
    let onEnd = other.finished
    let onWait = other.waiting
    var sawWait = false
    var cancelledAt: TimeInterval?
    other.waiting = { deadline in
        onWait?(deadline)
        precondition(model.retryDeadline == deadline && model.busy)
        guard let deadline else { return }
        precondition(!sawWait && deadline.timeIntervalSinceNow > 0 && deadline.timeIntervalSinceNow <= 45)
        sawWait = true
        if cancelWait {
            cancelledAt = ProcessInfo.processInfo.systemUptime
            model.connect() // Same action as the Cancel button.
        } else {
            try! Data().write(to:URL(fileURLWithPath:CommandLine.arguments[4]))
        }
    }
    other.started = { [weak other] in
        precondition(!cancelWait && sawWait && model.retryDeadline == nil)
        print("Delayed RDP listener connected without a second click")
        onStart?()
        guard let other else { finish(8) }
        precondition(model.sessions == [first,other] && model.active === other)
        precondition(first.desktop?.window == nil && other.desktop?.window === workspace.window)
        precondition(workspace.window.firstResponder === other.desktop)
        DispatchQueue.main.asyncAfter(deadline:.now()+0.45) {
            precondition(other.desktop?.size == CGSize(width:1280,height:720))
            model.cycle(-1)
            precondition(model.active === first && first.isActive && !other.isActive)
            precondition(first.desktop?.window === workspace.window && other.desktop?.window == nil)
            model.show(nil)
            model.select(second)
            model.connect()
            precondition(model.active === other && model.pending == nil && model.sessions.count == 2)
            first.desktop?.chord([desk_scan(5)]) // Inactive: must have no effect.
            model.active?.desktop?.chord([desk_scan(5)])
            DispatchQueue.main.asyncAfter(deadline:.now()+0.6) {
                precondition(first.desktop?.size == CGSize(width:1920,height:1080))
                precondition(other.desktop?.size == CGSize(width:800,height:600))
                workspace.closeCurrent()
            }
        }
    }
    other.finished = { error in
        onEnd?(error)
        if cancelWait {
            precondition(sawWait && error.isEmpty && !model.busy && model.retryDeadline == nil)
            precondition(ProcessInfo.processInfo.systemUptime - cancelledAt! < 1.5)
            precondition(model.sessions == [first] && !passwords.contains(second))
            print("Wake wait cancelled immediately, other tab preserved")
            model.show(first)
            DispatchQueue.main.async { testTabs(first,cancelWait:false) }
            return
        }
        precondition(error.isEmpty && model.sessions == [first] && model.active === first)
        precondition(workspace.window.firstResponder === first.desktop)
        model.remove(second)
        first.desktop?.chord([desk_scan(5)])
        DispatchQueue.main.asyncAfter(deadline:.now()+0.6) {
            precondition(first.desktop?.size == CGSize(width:800,height:600))
            print("Concurrent RDP tabs, input isolation, reuse and independent close passed")
            workspace.closeCurrent()
        }
    }
}
private final class MenuProbe: NSObject {
    var calls = 0
    @objc func shortcut() { calls += 1 }
}

func testCommandShortcuts(_ desktop: Desktop) {
    let window = workspace.window
    precondition(window.firstResponder === desktop)
    if !window.isKeyWindow { window.makeKey() }
    let probe = MenuProbe()
    let previous = app.mainMenu
    let menu = NSMenu()
    let submenu = NSMenu(title:"Test")
    menu.addItem(NSMenuItem())
    menu.items[0].submenu = submenu
    let keys: [(UInt16,String)] = [(13,"w"),(17,"t"),(12,"q"),(4,"h"),(46,"m"),
                                    (18,"1"),(25,"9"),(8,"c"),(9,"v"),(0,"a"),(1,"s")]
    for (_,name) in keys {
        submenu.addItem(withTitle:name,action:#selector(MenuProbe.shortcut),keyEquivalent:name).target = probe
    }
    app.mainMenu = menu
    defer { app.mainMenu = previous }

    func event(_ code: UInt16, _ name: String, _ flags: NSEvent.ModifierFlags, _ type: NSEvent.EventType = .keyDown) -> NSEvent {
        NSEvent.keyEvent(with:type,location:.zero,modifierFlags:flags,timestamp:ProcessInfo.processInfo.systemUptime,
                         windowNumber:window.windowNumber,context:nil,characters:name,
                         charactersIgnoringModifiers:name,isARepeat:false,keyCode:code)!
    }
    // Hold left Command across several menu equivalents, without corresponding key-ups.
    desktop.flagsChanged(with:event(55,"",.command,.flagsChanged))
    for (code,name) in keys { app.sendEvent(event(code,name,.command)) }
    desktop.flagsChanged(with:event(55,"",[],.flagsChanged))
    precondition(probe.calls == 0, "An application shortcut intercepted a remote Command combination")
    // Right Command, Shift, Option and overlapping Control must not duplicate or stick Ctrl.
    desktop.flagsChanged(with:event(54,"",.command,.flagsChanged))
    app.sendEvent(event(33,"{",[.command,.shift]))
    app.sendEvent(event(30,"}",[.command,.shift]))
    app.sendEvent(event(2,"d",[.command,.option]))
    app.sendEvent(event(3,"f",[.command,.control]))
    desktop.flagsChanged(with:event(54,"",.control,.flagsChanged))
    desktop.flagsChanged(with:event(59,"",[],.flagsChanged))
    app.sendEvent(event(13,"w",.command))
    window.makeFirstResponder(nil)
    precondition(!desktop.performKeyEquivalent(with:event(13,"w",.command)))
    precondition(window.makeFirstResponder(desktop))
    print("Remote Command shortcuts bypassed AppKit menus only while the desktop had focus")
}

func runConnection(round: Int) {
    if round == 0 {
        model.password = "sample"
        model.save()
        precondition(!passwords.contains(pc), "Saving settings must not store the password")
    } else if round == 1 {
        workspace.window.orderOut(nil)
        model = Connections(defaults:defaults,passwords:LocalPasswords(root:root))
        workspace = Workspace(model)
        workspace.window.makeKeyAndOrderFront(nil)
        precondition(model.hasPassword && model.password.isEmpty && model.canConnect)
        model.pc.showWallpaper = false
        model.pc.quality = 1
        model.pc.audioOutput = .windows
        model.pc.disconnectPower = .delayedSleep
    } else {
        // Only the localhost sample peer sees this deliberately invalid test credential.
        model.password = "invalid-test-secret"
    }
    model.connect()
    guard let session = model.pending else { print(model.message); finish(3) }
    session.waiting = { _ in preconditionFailure("Online host or incorrect password must not trigger a wake wait") }
    let onStart = session.started
    let onEnd = session.finished
    session.started = { [weak session] in
        onStart?()
        precondition(round < 2 && model.hasPassword)
        precondition((try? passwords.read(pc)) == "sample")
        if round == 1 {
            DispatchQueue.main.asyncAfter(deadline:.now()+0.4) { testTabs(session!) }
            return
        }
        DispatchQueue.main.asyncAfter(deadline:.now()+0.6) {
            guard let desktop = session?.desktop, let shown = session?.frames.sample().shown else { finish(4) }
            print("Metal presented", shown, "frame(s), size",desktop.size)
            let layerFrame = desktop.surface.frame
            precondition(desktop.bounds.contains(layerFrame) && !layerFrame.isEmpty)
            precondition(abs(layerFrame.midY-desktop.bounds.midY) < 1 && abs(layerFrame.midX-desktop.bounds.midX) < 1)
            rendered = shown > 0 && desktop.size.width > 0
            model.openTransfers?(session!.pc)
            guard let panel = NSApp.windows.first(where:{ $0.title.contains("SFTP") && $0.isVisible }) else { finish(8) }
            DispatchQueue.main.asyncAfter(deadline:.now()+0.15) {
                // WindowServer can keep the test process in the background.
                if !panel.isKeyWindow { panel.makeKey() }
                precondition(model.transferFocused && session?.clipboardPaused == true)
                if NSApp.keyWindow === panel { workspace.closeCurrent() }
                else { panel.performClose(nil) }
                precondition(!panel.isVisible && model.active === session && session?.isActive == true)
                workspace.window.makeKeyAndOrderFront(nil)
                if !workspace.window.isKeyWindow { workspace.window.makeKey() }
                precondition(!model.transferFocused && session?.clipboardPaused == false)
                print("Transfer window focus, clipboard pause and independent close passed")
                testCommandShortcuts(desktop)
            }
            desktop.chord([desk_scan(5)])
        }
        DispatchQueue.main.asyncAfter(deadline:.now()+1.4) {
            resized = session?.desktop?.size == CGSize(width:800,height:600)
            print("Resized to 800x600:",resized)
            session?.stop()
        }
    }
    session.finished = { [weak session] error in
        onEnd?(error)
        guard session?.desktop == nil, model.sessions.isEmpty, model.active == nil,
              !model.busy, model.message == error else { finish(5) }
        if round < 2 {
            guard error.isEmpty else { print(error); finish(6) }
            print(round == 0 ? "Saved after login" : "Reconnected using app-local password")
            DispatchQueue.main.async { runConnection(round:round+1) }
            return
        }
        precondition(!error.isEmpty && (try? passwords.read(pc)) == "sample")
        let restored = Connections(defaults:defaults,passwords:passwords)
        precondition(!restored.pc.showWallpaper && restored.pc.audioOutput == .windows)
        var second = PC()
        second.host = "localhost"
        second.user = "sample"
        second.audioOutput = .off
        restored.select(second)
        restored.save()
        let profiles = Connections(defaults:defaults,passwords:passwords).records
        precondition(profiles.map(\.audioOutput) == [.off, .windows])
        var other = pc
        other.port = "3390"
        precondition(!passwords.contains(other))
        other = pc
        other.user += "-other"
        precondition(!passwords.contains(other))
        other = pc
        other.host = "localhost"
        precondition(!passwords.contains(other))
        let sentinel = "synthetic-测试-" + UUID().uuidString
        try! passwords.save(sentinel, for:pc)
        precondition((try? passwords.read(pc)) == sentinel)
        let dir = root.appendingPathComponent("Passwords")
        for file in try! FileManager.default.contentsOfDirectory(at:dir,includingPropertiesForKeys:nil) {
            let attributes = try! FileManager.default.attributesOfItem(atPath:file.path)
            precondition(attributes[.posixPermissions] as? Int == 0o600)
            let data = try! Data(contentsOf:file)
            precondition(data.range(of:Data(sentinel.utf8)) == nil)
            if file.pathExtension == "sealed" {
                try! Data(data.dropLast()).write(to:file)
                precondition((try? passwords.read(pc)) == nil)
            }
        }
        model.forgetPassword()
        precondition(!model.hasPassword && !passwords.contains(pc))
        try! passwords.save(sentinel,for:pc)
        model.remove(pc)
        precondition(!passwords.contains(pc) && model.records.isEmpty)
        print("Failed-login protection, account isolation, encrypted storage, update and removal passed")
        finish(rendered && resized ? 0 : 1)
    }
}
DispatchQueue.main.async {
    testHighResolution()
    testFrameDamage()
    testClipboardFocus()
    workspace.window.makeKeyAndOrderFront(nil)
    NSApp.activate(ignoringOtherApps:true)
    runConnection(round:0)
}
DispatchQueue.main.asyncAfter(deadline:.now()+55) { finish(2) }
app.run()
