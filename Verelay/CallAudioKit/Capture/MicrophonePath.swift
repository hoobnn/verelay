import Accelerate
import AVFoundation
import Foundation
import WebRTCAPM

/// The microphone's first stop: takes what we played to the user back out of
/// what the microphone heard, then hands the rest on.
///
/// Headphones do not make this unnecessary. A 3.5 mm headset shares one ground
/// between its earpieces and its microphone, so the far end leaks into the
/// microphone electrically at around −20 dB. That is too quiet to notice in a
/// plain call, but the translation service recognises it, and speaks it back
/// to the far end at full volume seconds later, where no conferencing app's
/// own canceller can match it to anything.
///
/// Everything here runs on one worker: the IO thread only publishes into the
/// queue, and playback publishes into `PlaybackReference`.
nonisolated final class MicrophonePath: @unchecked Sendable {
    typealias Output = @Sendable (AVAudioPCMBuffer, _ holdsOriginal: Bool) -> Void

    private final class Callback: @unchecked Sendable { weak var owner: MicrophonePath? }
    private let callback: Callback
    private let queue: RealtimeAudioQueue
    private var output: Output?
    private var onClipping: (@Sendable () -> Void)?
    private var onEchoCancellationUnavailable: (@Sendable () -> Void)?
    private var reference: PlaybackReference?
    private var canceller: EchoCanceller?
    private var format: AVAudioFormat?
    private var clippedBlocks = 0
    private var clippingWindowEnd: ContinuousClock.Instant?
    /// AEC emits whole blocks, so a single result can straddle one or more
    /// press/release edges. Carry each run until its last sample is emitted.
    private var pending: [(held: Bool, frames: Int)] = []
    private var lastHold: Bool?
    private var tailFrames = 0

    init() {
        let callback = Callback()
        self.callback = callback
        queue = RealtimeAudioQueue(label: "com.ikuyu.verelay.microphone") { [weak callback] buffer in
            callback?.owner?.process(buffer)
        } onDrop: { count in
            BridgeLog.audio.notice("microphone queue dropped \(count) stale/full buffers")
        }
        callback.owner = self
    }

    /// Without a `reference` the microphone passes through untouched.
    /// `onClipping` is called at most once per install.
    func install(reference: PlaybackReference?, onClipping: (@Sendable () -> Void)? = nil,
                 onEchoCancellationUnavailable: (@Sendable () -> Void)? = nil,
                 output: @escaping Output) {
        replace(reference: reference, onClipping: onClipping,
                onEchoCancellationUnavailable: onEchoCancellationUnavailable, output: output)
    }

    func stop() { replace(reference: nil, onClipping: nil, output: nil) }

    /// Graceful stop, after the input device has stopped producing. Emit
    /// the final partial AEC block without the padding, then close this
    /// generation on its worker. An immediate stop still discards it.
    func finish() async {
        await queue.drainAccepted { [self] in
            if let canceller, let cleaned = canceller.finish() {
                deliver(cleaned)
            }
            reference = nil
            onClipping = nil
            onEchoCancellationUnavailable = nil
            output = nil
            resetCancellation()
        }
    }

    private func replace(reference: PlaybackReference?, onClipping: (@Sendable () -> Void)?,
                         onEchoCancellationUnavailable: (@Sendable () -> Void)? = nil,
                         output: Output?) {
        queue.invalidate { [weak self] in
            guard let self else { return }
            self.reference = reference
            self.onClipping = onClipping
            self.onEchoCancellationUnavailable = onEchoCancellationUnavailable
            self.output = output
            resetCancellation()
            clippedBlocks = 0
            clippingWindowEnd = nil
        }
    }

    /// Realtime-safe.
    func enqueue(_ buffer: CapturedAudio, holdsOriginal: Bool = false) {
        queue.enqueue(buffer, holdsOriginal: holdsOriginal)
    }

    private func resetCancellation() {
        pending.removeAll(keepingCapacity: true)
        lastHold = nil
        tailFrames = 0
        canceller = nil
        format = nil
    }

    private func process(_ buffer: AVAudioPCMBuffer) {
        guard let output else { return }
        noteClipping(in: buffer)
        let held = queue.handlingHoldsOriginal
        if let reference, format != buffer.format {
            resetCancellation()
            format = buffer.format
            canceller = EchoCanceller(format: buffer.format, reference: reference)
            if canceller == nil {
                BridgeLog.audio.error("echo cancellation unavailable for \(buffer.format)")
                reportUnavailable()
            }
        }
        guard let canceller else { output(buffer, held); return }
        if pending.last?.held == held {
            pending[pending.count - 1].frames += Int(buffer.frameLength)
        } else {
            pending.append((held, Int(buffer.frameLength)))
        }
        guard let cleaned = canceller.process(buffer, hostTime: queue.handlingHostTime) else { return }
        deliver(cleaned)
    }

    private func deliver(_ cleaned: AVAudioPCMBuffer) {
        guard let output else { return }
        if canceller?.failed == true { reportUnavailable() }
        let total = Int(cleaned.frameLength)
        var offset = 0
        while offset < total {
            let count = min(total - offset, pending[0].frames)
            suppressFilterTail(in: cleaned, offset: offset, count: count, held: pending[0].held)
            if count == total {
                output(cleaned, pending[0].held)
            } else if let slice = AVAudioPCMBuffer(
                pcmFormat: cleaned.format, frameCapacity: AVAudioFrameCount(count)
            ), let dst = slice.floatChannelData, let src = cleaned.floatChannelData {
                // Only a block spanning a hold boundary needs a copy.
                slice.frameLength = AVAudioFrameCount(count)
                for channel in 0..<Int(cleaned.format.channelCount) {
                    dst[channel].update(from: src[channel] + offset, count: count)
                }
                output(slice, pending[0].held)
            }
            offset += count
            pending[0].frames -= count
            if pending[0].frames == 0 { pending.removeFirst() }
        }
    }

    /// APM delays speech even within complete blocks. Impulse and tone
    /// tests at 8–384 kHz show peaks 8–11 ms late and tails through 27 ms.
    /// Silence the first 30 ms on both edges so the other path never gets
    /// the preceding speech. Keep the AEC adaptive filter and timing intact.
    private func suppressFilterTail(in buffer: AVAudioPCMBuffer, offset: Int, count: Int, held: Bool) {
        if let lastHold, lastHold != held {
            tailFrames = Int((buffer.format.sampleRate * 0.030).rounded(.up))
        }
        lastHold = held
        guard tailFrames > 0, let channels = buffer.floatChannelData else { return }
        let muted = min(tailFrames, count)
        for channel in 0..<Int(buffer.format.channelCount) {
            (channels[channel] + offset).update(repeating: 0, count: muted)
        }
        tailFrames -= muted
    }

    private func reportUnavailable() {
        onEchoCancellationUnavailable?()
        onEchoCancellationUnavailable = nil
    }

    /// A clipped microphone distorts the leak along with the voice, and what
    /// is distorted no longer matches what was played. A stray peak is
    /// harmless, so this waits for a fifth of a second of them in ten.
    private func noteClipping(in buffer: AVAudioPCMBuffer) {
        guard onClipping != nil, let channels = buffer.floatChannelData else { return }
        var peak: Float = 0
        for channel in 0..<Int(buffer.format.channelCount) {
            var value: Float = 0
            vDSP_maxmgv(channels[channel], 1, &value, vDSP_Length(buffer.frameLength))
            peak = max(peak, value)
        }
        guard peak >= 0.999 else { return }
        let now = ContinuousClock.now
        if clippingWindowEnd.map({ now > $0 }) ?? true {
            clippingWindowEnd = now + .seconds(10)
            clippedBlocks = 0
        }
        clippedBlocks += 1
        guard clippedBlocks >= 20 else { return }
        BridgeLog.audio.notice("microphone input is clipping")
        onClipping?()
        onClipping = nil
    }
}

/// WebRTC's AEC3 fed with 10 ms pairs of "captured" and "played at that
/// moment". Not thread-safe.
///
/// The microphone and the headphones may be different devices on different
/// clocks at different rates. Both timestamp their audio on the host clock,
/// so each captured frame is matched to the playback due at the same instant,
/// and the read position is steered by fractions of a sample to stay there.
nonisolated final class EchoCanceller {
    /// Playback is offered this much early: the canceller can only find an
    /// echo that comes after its cause, and the two devices' timestamps are
    /// not exact to the millisecond.
    private static let lead = 0.005
    /// Beyond this the timeline has jumped, not drifted.
    private static let resyncSeconds = 0.002
    private static let maximumSlew = 0.005

    private let apm: OpaquePointer
    private let format: AVAudioFormat
    private let reference: PlaybackReference
    private let captureFrames: Int
    private let renderFrames: Int
    private let blockDuration: Double
    private let referenceStep: Double
    private(set) var failed = false
    private let render: ChannelBlock
    private let renderPointers: [UnsafePointer<Float>?]
    /// Captured audio short of a full 10 ms, waiting for the next block.
    private let pending: ChannelBlock
    private var pendingFrames = 0
    private var nextHostTime: UInt64 = 0
    private var cursor: Double?
    private var output: AVAudioPCMBuffer?

    init?(format: AVAudioFormat, reference: PlaybackReference) {
        // APM requires whole samples per 10 ms tick. For a fractional
        // block (e.g. 220.5 samples at 22,050 Hz), let APM's clock tick
        // slightly slower/faster. Keep every captured sample at its device
        // rate, and interpolate the reference over that same real duration.
        let captureRate = format.sampleRate, renderRate = reference.sampleRate
        guard (8_000...384_000).contains(captureRate),
              (8_000...384_000).contains(renderRate) else { return nil }
        captureFrames = Int((captureRate / 100).rounded())
        renderFrames = Int((renderRate / 100).rounded())
        blockDuration = Double(captureFrames) / captureRate
        referenceStep = blockDuration * renderRate / Double(renderFrames)
        let channels = Int(format.channelCount)
        guard let apm = webrtc_apm_create(Int32(captureFrames * 100), Int32(channels),
                                          Int32(renderFrames * 100), Int32(reference.channelCount))
        else { return nil }
        self.apm = apm
        self.format = format
        self.reference = reference
        render = ChannelBlock(channels: reference.channelCount, frames: renderFrames)
        renderPointers = render.channels.map { UnsafePointer($0) }
        pending = ChannelBlock(channels: channels, frames: captureFrames)
    }

    deinit { webrtc_apm_destroy(apm) }

    /// APM only accepts whole blocks. Complete the last one using silence
    /// at the next expected capture time, then expose only real input frames.
    func finish() -> AVAudioPCMBuffer? {
        let valid = pendingFrames
        guard valid > 0 else { return nil }
        let padding = captureFrames - valid
        guard let silence = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(padding)),
              let channels = silence.floatChannelData else { return nil }
        silence.frameLength = AVAudioFrameCount(padding)
        for channel in 0..<pending.channels.count {
            channels[channel].update(repeating: 0, count: padding)
        }
        let cleaned = process(silence, hostTime: nextHostTime)
        cleaned?.frameLength = AVAudioFrameCount(valid)
        return cleaned
    }

    /// Returns the cleaned audio in whole 10 ms frames, or nil until there is
    /// one. The buffer is reused by the next call.
    func process(_ buffer: AVAudioPCMBuffer, hostTime: UInt64) -> AVAudioPCMBuffer? {
        guard let input = buffer.floatChannelData else { return nil }
        let incoming = Int(buffer.frameLength)
        nextHostTime = hostTime == 0 ? 0 : hostTime &+ HostClock.ticks(Double(incoming) / format.sampleRate)
        let count = (pendingFrames + incoming) / captureFrames
        let channels = pending.channels.count
        guard count > 0 else {
            pending.append(input, from: 0, count: incoming, at: pendingFrames)
            pendingFrames += incoming
            return nil
        }
        let total = count * captureFrames
        if output.map({ Int($0.frameCapacity) < total }) ?? true {
            output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(total))
        }
        guard let output, let cleaned = output.floatChannelData else { return nil }
        output.frameLength = AVAudioFrameCount(total)

        let taken = total - pendingFrames
        for channel in 0..<channels {
            cleaned[channel].update(from: pending.channels[channel], count: pendingFrames)
            (cleaned[channel] + pendingFrames).update(from: input[channel], count: taken)
        }
        // The first frame began before this block did.
        let lag = HostClock.ticks(Double(pendingFrames) / format.sampleRate)
        let begin = hostTime >= lag ? hostTime - lag : 0
        for index in 0..<count {
            readReference(at: begin &+ HostClock.ticks(Double(index) * blockDuration), hasTime: begin > 0)
            let frame: [UnsafeMutablePointer<Float>?] = (0..<channels).map {
                cleaned[$0] + index * captureFrames
            }
            if !webrtc_apm_process(apm, renderPointers, frame), !failed {
                failed = true
                BridgeLog.audio.error("echo cancellation failed for \(format)")
            }
        }
        pendingFrames = incoming - taken
        pending.append(input, from: taken, count: pendingFrames, at: 0)
        return output
    }

    private func readReference(at hostTime: UInt64, hasTime: Bool) {
        guard hasTime, let now = reference.position(at: hostTime) else {
            cursor = nil
            render.clear()
            return
        }
        let target = now + Self.lead * reference.sampleRate
        var position = cursor ?? target
        if abs(target - position) > Self.resyncSeconds * reference.sampleRate { position = target }
        // Close the gap over a quarter second. Even a 2500 ppm clock
        // difference then stays below the discontinuity threshold.
        let slew = (target - position) / (reference.sampleRate * 0.25)
        let step = referenceStep * (1 + min(max(slew, -Self.maximumSlew), Self.maximumSlew))
        reference.read(from: position, step: step, frames: renderFrames) { render.channels[$0] }
        cursor = position + Double(renderFrames) * step
    }
}

/// Fixed storage for a few channels of samples.
private nonisolated final class ChannelBlock {
    let channels: [UnsafeMutablePointer<Float>]
    private let storage: UnsafeMutablePointer<Float>
    private let samples: Int

    init(channels: Int, frames: Int) {
        let samples = channels * frames
        let storage = UnsafeMutablePointer<Float>.allocate(capacity: samples)
        storage.initialize(repeating: 0, count: samples)
        self.channels = (0..<channels).map { storage + $0 * frames }
        self.storage = storage
        self.samples = samples
    }

    deinit { storage.deallocate() }

    func clear() { storage.update(repeating: 0, count: samples) }

    func append(_ source: UnsafePointer<UnsafeMutablePointer<Float>>, from: Int, count: Int, at: Int) {
        for (index, channel) in channels.enumerated() {
            (channel + at).update(from: source[index] + from, count: count)
        }
    }
}
