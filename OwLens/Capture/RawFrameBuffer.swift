import Foundation
import CoreVideo
import os

/// Thread-safe ring buffer for incoming RAW frames.
/// Decouples capture rate from processing rate — if the Metal pipeline
/// falls behind, oldest frames are silently dropped rather than
/// back-pressuring the capture loop / exploding RAM.
final class RawFrameBuffer {
    private let capacity: Int
    private var buffer: [RawFrameData?]
    private var writeIndex = 0
    private var readIndex = 0
    private var count = 0
    private let lock = OSAllocatedUnfairLock()
    private var _droppedCount: Int = 0
    private var recordingDrops: [UInt64: Int] = [:]

    var droppedCount: Int {
        lock.withLock { _droppedCount }
    }

    func droppedCount(forRecordingSessionID id: UInt64) -> Int {
        lock.withLock { recordingDrops[id, default: 0] }
    }

    // Called only while lock is held, before removing the frame.
    private func countDrop(at index: Int) {
        _droppedCount += 1
        if let id = buffer[index]?.recordingSessionID, id != 0 {
            recordingDrops[id, default: 0] += 1
        }
    }

    init(capacity: Int = 3) {
        self.capacity = max(1, capacity)
        self.buffer = Array(repeating: nil, count: self.capacity)
    }

    /// Enqueue a new raw frame. Overwrites oldest if full.
    func enqueue(_ frame: RawFrameData) {
        lock.withLock {
            if count == capacity {
                // Drop oldest
                countDrop(at: readIndex)
                buffer[readIndex] = nil
                readIndex = (readIndex + 1) % capacity
                count -= 1
            }

            buffer[writeIndex] = frame
            writeIndex = (writeIndex + 1) % capacity
            count += 1
        }
    }

    /// Dequeue the oldest available frame. Returns nil if empty.
    func dequeue() -> RawFrameData? {
        lock.withLock {
            guard count > 0 else { return nil }

            let frame = buffer[readIndex]
            buffer[readIndex] = nil
            readIndex = (readIndex + 1) % capacity
            count -= 1
            return frame
        }
    }

    /// Drop backlog; return only the newest frame (lowest preview/encode latency).
    func dequeueLatest() -> RawFrameData? {
        lock.withLock {
            guard count > 0 else { return nil }

            let dropped = count - 1
            if dropped > 0 {
                for i in 0..<dropped {
                    let index = (readIndex + i) % capacity
                    countDrop(at: index)
                    buffer[index] = nil
                }
                readIndex = (readIndex + dropped) % capacity
                count -= dropped
            }

            let frame = buffer[readIndex]
            buffer[readIndex] = nil
            readIndex = (readIndex + 1) % capacity
            count -= 1
            return frame
        }
    }

    var currentCount: Int {
        lock.withLock { count }
    }

    var isFull: Bool {
        lock.withLock { count == capacity }
    }

    func flush() {
        lock.withLock {
            buffer = Array(repeating: nil, count: capacity)
            writeIndex = 0
            readIndex = 0
            count = 0
            _droppedCount = 0
            recordingDrops.removeAll(keepingCapacity: true)
        }
    }
}

#if DEBUG
/// Caller serializes access. Bounded storage even during long recordings.
/// Percentiles are upper bin edges in milliseconds, overflow uses actual max.
struct StageTimings {
    private struct Distribution {
        var bins = [Int](repeating: 0, count: 4097)
        var count = 0
        var maximum = 0.0

        mutating func add(_ ms: Double) {
            bins[Int(min(4096, ceil(ms * 8)))] += 1
            count += 1
            maximum = max(maximum, ms)
        }

        func percentile(_ fraction: Double) -> Double {
            var remaining = Int(ceil(Double(count) * fraction))
            for (index, n) in bins.enumerated() {
                remaining -= n
                if remaining <= 0 { return index == 4096 ? maximum : min(maximum, Double(index) / 8) }
            }
            return maximum
        }
    }
    private var stages: [String: Distribution] = [:]
    mutating func add(_ stage: String, _ ms: Double) {
        guard ms.isFinite, ms >= 0 else { return }
        stages[stage, default: Distribution()].add(ms)
    }
    var report: [String: String] {
        var result = [String: String]()
        for (name, d) in stages {
            result[name + "Count"] = String(d.count)
            result[name + "P50Ms"] = String(d.percentile(0.5))
            result[name + "P95Ms"] = String(d.percentile(0.95))
            result[name + "P99Ms"] = String(d.percentile(0.99))
            result[name + "MaxMs"] = String(d.maximum)
        }
        return result
    }
}
#endif
