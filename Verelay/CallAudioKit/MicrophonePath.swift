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
    typealias Output = @Sendable (AVAudioPCMBuffer) -> Void

    private final class Callback: @unchecked Sendable { weak var owner: MicrophonePath? }
    private let callback: Callback
    private let queue: RealtimeAudioQueue
    private var output: Output?
    private var onClipping: (@Sendable () -> Void)?
    private var reference: PlaybackReference?
    private var canceller: EchoCanceller?
    private var format: AVAudioFormat?
    private var clippedBlocks = 0
    private var clippingWindowEnd: ContinuousClock.Instant?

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
                 output: @escaping Output) {
        replace(reference: reference, onClipping: onClipping, output: output)
    }

    func stop() { replace(reference: nil, onClipping: nil, output: nil) }

    private func replace(reference: PlaybackReference?, onClipping: (@Sendable () -> Void)?,
                         output: Output?) {
        queue.invalidate()
        queue.perform { [weak self] in
            guard let self else { return }
            self.reference = reference
            self.onClipping = onClipping
            self.output = output
            canceller = nil
            format = nil
            clippedBlocks = 0
            clippingWindowEnd = nil
        }
    }

    /// Realtime-safe.
    func enqueue(_ buffer: CapturedAudio) { queue.enqueue(buffer) }

    private func process(_ buffer: AVAudioPCMBuffer) {
        guard let output else { return }
        noteClipping(in: buffer)
        if let reference, format != buffer.format {
            format = buffer.format
            canceller = EchoCanceller(format: buffer.format, reference: reference)
            if canceller == nil {
                BridgeLog.audio.error("echo cancellation unavailable for \(buffer.format)")
            }
        }
        guard let canceller else { output(buffer); return }
        if let cleaned = canceller.process(buffer, hostTime: queue.handlingHostTime) {
            output(cleaned)
        }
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
    private static let maximumSlew = 0.001

    private let apm: OpaquePointer
    private let format: AVAudioFormat
    private let reference: PlaybackReference
    private let captureFrames: Int
    private let renderFrames: Int
    private let render: ChannelBlock
    private let renderPointers: [UnsafePointer<Float>?]
    /// Captured audio short of a full 10 ms, waiting for the next block.
    private let pending: ChannelBlock
    private var pendingFrames = 0
    private var cursor: Double?
    private var output: AVAudioPCMBuffer?

    init?(format: AVAudioFormat, reference: PlaybackReference) {
        let captureRate = Int(format.sampleRate), renderRate = Int(reference.sampleRate)
        let channels = Int(format.channelCount)
        guard Double(captureRate) == format.sampleRate, Double(renderRate) == reference.sampleRate,
              let apm = webrtc_apm_create(Int32(captureRate), Int32(channels),
                                          Int32(renderRate), Int32(reference.channelCount))
        else { return nil }
        self.apm = apm
        self.format = format
        self.reference = reference
        captureFrames = captureRate / 100
        renderFrames = renderRate / 100
        render = ChannelBlock(channels: reference.channelCount, frames: renderFrames)
        renderPointers = render.channels.map { UnsafePointer($0) }
        pending = ChannelBlock(channels: channels, frames: captureFrames)
    }

    deinit { webrtc_apm_destroy(apm) }

    /// Returns the cleaned audio in whole 10 ms frames, or nil until there is
    /// one. The buffer is reused by the next call.
    func process(_ buffer: AVAudioPCMBuffer, hostTime: UInt64) -> AVAudioPCMBuffer? {
        guard let input = buffer.floatChannelData else { return nil }
        let incoming = Int(buffer.frameLength)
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
        let begin = hostTime &- HostClock.ticks(Double(pendingFrames) / format.sampleRate)
        for index in 0..<count {
            readReference(at: begin &+ HostClock.ticks(Double(index) * 0.01), hasTime: hostTime > 0)
            let frame: [UnsafeMutablePointer<Float>?] = (0..<channels).map {
                cleaned[$0] + index * captureFrames
            }
            _ = webrtc_apm_process(apm, renderPointers, frame)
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
        // Closes the gap over about a second.
        let slew = (target - position) / reference.sampleRate
        let step = 1 + min(max(slew, -Self.maximumSlew), Self.maximumSlew)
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
