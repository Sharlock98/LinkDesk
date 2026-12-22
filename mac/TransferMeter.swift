import Foundation
import os

// Only the small footer redraws on a timer. The SFTP actor records completed
// bytes directly, without queuing work on the main thread for each block.
final class TransferMeter: Sendable {
    struct Reading {
        let bytes: UInt64
        let total: UInt64?
        let rate: Double
        let average: Double
        var fraction: Double? {
            guard let total, total > 0 else { return nil }
            return min(1,Double(bytes)/Double(total))
        }
    }

    private struct Sample {
        let time: TimeInterval
        let bytes: UInt64
        let total: UInt64?
    }

    private let start: TimeInterval
    private let samples: OSAllocatedUnfairLock<[Sample]>

    init(start: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        self.start = start
        samples = OSAllocatedUnfairLock(initialState:[Sample(time:start,bytes:0,total:nil)])
    }

    func record(_ bytes: UInt64, total: UInt64?, at time: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        samples.withLock { window in
            while window.count > 1 && time - window[1].time >= 1.5 { window.removeFirst() }
            if window.count > 1, time - window[window.count-1].time < 0.05,
               time - window[window.count-2].time < 0.1 { window.removeLast() }
            window.append(Sample(time:time,bytes:bytes,total:total))
        }
    }

    func reading(at now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Reading {
        let (first,last) = samples.withLock { ($0[0],$0[$0.count-1]) }
        let elapsed = last.time - first.time
        let rate = elapsed > 0 && now - last.time < 2 ? Double(last.bytes-first.bytes)/elapsed : 0
        return Reading(bytes:last.bytes,total:last.total,rate:rate,
                       average:now > start ? Double(last.bytes)/(now-start) : 0)
    }

    static func speed(_ rate: Double) -> String {
        if rate < 1000 { return String(format:"%.0f B/s",rate) }
        if rate < 1e6 { return String(format:"%.1f KB/s",rate/1e3) }
        if rate < 1e9 { return String(format:"%.1f MB/s",rate/1e6) }
        return String(format:"%.2f GB/s",rate/1e9)
    }
}

// Combine cumulative per-file (or per-range) callbacks under a single lock.
// The overall total becomes known once the last page has been scanned.
final class BatchProgress: Sendable {
    private struct State {
        var bytes: UInt64 = 0
        var total: UInt64?
        var skipped: UInt64 = 0
        var positions = [Int:UInt64]()
    }
    private let state = OSAllocatedUnfairLock(initialState:State())
    private let meter: TransferMeter

    init(_ meter: TransferMeter) { self.meter = meter }

    func setTotal(_ total: UInt64?) {
        state.withLock { value in
            value.total = total.map { $0 - min($0,value.skipped) }
            meter.record(value.bytes,total:value.total)
        }
    }

    func report(_ slot: Int, bytes: UInt64) {
        state.withLock { value in
            let previous = value.positions[slot] ?? 0
            guard bytes > previous else { return }
            value.bytes += bytes - previous
            value.positions[slot] = bytes
            meter.record(value.bytes,total:value.total)
        }
    }

    func position(_ slot: Int) -> UInt64 { state.withLock { $0.positions[slot] ?? 0 } }

    func finish(_ slot: Int, expected: UInt64?) {
        state.withLock { value in
            let sent = value.positions.removeValue(forKey:slot) ?? 0
            guard let expected, expected > sent else { return }
            let skipped = expected - sent
            value.skipped += skipped
            if let total = value.total { value.total = total - min(total,skipped) }
            meter.record(value.bytes,total:value.total)
        }
    }
}
