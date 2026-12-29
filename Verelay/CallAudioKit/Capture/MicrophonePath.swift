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
    /// Evaluates microphone peaks in fixed 10 ms windows so sparse spikes do
    /// not scale with IO buffer size, reporting once after 20 clipped windows
    /// (0.2 s) within ten seconds.
    private struct ClippingDetector {
        private var clippedWindows = 0
        private var windowEnd: ContinuousClock.Instant?
        private var probeRate = 0.0
        private var probeFrames = 0
        private var probeClipped = false

        mutating func inspect(_ buffer: AVAudioPCMBuffer) -> Bool {
            guard let channels = buffer.floatChannelData else { return false }
            let rate = buffer.format.sampleRate
            if probeRate != rate {
                probeRate = rate
                probeFrames = 0
                probeClipped = false
            }
            let windowFrames = max(1, Int((rate * 0.01).rounded()))
            let totalFrames = Int(buffer.frameLength)
            let channelCount = Int(buffer.format.channelCount)
            var offset = 0
            while offset < totalFrames {
                let step = min(windowFrames - probeFrames, totalFrames - offset)
                if !probeClipped {
                    for channel in 0..<channelCount {
                        var peak: Float = 0
                        vDSP_maxmgv(channels[channel] + offset, 1, &peak, vDSP_Length(step))
                        if peak >= 0.999 { probeClipped = true; break }
                    }
                }
                probeFrames += step
                offset += step
                guard probeFrames == windowFrames else { continue }
                let clipped = probeClipped
                probeFrames = 0
                probeClipped = false
                guard clipped else { continue }
                let now = ContinuousClock.now
                if windowEnd.map({ now > $0 }) ?? true {
                    windowEnd = now + .seconds(10)
                    clippedWindows = 0
                }
                clippedWindows += 1
                if clippedWindows >= 20 { return true }
            }
            return false
        }
    }

    private let callback: Callback
    private let queue: RealtimeAudioQueue
    private var output: Output?
    private var onClipping: (@Sendable () -> Void)?
    private var onEchoCancellationUnavailable: (@Sendable () -> Void)?
    private var reference: PlaybackReference?
    private var canceller: EchoCanceller?
    private var format: AVAudioFormat?
    private var clipping = ClippingDetector()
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
            clipping = ClippingDetector()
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
            // Drain any complete or partial blocks held by the previous
            // canceller before switching to the new device layout.
            if let tail = canceller?.finish() { deliver(tail) }
            resetCancellation()
            format = buffer.format
            canceller = EchoCanceller(format: buffer.format, reference: reference)
            if canceller != nil {
                BridgeLog.audio.notice(
                    "echo cancellation active: capture \(Int(buffer.format.sampleRate)) Hz "
                        + "\(buffer.format.channelCount) ch, reference \(Int(reference.sampleRate)) Hz "
                        + "\(reference.channelCount) ch"
                )
            } else {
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
    /// is distorted no longer matches what was played.
    private func noteClipping(in buffer: AVAudioPCMBuffer) {
        guard onClipping != nil, clipping.inspect(buffer) else { return }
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
    /// Playback is offered this much early so negative timestamp skew between
    /// independent capture and output devices stays causal for AEC3.
    private static let lead = 0.010
    /// Sustained median offset beyond 2–5 ms (scaled by measured jitter noise)
    /// snaps the cursor to recover from dropped IO buffers and timeline jumps.
    private static let minResyncSeconds = 0.0020
    private static let maxResyncSeconds = 0.0050
    private static let maxDriftGateSeconds = 0.012
    private static let maximumSlew = 0.005
    /// Defer capture briefly on small output buffers so reads stay behind `newest`.
    private static let maxDeferredBlocks = 2
    private static let maxAwaitRenderSeconds = 0.030

    /// Fixed-size ring of per-callback alignment errors. The full-window median
    /// rejects isolated timestamp spikes (up to half the window) while detecting
    /// persistent jumps; the newest half gives an unbiased post-jump magnitude.
    private struct ErrorWindow {
        static let capacity = 17
        private var samples: [(error: Double, anchor: Int)] = []
        private var nextIndex = 0

        var count: Int { samples.count }

        mutating func clear() {
            samples.removeAll(keepingCapacity: true)
            nextIndex = 0
        }

        mutating func append(_ value: Double, anchor: Int) {
            if samples.count < Self.capacity {
                samples.append((value, anchor))
            } else {
                samples[nextIndex] = (value, anchor)
                nextIndex = (nextIndex + 1) % Self.capacity
            }
        }

        func median() -> Double { Self.median(of: samples.map(\.error)) }

        /// True when at least two distinct playback anchors agree on an error
        /// exceeding `threshold` in the given direction, preventing a single
        /// bad timestamp from a large render buffer from flipping the median.
        func hasMultipleAnchors(exceeding threshold: Double, positive: Bool) -> Bool {
            var firstAnchor: Int?
            for entry in samples where abs(entry.error) > threshold && (entry.error > 0) == positive {
                if let firstAnchor {
                    if firstAnchor != entry.anchor { return true }
                } else {
                    firstAnchor = entry.anchor
                }
            }
            return false
        }

        /// Mean of consecutive tail observations exceeding `threshold` in the
        /// same direction across at least `take` capture callbacks AND `take`
        /// distinct playback anchors, so a single bad timestamp on either side
        /// cannot trigger a fast resync.
        func sustainedTail(count take: Int, exceeding threshold: Double) -> Double? {
            let n = samples.count
            guard n >= take, take > 0 else { return nil }
            var sum = 0.0
            var matched = 0
            var distinctAnchors = 0
            var lastAnchor: Int?
            var positive: Bool?
            for step in 1...n {
                let entry = samples[(nextIndex + n - step) % n]
                guard abs(entry.error) > threshold else { break }
                if let positive, (entry.error > 0) != positive { break }
                positive = entry.error > 0
                sum += entry.error
                matched += 1
                if lastAnchor != entry.anchor {
                    distinctAnchors += 1
                    lastAnchor = entry.anchor
                }
                if matched >= take, distinctAnchors >= take {
                    return sum / Double(matched)
                }
            }
            return nil
        }

        func recentMedian() -> Double {
            let take = (samples.count + 1) / 2
            guard take > 0 else { return 0 }
            let n = samples.count
            let recent = ((n - take)..<n).map { samples[(nextIndex + $0) % n].error }
            return Self.median(of: recent)
        }

        private static func median(of values: [Double]) -> Double {
            guard !values.isEmpty else { return 0 }
            let sorted = values.sorted()
            let mid = sorted.count / 2
            return sorted.count.isMultiple(of: 2)
                ? 0.5 * (sorted[mid - 1] + sorted[mid])
                : sorted[mid]
        }
    }

    /// Exponentially-weighted online linear regression (Welford form) of
    /// open-loop reference offset over time. Estimates crystal clock drift and
    /// residual timestamp jitter, gating with a Student-t critical factor and
    /// Wiener shrinkage so HAL jitter does not FM-modulate the read step.
    private struct DriftEstimator {
        private static let windowSeconds = 15.0
        private static let significance = 3.0
        private static let minElapsedSeconds = 0.30
        private static let minObservations = 5

        private var count = 0
        private var weight = 0.0
        private var meanT = 0.0
        private var meanY = 0.0
        private var varT = 0.0
        private var covTY = 0.0
        private var varY = 0.0

        mutating func observe(time: Double, offset: Double, dt: Double) {
            let decay = exp(-dt / Self.windowSeconds)
            let nextWeight = weight * decay + 1
            let dT = time - meanT
            let dY = offset - meanY
            meanT += dT / nextWeight
            meanY += dY / nextWeight
            varT = varT * decay + dT * (time - meanT)
            covTY = covTY * decay + dT * (offset - meanY)
            varY = varY * decay + dY * (offset - meanY)
            weight = nextWeight
            count += 1
        }

        var noiseStdSeconds: Double? {
            guard count >= 8, let fit = regression() else { return nil }
            return sqrt(fit.residual / fit.df)
        }

        func estimatedSlew(elapsed: Double) -> (slew: Double, predictedOffset: Double)? {
            guard count >= Self.minObservations, elapsed >= Self.minElapsedSeconds,
                  let fit = regression() else { return nil }
            let variance = (fit.residual / fit.df) / varT
            // Exact tail scaling from normal z to Student-t with `df` degrees of freedom.
            let t2 = fit.df * (exp(Self.significance * Self.significance / fit.df) - 1)
            let slope2 = fit.slope * fit.slope
            guard slope2 > t2 * variance else { return nil }
            let slew = fit.slope * (1 - variance / slope2)
            return (slew, meanY + fit.slope * (elapsed - meanT))
        }

        private func regression() -> (slope: Double, residual: Double, df: Double)? {
            guard varT > 1e-6 else { return nil }
            let slope = covTY / varT
            return (slope, max(0, varY - slope * covTY), max(weight - 2, 1))
        }
    }

    private struct Metrics {
        var lastReport: ContinuousClock.Instant = .now
        var lastResyncLog: ContinuousClock.Instant?
        var frames = 0
        var renderFrames = 0
        var inputEnergy = 0.0
        var outputEnergy = 0.0
        var renderEnergy = 0.0
        var resyncs = 0
        var missingReference = 0
        var underruns = 0
        var overruns = 0
        var deferred = 0

        mutating func noteResync(deltaMs: Double) {
            resyncs += 1
            let now = ContinuousClock.now
            guard lastResyncLog.map({ now - $0 >= .seconds(2) }) ?? true else { return }
            lastResyncLog = now
            BridgeLog.audio.notice(
                "echo cancellation resynced reference by \(String(format: "%+.1f", deltaMs)) ms"
            )
        }

        mutating func reportIfDue(_ snapshot: () -> (errorMs: Double, jitterMs: Double, driftPpm: Double)) {
            let now = ContinuousClock.now
            guard frames > 0, now - lastReport >= .seconds(5) else { return }
            let state = snapshot()
            let inDb = 10 * log10(inputEnergy / Double(frames) + 1e-12)
            let outDb = 10 * log10(outputEnergy / Double(frames) + 1e-12)
            let refDb = renderFrames > 0 ? 10 * log10(renderEnergy / Double(renderFrames) + 1e-12) : -120
            let message = "echo cancellation: in \(String(format: "%.1f", inDb)) dBFS → "
                + "out \(String(format: "%.1f", outDb)) dBFS, ref \(String(format: "%.1f", refDb)) dBFS, "
                + "err \(String(format: "%+.1f", state.errorMs)) ms (±\(String(format: "%.1f", state.jitterMs)) ms), "
                + "drift \(String(format: "%+.0f", state.driftPpm)) ppm; "
                + "resyncs \(resyncs), missing-ref \(missingReference), underruns \(underruns), "
                + "overruns \(overruns), deferred \(deferred)"
            let anomalous = resyncs > 0 || missingReference > 0 || underruns > 0 || overruns > 0
            let savedResyncLog = lastResyncLog
            self = Metrics(lastReport: now, lastResyncLog: savedResyncLog)
            if anomalous { BridgeLog.audio.notice("\(message)") }
            else { BridgeLog.audio.info("\(message)") }
        }
    }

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
    private var capturePointers: [UnsafeMutablePointer<Float>?]
    /// Captured audio short of a full 10 ms, plus at most `maxDeferredBlocks`
    /// full frames waiting for the render thread to cover the lead window.
    private let pending: ChannelBlock
    private var pendingFrames = 0
    private var nextHostTime: UInt64 = 0
    private var cursor: Double?
    private var nominalCursor = 0.0
    private var elapsed = 0.0
    private var startupSettled = false
    private var errors = ErrorWindow()
    private var drift = DriftEstimator()
    private var currentSlew = 0.0
    private var callbackStep: Double
    private var metrics = Metrics()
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
        callbackStep = referenceStep
        render = ChannelBlock(channels: reference.channelCount, frames: renderFrames)
        renderPointers = render.channels.map { UnsafePointer($0) }
        capturePointers = Array(repeating: nil, count: channels)
        pending = ChannelBlock(channels: channels, frames: captureFrames * (Self.maxDeferredBlocks + 1))
    }

    deinit { webrtc_apm_destroy(apm) }

    /// APM only accepts whole blocks. Complete any remaining frames using
    /// silence at the next expected capture time, then expose only real input.
    func finish() -> AVAudioPCMBuffer? {
        let valid = pendingFrames
        guard valid > 0 else { return nil }
        let remainder = valid % captureFrames
        let padding = remainder == 0 ? 0 : captureFrames - remainder
        guard let tail = AVAudioPCMBuffer(
            pcmFormat: format, frameCapacity: AVAudioFrameCount(max(padding, 1))
        ), let channels = tail.floatChannelData else { return nil }
        tail.frameLength = AVAudioFrameCount(padding)
        for channel in 0..<pending.channels.count {
            channels[channel].update(repeating: 0, count: padding)
        }
        let cleaned = process(tail, hostTime: nextHostTime, flushPending: true)
        cleaned?.frameLength = AVAudioFrameCount(valid)
        return cleaned
    }

    /// Returns the cleaned audio in whole 10 ms frames, or nil until there is
    /// one. The buffer is reused by the next call.
    func process(_ buffer: AVAudioPCMBuffer, hostTime: UInt64) -> AVAudioPCMBuffer? {
        process(buffer, hostTime: hostTime, flushPending: false)
    }

    private func process(_ buffer: AVAudioPCMBuffer, hostTime: UInt64, flushPending: Bool) -> AVAudioPCMBuffer? {
        guard let input = buffer.floatChannelData else { return nil }
        let incoming = Int(buffer.frameLength)
        if incoming > 0 {
            nextHostTime = hostTime == 0 ? 0 : hostTime &+ HostClock.ticks(Double(incoming) / format.sampleRate)
        }
        let available = (pendingFrames + incoming) / captureFrames
        let channels = pending.channels.count
        let lag = HostClock.ticks(Double(pendingFrames) / format.sampleRate)
        let begin = hostTime >= lag ? hostTime - lag : 0

        var emit = available
        // Only defer when the capture callback cadence fits within the 20 ms
        // deferral budget; deferring on a large callback (e.g. 128 ms) would
        // hold speech until the next callback arrives.
        if !flushPending, begin > 0, incoming <= Self.maxDeferredBlocks * captureFrames {
            let previouslyDeferred = pendingFrames / captureFrames
            while emit > 0, (available - emit) < Self.maxDeferredBlocks,
                  awaitsReference(at: begin &+ HostClock.ticks(Double(emit - 1) * blockDuration),
                                  blockOffset: emit - 1) {
                emit -= 1
            }
            let newlyDeferred = available - max(emit, previouslyDeferred)
            if newlyDeferred > 0 { metrics.deferred += newlyDeferred }
        }
        guard emit > 0 else {
            pending.append(input, from: 0, count: incoming, at: pendingFrames)
            pendingFrames += incoming
            return nil
        }

        let total = emit * captureFrames
        if output.map({ Int($0.frameCapacity) < total }) ?? true {
            output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(total))
        }
        guard let output, let cleaned = output.floatChannelData else { return nil }
        output.frameLength = AVAudioFrameCount(total)

        let fromPending = min(pendingFrames, total)
        let fromInput = total - fromPending
        for channel in 0..<channels {
            cleaned[channel].update(from: pending.channels[channel], count: fromPending)
            (cleaned[channel] + fromPending).update(from: input[channel], count: fromInput)
        }
        let keepPending = pendingFrames - fromPending
        let keepInput = incoming - fromInput
        pending.shiftLeft(by: fromPending, keeping: keepPending)
        pending.append(input, from: fromInput, count: keepInput, at: keepPending)
        pendingFrames = keepPending + keepInput

        // Observe the HAL clock once per capture callback so a large buffer
        // (multiple 10 ms blocks from one timestamp) cannot multiply a single
        // outlier into a confirmed discontinuity.
        updateSync(at: begin, hasTime: begin > 0, blocks: emit)
        for index in 0..<emit {
            readReference(hasTime: begin > 0)
            for channel in 0..<channels {
                capturePointers[channel] = cleaned[channel] + index * captureFrames
            }
            metrics.inputEnergy += meanEnergy(count: channels, frames: captureFrames) {
                UnsafePointer(cleaned[$0] + index * captureFrames)
            }
            if !webrtc_apm_process(apm, renderPointers, capturePointers), !failed {
                failed = true
                BridgeLog.audio.error("echo cancellation failed for \(format)")
            }
            metrics.outputEnergy += meanEnergy(count: channels, frames: captureFrames) {
                UnsafePointer(cleaned[$0] + index * captureFrames)
            }
            metrics.frames += captureFrames
        }
        if cursor != nil {
            nominalCursor += Double(emit * renderFrames) * referenceStep
            elapsed += Double(emit) * blockDuration
        }
        metrics.reportIfDue {
            (
                errorMs: errors.median() / reference.sampleRate * 1_000,
                jitterMs: (drift.noiseStdSeconds ?? 0) * 1_000,
                driftPpm: currentSlew * 1_000_000
            )
        }
        return output
    }

    private func resetSync(to newCursor: Double?, settled: Bool) {
        cursor = newCursor
        nominalCursor = newCursor ?? 0
        elapsed = 0
        startupSettled = settled
        errors.clear()
        drift = DriftEstimator()
        currentSlew = 0
        callbackStep = referenceStep
    }

    private func awaitsReference(at hostTime: UInt64, blockOffset: Int) -> Bool {
        guard let ref = reference.position(at: hostTime) else { return false }
        let target = ref.position + Self.lead * reference.sampleRate
        let projected = cursor.map { $0 + Double(blockOffset) * Double(renderFrames) * callbackStep } ?? target
        return reference.awaitsRender(
            from: max(projected, target),
            step: callbackStep,
            frames: renderFrames,
            maxGap: Self.maxAwaitRenderSeconds * reference.sampleRate
        )
    }

    private func updateSync(at hostTime: UInt64, hasTime: Bool, blocks: Int) {
        guard hasTime, let ref = reference.position(at: hostTime) else {
            resetSync(to: nil, settled: false)
            return
        }
        let target = ref.position + Self.lead * reference.sampleRate
        guard let current = cursor else {
            resetSync(to: target, settled: false)
            return
        }
        let dt = Double(blocks) * blockDuration
        let error = target - current
        errors.append(error, anchor: ref.anchor)

        // Center out single-sample startup jitter once before the adaptive filter
        // finishes converging.
        if !startupSettled {
            if errors.count >= ErrorWindow.capacity || (errors.count >= 3 && elapsed >= 0.12) {
                resetSync(to: current + errors.median(), settled: true)
            }
            return
        }

        let noiseStd = drift.noiseStdSeconds
        let resyncSec = noiseStd.map { min(Self.maxResyncSeconds, max(Self.minResyncSeconds, 7.0 * $0)) }
            ?? Self.maxResyncSeconds
        let resync = resyncSec * reference.sampleRate

        let fastNoise = noiseStd ?? Self.maxResyncSeconds
        let fastThreshold = max(resyncSec, 3.5 * fastNoise) * reference.sampleRate
        if let jump = errors.sustainedTail(count: fastNoise > 0.0005 ? 3 : 2, exceeding: fastThreshold) {
            resetSync(to: current + jump, settled: true)
            metrics.noteResync(deltaMs: jump / reference.sampleRate * 1_000)
            return
        }
        let windowReady = errors.count == ErrorWindow.capacity || (errors.count >= 5 && elapsed >= 0.5)
        if windowReady {
            let medianError = errors.median()
            if abs(medianError) > resync,
               errors.hasMultipleAnchors(exceeding: resync, positive: medianError > 0) {
                let jump = errors.recentMedian()
                resetSync(to: current + jump, settled: true)
                metrics.noteResync(deltaMs: jump / reference.sampleRate * 1_000)
                return
            }
        }

        if abs(error) <= Self.maxDriftGateSeconds * reference.sampleRate {
            drift.observe(time: elapsed,
                          offset: (target - nominalCursor) / reference.sampleRate,
                          dt: dt)
        }
        let previousSlew = currentSlew
        if let estimate = drift.estimatedSlew(elapsed: elapsed) {
            currentSlew = min(max(estimate.slew, -Self.maximumSlew), Self.maximumSlew)
            // When drift first locks after a slow-callback warmup, clear any
            // accumulated warmup lag once without discarding the regression.
            if previousSlew == 0 {
                let fittedTarget = nominalCursor + estimate.predictedOffset * reference.sampleRate
                if abs(fittedTarget - current) > 0.0015 * reference.sampleRate {
                    cursor = fittedTarget
                    errors.clear()
                }
            }
        } else {
            currentSlew = 0
        }
        callbackStep = referenceStep * (1 + currentSlew)
    }

    private func readReference(hasTime: Bool) {
        guard hasTime, let position = cursor else {
            metrics.missingReference += 1
            render.clear()
            return
        }
        let missing = reference.read(from: position, step: callbackStep, frames: renderFrames) { render.channels[$0] }
        metrics.overruns += missing.overrun
        metrics.underruns += missing.underrun
        metrics.renderEnergy += meanEnergy(count: renderPointers.count, frames: renderFrames) { renderPointers[$0] }
        metrics.renderFrames += renderFrames
        cursor = position + Double(renderFrames) * callbackStep
    }

    private func meanEnergy(count: Int, frames: Int, channel: (Int) -> UnsafePointer<Float>?) -> Double {
        var sum = 0.0
        for index in 0..<count {
            guard let pointer = channel(index) else { continue }
            var channelSum: Float = 0
            vDSP_svesq(pointer, 1, &channelSum, vDSP_Length(frames))
            sum += Double(channelSum)
        }
        return sum / Double(max(count, 1))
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

    func shiftLeft(by offset: Int, keeping count: Int) {
        guard count > 0, offset > 0 else { return }
        for channel in channels {
            channel.update(from: channel + offset, count: count)
        }
    }
}
