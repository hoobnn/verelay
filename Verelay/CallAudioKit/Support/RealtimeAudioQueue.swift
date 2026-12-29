import Accelerate
import AVFoundation
import Dispatch
import Foundation
import Synchronization

/// A single-producer/single-consumer ring used at the Core Audio boundary.
///
/// The producer performs no allocation, locking, conversion, logging or
/// networking. It only copies Float32 samples into storage allocated at init
/// and publishes the callback with release ordering. The worker rebuilds an
/// `AVAudioPCMBuffer` and performs all expensive work off the IO thread.
///
/// Slots always hold one contiguous run per channel, whatever layout the
/// callback used, so the consumer has a single shape to rebuild.
nonisolated final class RealtimeAudioQueue: @unchecked Sendable {
    typealias Handler = @Sendable (AVAudioPCMBuffer) -> Void
    typealias DropHandler = @Sendable (Int) -> Void

    private static let slotCount = 16
    private static let slotBytes = 256 * 1024
    private static let slotSamples = slotBytes / MemoryLayout<Float>.stride

    private final class Slot: @unchecked Sendable {
        let storage = UnsafeMutableRawPointer.allocate(
            byteCount: RealtimeAudioQueue.slotBytes,
            alignment: MemoryLayout<Float>.alignment
        )
        var epoch = 0
        var enqueuedAt: UInt64 = 0
        var hostTime: UInt64 = 0
        var sampleRate: Double = 0
        var channelCount = 0
        var frameCount = 0
        var span = 1
        var holdsOriginal = false

        deinit { storage.deallocate() }
    }

    private let slots = (0..<slotCount).map { _ in Slot() }
    private let readIndex = Atomic<Int>(0)
    private let writeIndex = Atomic<Int>(0)
    private let dropped = Atomic<Int>(0)
    private let oversizedFrames = Atomic<Int>(0)
    private let epoch = Atomic<Int>(0)
    private var installedEpoch = 0
    private var waitingForInstall = false
    private let workerQueue: DispatchQueue
    private let source: DispatchSourceUserDataAdd
    private let maximumAge: UInt64
    private let handler: Handler
    private let dropHandler: DropHandler
    private var stagingBuffer: AVAudioPCMBuffer?
    /// When the buffer now being handled was captured, on the host clock;
    /// 0 if its source did not say. Read it only from the handler.
    private(set) var handlingHostTime: UInt64 = 0
    /// Sampled by the producer before any worker or echo cancellation delay.
    private(set) var handlingHoldsOriginal = false
    /// The fold's gain at the end of the last block; worker-only.
    private var foldGain: Float = 1
    private var foldEpoch: Int?
    private var foldRate: Double = 0
    /// Per channel, frames since it last reached `liveChannelPeak`; worker-only.
    private var framesSinceLoud: [Int] = []
    /// −50 dBFS: well above an idle input's noise, below quiet speech peaks.
    private static let liveChannelPeak: Float = 0.003_2
    /// How long a channel stays live after its last loud block, in seconds.
    private static let liveChannelHold = 0.5

    init(
        label: String,
        maximumAge: Double = 0.5,
        handler: @escaping Handler,
        onDrop: @escaping DropHandler
    ) {
        self.maximumAge = UInt64(maximumAge * 1_000_000_000)
        self.handler = handler
        self.dropHandler = onDrop
        let queue = DispatchQueue(label: label, qos: .userInitiated)
        workerQueue = queue
        source = DispatchSource.makeUserDataAddSource(queue: queue)
        source.setEventHandler { [weak self] in self?.drain() }
        source.resume()
    }

    deinit {
        source.setEventHandler {}
        source.cancel()
    }

    /// The serial lifecycle owner invalidates old input immediately. A drain
    /// already scheduled ahead of the install must not feed new input to the
    /// old consumer (e.g. a microphone from the previous session).
    func invalidate(_ install: @escaping @Sendable () -> Void = {}) {
        let next = epoch.wrappingAdd(1, ordering: .acquiringAndReleasing).newValue
        workerQueue.async { [weak self] in
            guard let self else { return }
            install()
            installedEpoch = next
            if waitingForInstall {
                waitingForInstall = false
                drain()
            }
        }
    }

    /// Runs lifecycle work on the same serial queue as conversion.
    func perform(_ work: @escaping @Sendable () -> Void) {
        workerQueue.async(execute: work)
    }

    #if DEBUG
    /// A dispatch source can wake later than an ordinary queue barrier.
    /// Consume the published slots before the test reads a synchronous result.
    func drainForTesting() {
        workerQueue.sync { drain() }
    }
    #endif

    /// After the producer has stopped, consume all published slots before
    /// returning. A queue barrier alone could overtake the dispatch source.
    func drainAccepted() async {
        await drainAccepted(then: {})
    }

    /// A stop or reinstall invalidates a pending finish, too. Close the
    /// originating consumer on its worker without touching a replacement.
    func drainAccepted(then finish: @escaping @Sendable () -> Void) async {
        let token = epoch.load(ordering: .acquiring)
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            workerQueue.async { [self] in
                defer { continuation.resume() }
                guard token == epoch.load(ordering: .acquiring) else { return }
                drain()
                if token == epoch.load(ordering: .acquiring) { finish() }
            }
        }
    }

    /// Copies a realtime capture callback's buffers, splitting each
    /// buffer's interleaved channels into their own runs.
    func enqueue(_ buffer: CapturedAudio, holdsOriginal: Bool = false) {
        enqueue(
            sampleRate: buffer.sampleRate,
            channelCount: buffer.channelCount,
            frameCount: buffer.frameCount,
            holdsOriginal: holdsOriginal,
            hostTime: buffer.hostTime
        ) { destination, start, frames in
            let list = UnsafeMutableAudioBufferListPointer(
                UnsafeMutablePointer(mutating: buffer.buffers)
            )
            var channel = 0
            for source in list {
                let samples = source.mData!.assumingMemoryBound(to: Float.self)
                let width = Int(source.mNumberChannels)
                for offset in 0..<width {
                    Self.copy(samples + start * width + offset, stride: width, frames: frames,
                              into: destination + channel * frames)
                    channel += 1
                }
            }
        }
    }

    func enqueue(_ buffer: AVAudioPCMBuffer, holdsOriginal: Bool = false) {
        guard buffer.format.commonFormat == .pcmFormatFloat32,
              let channels = buffer.floatChannelData else {
            recordDrop()
            return
        }
        let channelCount = Int(buffer.format.channelCount)
        let interleaved = buffer.format.isInterleaved
        enqueue(
            sampleRate: buffer.format.sampleRate,
            channelCount: channelCount,
            frameCount: Int(buffer.frameLength),
            holdsOriginal: holdsOriginal
        ) { destination, start, frames in
            for channel in 0..<channelCount {
                Self.copy(
                    interleaved ? channels[0] + start * channelCount + channel : channels[channel] + start,
                    stride: interleaved ? channelCount : 1,
                    frames: frames,
                    into: destination + channel * frames
                )
            }
        }
    }

    /// One channel out of a possibly interleaved run. Realtime-safe.
    private static func copy(_ source: UnsafePointer<Float>, stride: Int, frames: Int,
                             into destination: UnsafeMutablePointer<Float>) {
        if stride == 1 {
            destination.update(from: source, count: frames)
        } else {
            // One column out of a matrix `stride` wide.
            vDSP_mmov(source, destination, 1, vDSP_Length(frames), vDSP_Length(stride), 1)
        }
    }

    private func enqueue(
        sampleRate: Double,
        channelCount: Int,
        frameCount: Int,
        holdsOriginal: Bool,
        hostTime: UInt64 = 0,
        copy: (UnsafeMutablePointer<Float>, Int, Int) -> Void
    ) {
        let producerEpoch = epoch.load(ordering: .acquiring)
        guard sampleRate > 0, sampleRate.isFinite, channelCount > 0, frameCount > 0 else {
            recordDrop()
            return
        }

        // A 64-channel interface at 2048 frames needs two slots. Reserve
        // every part before copying, then publish them in a single step so
        // a full queue cannot truncate the callback or reorder its metadata.
        let framesPerSlot = Self.slotSamples / channelCount
        guard frameCount <= framesPerSlot * (Self.slotCount - 1) else {
            _ = oversizedFrames.wrappingAdd(frameCount, ordering: .relaxed)
            recordDrop()
            return
        }
        let span = (frameCount - 1) / framesPerSlot + 1
        let write = writeIndex.load(ordering: .relaxed)
        let read = readIndex.load(ordering: .acquiring)
        let free = (read + Self.slotCount - write - 1) % Self.slotCount
        guard span <= free else {
            recordDrop()
            return
        }

        let slot = slots[write]
        for part in 0..<span {
            let offset = part * framesPerSlot
            let storage = slots[(write + part) % Self.slotCount].storage
            copy(storage.assumingMemoryBound(to: Float.self), offset, min(frameCount - offset, framesPerSlot))
        }
        slot.epoch = producerEpoch
        slot.enqueuedAt = DispatchTime.now().uptimeNanoseconds
        slot.hostTime = hostTime
        slot.sampleRate = sampleRate
        slot.channelCount = channelCount
        slot.frameCount = frameCount
        slot.span = span
        slot.holdsOriginal = holdsOriginal
        writeIndex.store((write + span) % Self.slotCount, ordering: .releasing)
        source.add(data: 1)
    }

    private func recordDrop() {
        _ = dropped.wrappingAdd(1, ordering: .relaxed)
        source.add(data: 1)
    }

    private func drain() {
        let oversized = oversizedFrames.exchange(0, ordering: .acquiringAndReleasing)
        if oversized > 0 {
            BridgeLog.audio.error(
                "\(workerQueue.label) dropped \(oversized) frames: callback exceeds queue capacity"
            )
        }
        let dropCount = dropped.exchange(0, ordering: .acquiringAndReleasing)
        if dropCount > 0 { dropHandler(dropCount) }

        var read = readIndex.load(ordering: .relaxed)
        let write = writeIndex.load(ordering: .acquiring)
        while read != write {
            let slot = slots[read]
            let current = epoch.load(ordering: .acquiring)
            if slot.epoch == current && current != installedEpoch {
                waitingForInstall = true
                return
            }
            if slot.epoch == current,
               DispatchTime.now().uptimeNanoseconds - slot.enqueuedAt <= maximumAge {
                handlingHostTime = slot.hostTime
                handlingHoldsOriginal = slot.holdsOriginal
                if let buffer = makeBuffer(at: read) { handler(buffer) } else { dropHandler(1) }
            } else {
                dropHandler(1)
            }
            read = (read + slot.span) % Self.slotCount
            readIndex.store(read, ordering: .releasing)
        }
    }

    /// Rebuilds the slot as a buffer the rest of the pipeline can convert.
    ///
    /// More than two channels — a multichannel interface or an aggregate
    /// device — are folded to mono here. `AVAudioFormat` has no layout-free
    /// form beyond stereo (the initialiser returns nil), and with a discrete
    /// layout `AVAudioConverter` has no idea where the channels go and
    /// renders silence.
    ///
    /// The fold averages over the channels that carry sound, not over all of
    /// them: a microphone on one input of four keeps its full level instead
    /// of losing 12 dB to three idle inputs, and the same programme on two
    /// inputs — a stereo loopback inside an aggregate — stays at unity
    /// instead of summing into clipping.
    ///
    /// "Carries sound" has hysteresis: a channel joins above −50 dBFS and
    /// leaves only after half a second without reaching it. An idle preamp
    /// whose noise hovers near a single threshold would otherwise flip in and
    /// out every block and put a 6 dB tremolo on the voice.
    private func makeBuffer(at index: Int) -> AVAudioPCMBuffer? {
        let slot = slots[index]
        let folds = slot.channelCount > 2
        let channels = AVAudioChannelCount(folds ? 1 : slot.channelCount)
        let frames = AVAudioFrameCount(slot.frameCount)
        let reusable = stagingBuffer.flatMap { buffer -> AVAudioPCMBuffer? in
            guard buffer.format.sampleRate == slot.sampleRate,
                  buffer.format.channelCount == channels,
                  buffer.frameCapacity >= frames else { return nil }
            return buffer
        }

        let buffer: AVAudioPCMBuffer
        if let reusable {
            buffer = reusable
        } else {
            guard let format = AVAudioFormat(
                commonFormat: .pcmFormatFloat32,
                sampleRate: slot.sampleRate,
                channels: channels,
                interleaved: false
            ), let fresh = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)
            else { return nil }
            stagingBuffer = fresh
            buffer = fresh
        }

        buffer.frameLength = frames
        guard let destination = buffer.floatChannelData else { return nil }
        if !folds {
            foldEpoch = nil
        } else if foldEpoch != slot.epoch || foldRate != slot.sampleRate || framesSinceLoud.count != slot.channelCount {
            foldEpoch = slot.epoch
            foldRate = slot.sampleRate
            foldGain = 1
            framesSinceLoud = Array(repeating: Int.max / 2, count: slot.channelCount)
        }
        let framesPerSlot = Self.slotSamples / slot.channelCount
        for part in 0..<slot.span {
            let samples = slots[(index + part) % Self.slotCount].storage.assumingMemoryBound(to: Float.self)
            let offset = part * framesPerSlot
            let count = min(slot.frameCount - offset, framesPerSlot)
            if folds {
                fold(samples, frames: count, channels: slot.channelCount, into: destination[0] + offset)
            } else {
                for channel in 0..<slot.channelCount {
                    (destination[channel] + offset).update(from: samples + channel * count, count: count)
                }
            }
        }
        return buffer
    }

    private func fold(_ samples: UnsafePointer<Float>, frames: Int, channels: Int,
                      into mono: UnsafeMutablePointer<Float>) {
        let length = vDSP_Length(frames)
        let hold = Int(Self.liveChannelHold * foldRate)
        var live = 0
        for channel in 0..<channels {
            var peak: Float = 0
            vDSP_maxmgv(samples + channel * frames, 1, &peak, length)
            framesSinceLoud[channel] = peak > Self.liveChannelPeak
                ? 0 : framesSinceLoud[channel] + frames
            if framesSinceLoud[channel] < hold { live += 1 }
        }
        mono.update(from: samples, count: frames)
        for channel in 1..<channels {
            vDSP_vadd(samples + channel * frames, 1, mono, 1, mono, 1, length)
        }
        // Two correlated inputs can start on the very first sample. Attenuate
        // immediately, ramp only on release when a channel has gone quiet.
        let gain = 1 / Float(max(live, 1))
        var start = min(gain, foldGain)
        var step = (gain - start) / Float(frames)
        vDSP_vrampmul(mono, 1, &start, &step, mono, 1, length)
        foldGain = gain
        var low: Float = -1, high: Float = 1
        vDSP_vclip(mono, 1, &low, &high, mono, 1, length)
    }
}
