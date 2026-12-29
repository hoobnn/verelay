import AVFoundation
import Foundation
import Synchronization
import Testing
@testable import Verelay

@Suite(.serialized)
struct PlaybackBoundaryTests {
    private func speech(_ frames: Int) -> Data {
        let samples = (0..<frames).map { frame in
            Int16(12_000 * sin(Double(frame) * .pi * 880 / 24_000))
        }
        return samples.withUnsafeBytes { Data($0) }
    }

    @Test func skippedAudioCannotReachRecorderOrSettleAsHeard() throws {
        let player = TranslationPlayer(manualRendering: true)
        let pcm = Mutex(Data())
        let receipts = Mutex([Bool]())
        player.onTranslationQueued = { bytes in pcm.withLock { $0.append(bytes) } }
        try player.start(device: nil, originalVolume: 0)
        defer { player.stop() }
        let tone = speech(12_000)
        player.enqueue(tone) { heard in receipts.withLock { $0.append(heard) } }
        player.flush()
        player.responseEnded()
        for _ in 0..<5 { _ = try player.renderOffline(frames: 480) }
        #expect(pcm.withLock { $0.isEmpty })
        #expect(receipts.withLock { $0 } == [false])

        player.enqueue(tone) { heard in receipts.withLock { $0.append(heard) } }
        player.enqueue(tone) { heard in receipts.withLock { $0.append(heard) } }
        #expect(pcm.withLock { $0.isEmpty })
        for _ in 0..<10 { _ = try player.renderOffline(frames: 480) }
        player.flush()
        let recorded = pcm.withLock { $0 }
        #expect(receipts.withLock { $0 } == [false, true, false])
        #expect(SilenceGate.peak(of: recorded) > 10_000)
        #expect(recorded.count < tone.count / 2)
    }

    @Test func holdingAndMutingTranslationDoesNotRecordUnplayedSpeech() throws {
        let player = TranslationPlayer(manualRendering: true)
        let pcm = Mutex(Data())
        player.onTranslationQueued = { bytes in pcm.withLock { $0.append(bytes) } }
        try player.start(device: nil, originalVolume: 0, translationVolume: 0)
        defer { player.stop() }
        player.enqueue(speech(24_000))
        for _ in 0..<12 { _ = try player.renderOffline(frames: 480) }
        #expect(pcm.withLock { $0.isEmpty })
        player.setVolumes(original: 0, translation: 1, holdsTranslation: true)
        // The effect can still emit silence it pulled while muted. No new
        // frames may leave the ring, even during this initial lookahead.
        let unread = player.unreadTranslationFramesForTesting
        for _ in 0..<20 { _ = try player.renderOffline(frames: 480) }
        #expect(player.unreadTranslationFramesForTesting == unread)
        let pending = player.queuedTranslationSeconds
        #expect(pending == Double(unread) / TranslationPlayer.translationRate)
        for _ in 0..<10 { _ = try player.renderOffline(frames: 480) }
        #expect(pending == player.queuedTranslationSeconds)
        #expect(pcm.withLock { $0.isEmpty })
        player.setVolumes(original: 0, translation: 0.5)
        for _ in 0..<20 { _ = try player.renderOffline(frames: 480) }
        let peak = pcm.withLock { SilenceGate.peak(of: $0) }
        #expect((5_500...6_100).contains(peak))
    }

    @Test func recordedSpeechFollowsOutputClockDuringCatchUp() throws {
        let player = TranslationPlayer(manualRendering: true)
        let bytes = Mutex(0)
        player.onTranslationQueued = { pcm in bytes.withLock { $0 += pcm.count } }
        try player.start(device: nil)
        defer { player.stop() }
        let tone = speech(24_000)
        for _ in 0..<8 { player.enqueue(tone) }
        for _ in 0..<100 { _ = try player.renderOffline(frames: 480) }
        #expect(player.playbackRateForTesting > 1)
        #expect(player.queuedTranslationSeconds < 6.9)
        let count = bytes.withLock { $0 }
        // One second of rendered speech, regardless of pitch shifter lookahead.
        #expect((40_000...50_000).contains(count))
    }

    @Test func captureTimeOverrideSurvivesBothEdgesOfAHold() throws {
        let player = TranslationPlayer(manualRendering: true)
        try player.start(device: nil, originalVolume: 0)
        defer { player.stop() }
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
        let block = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 2400))
        block.frameLength = 2400
        for i in 0..<2400 { block.floatChannelData![0][i] = Float(sin(Double(i) * .pi / 32)) * 0.25 }
        player.enqueueStagedOriginal(block, holdsOriginal: false)
        player.setVolumes(original: 0, translation: 1, holdsTranslation: true)
        player.enqueueStagedOriginal(block, holdsOriginal: true)
        player.setVolumes(original: 0, translation: 1)
        player.enqueueStagedOriginal(block, holdsOriginal: false)
        var peaks: [Float] = []
        for _ in 0..<16 {
            let output = try player.renderOffline(frames: 480)
            let samples = UnsafeBufferPointer(start: output.floatChannelData![0], count: Int(output.frameLength))
            peaks.append(samples.reduce(Float.zero) { max($0, abs($1)) })
        }
        #expect(peaks[0..<5].allSatisfy { $0 < 0.001 })
        #expect(peaks[6..<10].allSatisfy { $0 > 0.1 })
        #expect(peaks[12...].allSatisfy { $0 < 0.001 })
    }

    @Test func discardingAnInFlightReadKeepsItsStoragePinned() {
        let ring = AudioRing(channels: 1, capacity: 8)
        let before = [Float](repeating: 1, count: 8)
        let after = [Float](repeating: 2, count: 8)
        _ = before.withUnsafeBufferPointer { ptr in ring.write(frames: 8) { _ in ptr.baseAddress! } }
        var output: Float = 0
        var written = 0
        let read = withUnsafeMutablePointer(to: &output) { destination in
            ring.read(frames: 1) { _ in
                ring.discard()
                written = after.withUnsafeBufferPointer { ptr in ring.write(frames: 8) { _ in ptr.baseAddress! } }
                return destination
            }
        }
        #expect(read == 0 && written == 0)
        #expect(output != 2)
        let next = after.withUnsafeBufferPointer { ptr in ring.write(frames: 8) { _ in ptr.baseAddress! } }
        #expect(next == 8)
    }
}

extension PlaybackBoundaryTests {
    @Test(arguments: [false, true])
    func silentLeadInDoesNotConfirmAnAgentReplyUntilSpeechIsRendered(playTone: Bool) throws {
        let player = TranslationPlayer(manualRendering: true)
        try player.start(device: nil, originalVolume: 0)
        defer { player.stop() }
        let router = ResponseAudioRouter(player: player)
        let receipts = Mutex([Bool]())
        let received: @Sendable (Bool) -> Void = { heard in receipts.withLock { $0.append(heard) } }
        _ = router.enqueueAgentAudio(Data(count: 4800), turn: 1, onSettled: received)
        _ = try player.renderOffline(frames: 480)
        #expect(receipts.withLock { $0.isEmpty })
        _ = router.enqueueAgentAudio(speech(2400), turn: 1, onSettled: received)
        router.agentSpeechEnded(turn: 1)
        if playTone {
            for _ in 0..<13 { _ = try player.renderOffline(frames: 480) }
        }
        router.interruptAgent(through: 1)
        #expect(receipts.withLock { $0 } == [playTone])
    }

    @Test func consumedMutedTurnAndSilentTurnSettleUnheard() throws {
        let player = TranslationPlayer(manualRendering: true)
        try player.start(device: nil, translationVolume: 0)
        defer { player.stop() }
        let router = ResponseAudioRouter(player: player)
        let receipts = Mutex([Bool]())
        let received: @Sendable (Bool) -> Void = { heard in receipts.withLock { $0.append(heard) } }
        _ = router.enqueueAgentAudio(speech(2400), turn: 1, onSettled: received)
        router.agentSpeechEnded(turn: 1)
        for _ in 0..<15 { _ = try player.renderOffline(frames: 480) }
        player.setVolumes(original: 0, translation: 1)
        _ = router.enqueueAgentAudio(Data(count: 4800), turn: 2, onSettled: received)
        router.agentSpeechEnded(turn: 2)
        for _ in 0..<15 { _ = try player.renderOffline(frames: 480) }
        #expect(receipts.withLock { $0 } == [false, false])
    }
}

extension PlaybackBoundaryTests {
    @Test(arguments: [false, true], [1, 8])
    func interruptAfterIdleWithdrawsOnlyUnrenderedSpeech(playThrough: Bool, seconds: Int) throws {
        let player = TranslationPlayer(manualRendering: true)
        let receipts = Mutex([Bool]())
        let bytes = Mutex(0)
        player.onRenderedSpeech = { data, _ in bytes.withLock { $0 += data.count } }
        try player.start(device: nil, originalVolume: 0)
        defer { player.stop() }
        let router = ResponseAudioRouter(player: player)
        for _ in 0..<50 { _ = try player.renderOffline(frames: 480) }
        let tone = speech(24_000)
        for _ in 0..<seconds {
            _ = router.enqueueAgentAudio(tone, turn: 1) { heard in receipts.withLock { $0.append(heard) } }
        }
        router.agentSpeechEnded(turn: 1)
        for _ in 0..<(playThrough ? 15 : 1) {
            _ = try player.renderOffline(frames: 480)
            // Source reads don't constitute delivery until speech reaches
            // the time-pitch output. Compare these at every render boundary.
            #expect(receipts.withLock { $0 } == (bytes.withLock { $0 } > 0 ? [true] : []))
        }
        let recorded = bytes.withLock { $0 }
        if playThrough { #expect(recorded > 0) }
        router.interruptAgent(through: 1)
        #expect(receipts.withLock { $0 } == [recorded > 0])
        #expect(!player.isPlaying)
        for _ in 0..<20 { _ = try player.renderOffline(frames: 480) }
        #expect(bytes.withLock { $0 } == recorded)
        // Resetting an old AU buffer must not suppress the next reply.
        _ = router.enqueueAgentAudio(tone, turn: 2) { heard in receipts.withLock { $0.append(heard) } }
        router.agentSpeechEnded(turn: 2)
        for _ in 0..<20 { _ = try player.renderOffline(frames: 480) }
        #expect(receipts.withLock { $0 } == [recorded > 0, true])
        #expect(bytes.withLock { $0 } > recorded)
    }

    @Test func shortTurnsPrefetchedTogetherAreConfirmedIndividuallyWithoutRecording() throws {
        let player = TranslationPlayer(manualRendering: true)
        try player.start(device: nil)
        defer { player.stop() }
        let router = ResponseAudioRouter(player: player)
        let receipts = Mutex([Bool]())
        for turn in 1...3 {
            _ = router.enqueueAgentAudio(speech(480), turn: turn) { heard in receipts.withLock { $0.append(heard) } }
            router.agentSpeechEnded(turn: turn)
        }
        _ = try player.renderOffline(frames: 480)
        #expect(receipts.withLock { $0 } == [true])
        #expect(player.isPlaying)
        router.interruptAgent(through: 3)
        #expect(receipts.withLock { $0 } == [true, false, false])
    }
}

extension PlaybackBoundaryTests {
    @Test func skippingBeforeSpeechOnsetAlsoDiscardsTheEffectsLookahead() throws {
        let player = TranslationPlayer(manualRendering: true)
        let bytes = Mutex(0)
        let receipts = Mutex([Bool]())
        player.onRenderedSpeech = { data, _ in bytes.withLock { $0 += data.count } }
        try player.start(device: nil, originalVolume: 0)
        defer { player.stop() }
        let router = ResponseAudioRouter(player: player)
        // A 20 ms lead-in fits inside the effect's initial prefetch, but
        // the listener has only been given the first 10 ms when we skip.
        _ = router.enqueueAgentAudio(Data(count: 960) + speech(2400), turn: 1) { heard in
            receipts.withLock { $0.append(heard) }
        }
        router.agentSpeechEnded(turn: 1)
        _ = try player.renderOffline(frames: 480)
        #expect(receipts.withLock { $0.isEmpty })
        #expect(bytes.withLock { $0 } == 0)
        router.interruptAgent(through: 1)
        for _ in 0..<20 {
            let mix = try player.renderOffline(frames: 480)
            let samples = UnsafeBufferPointer(start: mix.floatChannelData![0], count: Int(mix.frameLength))
            #expect(samples.allSatisfy { abs($0) < 0.001 })
        }
        #expect(receipts.withLock { $0 } == [false])
        #expect(bytes.withLock { $0 } == 0)
    }
}
