import Accelerate
import AVFoundation
import CoreAudio
import Foundation
import Synchronization

/// Two independent lanes rendered by `AVAudioSourceNode`s that pull from
/// lock-free rings, mixed and peak-limited on one output device.
///
/// Why pull rather than `AVAudioPlayerNode.scheduleBuffer`: the original lane
/// arrives in ~10 ms capture blocks, and scheduling each one from a worker
/// queue made its playback timing depend on that queue's jitter — any late
/// block was an audible gap. A pull model with a small jitter buffer gives a
/// constant latency, conceals nothing, and catches up in one step when the
/// capture clock outruns the output clock.
///
/// Gain and ducking are applied per sample with
/// one-pole smoothing, so slider moves and ducks are click-free at any rate
/// and gains above 100 % are plain multiplications ahead of the limiter.
/// Every engine mutation stays serialized on `control`.
nonisolated final class TranslationPlayer: @unchecked Sendable {
    /// 24 kHz mono Int16 is the service's fixed output format.
    static let translationRate = 24_000.0
    /// Translation queued beyond this is dropped for the rest of the response.
    static let translationBacklog = 15.0
    /// Original-lane jitter buffer: playback starts once this much is queued…
    static let originalTarget = 0.04
    /// …and jumps back to the target if capture runs this far ahead.
    static let originalCeiling = 0.2
    /// Ducked original level while translated speech is audible.
    static let duckLevel: Float = 0.25
    /// Translated speech is played faster, pitch unchanged, once this much
    /// is queued, so the lag behind the speaker stays bounded instead of
    /// growing until the 15 s cut discards a whole response.
    static let catchUpBacklog = 3.0
    /// Faster still past this.
    static let rushBacklog = 6.0
    /// Back to normal speed once the queue drains below this.
    static let relaxedBacklog = 1.5
    static let catchUpRate: Float = 1.15
    static let rushRate: Float = 1.3

    private let control = DispatchQueue(label: "com.ikuyu.verelay.player", qos: .userInitiated)
    private let controlKey = DispatchSpecificKey<UInt8>()
    private let engine = AVAudioEngine()
    private let limiter = AVAudioUnitEffect(audioComponentDescription: AudioComponentDescription(
        componentType: kAudioUnitType_Effect,
        componentSubType: kAudioUnitSubType_PeakLimiter,
        componentManufacturer: kAudioUnitManufacturer_Apple,
        componentFlags: 0, componentFlagsMask: 0
    ))
    /// Time-compresses the translation lane under backlog. Bypassed at
    /// normal speed so the common case is untouched by the phase vocoder.
    private let timePitch = AVAudioUnitTimePitch()
    private var playbackRate: Float = 1
    private let manualRendering: Bool
    private var prepared = false
    private var originalNode: AVAudioSourceNode?
    private var translationNode: AVAudioSourceNode?
    private var originalRing: AudioRing?
    private var translationRing: AudioRing?
    private var originalFormat: AVAudioFormat?
    private var played: PlaybackReference?
    private var converter: OriginalAudioConverter?
    private var previousHold: Bool?
    private var stagedGain: Float = 1
    private var speechTap: RenderedSpeechTap?
    private struct Receipt {
        let turn: Int?
        var frame: Int
        var end: Int
        var closed: Bool
        let settled: @Sendable (Bool) -> Void
    }
    private var discardedThrough = 0
    private var receipts: [Receipt] = []
    private var scratch: [Float] = []
    private let mix = MixState()
    private var suppressResponse = false
    private var responseActive = false
    private var reportedPlaying = false
    private var statusTimer: DispatchSourceTimer?
    private var lastSpeechStop: ContinuousClock.Instant?
    private var lastMetric: ContinuousClock.Instant = .now
    var onPlaybackChange: (@Sendable (Bool) -> Void)?
    var onWarning: (@Sendable (String) -> Void)?
    /// PCM submitted to the recorder after rendering, on the control queue.
    /// Set before starting the player. Skipping pending speech emits nothing.
    var onRenderedSpeech: (@Sendable (Data, ContinuousClock.Instant) -> Void)?
    var onTranslationQueued: (@Sendable (Data) -> Void)?
    #if DEBUG
    var onTranslationAcceptedForTesting: (@Sendable (Data) -> Void)?
    #endif

    /// Shared between the control queue (writes targets, reads counters) and
    /// the render thread (reads targets, bumps counters).
    private final class MixState: @unchecked Sendable {
        static let capacity = Int(translationRate * (translationBacklog + 1))
        let progress = SpeechRenderProgress(capacity: capacity)
        let originalGain = AtomicGain(1)
        let translationGain = AtomicGain(1)
        let ducks = Atomic<Bool>(false)
        let holdsTranslation = Atomic<Bool>(false)
        let underruns = Atomic<Int>(0)
        let catchUps = Atomic<Int>(0)
    }

    /// Render-thread-only smoothing state for one lane.
    private final class LaneState: @unchecked Sendable {
        var gain: Float
        var duck: Float = 1
        var primed = false
        init(gain: Float) { self.gain = gain }
    }

    convenience init() { self.init(manualRendering: false) }

    init(manualRendering: Bool) {
        self.manualRendering = manualRendering
        control.setSpecific(key: controlKey, value: 1)
    }

    deinit { stop() }

    func start(device: AudioOutputDevice?, originalVolume: Float = 1,
               translationVolume: Float = 1, ducksOriginal: Bool = false,
               capturesReference: Bool = false) throws {
        try withControl {
            guard !prepared else { return }
            if let device {
                var status = OSStatus(kAudioUnitErr_InvalidElement)
                engine.outputNode.withAudioUnit { unit in
                    guard let unit else { return }
                    var id = device.id
                    status = AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice,
                        kAudioUnitScope_Global, 0, &id, UInt32(MemoryLayout<AudioDeviceID>.size))
                }
                guard status == noErr else { throw CallAudioError.status("select output", status) }
            }
            let outputFormat = manualRendering
                ? AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!
                : engine.outputNode.inputFormat(forBus: 0)
            guard outputFormat.sampleRate > 0,
                  let original = AVAudioFormat(standardFormatWithSampleRate: outputFormat.sampleRate, channels: 2),
                  let translation = AVAudioFormat(standardFormatWithSampleRate: Self.translationRate, channels: 1)
            else { throw CallAudioError("output device reports no usable format") }

            discardedThrough = 0
            mix.progress.start()
            mix.originalGain.value = Self.clamped(originalVolume)
            mix.translationGain.value = Self.clamped(translationVolume)
            mix.holdsTranslation.store(false, ordering: .relaxed)
            stagedGain = mix.originalGain.value
            previousHold = nil
            mix.ducks.store(ducksOriginal, ordering: .relaxed)
            let originalRing = AudioRing(channels: 2, capacity: Int(outputFormat.sampleRate))
            let translationRing = AudioRing(
                channels: 1, capacity: MixState.capacity
            )
            let originalNode = Self.originalSource(
                format: original, ring: originalRing, translation: translationRing, mix: mix
            )
            let translationNode = Self.translationSource(
                format: translation, ring: translationRing, mix: mix
            )
            engine.attach(originalNode)
            engine.attach(translationNode)
            engine.attach(timePitch)
            engine.attach(limiter)
            timePitch.rate = 1
            timePitch.bypass = true
            playbackRate = 1
            do {
                try engine.connectNode(originalNode, to: engine.mainMixerNode, format: original)
                try engine.connectNode(translationNode, to: timePitch, format: translation)
                try engine.connectNode(timePitch, to: engine.mainMixerNode, format: translation)
                try engine.connectNode(engine.mainMixerNode, to: limiter, format: outputFormat)
                try engine.connectNode(limiter, to: engine.outputNode, format: outputFormat)
                if manualRendering {
                    try engine.enableManualRenderingMode(.offline, format: outputFormat, maximumFrameCount: 4096)
                }
                if capturesReference {
                    let played = PlaybackReference(
                        sampleRate: outputFormat.sampleRate,
                        channelCount: min(2, Int(outputFormat.channelCount))
                    )
                    try observePlayback(into: played)
                    self.played = played
                }
                let tap = RenderedSpeechTap(
                    queue: control, progress: mix.progress,
                    records: onRenderedSpeech != nil || onTranslationQueued != nil
                ) { [onRenderedSpeech, onTranslationQueued] data, timestamp in
                    onRenderedSpeech?(data, timestamp)
                    onTranslationQueued?(data)
                }
                try tap.install(on: timePitch)
                speechTap = tap
                try engine.start()
            } catch {
                engine.stop()
                stopObservingPlayback()
                engine.detach(originalNode)
                engine.detach(translationNode)
                engine.detach(timePitch)
                engine.detach(limiter)
                if manualRendering { engine.disableManualRenderingMode() }
                throw error
            }
            self.originalNode = originalNode
            self.translationNode = translationNode
            self.originalRing = originalRing
            self.translationRing = translationRing
            originalFormat = original
            converter = OriginalAudioConverter()
            suppressResponse = false
            responseActive = false
            reportedPlaying = false
            prepared = true
        }
    }

    /// Original gain follows incoming blocks, translation gain follows the render cycle.
    /// `holdsTranslation` fades translated speech out and keeps what is
    /// queued, to play on from there once it is cleared.
    func setVolumes(original: Float, translation: Float, holdsTranslation: Bool = false) {
        mix.originalGain.value = Self.clamped(original)
        mix.translationGain.value = Self.clamped(translation)
        mix.holdsTranslation.store(holdsTranslation, ordering: .relaxed)
    }

    func stop() {
        withControl {
            guard prepared else { return }
            prepared = false
            stopStatusTimer()
            engine.stop()
            discardPendingSpeech()
            stopObservingPlayback()
            if let originalNode { engine.detach(originalNode) }
            if let translationNode { engine.detach(translationNode) }
            engine.detach(timePitch)
            engine.detach(limiter)
            if manualRendering { engine.disableManualRenderingMode() }
            originalNode = nil
            translationNode = nil
            originalRing = nil
            translationRing = nil
            converter = nil
            originalFormat = nil
            lastSpeechStop = nil
            if reportedPlaying { reportedPlaying = false; onPlaybackChange?(false) }
        }
    }

    /// Bound the player queue as well as the network queue. On overload stop
    /// voice output through this response's end; subtitles continue intact.
    /// Returns whether the PCM frames were accepted into the render ring.
    @discardableResult
    func enqueue(_ pcm: Data, turn: Int? = nil,
                 onFirstRender: (@Sendable (Bool) -> Void)? = nil) -> Bool {
        withControl {
            guard prepared, !suppressResponse, let ring = translationRing,
                  !pcm.isEmpty, pcm.count.isMultiple(of: 2) else { return false }
            responseActive = true
            let frames = pcm.count / 2
            let consumed = renderedThrough
            settleReceipts(before: consumed)
            let ahead = Double(ring.writtenFrames - consumed) / Self.translationRate
            guard ahead + Double(frames) / Self.translationRate <= Self.translationBacklog else {
                suppressResponse = true
                onWarning?("audio.backlog")
                BridgeLog.audio.error("translation backlog exceeded 15 s; suppressing current response")
                return false
            }
            if scratch.count < frames { scratch = [Float](repeating: 0, count: frames) }
            let start = ring.writtenFrames
            if start == consumed, !hasEffectTail, playbackRate == 1 {
                // A drained effect may still contain prefetched padding.
                // Discard only that silence before starting a new utterance.
                timePitch.reset()
                mix.progress.discardLookahead()
            }
            let written = scratch.withUnsafeMutableBufferPointer { floats in
                pcm.withUnsafeBytes { bytes in
                    let samples = bytes.bindMemory(to: Int16.self).baseAddress!
                    vDSP_vflt16(samples, 1, floats.baseAddress!, 1, vDSP_Length(frames))
                    var scale = Float(1) / 32_768
                    vDSP_vsmul(floats.baseAddress!, 1, &scale, floats.baseAddress!, 1, vDSP_Length(frames))
                }
                return ring.write(frames: frames, allowPartial: false) { _ in UnsafePointer(floats.baseAddress!) }
            }
            guard written == frames else { return false }
            if let onFirstRender {
                receipts.append(Receipt(turn: turn, frame: start, end: start + frames,
                                        closed: turn == nil, settled: onFirstRender))
            } else if let turn, receipts.last?.turn == turn {
                receipts[receipts.count - 1].end = start + frames
            }
            #if DEBUG
            onTranslationAcceptedForTesting?(pcm)
            #endif
            if !reportedPlaying { reportedPlaying = true; onPlaybackChange?(true) }
            startStatusTimer()
            if let stopped = lastSpeechStop {
                BridgeLog.audio.notice(
                    "speech-stop to first audio received: \(String(describing: stopped.duration(to: .now))); "
                        + "queued ahead \(ahead) s (not measured hardware latency)"
                )
                lastSpeechStop = nil
            }
            reportQueues()
            return true
        }
    }

    func responseEnded() {
        withControl {
            suppressResponse = false
            responseActive = false
            if !receipts.isEmpty {
                receipts[receipts.count - 1].closed = true
                settleReceipts(before: renderedThrough)
            }
        }
    }

    func speechStopped() {
        withControl { lastSpeechStop = .now }
    }

    /// Converts to the lane's output format and hands it to the render ring.
    func enqueueStagedOriginal(_ source: AVAudioPCMBuffer, holdsOriginal: Bool? = nil) {
        withControl {
            guard prepared, let format = originalFormat, let ring = originalRing else { return }
            // Bind the override to these samples before the jitter buffer.
            // Neither edge of a hold may change an earlier block's gain.
            let held = holdsOriginal ?? mix.holdsTranslation.load(ordering: .relaxed)
            if let previousHold, held != previousHold { converter = OriginalAudioConverter() }
            previousHold = held
            guard let buffer = converter?.convert(source, to: format),
                  let channels = buffer.floatChannelData else { return }
            let frames = Int(buffer.frameLength)
            let goal = mix.originalGain.value
            let gainStep = Self.smoothing(seconds: 0.015, rate: Float(format.sampleRate))
            if goal == 0 { stagedGain = 0 }
            var gain = stagedGain
            for index in 0..<frames {
                gain += (goal - gain) * gainStep
                let applied = held ? max(1, gain) : gain
                channels[0][index] *= applied
                channels[1][index] *= applied
            }
            stagedGain = abs(goal - gain) < 1e-5 ? goal : gain
            if ring.write(frames: frames, source: { UnsafePointer(channels[$0]) }) < frames {
                _ = mix.catchUps.wrappingAdd(1, ordering: .relaxed)
            }
            reportQueues()
        }
    }

    /// Interrupt translated speech without interrupting the original lane.
    func flush() {
        withControl {
            guard prepared else { return }
            discardPendingSpeech()
            // A ring discard cannot withdraw frames already inside the AU.
            timePitch.reset()
            mix.progress.discardLookahead()
            suppressResponse = responseActive
            updatePlaybackState()
        }
    }

    func drainRenderedSpeech() {
        withControl { speechTap?.drain() }
    }

    /// A board can be cleared between two status timer ticks.
    func confirmRenderedSpeech() {
        withControl {
            settleReceipts(before: renderedThrough)
        }
    }

    private var renderedThrough: Int { max(discardedThrough, mix.progress.rendered) }
    private var hasEffectTail: Bool { mix.progress.soundingThrough > discardedThrough }
    private var pendingFrames: Int { max(0, (translationRing?.writtenFrames ?? 0) - renderedThrough) }
    var isPlaying: Bool { withControl { pendingFrames > 0 || hasEffectTail } }
    var queuedTranslationSeconds: Double {
        withControl { Double(pendingFrames) / Self.translationRate }
    }

    #if DEBUG
    /// Excludes frames already pulled into the time-pitch unit.
    var unreadTranslationFramesForTesting: Int {
        withControl { translationRing?.availableFrames ?? 0 }
    }
    #endif

    /// Uses the production graph without opening a hardware device.
    func renderOffline(frames: AVAudioFrameCount) throws -> AVAudioPCMBuffer {
        try withControl {
            let buffer = AVAudioPCMBuffer(pcmFormat: engine.manualRenderingFormat, frameCapacity: frames)!
            _ = try engine.renderOffline(frames, to: buffer)
            speechTap?.drain()
            updatePlaybackState()
            return buffer
        }
    }

    /// What this player's device is given to play, for echo cancellation.
    var playbackReference: PlaybackReference? { withControl { played } }

    // MARK: - playback reference

    /// Reads the limiter's output on the render thread: the last node, so it
    /// carries every gain, duck, speed change and dropped frame the listener
    /// hears. `installTap` would deliver the same audio 100 ms or more late.
    private func observePlayback(into reference: PlaybackReference) throws {
        let context = Unmanaged.passUnretained(reference).toOpaque()
        let status = limiter.withAudioUnit { AudioUnitAddRenderNotify($0, Self.renderNotify, context) }
        guard status == noErr else { throw CallAudioError.status("observe playback", status) }
    }

    /// Call with the engine stopped: the callback holds `played` unretained.
    private func stopObservingPlayback() {
        speechTap?.uninstall(from: timePitch)
        speechTap = nil
        guard let played else { return }
        let context = Unmanaged.passUnretained(played).toOpaque()
        _ = limiter.withAudioUnit { AudioUnitRemoveRenderNotify($0, Self.renderNotify, context) }
        self.played = nil
    }

    private static let renderNotify: AURenderCallback = { context, flags, time, _, frames, data in
        guard flags.pointee.contains(.unitRenderAction_PostRender),
              !flags.pointee.contains(.unitRenderAction_PostRenderError),
              time.pointee.mFlags.contains(.hostTimeValid),
              time.pointee.mHostTime != 0, let data else { return noErr }
        let reference = Unmanaged<PlaybackReference>.fromOpaque(context).takeUnretainedValue()
        let list = UnsafeMutableAudioBufferListPointer(data)
        let silent = flags.pointee.contains(.unitRenderAction_OutputIsSilence)
        let requiredBytes = Int(frames) * MemoryLayout<Float>.size
        reference.write(frames: Int(frames), hostTime: time.pointee.mHostTime) { channel in
            guard !silent, channel < list.count,
                  list[channel].mNumberChannels == 1,
                  Int(list[channel].mDataByteSize) >= requiredBytes else { return nil }
            return list[channel].mData.map { UnsafePointer($0.assumingMemoryBound(to: Float.self)) }
        }
        return noErr
    }

    // MARK: - render

    private static func originalSource(format: AVAudioFormat, ring: AudioRing,
                                       translation: AudioRing, mix: MixState) -> AVAudioSourceNode {
        let rate = Float(format.sampleRate)
        let target = Int(originalTarget * format.sampleRate)
        let ceiling = Int(originalCeiling * format.sampleRate)
        let attack = smoothing(seconds: 0.04, rate: rate)
        let release = smoothing(seconds: 0.3, rate: rate)
        let state = LaneState(gain: mix.originalGain.value)
        return AVAudioSourceNode(format: format) { _, _, frameCount, output in
            let list = UnsafeMutableAudioBufferListPointer(output)
            let frames = Int(frameCount)
            guard list.count == ring.channelCount else { return kAudioUnitErr_FormatNotSupported }
            let channel = { (index: Int) in list[index].mData!.assumingMemoryBound(to: Float.self) }

            var available = ring.availableFrames
            if !state.primed, available >= target { state.primed = true }
            if available > ceiling {
                ring.discard(keeping: target)
                available = target
                _ = mix.catchUps.wrappingAdd(1, ordering: .relaxed)
            }
            var copied = 0
            if state.primed {
                copied = ring.read(frames: frames, into: channel)
                if copied < frames {
                    state.primed = false
                    _ = mix.underruns.wrappingAdd(1, ordering: .relaxed)
                }
            }
            for index in 0..<list.count where copied < frames {
                (channel(index) + copied).update(repeating: 0, count: frames - copied)
            }

            let speaking = (translation.availableFrames > 0 || mix.progress.soundingThrough > 0)
                && mix.translationGain.value > 0
                && !mix.holdsTranslation.load(ordering: .relaxed)
            let duckGoal: Float = mix.ducks.load(ordering: .relaxed) && speaking ? duckLevel : 1
            let duckStep = duckGoal < state.duck ? attack : release
            var duck = state.duck
            let left = channel(0), right = channel(1)
            for frame in 0..<frames {
                duck += (duckGoal - duck) * duckStep
                left[frame] *= duck
                right[frame] *= duck
            }
            state.duck = abs(duckGoal - duck) < 1e-5 ? duckGoal : duck
            return noErr
        }
    }

    private static func translationSource(format: AVAudioFormat, ring: AudioRing,
                                          mix: MixState) -> AVAudioSourceNode {
        let gainStep = smoothing(seconds: 0.015, rate: Float(format.sampleRate))
        let state = LaneState(gain: mix.translationGain.value)
        return AVAudioSourceNode(format: format) { isSilence, _, frameCount, output in
            let list = UnsafeMutableAudioBufferListPointer(output)
            let frames = Int(frameCount)
            guard let samples = list.first?.mData?.assumingMemoryBound(to: Float.self) else {
                return kAudioUnitErr_FormatNotSupported
            }
            let holds = mix.holdsTranslation.load(ordering: .relaxed)
            // Held and faded out: leave the queue where it is.
            if holds, state.gain < 0.01 {
                state.gain = 0
                samples.update(repeating: 0, count: frames)
                isSilence.pointee = true
                mix.progress.pulled(samples, count: 0, start: 0, frames: frames)
                return noErr
            }
            let goal = holds ? 0 : mix.translationGain.value
            var gain = state.gain
            let delivered = ring.readRange(frames: frames, into: { _ in samples })
            let copied = delivered?.count ?? 0
            for frame in 0..<copied {
                gain += (goal - gain) * gainStep
                samples[frame] *= gain
            }
            if copied < frames {
                (samples + copied).update(repeating: 0, count: frames - copied)
                // Volume changes also settle while no audio is queued.
                if gain != goal {
                    for _ in copied..<frames { gain += (goal - gain) * gainStep }
                }
                if copied == 0 { isSilence.pointee = true }
            }
            mix.progress.pulled(samples, count: copied, start: delivered?.lowerBound ?? 0, frames: frames)
            state.gain = abs(goal - gain) < 1e-5 ? goal : gain
            return noErr
        }
    }

    /// Per-sample coefficient of a one-pole smoother with time constant `seconds`.
    private static func smoothing(seconds: Float, rate: Float) -> Float {
        1 - exp(-1 / (seconds * rate))
    }

    // MARK: - status

    /// Runs only while translated speech is queued: a session is silent far
    /// longer than it speaks, and 50 wakeups a second add up over a call.
    private func startStatusTimer() {
        guard statusTimer == nil, !manualRendering else { return }
        let timer = DispatchSource.makeTimerSource(queue: control)
        timer.schedule(deadline: .now() + .milliseconds(20), repeating: .milliseconds(20),
                       leeway: .milliseconds(5))
        timer.setEventHandler { [weak self] in self?.updatePlaybackState() }
        timer.resume()
        statusTimer = timer
    }

    private func stopStatusTimer() {
        statusTimer?.cancel()
        statusTimer = nil
    }

    private func discardPendingSpeech() {
        guard let ring = translationRing else { return }
        ring.discard()
        settleReceipts(before: renderedThrough, droppingRest: true)
        discardedThrough = ring.writtenFrames
    }

    private func settleReceipts(before position: Int, droppingRest: Bool = false) {
        guard !receipts.isEmpty else { return }
        var completed: [(Receipt, Bool)] = []
        for index in receipts.indices {
            let receipt = receipts[index]
            let until = max(receipt.frame, min(position, receipt.end))
            let heard = mix.progress.hasSound(in: receipt.frame..<until)
            if heard || droppingRest || (receipt.closed && until == receipt.end) {
                completed.append((receipt, heard))
            } else {
                // A leading all-zero packet can be followed by speech for
                // the same turn. Wait for sound or an explicit end.
                receipts[index].frame = until
                break
            }
        }
        if !completed.isEmpty { receipts.removeFirst(completed.count) }
        for (receipt, heard) in completed { receipt.settled(heard) }
    }

    /// Called on the control queue. Reports transitions the render thread cannot.
    private func updatePlaybackState() {
        guard prepared else { return }
        adjustPlaybackRate()
        let rendered = renderedThrough
        let playing = (translationRing?.writtenFrames ?? 0) > rendered || hasEffectTail
        settleReceipts(before: rendered)
        if playing != reportedPlaying {
            reportedPlaying = playing
            onPlaybackChange?(playing)
        }
        if !playing { stopStatusTimer() }
        reportQueues()
    }

    /// Steps the translation lane between normal, catch-up and rush speeds
    /// with hysteresis, so the rate changes a few times per backlog rather
    /// than every tick. Called on `control`.
    private func adjustPlaybackRate() {
        let backlog = Double(pendingFrames) / Self.translationRate
        var rate = playbackRate
        if backlog >= Self.rushBacklog {
            rate = Self.rushRate
        } else if backlog >= Self.catchUpBacklog {
            rate = max(rate, Self.catchUpRate)
        } else if backlog < Self.relaxedBacklog {
            rate = 1
        }
        guard rate != playbackRate else { return }
        BridgeLog.audio.notice(
            "translation backlog \(String(format: "%.1f", backlog)) "
                + "s; playback rate \(playbackRate) → \(rate)"
        )
        playbackRate = rate
        timePitch.rate = rate
        timePitch.bypass = rate == 1
        mix.progress.rate.value = rate
    }

    var playbackRateForTesting: Float { withControl { playbackRate } }

    private func reportQueues() {
        guard lastMetric.duration(to: .now) >= .seconds(2) else { return }
        lastMetric = .now
        let rate = originalFormat?.sampleRate ?? 48_000
        let original = Double(originalRing?.availableFrames ?? 0) / rate
        let translation = Double(pendingFrames) / Self.translationRate
        let underruns = mix.underruns.exchange(0, ordering: .relaxed)
        let catchUps = mix.catchUps.exchange(0, ordering: .relaxed)
        BridgeLog.audio.info(
            "playback queue: original \(original) s, translation \(translation) "
                + "s; original underruns \(underruns), catch-ups \(catchUps)"
        )
    }

    /// The last reference can be released by a timer on this queue.
    /// Avoid dispatch_sync onto ourselves when deinit then calls stop().
    private func withControl<T>(_ work: () throws -> T) rethrows -> T {
        if DispatchQueue.getSpecific(key: controlKey) != nil { return try work() }
        return try control.sync(execute: work)
    }

    private static func clamped(_ gain: Float) -> Float {
        gain.isFinite ? min(max(gain, 0), 2) : 0
    }
}

/// Owns format-dependent conversion. Rebuilt on source/output changes, including
/// mono → stereo and stereo → mono. Output ownership passes to the player.
nonisolated final class OriginalAudioConverter {
    private var converter: AVAudioConverter?
    private var sourceFormat: AVAudioFormat?
    private var destinationFormat: AVAudioFormat?

    func convert(_ source: AVAudioPCMBuffer, to destination: AVAudioFormat) -> AVAudioPCMBuffer? {
        if sourceFormat != source.format || destinationFormat != destination {
            converter = AVAudioConverter(from: source.format, to: destination)
            sourceFormat = source.format
            destinationFormat = destination
            if source.format.channelCount == 1, destination.channelCount > 1 {
                converter?.channelMap = Array(repeating: NSNumber(value: 0), count: Int(destination.channelCount))
            } else if destination.channelCount == 1 {
                converter?.downmix = true
            }
        }
        guard let converter else { return nil }
        let frames = AVAudioFrameCount(ceil(Double(source.frameLength) * destination.sampleRate / source.format.sampleRate) + 64)
        guard let output = AVAudioPCMBuffer(pcmFormat: destination, frameCapacity: frames) else { return nil }
        var supplied = false
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { _, state in
            guard !supplied else { state.pointee = .noDataNow; return nil }
            supplied = true
            state.pointee = .haveData
            return source
        }
        guard status != .error, output.frameLength > 0 else { return nil }
        return output
    }
}
