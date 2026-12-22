import AppKit

/// Local, non-activating shortcut guide above the Metal video layer.
final class GameShortcutBar: NSView {
    private let defaults: UserDefaults
    private static let positionKey = "Game.shortcutPosition"
    private var anchor: CGPoint?
    private var grab: CGPoint?
    private var area = CGRect.zero
    private var home = CGPoint.zero
    private var columns = 6
    private let keys = ["⇧⌘M","⇧⌘I","⇧⌘B","⇧⌘L","⌃⌘F","⌘W"]
    private var titles: [String] = []

    init(defaults:UserDefaults) {
        self.defaults = defaults
        if let pair = defaults.array(forKey:Self.positionKey) as? [Double],
           pair.count == 2, pair.allSatisfy({ (0...1).contains($0) }) {
            anchor = CGPoint(x:pair[0],y:pair[1])
        }
        super.init(frame:.zero)
        wantsLayer = true
        isHidden = true
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityHelp("拖动调整位置，双击复位，松开 Command 收起")
    }
    required init?(coder:NSCoder) { fatalError() }
    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    func update(locked:Bool, stats:Bool, smooth:Bool, fullscreen:Bool) {
        let items = [locked ? "释放鼠标" : "锁定鼠标", stats ? "隐藏统计" : "显示统计",
                     smooth ? "低延迟" : "平滑缓冲", "降码率", fullscreen ? "退出全屏" : "全屏", "断开"]
        guard titles != items else { return }
        titles = items
        setAccessibilityLabel(zip(keys,titles).map { $0 + " " + $1 }.joined(separator:"，"))
        needsDisplay = true
    }

    // Anchor in the usable travel range, not in screen pixels. This keeps the
    // entire bar reachable across fullscreen, window and display changes.
    func place(in bounds:CGRect, video:CGRect) {
        columns = bounds.width >= 848 ? 6 : 3
        let size = CGSize(width:CGFloat(columns)*132+32,height:columns == 6 ? 44 : 78)
        let safe = bounds.insetBy(dx:8,dy:6)
        area = CGRect(x:safe.minX,y:safe.minY,width:max(0,safe.width-size.width),
                      height:max(0,safe.height-size.height))
        let band = max(0,bounds.maxY-video.maxY)
        let inset = band >= size.height ? (band-size.height)/2 : (band > 0 ? 6 : 12)
        home = CGPoint(x:(bounds.midX-size.width/2).rounded(),y:(bounds.maxY-size.height-inset).rounded())
        let origin = anchor.map { CGPoint(x:area.minX+$0.x*area.width,y:area.minY+$0.y*area.height) } ?? home
        let next = CGRect(origin:CGPoint(x:origin.x.rounded(),y:origin.y.rounded()),size:size)
        if frame != next { frame = next; needsDisplay = true }
    }

    func reveal() {
        guard isHidden else { return }
        isHidden = false
        window?.invalidateCursorRects(for:self)
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        let rise = CABasicAnimation(keyPath:"transform.translation.y")
        rise.fromValue = anchor == nil ? (superview?.bounds.maxY ?? frame.maxY)-frame.minY : 10
        rise.toValue = 0
        let fade = CABasicAnimation(keyPath:"opacity")
        fade.fromValue = 0
        fade.toValue = 1
        for animation in [rise,fade] {
            animation.duration = 0.18
            animation.timingFunction = CAMediaTimingFunction(name:.easeOut)
            layer?.add(animation,forKey:animation.keyPath)
        }
    }
    func dismiss() {
        guard !isHidden else { return }
        finishDrag()
        isHidden = true
        window?.invalidateCursorRects(for:self)
    }
    override func resetCursorRects() { addCursorRect(bounds,cursor:.openHand) }
    override func mouseDown(with event:NSEvent) {
        guard !isHidden else { return }
        layer?.removeAllAnimations()
        if event.clickCount == 2 {
            anchor = nil
            defaults.removeObject(forKey:Self.positionKey)
            setFrameOrigin(home)
            return
        }
        grab = convert(event.locationInWindow,from:nil)
        NSCursor.closedHand.set()
    }
    override func mouseDragged(with event:NSEvent) {
        guard let grab, let parent = superview else { return }
        let p = parent.convert(event.locationInWindow,from:nil)
        let x = min(area.maxX,max(area.minX,p.x-grab.x))
        let y = min(area.maxY,max(area.minY,p.y-grab.y))
        anchor = CGPoint(x:(x-area.minX)/max(1,area.width),y:(y-area.minY)/max(1,area.height))
        setFrameOrigin(CGPoint(x:x.rounded(),y:y.rounded()))
    }
    override func mouseUp(with event:NSEvent) { finishDrag() }
    private func finishDrag() {
        guard grab != nil else { return }
        grab = nil
        if let anchor { defaults.set([Double(anchor.x),Double(anchor.y)],forKey:Self.positionKey) }
        NSCursor.arrow.set()
        window?.invalidateCursorRects(for:self)
    }

    override func draw(_ dirtyRect:NSRect) {
        let outline = NSBezierPath(roundedRect:bounds.insetBy(dx:0.5,dy:0.5),xRadius:13,yRadius:13)
        NSColor(srgbRed:0.075,green:0.088,blue:0.115,alpha:0.96).setFill()
        outline.fill()
        NSColor(white:1,alpha:0.21).setStroke()
        outline.stroke()
        NSColor(white:1,alpha:0.45).setFill()
        for x in [12,17] {
            for y in [-6,0,6] {
                NSBezierPath(ovalIn:CGRect(x:CGFloat(x),y:bounds.midY+CGFloat(y)-1,width:2.5,height:2.5)).fill()
            }
        }
        let blue = NSColor(srgbRed:0.54,green:0.79,blue:1,alpha:1)
        for (i,title) in titles.enumerated() {
            let x = CGFloat(i%columns)*132+32
            let y = CGFloat(i/columns)*34+22
            let cap = CGRect(x:x,y:y-12,width:51,height:24)
            let path = NSBezierPath(roundedRect:cap,xRadius:6,yRadius:6)
            blue.withAlphaComponent(0.12).setFill()
            path.fill()
            blue.withAlphaComponent(0.22).setStroke()
            path.stroke()
            let key = NSAttributedString(string:keys[i],attributes:[
                .font:NSFont.systemFont(ofSize:13,weight:.semibold),.foregroundColor:blue])
            key.draw(at:CGPoint(x:cap.midX-key.size().width/2,y:y-key.size().height/2))
            let label = NSAttributedString(string:title,attributes:[
                .font:NSFont.systemFont(ofSize:13,weight:.medium),.foregroundColor:NSColor.white])
            label.draw(at:CGPoint(x:cap.maxX+8,y:y-label.size().height/2))
        }
    }
}
