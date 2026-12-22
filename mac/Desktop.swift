import AppKit
import Metal
import QuartzCore

extension DeskUpdate {
    init(x: Int32, y: Int32, width: Int32, height: Int32, codec: UnsafePointer<CChar>?) {
        self.init(x:x, y:y, width:width, height:height, codec:codec, rects:nil, count:0)
    }
}

// Keep distant updates separate. Bound both history and per-frame work, even
// when a peer splits the desktop into thousands of small rectangles.
struct FrameDamage {
    struct Change {
        let generation: Int
        let parts: [CGRect]
        var region: CGRect { parts.reduce(CGRect.null) { $0.union($1) } }
    }
    private var generation = 0
    private var recent = [[CGRect]]()
    private var dimensions = (0,0,0)

    private static func merge(_ rect: CGRect, into parts: inout [CGRect]) {
        for i in parts.indices {
            let old = parts[i]
            let box = old.union(rect)
            if box.width*box.height <= old.width*old.height + rect.width*rect.height + 4096 {
                parts[i] = box
                return
            }
        }
        parts.append(rect)
    }

    mutating func record(_ update: DeskUpdate, width: Int, height: Int, stride: Int,
                         previous: Int?) -> Change {
        let full = CGRect(x:0, y:0, width:width, height:height)
        let box = CGRect(x:Int(update.x), y:Int(update.y),
                         width:Int(update.width), height:Int(update.height))
        var dirty = [CGRect]()
        if dimensions != (width,height,stride) || update.width <= 0 || update.height <= 0 ||
            !full.contains(box) {
            dimensions = (width,height,stride)
            recent.removeAll(keepingCapacity:true)
            dirty = [full]
        } else if let rects = update.rects, (2...64).contains(update.count) {
            for i in 0..<Int(update.count) {
                let r = rects[i]
                let part = CGRect(x:Int(r.x),y:Int(r.y),width:Int(r.width),height:Int(r.height))
                guard r.width > 0, r.height > 0, box.contains(part) else { dirty = [box]; break }
                Self.merge(part,into:&dirty)
                if dirty.count > 12 { dirty = [box]; break }
            }
            if dirty.reduce(CGRect.null, { $0.union($1) }) != box { dirty = [box] }
        } else {
            dirty = [box]
        }
        generation += 1
        if recent.count == 8 { recent.removeFirst() }
        recent.append(dirty)
        guard let previous, previous < generation, generation-previous <= recent.count else {
            return Change(generation:generation,parts:[full])
        }
        var parts = [CGRect]()
        for batch in recent.suffix(generation-previous) {
            for r in batch {
                if r == full { return Change(generation:generation,parts:[full]) }
                Self.merge(r,into:&parts)
                if parts.count > 16 { return Change(generation:generation,parts:[full]) }
            }
        }
        return Change(generation:generation,parts:parts)
    }

    static func copy(_ region: CGRect, from bytes: UnsafePointer<UInt8>, to buffer: MTLBuffer,
                     width: Int, stride: Int) {
        let start = Int(region.minY), end = Int(region.maxY)
        let dest = buffer.contents()
        if Int(region.width) == width {
            memcpy(dest.advanced(by:start*stride), bytes+start*stride, (end-start)*stride)
        } else {
            let left = Int(region.minX)*4, length = Int(region.width)*4
            for y in start..<end {
                let offset = y*stride+left
                memcpy(dest.advanced(by:offset), bytes+offset, length)
            }
        }
    }
}

// Keep at most one unsubmitted desktop. A slow display never builds a FIFO of old frames.
final class Frames {
    final class Frame {
        let buffer: MTLBuffer
        let w, h, row, generation: Int
        weak var owner: Frames?
        init(buffer: MTLBuffer, w: Int, h: Int, row: Int, generation: Int) {
            self.buffer = buffer
            self.w = w
            self.h = h
            self.row = row
            self.generation = generation
        }
        deinit { owner?.reuse(buffer, generation) }
    }
    let device = MTLCreateSystemDefaultDevice()!
    private let lock = NSLock()
    private let producer = NSLock()
    private var latest: Frame?
    private var scheduled = false
    private var pool = [(MTLBuffer,Int)]()
    private var damage = FrameDamage()
    private var shown = 0, received = 0, merged = 0, discarded = 0
    private var codec: String?
    weak var view: Desktop?

    func submit(_ bytes: UnsafePointer<UInt8>, _ w: Int, _ h: Int, _ row: Int, _ update: DeskUpdate) {
        guard (1...8192).contains(w), (1...8192).contains(h), row >= w*4, row <= 65536 else { return }
        // Never hold the presentation lock during a 33 MB 4K copy. The
        // previous frame stays available to the main thread while we fill a
        // different buffer. Only completed frames can be superseded.
        producer.lock()
        defer { producer.unlock() }
        lock.lock()
        let old = pool.popLast()
        lock.unlock()
        let length = row*h
        let reuse = old?.0.length == length
        let change = damage.record(update,width:w,height:h,stride:row,previous:reuse ? old?.1 : nil)
        guard let buffer = reuse ? old?.0 : device.makeBuffer(length:length, options:.storageModeShared) else { return }
        for rect in change.parts {
            FrameDamage.copy(rect,from:bytes,to:buffer,width:w,stride:row)
        }
        lock.lock()
        received += 1
        if let name = update.codec { codec = String(cString:name) }
        if let pending = latest {
            merged += 1
            // The pending frame has no owner until present() takes it.
            if pool.count < 3 { pool.append((pending.buffer,pending.generation)) }
        }
        latest = Frame(buffer:buffer, w:w, h:h, row:row, generation:change.generation)
        let needsDisplay = !scheduled
        scheduled = true
        lock.unlock()
        if needsDisplay {
            DispatchQueue.main.async { [weak self] in self?.present() }
        }
    }

    private func present() {
        lock.lock()
        let frame = latest
        latest = nil
        scheduled = false
        lock.unlock()
        guard let frame else { return }
        frame.owner = self
        guard let view else {
            DispatchQueue.main.asyncAfter(deadline: .now()+0.05) { [weak self] in
                guard let view = self?.view, view.size == .zero else { return }
                view.render(frame)
            }
            return
        }
        view.render(frame)
    }

    func reuse(_ buffer: MTLBuffer, _ generation: Int) {
        lock.lock()
        if pool.count < 3 { pool.append((buffer,generation)) }
        lock.unlock()
    }
    func displayed() { lock.lock(); shown += 1; lock.unlock() }
    func dropped() { lock.lock(); discarded += 1; lock.unlock() }
    func sample() -> (received: Int, shown: Int, codec: String?, merged: Int, discarded: Int) {
        lock.lock()
        defer { received = 0; shown = 0; merged = 0; discarded = 0; lock.unlock() }
        return (received,shown,codec,merged,discarded)
    }
}

final class Desktop: NSView {
    let surface = CAMetalLayer()
    let frames: Frames
    let gpu: MTLCommandQueue
    weak var session: Session?
    var size = CGSize.zero
    var remoteCursor = NSCursor.arrow
    private var keys = Set<Int32>()
    private var buttons = Set<Int32>()
    private var point = (Int32(0), Int32(0))
    private var deltaX = 0.0, deltaY = 0.0
    override var acceptsFirstResponder: Bool { true }
    override var isFlipped: Bool { true }

    init(_ s: Session) {
        session = s
        frames = s.frames
        gpu = frames.device.makeCommandQueue()!
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        surface.device = frames.device
        surface.pixelFormat = .bgra8Unorm
        // The SDR bitmap already contains display-encoded RGB. Let ColorSync
        // map it to the monitor, including wide-gamut Mac displays.
        surface.colorspace = CGColorSpace(name:CGColorSpace.sRGB)
        surface.isOpaque = true
        surface.framebufferOnly = false
        surface.maximumDrawableCount = 3
        surface.actions = ["bounds": NSNull(), "position": NSNull(), "contents": NSNull()]
        layer?.addSublayer(surface)
        frames.view = self
    }
    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        guard size.width > 0 else { return }
        // Keep coordinates relative to this flipped view, including on Retina displays.
        let backing = window?.backingScaleFactor ?? 1
        let pixels = CGSize(width:bounds.width*backing, height:bounds.height*backing)
        // Ignore tiny rounding margins so a near-perfect fit stays pixel-for-pixel.
        let fit = min(pixels.width/size.width, pixels.height/size.height)
        let scale = fit >= 1 && (fit-1)*min(size.width,size.height) < 2 ? 1 : fit
        let w = (scale*size.width).rounded(), h = (scale*size.height).rounded()
        surface.frame = CGRect(x:floor((pixels.width-w)/2)/backing, y:floor((pixels.height-h)/2)/backing,
                               width:w/backing, height:h/backing)
        surface.drawableSize = size
    }
    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        needsLayout = true
    }
    var pixelMatched: Bool {
        let backing = window?.backingScaleFactor ?? 1
        return size.width > 0 && surface.frame.width*backing == size.width && surface.frame.height*backing == size.height
    }
    private var current: Frames.Frame?
    func render(_ frame: Frames.Frame, retries: Int = 2) {
        current = frame
        // Keep only the latest frame for inactive tabs. Avoid waiting for an
        // offscreen drawable on the main thread while another desktop is active.
        guard session?.isActive == true, window != nil else { return }
        let new = CGSize(width: frame.w, height: frame.h)
        if size != new {
            size = new
            needsLayout = true
            layoutSubtreeIfNeeded()
        }
        guard let drawable = surface.nextDrawable(), let job = gpu.makeCommandBuffer(),
              let copy = job.makeBlitCommandEncoder() else { frames.dropped(); return }
        copy.copy(from: frame.buffer, sourceOffset: 0, sourceBytesPerRow: frame.row,
                  sourceBytesPerImage: frame.row*frame.h,
                  sourceSize: .init(width: frame.w, height: frame.h, depth: 1),
                  to: drawable.texture, destinationSlice: 0, destinationLevel: 0,
                  destinationOrigin: .init(x: 0, y: 0, z: 0))
        copy.endEncoding()
        // Recycle only after the GPU is done and the frame is no longer needed for redraw.
        job.addCompletedHandler { [frame] _ in withExtendedLifetime(frame) {} }
        drawable.addPresentedHandler { [weak self, frames] d in
            if d.presentedTime > 0 {
                frames.displayed()
            } else {
                frames.dropped()
                guard retries > 0 else { return }
                // Window creation or a Space switch can discard the only frame of a static desktop.
                DispatchQueue.main.asyncAfter(deadline:.now()+0.08) { [weak self] in
                    guard let self, self.current === frame else { return }
                    self.render(frame, retries:retries-1)
                }
            }
        }
        // Preserve closely spaced video frames within one display refresh.
        job.present(drawable, afterMinimumDuration: 1.0/120.0)
        job.commit()
    }
    func redisplay() { if let current { render(current) } }
    override func resetCursorRects() { addCursorRect(bounds, cursor: remoteCursor) }
    func changeCursor(_ rgba: Data?, _ w: Int, _ h: Int, _ x: Int, _ y: Int) {
        if let rgba, let provider = CGDataProvider(data: rgba as CFData),
           let bitmap = CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32,
                bytesPerRow: w*4, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue),
                provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent) {
            let scale = min(1, max(0.5, surface.frame.width / max(1, size.width)))
            let image = NSImage(cgImage: bitmap, size: NSSize(width: CGFloat(w)*scale, height: CGFloat(h)*scale))
            remoteCursor = NSCursor(image: image, hotSpot: NSPoint(x: CGFloat(x)*scale, y: CGFloat(y)*scale))
        } else { remoteCursor = .arrow }
        window?.invalidateCursorRects(for: self)
    }

    private func move(_ e: NSEvent, _ flags: Int32 = 0x0800, clamp: Bool = false) {
        let p = convert(e.locationInWindow, from: nil), r = surface.frame
        guard session?.isActive == true, let handle = session?.handle, size.width > 0, !r.isEmpty,
              clamp || r.contains(p) else { return }
        let x = min(size.width-1, max(0,(p.x-r.minX)/r.width * size.width))
        let y = min(size.height-1, max(0,(p.y-r.minY)/r.height * size.height))
        point = (Int32(x), Int32(y))
        desk_mouse(handle, flags, point.0, point.1)
    }
    override func mouseMoved(with e: NSEvent) { move(e) }
    override func mouseDragged(with e: NSEvent) { move(e, clamp: true) }
    override func rightMouseDragged(with e: NSEvent) { mouseDragged(with:e) }
    override func otherMouseDragged(with e: NSEvent) { mouseDragged(with:e) }
    override func mouseDown(with e: NSEvent) {
        window?.makeFirstResponder(self)
        guard e.buttonNumber < 3, surface.frame.contains(convert(e.locationInWindow, from:nil)) else { return }
        let b: Int32 = 0x1000 << e.buttonNumber
        buttons.insert(b)
        move(e, b | 0x8000)
    }
    override func rightMouseDown(with e: NSEvent) { mouseDown(with:e) }
    override func otherMouseDown(with e: NSEvent) { mouseDown(with:e) }
    override func mouseUp(with e: NSEvent) {
        guard e.buttonNumber < 3, let b = buttons.remove(0x1000 << e.buttonNumber) else { return }
        move(e, b, clamp:true)
    }
    override func rightMouseUp(with e: NSEvent) { mouseUp(with:e) }
    override func otherMouseUp(with e: NSEvent) { mouseUp(with:e) }
    override func scrollWheel(with e: NSEvent) {
        let mult = e.hasPreciseScrollingDeltas ? 3.0 : 120.0
        deltaX -= Double(e.scrollingDeltaX)*mult
        deltaY += Double(e.scrollingDeltaY)*mult
        for (axis, value) in [(Int32(0x400), deltaX), (0x200, deltaY)] {
            var amount = min(1440, max(-1440, Int32(value)))
            while amount != 0 {
                let step = min(120, max(-120, amount))
                move(e, axis | (step & 0x1ff))
                amount -= step
            }
        }
        deltaX.formTruncatingRemainder(dividingBy: 1)
        deltaY.formTruncatingRemainder(dividingBy: 1)
    }

    func key(_ code: Int32, _ down: Bool, repeatKey: Bool = false) {
        guard session?.isActive == true, let handle = session?.handle, code > 0, code < 512 else { return }
        if down {
            if !keys.insert(code).inserted && !repeatKey { return }
        } else if keys.remove(code) == nil { return }
        desk_key(handle, code, down ? 1 : 0, repeatKey ? 1 : 0)
    }
    private func modifiers(_ f: NSEvent.ModifierFlags) {
        key(0x1d, !f.intersection([.command, .control]).isEmpty)
        key(0x2a, f.contains(.shift))
        key(0x38, f.contains(.option))
    }
    override func flagsChanged(with e: NSEvent) {
        if e.keyCode == 57 { key(0x3a,true); key(0x3a,false) }
        modifiers(e.modifierFlags)
    }
    override func resignFirstResponder() -> Bool {
        guard super.resignFirstResponder() else { return false }
        releaseAll()
        return true
    }
    override func performKeyEquivalent(with e: NSEvent) -> Bool {
        guard e.type == .keyDown, e.modifierFlags.contains(.command),
              session?.isActive == true, window?.isKeyWindow == true, window?.firstResponder === self else {
            return super.performKeyEquivalent(with:e)
        }
        // Handle every Command shortcut before AppKit invokes the window or app menu.
        // Command combinations may arrive without a key-up. Complete the non-modifier
        // key here and keep Ctrl held until both Command and Control are released.
        keyDown(with:e)
        keyUp(with:e)
        return true
    }
    override func keyDown(with e: NSEvent) {
        modifiers(e.modifierFlags)
        if e.keyCode == 9 && !e.modifierFlags.intersection([.command,.control]).isEmpty { session?.pasteClipboard() }
        key(desk_scan(Int32(e.keyCode)), true, repeatKey:e.isARepeat)
    }
    override func keyUp(with e: NSEvent) { key(desk_scan(Int32(e.keyCode)),false) }
    func releaseAll() {
        for k in Array(keys) { key(k,false) }
        if let h = session?.handle {
            for b in buttons { desk_mouse(h,b,point.0,point.1) }
        }
        buttons.removeAll()
    }
    func chord(_ codes: [Int32]) {
        releaseAll()
        for code in codes { key(code,true) }
        for code in codes.reversed() { key(code,false) }
    }
}
