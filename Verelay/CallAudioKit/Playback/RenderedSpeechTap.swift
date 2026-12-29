import AVFoundation
import Accelerate
import Foundation
import Synchronization

/// Records the translation lane after gain, holds and time compression. The
/// render thread only publishes complete blocks into preallocated rings. The
/// player's control queue converts samples and delivers the first frame's time.
nonisolated final class RenderedSpeechTap: @unchecked Sendable {
    private struct Block {
        var frames = 0
        var ticks: UInt64 = 0
        var frameOffset = 0
    }

    private let progress: SpeechRenderProgress?
    private let records: Bool
    private let ring = AudioRing(channels: 1, capacity: 48_000)
    private static let blockCapacity = 2048
    private let blocks: UnsafeMutablePointer<Block>
    private let published = Atomic<Int>(0)
    private let consumed = Atomic<Int>(0)
    private let ready: DispatchSourceUserDataAdd
    private let deliver: @Sendable (Data, ContinuousClock.Instant) -> Void
    private let clockOrigin = ContinuousClock.now
    private let tickOrigin = mach_continuous_time()

    // Render thread only, from install through engine stop. Manual rendering
    // has no device clock and may run much faster than wall time.
    private var manual = false
    private var firstRender: UInt64 = 0
    private var renderedFrames = 0

    // Player control queue only.
    private var scratch = [Float](repeating: 0, count: 4096)
    private var previousEnd: ContinuousClock.Instant?

    init(queue: DispatchQueue, progress: SpeechRenderProgress? = nil, records: Bool = true,
         deliver: @escaping @Sendable (Data, ContinuousClock.Instant) -> Void) {
        self.progress = progress
        self.records = records
        self.deliver = deliver
        blocks = .allocate(capacity: Self.blockCapacity)
        blocks.initialize(repeating: Block(), count: Self.blockCapacity)
        ready = DispatchSource.makeUserDataAddSource(queue: queue)
        ready.setEventHandler { [weak self] in self?.drain() }
        ready.resume()
    }

    deinit { blocks.deallocate() }

    func install(on node: AVAudioUnit) throws {
        manual = node.engine?.isInManualRenderingMode == true
        let pointer = Unmanaged.passUnretained(self).toOpaque()
        let status = node.withAudioUnit { AudioUnitAddRenderNotify($0, Self.callback, pointer) }
        guard status == noErr else { throw CallAudioError.status("observe translated speech", status) }
    }

    /// The engine must be stopped before releasing the callback context.
    func uninstall(from node: AVAudioUnit) {
        let pointer = Unmanaged.passUnretained(self).toOpaque()
        _ = node.withAudioUnit { AudioUnitRemoveRenderNotify($0, Self.callback, pointer) }
        ready.cancel()
        drain()
    }

    private static let callback: AURenderCallback = { context, flags, time, _, frames, data in
        guard flags.pointee.contains(.unitRenderAction_PostRender), frames > 0 else { return noErr }
        let tap = Unmanaged<RenderedSpeechTap>.fromOpaque(context).takeUnretainedValue()
        let offset = tap.renderedFrames
        if offset == 0 { tap.firstRender = mach_continuous_time() }
        tap.renderedFrames += Int(frames)

        // A silent unit may return the previous buffer untouched. Advance
        // the clock above, but never read those samples or wake the worker.
        guard !flags.pointee.contains(.unitRenderAction_OutputIsSilence),
              !flags.pointee.contains(.unitRenderAction_PostRenderError),
              let data, let buffer = UnsafeMutableAudioBufferListPointer(data).first,
              buffer.mNumberChannels == 1,
              Int(buffer.mDataByteSize) >= Int(frames) * MemoryLayout<Float>.size,
              let source = buffer.mData?.assumingMemoryBound(to: Float.self) else {
            tap.progress?.rendered(frames: Int(frames), signal: false)
            return noErr
        }
        var peak: Float = 0
        vDSP_maxmgv(source, 1, &peak, vDSP_Length(frames))
        let signal = peak >= 1.0 / 32_768
        tap.progress?.rendered(frames: Int(frames), signal: signal)
        guard signal, tap.records else { return noErr }

        let index = tap.published.load(ordering: .relaxed)
        guard index - tap.consumed.load(ordering: .acquiring) < blockCapacity,
              tap.ring.write(frames: Int(frames), allowPartial: false, source: { _ in UnsafePointer(source) }) > 0
        else { return noErr }
        var block = Block(frames: Int(frames), ticks: tap.firstRender, frameOffset: offset)
        if !tap.manual, time.pointee.mFlags.contains(.hostTimeValid), time.pointee.mHostTime != 0 {
            // Audio host time pauses during sleep. Map it to the continuous
            // clock at render time, before a potentially delayed handoff.
            let absolute = mach_absolute_time()
            block.ticks = time.pointee.mHostTime &+ (mach_continuous_time() &- absolute)
            block.frameOffset = 0
        }
        tap.blocks[index % blockCapacity] = block
        tap.published.store(index + 1, ordering: .releasing)
        tap.ready.add(data: 1)
        return noErr
    }

    #if DEBUG
    /// Exercise host-time mapping and a silent unit's untouched output
    /// without opening a device. Manual rendering uses the sample clock.
    func renderForTesting(_ buffer: AVAudioPCMBuffer, hostTime: UInt64, silent: Bool = false) {
        var flags: AudioUnitRenderActionFlags = [.unitRenderAction_PostRender]
        if silent { flags.insert(.unitRenderAction_OutputIsSilence) }
        var time = AudioTimeStamp()
        time.mFlags = [.hostTimeValid]
        time.mHostTime = hostTime
        _ = Self.callback(Unmanaged.passUnretained(self).toOpaque(), &flags, &time, 0,
                          buffer.frameLength, buffer.mutableAudioBufferList)
    }
    #endif

    func drain() {
        let limit = published.load(ordering: .acquiring)
        var read = consumed.load(ordering: .relaxed)
        while read < limit {
            let block = blocks[read % Self.blockCapacity]
            if scratch.count < block.frames { scratch = [Float](repeating: 0, count: block.frames) }
            let count = scratch.withUnsafeMutableBufferPointer { buffer in
                ring.read(frames: block.frames) { _ in buffer.baseAddress! }
            }
            guard count == block.frames else { return }
            read += 1
            consumed.store(read, ordering: .releasing)

            let elapsed = block.ticks >= tickOrigin
                ? HostClock.seconds(block.ticks - tickOrigin) : -HostClock.seconds(tickOrigin - block.ticks)
            let rate = TranslationPlayer.translationRate
            let due = clockOrigin + .seconds(elapsed + Double(block.frameOffset) / rate)
            let start = max(due, previousEnd ?? due)
            previousEnd = start + .seconds(Double(count) / rate)
            var pcm = Data(count: count * MemoryLayout<Int16>.size)
            pcm.withUnsafeMutableBytes { bytes in
                let samples = bytes.bindMemory(to: Int16.self)
                for i in 0..<count {
                    let value = scratch[i]
                    samples[i] = value.isFinite ? Int16(min(32767, max(-32768, value * 32768))) : 0
                }
            }
            deliver(pcm, start)
        }
    }
}
