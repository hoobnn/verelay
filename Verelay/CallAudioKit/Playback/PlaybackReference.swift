import CoreAudio
import Foundation
import Synchronization

/// What an output device was actually given to play, kept with the time it
/// was due, so the echo canceller can look up what was sounding while the
/// microphone captured any given moment.
///
/// One writer, the render thread, which never locks or allocates; one reader,
/// the microphone's worker, which addresses frames by position rather than
/// consuming them.
nonisolated final class PlaybackReference: @unchecked Sendable {
    let sampleRate: Double
    let channelCount: Int
    /// The reader trails the writer by a few tens of milliseconds; the rest
    /// covers a worker held up by a busy machine.
    private static let seconds = 2.0
    private let capacity: Int
    private let storage: UnsafeMutablePointer<Float>
    private let written = Atomic<Int>(0)

    /// The newest block's due time and first frame. Odd `anchorVersion` means
    /// a write is in progress.
    private let anchorVersion = Atomic<Int>(0)
    private let anchorTime = Atomic<UInt64>(0)
    private let anchorFrame = Atomic<Int>(0)

    init(sampleRate: Double, channelCount: Int) {
        self.sampleRate = sampleRate
        self.channelCount = channelCount
        capacity = Int(sampleRate * Self.seconds)
        storage = .allocate(capacity: capacity * channelCount)
        storage.initialize(repeating: 0, count: capacity * channelCount)
    }

    deinit { storage.deallocate() }

    /// Render thread. `source(channel)` yields `frames` contiguous samples, or
    /// nil for silence. `hostTime` is when the first of them is due out.
    func write(frames: Int, hostTime: UInt64, source: (Int) -> UnsafePointer<Float>?) {
        guard frames > 0, frames <= capacity else { return }
        let first = written.load(ordering: .relaxed)
        let start = first % capacity
        let head = min(frames, capacity - start)
        for channel in 0..<channelCount {
            let lane = storage + channel * capacity
            if let from = source(channel) {
                (lane + start).update(from: from, count: head)
                lane.update(from: from + head, count: frames - head)
            } else {
                (lane + start).update(repeating: 0, count: head)
                lane.update(repeating: 0, count: frames - head)
            }
        }
        written.store(first + frames, ordering: .releasing)

        let version = anchorVersion.load(ordering: .relaxed)
        anchorVersion.store(version + 1, ordering: .sequentiallyConsistent)
        anchorTime.store(hostTime, ordering: .sequentiallyConsistent)
        anchorFrame.store(first, ordering: .sequentiallyConsistent)
        anchorVersion.store(version + 2, ordering: .sequentiallyConsistent)
    }

    /// The fractional frame due out at `hostTime` together with the anchor
    /// version that produced it; nil before anything played.
    func position(at hostTime: UInt64) -> (position: Double, anchor: Int)? {
        for _ in 0..<8 {
            let version = anchorVersion.load(ordering: .sequentiallyConsistent)
            guard version > 0 else { return nil }
            let time = anchorTime.load(ordering: .sequentiallyConsistent)
            let frame = anchorFrame.load(ordering: .sequentiallyConsistent)
            guard version.isMultiple(of: 2),
                  anchorVersion.load(ordering: .sequentiallyConsistent) == version else { continue }
            let elapsed = hostTime >= time
                ? HostClock.seconds(hostTime - time) : -HostClock.seconds(time - hostTime)
            return (Double(frame) + elapsed * sampleRate, version)
        }
        return nil
    }

    /// True when the requested span reaches slightly past `newest`, meaning
    /// the next render callback can cover it; false once playback is idle or
    /// stalled far behind so capture never stays delayed.
    func awaitsRender(from position: Double, step: Double, frames: Int, maxGap: Double) -> Bool {
        let newest = written.load(ordering: .acquiring)
        let last = (position + Double(frames - 1) * step).rounded(.down)
        let shortfall = last + 2 - Double(newest)
        return shortfall >= 0 && shortfall <= maxGap
    }

    /// Reads `frames` samples per channel from `position`, `step` source
    /// frames apart, interpolating between them. Whatever is no longer held
    /// or was never played reads as silence; returns frame counts missing on
    /// the old (`overrun`) and future (`underrun`) sides.
    func read(from position: Double, step: Double, frames: Int,
              into destination: (Int) -> UnsafeMutablePointer<Float>) -> (overrun: Int, underrun: Int) {
        let newest = written.load(ordering: .acquiring)
        // A block's worth of room for what the writer adds meanwhile.
        let oldest = max(0, newest - capacity + capacity / 4)
        let minWhole = Double(oldest + 1)
        let maxWhole = Double(newest - 2)
        var overrun = 0, underrun = 0
        for channel in 0..<channelCount {
            let lane = storage + channel * capacity
            let out = destination(channel)
            for index in 0..<frames {
                let at = position + Double(index) * step
                let whole = at.rounded(.down)
                guard whole >= minWhole else {
                    out[index] = 0
                    if channel == 0 { overrun += 1 }
                    continue
                }
                guard whole < maxWhole else {
                    out[index] = 0
                    if channel == 0 { underrun += 1 }
                    continue
                }
                let base = Int(whole)
                let x = Float(at - whole)
                let a = lane[(base - 1) % capacity], b = lane[base % capacity]
                let c = lane[(base + 1) % capacity], d = lane[(base + 2) % capacity]
                // Catmull-Rom.
                out[index] = b + 0.5 * x * (c - a + x * (2 * a - 5 * b + 4 * c - d
                    + x * (3 * (b - c) + d - a)))
            }
        }
        return (overrun, underrun)
    }
}

nonisolated enum HostClock {
    private static let secondsPerTick: Double = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        return Double(info.numer) / Double(info.denom) / 1_000_000_000
    }()

    static func seconds(_ ticks: UInt64) -> Double { Double(ticks) * secondsPerTick }
    static func ticks(_ seconds: Double) -> UInt64 { UInt64(max(0, seconds) / secondsPerTick) }
}
