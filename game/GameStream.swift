import Foundation
import CoreVideo
import QuartzCore

struct GameSample {
    var frames = 0, skipped = 0, decoded = 0, displayed = 0, bytes = 0
    var submitted = 0
    var decodeMs = 0.0, hostMs = 0.0, hostFrames = 0, waitMs = 0.0
    var longestArrivalMs = 0.0, longestDisplayMs = 0.0
    var arrivalStalls = 0, displayStalls = 0
    var elapsed = 1.0
    var fps: Int { Int((Double(displayed)/elapsed).rounded()) }
    var incoming: Int { Int((Double(frames)/elapsed).rounded()) }
    var mbps: Double { Double(bytes) * 8 / 1_000_000 / elapsed }
    var gaps: Double { Double(skipped) / Double(max(frames+skipped,1)) }
    var averageDecode: Double { decodeMs / Double(max(decoded,1)) }
    var averageWait: Double { waitMs / Double(max(displayed,1)) }
}

// Keep an in-memory session summary. Exclude startup, when no window was
// available, and intervals spent minimized or covered by a different space.
struct GamePlaybackReport {
    private var warmup = 2
    private(set) var elapsed = 0.0, frames = 0, decoded = 0, displayed = 0
    private(set) var arrivals = 0, stalls = 0, decodeMs = 0.0, waitMs = 0.0

    mutating func observe(_ sample:GameSample, visible:Bool) {
        guard visible else { warmup = 1; return }
        if warmup > 0 { warmup -= 1; return }
        elapsed += sample.elapsed
        frames += sample.frames
        decoded += sample.decoded
        displayed += sample.displayed
        arrivals += sample.arrivalStalls
        stalls += sample.displayStalls
        decodeMs += sample.decodeMs
        waitMs += sample.waitMs
    }
    var summary: String? {
        guard elapsed >= 3, displayed > 0 else { return nil }
        return String(format:"%.0f 秒均值 · 接收 %.1f / 显示 %.1f FPS · 解码 %.1f / 到屏 %.0f ms",
                      elapsed,Double(frames)/elapsed,Double(displayed)/elapsed,
                      decodeMs/Double(max(1,decoded)),waitMs/Double(displayed))
    }
}

// These counters measure distinct parts of the pipeline. A received frame is
// not a rendered frame and an RTP gap is not a measurement of packet loss.
final class GameCounters: @unchecked Sendable {
    private let lock = NSLock()
    private var previous: Int?
    private var lastArrival: Double?
    private var lastDisplay: Double?
    private var start = CACurrentMediaTime()
    private var current = GameSample()

    func receive(_ number:Int, _ bytes:Int, _ host:UInt16) {
        lock.lock(); defer { lock.unlock() }
        let now = CACurrentMediaTime()
        if let lastArrival {
            let gap = (now-lastArrival)*1000
            current.longestArrivalMs = max(current.longestArrivalMs,gap)
            if gap > 50 { current.arrivalStalls += 1 }
        }
        lastArrival = now
        if let previous, number > previous { current.skipped += number-previous-1 }
        previous = number
        current.bytes += bytes
        current.frames += 1
        if host > 0 {
            current.hostMs += Double(host)/10
            current.hostFrames += 1
        }
    }
    func decoded(_ ms:Double) {
        lock.lock(); defer { lock.unlock() }
        current.decodeMs += ms
        current.decoded += 1
    }
    func submitted() { lock.withLock { current.submitted += 1 } }
    func displayed(_ ms:Double, at time:Double = CACurrentMediaTime()) {
        lock.lock(); defer { lock.unlock() }
        if let lastDisplay {
            let gap = (time-lastDisplay)*1000
            current.longestDisplayMs = max(current.longestDisplayMs,gap)
            if gap > 50 { current.displayStalls += 1 }
        }
        lastDisplay = max(lastDisplay ?? time,time)
        current.displayed += 1
        current.waitMs += max(ms,0)
    }
    func sample() -> GameSample {
        lock.lock(); defer { lock.unlock() }
        let now = CACurrentMediaTime()
        current.elapsed = max(0.001,now-start)
        start = now
        defer { current = GameSample() }
        return current
    }
}

private func gameOwner(_ p: UnsafeMutableRawPointer?) -> GameStream {
    Unmanaged<GameStream>.fromOpaque(p!).takeUnretainedValue()
}

enum GameSignal {
    case stage(Int32)
    case format(String, Int, Int)
    case poorNetwork(Bool)
    case audioError
    case ended(Int32)
}

final class GameStream: @unchecked Sendable {
    private let worker = DispatchQueue(label:"LinkDesk.Game.transport",qos:.userInitiated)
    let counters: GameCounters
    let signal: @Sendable (GameSignal) -> Void
    private let output: @Sendable (CVPixelBuffer, Double) -> Void
    // Access only on worker. The owner is retained by start and stop work items.
    private var connected = false
    private let cancelled = NSLock()
    private var stopping = false

    init(counters:GameCounters = GameCounters(), signal:@escaping @Sendable (GameSignal) -> Void,
         output:@escaping @Sendable (CVPixelBuffer, Double) -> Void) {
        self.counters = counters
        self.signal = signal
        self.output = output
    }
    private var callbacks: LDGameCallbacks {
        var cb = LDGameCallbacks()
        cb.owner = Unmanaged.passUnretained(self).toOpaque()
        cb.stage = { p,s in gameOwner(p).signal(.stage(s)) }
        cb.ended = { p,e in gameOwner(p).signal(.ended(e)) }
        cb.format = { p,fmt,w,h in gameOwner(p).signal(.format(fmt == VIDEO_FORMAT_H265 ? "HEVC" : "H.264",Int(w),Int(h))) }
        cb.poorNetwork = { p,poor in gameOwner(p).signal(.poorNetwork(poor)) }
        cb.audioError = { p in gameOwner(p).signal(.audioError) }
        cb.received = { p,n,b,h in gameOwner(p).counters.receive(Int(n),Int(b),h) }
        cb.frame = { p,buffer,ms,pts in
            guard let buffer else { return }
            let stream = gameOwner(p)
            stream.counters.decoded(ms)
            stream.output(buffer,pts)
        }
        return cb
    }
    func start(_ launch:GameLaunch) async throws {
        try await withCheckedThrowingContinuation { (result:CheckedContinuation<Void,Error>) in
            worker.async { [self] in
                let skip = cancelled.withLock { stopping }
                if skip { result.resume(throwing:CancellationError()); return }
                let server = launch.server
                let error = ld_game_start(launch.host.address,server.version,server.gfe,launch.url,
                                          server.codecs,launch.settings,callbacks)
                connected = error == 0
                if connected { result.resume() }
                else { result.resume(throwing:GameError("串流连接未完成（\(error)）。请检查 Sunshine 日志、编码器和网络。")) }
            }
        }
    }
    // The engine is process-global. Keep LiStopConnection off the UI and never
    // start a second connection until this one has stopped, including its decoder.
    func stop() async {
        cancelled.withLock { stopping = true }
        LiInterruptConnection()
        await withCheckedContinuation { result in
            worker.async { [self] in
                if connected {
                    ld_game_stop()
                    connected = false
                }
                result.resume()
            }
        }
    }
}
