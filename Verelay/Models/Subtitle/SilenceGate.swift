import Foundation

/// Decides which 16 kHz mono Int16 chunks are worth uploading.
///
/// The service bills input audio by duration, and a session left running
/// between calls — or through the long silences of one — streamed digital
/// zeros the whole time. The gate stops the upload once a side has been quiet
/// for `hangover` and resumes it on the first loud chunk, prefixed with the
/// `preroll` it held back so the onset of the next word is not clipped.
///
/// The hangover has to outlast the service's own end-of-turn silence
/// (`session.created` reports 2500 ms; Gemini needs ~6–7 s): stopping sooner
/// would leave the last utterance of a turn without the silence that closes it.
/// For a microphone, passing raw room audio through an 8-second hangover would
/// also upload background speakers, so after `holdSeconds` of quiet the gate
/// substitutes digital zeros for evicted preroll chunks for a full `hangover`
/// of zero silence, preserving the exact sample timeline on resume.
nonisolated struct SilenceGate {
    private enum Metric {
        case peak
        case rms
    }

    enum Phase: Equatable {
        case open
        case muting
        case closed
    }

    /// RMS level (−33 dBFS) separating near-field speech from office chatter
    /// and single-sample clicks without relying on fragile peak thresholds.
    private static let microphoneRMSThreshold: Int16 = 734
    /// Conservative RMS level (−40 dBFS) distinguishing active speech from
    /// office room noise for session-rotation quiet checks even when the
    /// microphone upload gate is turned off.
    private static let activeSpeechRMSThreshold = 328
    /// Short raw-audio tail before substituting zeros during the drain hangover,
    /// preserving soft endings and brief inter-word pauses.
    private static let microphoneHoldSeconds: Double = 1.0

    /// Magnitude a chunk must exceed to count as sound (peak or RMS per mode).
    let threshold: Int16
    private let holdBytes: Int
    /// Zero-filled silent tail emitted after `holdBytes` before closing (`0` for digital silence).
    private let drainBytes: Int
    private let prerollBytes: Int
    private let metric: Metric

    private(set) var phase: Phase
    /// Bytes accumulated in the current quiet phase (`open` hold or `muting` zero drain).
    private var phaseBytes = 0
    private var preroll: [(data: Data, level: Int)] = []
    private var prerollCount = 0
    /// Measured level of the chunk most recently passed to `admit`.
    private(set) var lastLevel = 0
    /// Loudest evicted chunk level actually suppressed while muting or paused.
    private(set) var maxSuppressedLevel = 0

    /// Whether chunks are currently being uploaded (raw voice or zero-filled drain).
    var isOpen: Bool { phase != .closed }

    /// Exact digital silence, allowing for rounding in the resampler. Safe for
    /// any source: a tap on an app that is not playing reads zeros.
    static func digitalSilence(hangoverSeconds: Double = 3) -> SilenceGate {
        SilenceGate(threshold: 8, hangoverSeconds: hangoverSeconds, prerollSeconds: 0.5)
    }

    /// Gates a microphone on frame RMS (−33 dBFS), starting paused so initial
    /// room chatter is not uploaded before the user speaks.
    static func microphone(hangoverSeconds: Double = 3) -> SilenceGate {
        SilenceGate(
            threshold: microphoneRMSThreshold,
            holdSeconds: microphoneHoldSeconds,
            drainSeconds: hangoverSeconds,
            prerollSeconds: 0.5,
            metric: .rms,
            startsOpen: false
        )
    }

    init(threshold: Int16, hangoverSeconds: Double, prerollSeconds: Double) {
        self.init(
            threshold: threshold,
            holdSeconds: hangoverSeconds,
            drainSeconds: 0,
            prerollSeconds: prerollSeconds,
            metric: .peak,
            startsOpen: true
        )
    }

    private init(
        threshold: Int16,
        holdSeconds: Double,
        drainSeconds: Double,
        prerollSeconds: Double,
        metric: Metric,
        startsOpen: Bool
    ) {
        let bytesPerSecond = Resampler.targetSampleRate * Double(MemoryLayout<Int16>.size)
        self.threshold = threshold
        self.holdBytes = Int(holdSeconds * bytesPerSecond)
        self.drainBytes = Int(drainSeconds * bytesPerSecond)
        self.prerollBytes = Int(prerollSeconds * bytesPerSecond)
        self.metric = metric
        self.phase = startsOpen ? .open : .closed
    }

    /// The chunks to upload now, oldest first; empty while the gate is shut.
    /// When `chunk` was zero-padded to a full frame (e.g. `flushTail`), pass
    /// `measuredBytes` so RMS is evaluated only over real unpadded samples.
    mutating func admit(_ chunk: Data, measuredBytes: Int? = nil) -> [Data] {
        let measured = measuredBytes.map { chunk.prefix(min($0, chunk.count)) } ?? chunk
        let level = Self.level(of: measured, metric: metric)
        lastLevel = level
        if level > Int(threshold) {
            phaseBytes = 0
            guard phase != .open else { return [chunk] }
            phase = .open
            let released = preroll.map(\.data) + [chunk]
            preroll.removeAll(keepingCapacity: true)
            prerollCount = 0
            return released
        }

        switch phase {
        case .open:
            phaseBytes += chunk.count
            if phaseBytes >= holdBytes {
                phase = drainBytes > 0 ? .muting : .closed
                // Only actual zero-filled chunks count toward `drainBytes` so
                // the service always receives a full silent tail even if a
                // background speaker spoke during the 1 s voice hold.
                phaseBytes = 0
                maxSuppressedLevel = 0
            }
            return [chunk]

        case .muting:
            let emitted = bufferQuiet(chunk, level: level, emitZeros: true)
            if phaseBytes >= drainBytes {
                phase = .closed
                phaseBytes = 0
            }
            return emitted

        case .closed:
            _ = bufferQuiet(chunk, level: level, emitZeros: false)
            return []
        }
    }

    private mutating func bufferQuiet(_ chunk: Data, level: Int, emitZeros: Bool) -> [Data] {
        preroll.append((chunk, level))
        prerollCount += chunk.count
        var emitted: [Data] = []
        while prerollCount > prerollBytes, !preroll.isEmpty {
            let evicted = preroll.removeFirst()
            prerollCount -= evicted.data.count
            maxSuppressedLevel = max(maxSuppressedLevel, evicted.level)
            if emitZeros {
                emitted.append(Data(count: evicted.data.count))
                phaseBytes += evicted.data.count
            }
        }
        return emitted
    }

    private static func level(of pcm: Data, metric: Metric) -> Int {
        switch metric {
        case .peak: peak(of: pcm)
        case .rms: rms(of: pcm)
        }
    }

    static func peak(of pcm: Data) -> Int {
        pcm.withUnsafeBytes { raw -> Int in
            var loudest: Int32 = 0
            // `Int32` because `abs(Int16.min)` overflows Int16.
            for sample in raw.bindMemory(to: Int16.self) {
                let magnitude = abs(Int32(sample))
                if magnitude > loudest { loudest = magnitude }
            }
            return Int(loudest)
        }
    }

    static func hasActiveSpeech(_ pcm: Data) -> Bool {
        rms(of: pcm) > activeSpeechRMSThreshold
    }

    private static func rms(of pcm: Data) -> Int {
        pcm.withUnsafeBytes { raw -> Int in
            let samples = raw.bindMemory(to: Int16.self)
            guard !samples.isEmpty else { return 0 }
            var sumSquares = 0.0
            for sample in samples {
                let value = Double(sample)
                sumSquares += value * value
            }
            return Int((sumSquares / Double(samples.count)).squareRoot().rounded())
        }
    }
}
