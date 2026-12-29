import AVFoundation
import Foundation
import Synchronization
import Testing
@testable import Verelay

@Suite(.serialized)
struct RecordingTimelineTests {
    private struct Chunk: Sendable {
        let pcm: Data
        let timestamp: ContinuousClock.Instant
        var end: ContinuousClock.Instant {
            timestamp + .seconds(Double(pcm.count / 2) / TranslationPlayer.translationRate)
        }
    }

    private func tone(rate: Int = 24_000, milliseconds: Int) -> Data {
        let samples = (0..<(rate * milliseconds / 1_000)).map { frame in
            Int16(10_000 * sin(Double(frame) * 2 * .pi * 500 / Double(rate)))
        }
        return samples.withUnsafeBytes { Data($0) }
    }

    private func read(_ track: SessionRecorder.Track, recorder: SessionRecorder, directory: URL) throws -> [Float] {
        let url = SessionHistory.recordingURL(for: recorder.id, track: track, in: directory)
        let file = try AVAudioFile(forReading: url)
        let buffer = try #require(AVAudioPCMBuffer(
            pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)
        ))
        try file.read(into: buffer)
        let samples = try #require(buffer.floatChannelData?[0])
        return Array(UnsafeBufferPointer(start: samples, count: Int(buffer.frameLength)))
    }

    /// Measure the actual signal after decoding, not just the container's
    /// duration. Allow AAC's small onset and tail smearing at either edge.
    private func activeMilliseconds(_ audio: [Float], rate: Int) throws -> ClosedRange<Int> {
        let first = try #require(audio.firstIndex { abs($0) > 0.08 })
        let last = try #require(audio.lastIndex { abs($0) > 0.08 })
        return (first * 1_000 / rate)...(last * 1_000 / rate)
    }

    @Test func delayedDrainUsesDeviceTimestampsAndIgnoresStaleSilentBuffers() throws {
        let queue = DispatchQueue(label: "com.ikuyu.verelay.test.render-time")
        let chunks = Mutex<[Chunk]>([])
        let tap = RenderedSpeechTap(queue: queue) { data, timestamp in
            chunks.withLock { $0.append(Chunk(pcm: data, timestamp: timestamp)) }
        }
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 24_000, channels: 1))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 240))
        buffer.frameLength = 240
        for index in 0..<240 { buffer.floatChannelData![0][index] = 0.25 }
        let now = ContinuousClock.now
        let host = mach_absolute_time()
        queue.sync {
            tap.renderForTesting(buffer, hostTime: host - HostClock.ticks(0.5))
            tap.renderForTesting(buffer, hostTime: host - HostClock.ticks(0.3), silent: true)
            tap.renderForTesting(buffer, hostTime: host - HostClock.ticks(0.1))
            tap.drain()
        }
        let received = chunks.withLock { $0 }
        try #require(received.count == 2)
        let age = received[0].timestamp.duration(to: now)
        let span = received[0].timestamp.duration(to: received[1].timestamp)
        #expect(age >= .milliseconds(495) && age <= .milliseconds(505))
        #expect(span >= .milliseconds(399) && span <= .milliseconds(401))
    }

    @Test func offlinePlaybackPreservesFourHundredMillisecondsOfSilence() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let recorder = SessionRecorder(id: UUID(), directory: directory)
        let player = TranslationPlayer(manualRendering: true)
        let chunks = Mutex<[Chunk]>([])
        player.onRenderedSpeech = { data, time in
            chunks.withLock { $0.append(Chunk(pcm: data, timestamp: time)) }
        }
        try player.start(device: nil)
        defer { player.stop() }
        let pulse = tone(milliseconds: 100)
        player.enqueue(pulse + Data(count: 9_600 * 2) + pulse)
        for _ in 0..<75 { _ = try player.renderOffline(frames: 480) }
        let delivered = chunks.withLock { $0 }
        let gaps = zip(delivered, delivered.dropFirst()).map { $0.end.duration(to: $1.timestamp) }
        let gap = try #require(gaps.max())
        #expect(gap >= .milliseconds(385) && gap <= .milliseconds(415))
        #expect(gaps.allSatisfy { $0 >= .zero })

        // Simulate the control queue handing off the whole burst at once.
        for chunk in delivered { recorder.append(chunk.pcm, to: .localTranslation, at: chunk.timestamp) }
        recorder.finish()
        let audio = try read(.localTranslation, recorder: recorder, directory: directory)
        let speech = try activeMilliseconds(audio, rate: 24_000)
        #expect(abs(speech.upperBound - speech.lowerBound - 600) < 20)
        #expect(audio.dropFirst(4_800).prefix(4_800).allSatisfy { abs($0) < 0.02 })
    }

    @Test func heldSpeechResumesOnTheOutputClock() throws {
        let player = TranslationPlayer(manualRendering: true)
        let chunks = Mutex<[Chunk]>([])
        player.onRenderedSpeech = { data, time in
            chunks.withLock { $0.append(Chunk(pcm: data, timestamp: time)) }
        }
        try player.start(device: nil)
        defer { player.stop() }
        player.enqueue(tone(milliseconds: 1_000))
        for _ in 0..<10 { _ = try player.renderOffline(frames: 480) }
        player.setVolumes(original: 0, translation: 1, holdsTranslation: true)
        // Allow the fade and the time-pitch unit's lookahead to drain.
        for _ in 0..<25 { _ = try player.renderOffline(frames: 480) }
        let before = chunks.withLock { $0 }
        let queued = player.queuedTranslationSeconds
        for _ in 0..<40 { _ = try player.renderOffline(frames: 480) }
        #expect(player.queuedTranslationSeconds == queued)
        #expect(chunks.withLock { $0.count } == before.count)
        player.setVolumes(original: 0, translation: 1)
        for _ in 0..<25 { _ = try player.renderOffline(frames: 480) }
        let delivered = chunks.withLock { $0 }
        let first = try #require(before.first)
        let last = try #require(delivered.last)
        let duration = first.timestamp.duration(to: last.end)
        #expect(duration >= .milliseconds(985) && duration <= .milliseconds(1_015))
    }

    /// On an idle graph a source read can precede sound at the mixer by
    /// several callbacks. Recording must follow the actual output in both a
    /// new session and a session resuming after a pause.
    @Test(arguments: [false, true])
    func outputAfterIdleMatchesRenderedSpeech(prefill: Bool) throws {
        let player = TranslationPlayer(manualRendering: true)
        let chunks = Mutex<[Chunk]>([])
        player.onRenderedSpeech = { data, timestamp in
            chunks.withLock { $0.append(Chunk(pcm: data, timestamp: timestamp)) }
        }
        try player.start(device: nil, originalVolume: 0, translationVolume: 1)
        defer { player.stop() }
        let pulse = tone(milliseconds: 100)
        if prefill { player.enqueue(pulse) }
        for _ in 0..<50 { _ = try player.renderOffline(frames: 480) }
        let initial = chunks.withLock { $0 }
        player.enqueue(pulse)
        var firstMix: Int?
        var firstTap: Int?
        for tick in 50..<75 {
            let rendered = try player.renderOffline(frames: 480)
            let samples = UnsafeBufferPointer(start: rendered.floatChannelData![0], count: Int(rendered.frameLength))
            if firstMix == nil, samples.contains(where: { abs($0) > 0.05 }) { firstMix = tick }
            if firstTap == nil, chunks.withLock({ $0.count }) > initial.count { firstTap = tick }
        }
        let mix = try #require(firstMix)
        let tap = try #require(firstTap)
        #expect(abs(mix - tap) <= 1)
        if let first = initial.first {
            let resumed = chunks.withLock { $0[initial.count] }
            let delta = first.timestamp.duration(to: resumed.timestamp) - .milliseconds(mix * 10)
            #expect(delta >= .milliseconds(-15) && delta <= .milliseconds(15))
        }
    }

    @Test func delayedDeliveryAlignsAllFourTracksAtTheirOwnSampleRates() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let recorder = SessionRecorder(id: UUID(), directory: directory)
        let origin = ContinuousClock.now - .seconds(5)
        let source = tone(rate: 16_000, milliseconds: 100)
        recorder.append(source, to: .local, at: origin)
        recorder.append(source, to: .remote, at: origin + .milliseconds(150))
        // The translated tracks arrive together, well after their render times.
        let chunk = tone(milliseconds: 10)
        for i in 0..<10 {
            recorder.append(chunk, to: .localTranslation, at: origin + .milliseconds(150 + i * 10))
            recorder.append(chunk, to: .remoteTranslation, at: origin + .milliseconds(550 + i * 10))
        }
        recorder.finish()
        for (track, offset) in [(SessionRecorder.Track.local, 0), (.remote, 150),
                                (.localTranslation, 150), (.remoteTranslation, 550)] {
            let audio = try read(track, recorder: recorder, directory: directory)
            let range = try activeMilliseconds(audio, rate: Int(track.sampleRate))
            #expect(abs(range.lowerBound - offset) <= 10)
            #expect(abs(range.upperBound - (offset + 100)) <= 10)
        }
    }
}
