import AppKit
import QuartzCore

// Exercise the public decoded-frame path. No credentials, clipboard or RDP peer.
let app = NSApplication.shared
app.setActivationPolicy(.regular)
var pc = PC()
pc.clipboard = false
let session = Session(pc)
let view = Desktop(session)
let window = NSWindow(contentRect:NSRect(x:0,y:0,width:1400,height:788),
                      styleMask:[.titled],backing:.buffered,defer:false)
window.title = "LinkDesk · 4K / 60 Hz · 本地显示测试"
window.contentView = view
window.collectionBehavior = [.moveToActiveSpace]
window.center()
let w = 3840, h = 2160
let count = 240
let fps = 60.0
let frames = session.frames
let burst = CommandLine.arguments.contains("--burst")
func feed() {
    let pixels = UnsafeMutablePointer<UInt32>.allocate(capacity:w*h)
    defer { pixels.deallocate() }
    pixels.initialize(repeating:0xff182132,count:w*h)
    let start = CACurrentMediaTime()
    var costs = [Double]()
    for i in 0..<count {
        let index = burst ? (i & ~1) : i
        let delay = start + Double(index)/fps - CACurrentMediaTime()
        if delay > 0 { Thread.sleep(forTimeInterval:delay) }
        // Move one stripe. Mark the whole source dirty to model a full-screen stream.
        for y in 0..<h {
            let offset = y*w
            pixels.advanced(by:offset+((i+count-1)%count)*16).update(repeating:0xff182132,count:16)
            pixels.advanced(by:offset+i*16).update(repeating:0xff70b3ff,count:16)
        }
        let t = CACurrentMediaTime()
        frames.submit(UnsafeRawPointer(pixels).assumingMemoryBound(to:UInt8.self),w,h,w*4,
                      DeskUpdate(x:0,y:0,width:Int32(w),height:Int32(h),codec:nil))
        costs.append((CACurrentMediaTime()-t)*1000)
    }
    let elapsed = CACurrentMediaTime()-start+1/fps
    let p95 = costs.sorted()[Int(Double(count)*0.95)]
    DispatchQueue.main.asyncAfter(deadline:.now()+0.3) {
        guard window.occlusionState.contains(.visible) else {
            print("Test window obscured. Keep it in the visible Space for the full run.")
            exit(3)
        }
        let s = frames.sample()
        print("4K", burst ? "paired" : "steady","source",s.received,"shown",s.shown,"merged",s.merged,"discarded",s.discarded,
              "presentations per source second",String(format:"%.1f",Double(s.shown)/elapsed),
              "p95 submit ms",String(format:"%.2f",p95))
        exit(s.received == count && s.shown > 0 ? 0 : 1)
    }
}
DispatchQueue.main.async {
    NSApp.activate(ignoringOtherApps:true)
    window.makeKeyAndOrderFront(nil)
    window.orderFrontRegardless()
    session.activate()
    // Session.sample() is not drained by its timer until session.desktop is assigned.
    DispatchQueue.global(qos:.userInteractive).asyncAfter(deadline:.now()+0.5) { feed() }
}
DispatchQueue.main.asyncAfter(deadline:.now()+12) { exit(2) }
app.run()
