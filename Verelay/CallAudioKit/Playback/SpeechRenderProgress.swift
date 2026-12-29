import Foundation
import Synchronization

/// The time-pitch unit can pull several blocks from its source before the
/// first sample reaches its output, even at 1x. Keep the correspondence
/// between source frames and ring positions on the render thread. Only the
/// post-render callback may publish progress to the player's control queue.
nonisolated final class SpeechRenderProgress: @unchecked Sendable {
    // One byte per ring position. The producer settles old receipts before
    // it can reuse these positions, and never queues a full lap of audio.
    private let capacity: Int
    private let audible: UnsafeMutablePointer<UInt8>
    private let published = Atomic<Int>(0)
    // A vocoder can keep producing sound for a few frames after the last
    // input position. Do not promote another speaker or reset that tail.
    private let sounding = Atomic<Int>(0)
    private let reset = Atomic<Bool>(false)
    let rate = AtomicGain(1)

    // Render thread only. The sign distinguishes silent or muted input
    // from audible input. Zero denotes padding outside the playback ring.
    // Bounded well above the AU lookahead plus the largest render slice.
    private static let size = 16_384
    private let positions = UnsafeMutablePointer<Int>.allocate(capacity: size)
    private var input = 0
    private var output = 0
    private var fraction = 0.0
    private var previousSignal = false
    private var lastInputEnd = 0

    init(capacity: Int) {
        self.capacity = capacity
        audible = .allocate(capacity: capacity)
        audible.initialize(repeating: 0, count: capacity)
        positions.initialize(repeating: 0, count: Self.size)
    }

    deinit {
        audible.deallocate()
        positions.deallocate()
    }

    var rendered: Int { published.load(ordering: .acquiring) }
    var soundingThrough: Int { sounding.load(ordering: .acquiring) }

    /// The engine is stopped and a fresh ring starts at zero.
    func start() {
        published.store(0, ordering: .relaxed)
        sounding.store(0, ordering: .relaxed)
        rate.value = 1
        discardLookahead()
    }

    func hasSound(in range: Range<Int>) -> Bool {
        guard !range.isEmpty else { return false }
        let start = range.lowerBound % capacity
        let head = min(range.count, capacity - start)
        return memchr(audible + start, 1, head) != nil
            || (range.count > head && memchr(audible, 1, range.count - head) != nil)
    }

    /// Called after resetting the effect, before accepting new input.
    func discardLookahead() { reset.store(true, ordering: .releasing) }

    private func applyReset() {
        guard reset.load(ordering: .acquiring),
              reset.exchange(false, ordering: .acquiringAndReleasing) else { return }
        input = 0
        output = 0
        fraction = 0
        previousSignal = false
        lastInputEnd = 0
    }

    func pulled(_ samples: UnsafePointer<Float>, count: Int, start: Int, frames: Int) {
        applyReset()
        for i in 0..<count {
            let position = start + i + 1
            positions[(input + i) & (Self.size - 1)] =
                abs(samples[i]) >= 1.0 / 32_768 ? position : -position
        }
        if count > 0 { lastInputEnd = input + count }
        if count < frames {
            let start = (input + count) & (Self.size - 1)
            let padding = min(frames - count, Self.size)
            let head = min(padding, Self.size - start)
            (positions + start).update(repeating: 0, count: head)
            if padding > head { positions.update(repeating: 0, count: padding - head) }
        }
        input += frames
    }

    func rendered(frames: Int, signal: Bool) {
        applyReset()
        let speed = Double(rate.value)
        let advance = fraction + Double(frames) * speed
        fraction = advance - floor(advance)
        output = max(output, input - Self.size)
        var end = min(input, output + Int(advance))
        // Phase-vocoder windows can bring a new onset forward at 1.15x or
        // 1.3x. Align to that onset only if the effect actually emitted it.
        if signal, !previousSignal, speed > 1 {
            var onset = output
            while onset < input, positions[onset & (Self.size - 1)] <= 0 { onset += 1 }
            if onset < input { end = max(end, onset + 1) }
        }
        previousSignal = signal
        var last = 0
        while output < min(end, lastInputEnd) {
            let mark = positions[output & (Self.size - 1)]
            output += 1
            guard mark != 0 else { continue }
            last = abs(mark)
            audible[(last - 1) % capacity] = signal && mark > 0 ? 1 : 0
        }
        output = end
        let cursor = last != 0 ? last : published.load(ordering: .relaxed)
        sounding.store(signal ? cursor : 0, ordering: .releasing)
        if last != 0 { published.store(last, ordering: .releasing) }
    }
}
