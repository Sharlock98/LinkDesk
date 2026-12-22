import Foundation

// Relate sender capture times to this Mac's monotonic clock. Only buffer when
// delay spikes recur in separate intervals. A slow drift tracks clock skew.
// Never infer a missing frame from a long pause in an otherwise static desktop.
struct GameFrameClock {
    static let limit = 0.080
    private var base: Double?
    private var previousPTS: Double?
    private var lastArrival = 0.0
    private var bucketStart = 0.0
    private var peak = 0.0
    private var peaks = [Double]()
    private(set) var delay = 0.0

    mutating func deadline(source:Double, now:Double) -> Double {
        guard source.isFinite, source >= 0 else { self = .init(); return now }
        let offset = now - source
        guard let old = previousPTS, let base, source > old, source-old < 0.5,
              now >= lastArrival, now-lastArrival < 0.5, abs(offset-base) < 0.25 else {
            self = .init()
            self.base = offset
            previousPTS = source
            lastArrival = now
            bucketStart = now
            return now
        }
        let dt = source-old
        previousPTS = source
        lastArrival = now
        let baseline = min(offset,base + dt * 0.001)
        self.base = baseline
        if now-bucketStart >= 0.4 {
            peaks.append(peak)
            if peaks.count > 6 { peaks.removeFirst() }
            peak = 0
            bucketStart = now
        }
        peak = max(peak,offset-baseline)
        // Keep the second largest peak to ignore an isolated late packet.
        var highest = peak, repeated = 0.0
        for sample in peaks {
            if sample > highest { repeated = highest; highest = sample }
            else { repeated = max(repeated,sample) }
        }
        let target = repeated > 0.012 ? min(Self.limit,repeated+0.002) : 0
        // A gradual change avoids a visible jump on the first late burst.
        delay += min(dt*0.10,max(-dt*0.025,target-delay))
        return max(now,source+baseline+delay)
    }
}

// All operations are serialized by the renderer lock. Late frames coalesce,
// never filling the GPU queue with an old burst. Retain at most ~100 ms of
// video at 120 Hz, even with invalid timestamps or an occluded drawable.
struct GameFrameQueue<Frame> {
    struct Item {
        let frame: Frame
        let stamp: Double
        let due: Double
    }
    private var frames: [Item] = []
    private var clock = GameFrameClock()
    var smoothing: Bool
    var count: Int { frames.count }
    var deadline: Double? { frames.first?.due }
    var bufferMs: Int { Int((clock.delay*1000).rounded()) }

    init(smoothing:Bool) { self.smoothing = smoothing }
    mutating func append(_ frame:Frame, source:Double, now:Double) {
        let due = smoothing ? clock.deadline(source:source,now:now) : now
        if !smoothing || due <= now { frames.removeAll(keepingCapacity:true) }
        if frames.count >= 12 { frames.removeFirst() }
        frames.append(Item(frame:frame,stamp:now,due:due))
    }
    mutating func ready(at now:Double) -> Item? {
        var result: Item?
        while let first = frames.first, first.due <= now {
            result = frames.removeFirst()
        }
        return result
    }
}
