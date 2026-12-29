import AppKit
import AVFoundation
import CoreAudio
import Foundation
import SwiftUI
import Synchronization
import Testing
@testable import Verelay

struct AudioRoutePolicyTests {
    @Test func disconnectedExplicitMicrophoneDoesNotBecomeDefault() {
        #expect(AudioRoutePolicy.missingExplicitInput(uid: "saved-mic", resolved: nil))
        #expect(!AudioRoutePolicy.missingExplicitInput(uid: "", resolved: nil))
    }

    @Test func duplexHardwareIsNotMistakenForLoopback() {
        let usb = AudioInputDevice(id: 1, name: "USB Audio Interface", uid: "usb", hasOutputStreams: true)
        let loopback = AudioInputDevice(id: 2, name: "BlackHole 2ch", uid: "bh", hasOutputStreams: true)
        #expect(!usb.isKnownLoopback)
        #expect(loopback.isKnownLoopback)
        let usbOut = AudioOutputDevice(id: 1, name: "USB Audio Interface", uid: "usb", hasInputStreams: true)
        let bhOut = AudioOutputDevice(id: 2, name: "BlackHole 2ch", uid: "bh", hasInputStreams: true)
        #expect(!AudioRoutePolicy.feedsOwnOutput(input: usb, outputs: [usbOut, usbOut]))
        #expect(AudioRoutePolicy.feedsOwnOutput(input: loopback, outputs: [bhOut, nil]))
        #expect(!AudioRoutePolicy.feedsOwnOutput(input: loopback, outputs: [nil, usbOut]))
    }

    /// A user-named aggregate hides the loopback inside it; so does a
    /// multi-output device on the other side. Either way the app would read
    /// back its own translation.
    @Test func aggregatesAreCheckedThroughTheirMembers() {
        let blackHole = AudioDeviceMember(uid: "bh", name: "BlackHole 2ch")
        let mic = AudioDeviceMember(uid: "mic", name: "MacBook Pro Microphone")
        let aggregate = AudioInputDevice(id: 3, name: "Studio", uid: "agg", hasOutputStreams: false,
                                         members: [mic, blackHole])
        #expect(aggregate.isKnownLoopback)
        #expect(aggregate.loopbackUIDs == ["bh"])

        let bhOut = AudioOutputDevice(id: 2, name: "BlackHole 2ch", uid: "bh", hasInputStreams: true)
        #expect(AudioRoutePolicy.feedsOwnOutput(input: aggregate, outputs: [bhOut]))

        let speakers = AudioDeviceMember(uid: "spk", name: "MacBook Pro Speakers")
        let multiOutput = AudioOutputDevice(id: 4, name: "Both", uid: "multi", hasInputStreams: false,
                                            members: [speakers, blackHole])
        let blackHoleIn = AudioInputDevice(id: 2, name: "BlackHole 2ch", uid: "bh", hasOutputStreams: true)
        #expect(AudioRoutePolicy.feedsOwnOutput(input: blackHoleIn, outputs: [nil, multiOutput]))

        let plainMics = AudioInputDevice(id: 5, name: "Two Mics", uid: "mics", hasOutputStreams: false,
                                         members: [mic, AudioDeviceMember(uid: "usb", name: "USB Mic")])
        #expect(!AudioRoutePolicy.feedsOwnOutput(input: plainMics, outputs: [bhOut, multiOutput]))
    }
}

private func tone(rate: Double, channels: AVAudioChannelCount, frames: AVAudioFrameCount = 4800, amplitude: Float = 0.2) -> AVAudioPCMBuffer {
    let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: channels)!
    let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
    buffer.frameLength = frames
    for channel in 0..<Int(channels) {
        for frame in 0..<Int(frames) {
            buffer.floatChannelData![channel][frame] = amplitude * sin(Float(frame) * 2 * .pi * 440 / Float(rate))
        }
    }
    return buffer
}

struct OriginalAudioConversionTests {
    @Test func monoIsAudibleInBothStereoChannels() throws {
        let converter = OriginalAudioConverter()
        let output = try #require(converter.convert(tone(rate: 48_000, channels: 1),
            to: AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!))
        #expect(output.frameLength > 0)
        let left = output.floatChannelData![0], right = output.floatChannelData![1]
        #expect((0..<Int(output.frameLength)).contains { abs(left[$0]) > 0.1 })
        #expect((0..<Int(output.frameLength)).allSatisfy { abs(left[$0] - right[$0]) < 0.0001 })
    }

    @Test func sampleRateAndChannelChangesRebuildConversion() throws {
        let converter = OriginalAudioConverter()
        let destination = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!
        for rate in [44_100.0, 48_000.0, 32_000.0] {
            let output = try #require(converter.convert(tone(rate: rate, channels: 2), to: destination))
            #expect(output.frameLength > 0)
            #expect(output.format == destination)
            #expect((0..<Int(output.frameLength)).contains { abs(output.floatChannelData![0][$0]) > 0.05 })
        }
    }
}

@Suite(.serialized)
struct AudioPlaybackTests {
    @Test func productionGraphPlaysMonoOriginalThroughStereoLimiter() throws {
        let player = TranslationPlayer(manualRendering: true)
        try player.start(device: nil, originalVolume: 2, translationVolume: 2)
        defer { player.stop() }
        player.enqueueStagedOriginal(tone(rate: 48_000, channels: 1))
        var peak: Float = 0
        for _ in 0..<4 {
            let output = try player.renderOffline(frames: 1024)
            for frame in 0..<Int(output.frameLength) {
                peak = max(peak, abs(output.floatChannelData![0][frame]))
            }
        }
        #expect(peak > 0.05)
        #expect(peak <= 1.01)
    }

    @Test func limiterBoundsLoudMixedAudio() throws {
        let player = TranslationPlayer(manualRendering: true)
        try player.start(device: nil, originalVolume: 2, translationVolume: 2)
        defer { player.stop() }
        player.enqueueStagedOriginal(tone(rate: 48_000, channels: 1, amplitude: 0.9))
        let samples = (0..<2400).map { Int16(29_000 * sin(Double($0) * 2 * .pi * 440 / 24_000)) }
        player.enqueue(samples.withUnsafeBytes { Data($0) })
        var peak: Float = 0
        for _ in 0..<6 {
            let output = try player.renderOffline(frames: 1024)
            for frame in 0..<Int(output.frameLength) {
                peak = max(peak, abs(output.floatChannelData![0][frame]))
            }
        }
        #expect(peak > 0.1)
        #expect(peak <= 1.05)
    }

    @Test func concurrentStopCannotScheduleOnDetachedNodes() async throws {
        let player = TranslationPlayer(manualRendering: true)
        try player.start(device: nil)
        let workers = DispatchGroup()
        for _ in 0..<20 {
            workers.enter()
            DispatchQueue.global().async {
                player.enqueue(Data(repeating: 0, count: 480))
                workers.leave()
            }
        }
        let finished = Mutex(false)
        workers.notify(queue: .global()) { finished.withLock { $0 = true } }
        player.stop()
        #expect(await waitUntil(timeout: .seconds(5)) { finished.withLock { $0 } })
        #expect(!player.isPlaying)
    }

    @Test func zeroOriginalGainReallyMutesAndStopCanRestart() throws {
        let player = TranslationPlayer(manualRendering: true)
        for _ in 0..<3 {
            try player.start(device: nil, originalVolume: 0)
            player.enqueueStagedOriginal(tone(rate: 48_000, channels: 1))
            let output = try player.renderOffline(frames: 1024)
            #expect((0..<Int(output.frameLength)).allSatisfy { abs(output.floatChannelData![0][$0]) < 0.0001 })
            player.enqueue(Data(repeating: 0, count: 4800))
            player.stop()
            #expect(!player.isPlaying)
            #expect(player.queuedTranslationSeconds == 0)
        }
    }

    @Test func skippingCompletedResponseDoesNotSkipNextResponse() throws {
        let player = TranslationPlayer(manualRendering: true)
        try player.start(device: nil)
        defer { player.stop() }
        player.enqueue(Data(repeating: 0, count: 4800))
        player.responseEnded()
        player.flush()
        player.enqueue(Data(repeating: 0, count: 4800))
        #expect(player.queuedTranslationSeconds > 0)
    }

    @Test func backlogIsBoundedAndSkipPreservesOriginal() throws {
        let player = TranslationPlayer(manualRendering: true)
        try player.start(device: nil)
        defer { player.stop() }
        for _ in 0..<20 { player.enqueue(Data(repeating: 0, count: 48_000)) }
        #expect(player.queuedTranslationSeconds <= 15)
        player.flush()
        #expect(player.queuedTranslationSeconds == 0)
        player.enqueue(Data(repeating: 0, count: 48_000))
        #expect(player.queuedTranslationSeconds == 0)
        player.enqueueStagedOriginal(tone(rate: 48_000, channels: 1))
        var audible = false
        for _ in 0..<4 {
            let output = try player.renderOffline(frames: 1024)
            audible = audible || (0..<Int(output.frameLength)).contains { abs(output.floatChannelData![0][$0]) > 0.05 }
        }
        #expect(audible)
        player.responseEnded()
        player.enqueue(Data(repeating: 0, count: 4800))
        #expect(player.queuedTranslationSeconds > 0)
    }
}

struct AudioQueueGenerationTests {
    /// A backlog speeds translated speech up rather than letting the lag
    /// grow, and normal speed returns once it drains.
    @Test func backlogSpeedsPlaybackUpUntilItDrains() throws {
        let player = TranslationPlayer(manualRendering: true)
        try player.start(device: nil)
        defer { player.stop() }
        #expect(player.playbackRateForTesting == 1)
        // 4 s of 24 kHz Int16.
        player.enqueue(Data(repeating: 0, count: 192_000))
        _ = try player.renderOffline(frames: 1024)
        #expect(player.playbackRateForTesting == TranslationPlayer.catchUpRate)
        player.enqueue(Data(repeating: 0, count: 144_000))
        _ = try player.renderOffline(frames: 1024)
        #expect(player.playbackRateForTesting == TranslationPlayer.rushRate)
        player.flush()
        _ = try player.renderOffline(frames: 1024)
        #expect(player.playbackRateForTesting == 1)
    }

    /// Sped-up speech still comes out: a format the time-pitch unit refused
    /// would render silence rather than throw.
    @Test func spedUpTranslationIsStillAudible() throws {
        let player = TranslationPlayer(manualRendering: true)
        try player.start(device: nil)
        defer { player.stop() }
        var samples = (0..<96_000).map { Int16(12_000 * sin(Double($0) * 2 * .pi * 440 / 24_000)) }
        player.enqueue(Data(bytes: &samples, count: samples.count * 2))
        var audible = false
        for _ in 0..<16 {
            let output = try player.renderOffline(frames: 1024)
            audible = audible || (0..<Int(output.frameLength)).contains { abs(output.floatChannelData![0][$0]) > 0.05 }
        }
        #expect(player.playbackRateForTesting == TranslationPlayer.catchUpRate)
        #expect(audible)
    }

    /// Holding the talk key swaps our voice in for the translation, even with
    /// the original turned down, and loses none of the translation queued.
    @MainActor
    @Test func holdingOriginalReplacesTranslationUntilReleased() throws {
        let player = TranslationPlayer(manualRendering: true)
        try player.start(device: nil)
        let model = SubtitleModel()
        SubtitleModel.withTemporaryDefaults { model.localOriginalVolume = 0 }
        model.beginForTesting()
        model.setHoldsOriginal(true)
        #expect(!model.holdsOriginal) // no output to speak into yet
        model.installLocalPlayerForTesting(player)
        func peak(blocks: Int) throws -> Float {
            var peak: Float = 0
            for _ in 0..<blocks {
                let output = try player.renderOffline(frames: 1024)
                for frame in 0..<Int(output.frameLength) {
                    peak = max(peak, abs(output.floatChannelData![0][frame]))
                }
            }
            return peak
        }
        let samples = (0..<24_000).map { Int16(9_000 * sin(Double($0) * 2 * .pi * 440 / 24_000)) }
        player.enqueue(samples.withUnsafeBytes { Data($0) })
        #expect(try peak(blocks: 4) > 0.1)

        model.setHoldsOriginal(true)
        _ = try peak(blocks: 8) // fade out
        let held = player.queuedTranslationSeconds
        #expect(held > 0.5)
        #expect(try peak(blocks: 4) < 0.001)
        player.enqueueStagedOriginal(tone(rate: 48_000, channels: 1))
        #expect(try peak(blocks: 4) > 0.05)
        #expect(player.queuedTranslationSeconds == held)

        model.setHoldsOriginal(false)
        #expect(try peak(blocks: 8) > 0.1)
        #expect(player.queuedTranslationSeconds < held)

        model.setHoldsOriginal(true)
        model.stop()
        #expect(!model.holdsOriginal && !model.canHoldOriginal)
    }

    @Test func staleSocketAudioCannotReachReplacementPlayer() throws {
        let path = TranslationPlaybackPath()
        let first = TranslationPlayer(manualRendering: true)
        try first.start(device: nil)
        path.install(first)
        let oldToken = path.token
        let second = TranslationPlayer(manualRendering: true)
        try second.start(device: nil)
        path.install(second)
        defer { path.stop() }
        path.enqueue(Data(repeating: 0, count: 4800), token: oldToken)
        #expect(second.queuedTranslationSeconds == 0)
        path.enqueue(Data(repeating: 0, count: 4800), token: path.token)
        #expect(second.queuedTranslationSeconds > 0)
    }

    /// Give each producer its own short-lived sample storage. The queue
    /// must copy the block before enqueue returns, just like a HAL callback.
    private func enqueueMarker(_ value: Float, frames: Int, into queue: RealtimeAudioQueue) throws {
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
        var samples = [Float](repeating: value, count: frames)
        try samples.withUnsafeMutableBytes { bytes in
            let audio = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(bytes.count), mData: bytes.baseAddress)
            var list = AudioBufferList(mNumberBuffers: 1, mBuffers: audio)
            let input = try #require(AVAudioPCMBuffer(pcmFormat: format, bufferListNoCopy: &list, deallocator: nil))
            input.frameLength = AVAudioFrameCount(frames)
            queue.enqueue(input)
            bytes.initializeMemory(as: Float.self, repeating: 0)
        }
    }

    @Test func invalidationDiscardsPreviousCaptureGeneration() async throws {
        let entered = Mutex(false)
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let outcomes = Mutex<(delivered: [AVAudioFrameCount], dropped: Int)>(([], 0))
        let queue = RealtimeAudioQueue(label: "test.audio.epoch", maximumAge: 3) { buffer in
            #expect(buffer.floatChannelData?[0][0] == 0.5)
            outcomes.withLock { $0.delivered.append(buffer.frameLength) }
        } onDrop: { count in
            outcomes.withLock { $0.dropped += count }
        }
        queue.perform { entered.withLock { $0 = true }; release.wait() }
        try #require(await waitUntil { entered.withLock { $0 } })
        try enqueueMarker(0.25, frames: 100, into: queue)
        queue.invalidate()
        try enqueueMarker(0.5, frames: 200, into: queue)
        release.signal()
        try #require(await waitUntil { outcomes.withLock { $0.delivered.count + $0.dropped >= 2 } })
        #expect(outcomes.withLock { $0.delivered } == [200])
    }

    @Test func oldAudioExpiresBeforeProcessing() async throws {
        let entered = Mutex(false)
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let outcomes = Mutex<(delivered: Int, dropped: Int)>((0, 0))
        let queue = RealtimeAudioQueue(label: "test.audio.expiry", maximumAge: 0.001) { _ in
            Issue.record("expired audio reached the consumer")
            outcomes.withLock { $0.delivered += 1 }
        } onDrop: { count in
            outcomes.withLock { $0.dropped += count }
        }
        queue.perform { entered.withLock { $0 = true }; release.wait() }
        try #require(await waitUntil { entered.withLock { $0 } })
        try enqueueMarker(0.25, frames: 100, into: queue)
        try await Task.sleep(for: .milliseconds(20))
        release.signal()
        try #require(await waitUntil { outcomes.withLock { $0.delivered + $0.dropped >= 1 } })
        #expect(outcomes.withLock { $0.dropped } == 1)
    }
}

struct CaptureConversionTests {
    /// A stereo → mono converter without downmix keeps channel 0 only, so a
    /// source panned right reached ASR as silence.
    @Test func rightOnlyStereoReachesRecognition() throws {
        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!
        let buffer = tone(rate: 48_000, channels: 2)
        buffer.floatChannelData![0].update(repeating: 0, count: Int(buffer.frameLength))
        let pcm = try Resampler(sourceFormat: format).convert(buffer)
        let peak = pcm.withUnsafeBytes { raw in raw.bindMemory(to: Int16.self).map { abs(Int32($0)) }.max() ?? 0 }
        #expect(peak > 1000)
    }

    /// Four-channel blocks through a fresh queue; returns each block's
    /// peak over its second half, past the gain ramp from the block before.
    private func foldedPeaks(_ blocks: [AVAudioPCMBuffer]) async throws -> [Float] {
        let state = Mutex<(peaks: [Float], dropped: Int)>(([], 0))
        let queue = RealtimeAudioQueue(label: "test.audio.fold") { mono in
            #expect(mono.format.channelCount == 1)
            let tail = (Int(mono.frameLength) / 2)..<Int(mono.frameLength)
            let peak = tail.map { abs(mono.floatChannelData![0][$0]) }.max() ?? 0
            state.withLock { $0.peaks.append(peak) }
        } onDrop: { count in
            Issue.record("multichannel capture was dropped")
            state.withLock { $0.dropped += count }
        }
        for (index, block) in blocks.enumerated() {
            queue.enqueue(block)
            try #require(await waitUntil { state.withLock { $0.peaks.count + $0.dropped > index } })
        }
        let result = state.withLock { $0.peaks }
        try #require(result.count == blocks.count)
        return result
    }

    /// A 480-frame four-channel block; `fill(channel, frame)` gives each sample.
    private func fourChannels(interleaved: Bool, fill: (Int, Int) -> Float) throws -> AVAudioPCMBuffer {
        let layout = try #require(AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_DiscreteInOrder | 4))
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000,
                                   interleaved: interleaved, channelLayout: layout)
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 480))
        buffer.frameLength = 480
        for channel in 0..<4 {
            for frame in 0..<480 {
                if interleaved { buffer.floatChannelData![0][frame * 4 + channel] = fill(channel, frame) }
                else { buffer.floatChannelData![channel][frame] = fill(channel, frame) }
            }
        }
        return buffer
    }

    private func sine(_ frame: Int) -> Float { 0.4 * sin(Float(frame) * 2 * .pi * 440 / 48_000) }

    /// More than two channels cannot be described without a layout, and with a
    /// discrete layout the converter renders silence. The queue folds them to
    /// mono, so a microphone on any input of an interface reaches ASR at level,
    /// and the same signal on two inputs is averaged rather than doubled.
    @Test(arguments: [false, true])
    func multichannelCaptureIsFoldedToMono(interleaved: Bool) async throws {
        // Only input 3 carries signal.
        let single = try fourChannels(interleaved: interleaved) { $0 == 2 ? sine($1) : 0 }
        #expect(abs(try await foldedPeaks([single])[0] - 0.4) < 0.01)
        // Inputs 1 and 2 carry the same programme: averaged, not summed to 0.8.
        let doubled = try fourChannels(interleaved: interleaved) { $0 < 2 ? sine($1) : 0 }
        let peaks = try await foldedPeaks([doubled, doubled])
        #expect(abs(peaks[1] - 0.4) < 0.01)
    }

    /// An idle input whose noise sits just under speech level must not flip
    /// in and out of the average and put a tremolo on the microphone.
    @Test func idleInputNoiseDoesNotPumpTheFold() async throws {
        var generator = SystemRandomNumberGenerator()
        // −58 dBFS of noise on input 2, the voice on input 1.
        let blocks = try (0..<40).map { _ in
            try fourChannels(interleaved: false) { channel, frame in
                channel == 0 ? sine(frame)
                    : channel == 1 ? Float.random(in: -0.00126...0.00126, using: &generator) : 0
            }
        }
        let peaks = try await foldedPeaks(blocks)
        #expect(peaks.allSatisfy { abs($0 - 0.4) < 0.01 })
    }

    /// An aggregate's input arrives as one buffer per member stream, each
    /// interleaving its own channels. Every channel of every stream has to
    /// reach the fold, not only the first stream's.
    @Test func multiStreamCaptureReachesEveryChannel() async throws {
        let frames = 256
        let first = UnsafeMutablePointer<Float>.allocate(capacity: frames * 2)
        let second = UnsafeMutablePointer<Float>.allocate(capacity: frames * 2)
        defer { first.deallocate(); second.deallocate() }
        first.update(repeating: 0, count: frames * 2)
        second.update(repeating: 0, count: frames * 2)
        // Signal only on the second stream's first channel: overall channel 3.
        for frame in 0..<frames { second[frame * 2] = 0.4 * sin(Float(frame) * 2 * .pi * 440 / 48_000) }
        let list = AudioBufferList.allocate(maximumBuffers: 2)
        defer { free(list.unsafeMutablePointer) }
        list[0] = AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(frames * 8), mData: first)
        list[1] = AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(frames * 8), mData: second)
        let captured = try #require(CapturedAudio(buffers: list.unsafePointer, sampleRate: 48_000))
        #expect(captured.channelCount == 4)
        #expect(captured.frameCount == frames)

        let state = Mutex<(peak: Float?, dropped: Int)>((nil, 0))
        let queue = RealtimeAudioQueue(label: "test.audio.streams") { mono in
            var peak: Float = 0
            for frame in 0..<Int(mono.frameLength) { peak = max(peak, abs(mono.floatChannelData![0][frame])) }
            state.withLock { $0.peak = peak }
        } onDrop: { count in
            Issue.record("multi-stream capture was dropped")
            state.withLock { $0.dropped += count }
        }
        queue.enqueue(captured)
        try #require(await waitUntil { state.withLock { $0.peak != nil || $0.dropped > 0 } })
        let peak = try #require(state.withLock { $0.peak })
        #expect(abs(peak - 0.4) < 0.01)
    }

    /// The whole in-app input path after capture: 48 kHz stereo in IO-sized
    /// blocks becomes 40 ms chunks of 16 kHz mono Int16 at the same pitch
    /// and duration, in order.
    @Test func capturePathProducesPacedSixteenKilohertzChunks() throws {
        let client = QwenTranslationClient(config: .init(apiKey: "test", workspaceID: "test", targetLanguage: "en"))
        client.simulateDropForTesting()
        let path = SubtitleModel.AudioPath(direction: .local)
        path.install(client: client)
        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!
        for block in 0..<94 {
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 512)!
            buffer.frameLength = 512
            for channel in 0..<2 {
                for frame in 0..<512 {
                    buffer.floatChannelData![channel][frame] = 0.3 * sin(Float(block * 512 + frame) * 2 * .pi * 440 / 48_000)
                }
            }
            path.enqueue(buffer)
            // Keep the ring from filling: the IO thread publishes at this pace.
            if block % 8 == 7 { path.drainForTesting() }
        }
        path.drainForTesting()
        let chunks = client.bufferedChunksForTesting
        #expect(chunks.allSatisfy { $0.count == 1_280 })
        let samples = chunks.flatMap { chunk in chunk.withUnsafeBytes { Array($0.bindMemory(to: Int16.self)) } }
        // 94 × 512 frames at 48 kHz is 1.003 s; whole 40 ms chunks of it.
        #expect((15_360...16_040).contains(samples.count))
        var crossings = 0
        for index in 1..<samples.count where (samples[index - 1] < 0) != (samples[index] < 0) { crossings += 1 }
        let hertz = Double(crossings) / 2 / (Double(samples.count) / 16_000)
        #expect(abs(hertz - 440) < 5)
        let loudest = samples.map { abs(Int32($0)) }.max() ?? 0
        #expect(abs(Double(loudest) / 32_768 - 0.3) < 0.02)
    }

    /// Withheld speech reaches the service as silence of the same length, so
    /// its clock and its end-of-sentence detection keep working.
    @Test func withheldSpeechIsUploadedAsSilence() throws {
        let client = QwenTranslationClient(config: .init(apiKey: "test", workspaceID: "test", targetLanguage: "en"))
        client.simulateDropForTesting()
        let path = SubtitleModel.AudioPath(direction: .local)
        path.install(client: client)
        path.withholdSpeech(true)
        // 100 ms each: 12 whole chunks of 40 ms, and a remainder.
        for _ in 0..<5 { path.enqueue(tone(rate: 48_000, channels: 1)) }
        path.drainForTesting()
        let withheld = client.bufferedChunksForTesting
        #expect(withheld.count == 12)
        #expect(withheld.allSatisfy { $0.allSatisfy { $0 == 0 } })
        path.withholdSpeech(false)
        path.enqueue(tone(rate: 48_000, channels: 1))
        path.drainForTesting()
        let resumed = client.bufferedChunksForTesting
        #expect(resumed.count >= 14)
        #expect(resumed.last?.contains { $0 != 0 } == true)
    }

    /// Real capture-to-socket path: 48 kHz audio through `AudioPath` → `Resampler` →
    /// 40 ms chunks → `SilenceGate.microphone(hangoverSeconds: 8)`. Fails if coworker
    /// speech 4.4 s after user speech leaks raw PCM during Gemini's 8 s hangover, if
    /// upload never pauses after the full zero drain, or if `.remote` mutes -35 dBFS speech.
    @Test func audioPathMicrophoneGateMutesCoworkerInHangoverWithoutAffectingRemote() async throws {
        func sine48k(amplitude: Float, seconds: Double) -> [AVAudioPCMBuffer] {
            let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!
            let blocks = Int((seconds * 48_000) / 4_800) // 100 ms blocks
            return (0..<blocks).map { b in
                let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4_800)!
                buf.frameLength = 4_800
                let ch = buf.floatChannelData![0]
                for i in 0..<4_800 {
                    ch[i] = amplitude * sin(Float(b * 4_800 + i) * 2 * .pi * 440 / 48_000)
                }
                return buf
            }
        }

        func feed(_ buffers: [AVAudioPCMBuffer], into path: SubtitleModel.AudioPath,
                  draining client: QwenTranslationClient) -> [Data] {
            var collected: [Data] = []
            for (index, buf) in buffers.enumerated() {
                path.enqueue(buf)
                // Pace below the 16-slot ring and 50-chunk client buffer so no frames are dropped.
                if index % 8 == 7 || index == buffers.count - 1 {
                    path.drainForTesting()
                    collected += client.drainBufferForTesting()
                }
            }
            return collected
        }

        let localClient = QwenTranslationClient(config: .init(apiKey: "test", workspaceID: "test", targetLanguage: "en"))
        localClient.simulateDropForTesting()
        let localPath = SubtitleModel.AudioPath(direction: .local)
        localPath.install(client: localClient, gatesMicrophone: true, hangoverSeconds: 8)

        // 0.4 s user speech (~-18 dBFS RMS), 4.4 s office noise (~-52 dBFS), 3.0 s coworker (~-35 dBFS RMS), 4.0 s floor.
        let speechOut = feed(sine48k(amplitude: 0.18, seconds: 0.4), into: localPath, draining: localClient)
        #expect(speechOut.count >= 9)
        #expect(speechOut.contains { SilenceGate.peak(of: $0) > 1_000 })

        let preCoworkerOut = feed(sine48k(amplitude: 0.0035, seconds: 4.4), into: localPath, draining: localClient)
        let coworkerOut = feed(sine48k(amplitude: 0.025, seconds: 3.0), into: localPath, draining: localClient)
        let postCoworkerOut = feed(sine48k(amplitude: 0.0035, seconds: 4.0), into: localPath, draining: localClient)
        let afterPaused = feed(sine48k(amplitude: 0.0035, seconds: 1.0), into: localPath, draining: localClient)

        // Full 3.0 s coworker span (75 chunks) and its 12 trailing preroll-evicted chunks must all be digital zeros.
        #expect(coworkerOut.count == 75)
        #expect(coworkerOut.allSatisfy { SilenceGate.peak(of: $0) == 0 })
        #expect(postCoworkerOut.prefix(12).allSatisfy { SilenceGate.peak(of: $0) == 0 })

        // Total zero-filled drain across the full 8 s hangover must be exact 200 chunks, then pause completely.
        let totalZeros = (preCoworkerOut + coworkerOut + postCoworkerOut)
            .filter { SilenceGate.peak(of: $0) == 0 }.count
        #expect(totalZeros == 200)
        #expect(afterPaused.isEmpty)

        // Far-end `.remote` must pass the exact same -35 dBFS signal untouched.
        let remoteClient = QwenTranslationClient(config: .init(apiKey: "test", workspaceID: "test", targetLanguage: "zh"))
        remoteClient.simulateDropForTesting()
        let remotePath = SubtitleModel.AudioPath(direction: .remote)
        remotePath.install(client: remoteClient, gatesMicrophone: false, hangoverSeconds: 8)
        let remoteOut = feed(sine48k(amplitude: 0.025, seconds: 0.4), into: remotePath, draining: remoteClient)
        #expect(remoteOut.count >= 9)
        #expect(remoteOut.allSatisfy { SilenceGate.peak(of: $0) > 100 })
    }

    /// Fails if `AudioPath.flushTail()` zero-pads a short partial tail frame before
    /// measuring RMS, diluting valid weak speech below the −33 dBFS microphone gate.
    @Test func audioPathFlushTailPreservesShortWeakSpeechThroughMicrophoneGate() async throws {
        let client = QwenTranslationClient(config: .init(apiKey: "test", workspaceID: "test", targetLanguage: "en"))
        client.simulateDropForTesting()
        let path = SubtitleModel.AudioPath(direction: .local)
        path.install(client: client, gatesMicrophone: true, hangoverSeconds: 3)

        // 20 ms at 16 kHz (320 samples) with amplitude ~930/32768 (0.0284):
        // unpadded RMS ≈ 930 (> 734), zero-padded to 40 ms RMS ≈ 658 (< 734).
        let format = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1)!
        let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 320)!
        buf.frameLength = 320
        for i in 0..<320 { buf.floatChannelData![0][i] = 0.0284 }
        path.enqueue(buf)
        await path.flushTail()

        let chunks = client.drainBufferForTesting()
        #expect(chunks.count == 1)
        #expect(SilenceGate.peak(of: chunks[0]) > 800)
    }

    /// Recording does not depend on a socket: the converted audio of a side
    /// lands in that side's file, and only that side's, and plays back at
    /// the length it was captured.
    @Test func recordingKeepsEachCapturedSideInItsOwnFile() throws {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: directory) }
        let recorder = SessionRecorder(id: UUID(), directory: directory)
        let path = SubtitleModel.AudioPath(direction: .remote)
        path.record(into: recorder)
        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!
        for block in 0..<94 {
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 512)!
            buffer.frameLength = 512
            for channel in 0..<2 {
                for frame in 0..<512 {
                    buffer.floatChannelData![channel][frame] = 0.3 * sin(Float(block * 512 + frame) * 2 * .pi * 440 / 48_000)
                }
            }
            path.enqueue(buffer)
            if block % 8 == 7 { path.drainForTesting() }
        }
        path.drainForTesting()
        recorder.finish()
        let remote = SessionHistory.recordingURL(for: recorder.id, track: .remote, in: directory)
        let local = SessionHistory.recordingURL(for: recorder.id, track: .local, in: directory)
        #expect(!FileManager.default.fileExists(atPath: local.path(percentEncoded: false)))
        let file = try AVAudioFile(forReading: remote)
        #expect(file.fileFormat.sampleRate == 16_000)
        let seconds = Double(file.length) / file.fileFormat.sampleRate
        #expect(abs(seconds - 1.0) < 0.1)
    }

    /// Translated speech arrives in bursts. The quiet between two replies
    /// is kept as silence, so the track stays on the session's timeline;
    /// the silence before anything was heard is not.
    @Test func translationRecordingKeepsTheGapBetweenReplies() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: directory) }
        let recorder = SessionRecorder(id: UUID(), directory: directory)
        // Drain the recorder's async write queue before the directory cleanup defer runs.
        defer { recorder.finish() }
        // What an idle microphone delivers before anyone speaks: not kept,
        // and the timeline does not start until there is sound.
        recorder.append(Data(count: 1_600 * 2), to: .original(.local))
        try await Task.sleep(for: .milliseconds(500))
        let reply = Data(repeating: 0x40, count: 4_800 * 2) // 0.2 s at 24 kHz
        let firstReplyAt = ContinuousClock.now
        recorder.append(reply, to: .translation(.remote))
        try await Task.sleep(for: .seconds(1))
        let secondReplyAt = ContinuousClock.now
        recorder.append(reply, to: .translation(.remote))
        recorder.finish()
        let file = try AVAudioFile(forReading: SessionHistory.recordingURL(
            for: recorder.id, track: .remoteTranslation, in: directory
        ))
        #expect(file.fileFormat.sampleRate == 24_000)
        let elapsed = firstReplyAt.duration(to: secondReplyAt)
        let gapSeconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) * 1e-18
        let seconds = Double(file.length) / file.fileFormat.sampleRate
        #expect(abs(seconds - (gapSeconds + 0.2)) < 0.1)
        #expect(!FileManager.default.fileExists(atPath: SessionHistory.recordingURL(
            for: recorder.id, track: .local, in: directory
        ).path(percentEncoded: false)))
    }

    /// Helpers nested in an app bundle belong to that app, not to themselves.
    @Test func helperProcessesResolveToOutermostApp() {
        let helper = "/Applications/Google Chrome.app/Contents/Frameworks/Google Chrome Framework.framework/Versions/140/Helpers/Google Chrome Helper.app/Contents/MacOS/Google Chrome Helper"
        #expect(AppOwnership.outermostApp(in: helper)?.path == "/Applications/Google Chrome.app")
        #expect(AppOwnership.outermostApp(in: "/usr/libexec/avconferenced") == nil)
    }
}

@Suite(.serialized)
struct AudioSourceProbingTests {
    private static func waitUntil(
        timeout: Duration = .seconds(5),
        step: @MainActor () -> Void = {},
        condition: @MainActor () -> Bool
    ) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            await step()
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(15))
        }
        await step()
        return await condition()
    }

    @Test func multiInstanceAggregateUIDPreservesOwnerPIDForCleanup() {
        let first = DownlinkTap.makeAggregateUID(instance: 1, pid: 4242)
        let second = DownlinkTap.makeAggregateUID(instance: 2, pid: 4242)
        #expect(first != second)
        #expect(DownlinkTap.ownerPID(ofAggregateUID: first) == 4242)
        #expect(DownlinkTap.ownerPID(ofAggregateUID: second) == 4242)
        #expect(DownlinkTap.ownerPID(ofAggregateUID: "call-audio-bridge-agg-4242") == 4242)
        #expect(DownlinkTap.ownerPID(ofAggregateUID: "other-device-4242") == nil)
    }

    /// Verifies three distinct zero-signal cases:
    /// 1. TCC-denied / all-zero before any real audio is ever observed stays `.streamActive`
    ///    (no regression vs metadata-only labels).
    /// 2. A probed tap that never delivered any PCM buffer (`nil`) stays `.streamActive`.
    /// 3. Once real PCM audio is observed, digital silence (`0.0`) past the grace window
    ///    is demoted to `.silentStream`, while real speech holds across brief pauses and
    ///    prioritizes active-input apps first.
    @Test func trackerDistinguishesNoSampleTCCZeroDigitalSilenceAndSpeechHold() {
        let lark = AudioSourceApplication(
            bundleID: "com.larksuite.larkApp", name: "Lark",
            isProducingAudio: true, hasActiveInput: true,
            processBundleIDs: ["com.larksuite.larkApp"]
        )
        let music = AudioSourceApplication(
            bundleID: "com.netease.163music", name: "NetEase",
            isProducingAudio: true, hasActiveInput: false,
            processBundleIDs: ["com.netease.163music"]
        )
        let chrome = AudioSourceApplication(
            bundleID: "com.google.Chrome", name: "Google Chrome",
            isProducingAudio: true, hasActiveInput: false,
            processBundleIDs: ["com.google.Chrome"]
        )
        let stalled = AudioSourceApplication(
            bundleID: "com.example.stalled", name: "Stalled",
            isProducingAudio: true, hasActiveInput: false,
            processBundleIDs: ["com.example.stalled"]
        )
        let idle = AudioSourceApplication(
            bundleID: "com.tencent.xinWeChat", name: "WeChat",
            isProducingAudio: false, hasActiveInput: false,
            processBundleIDs: ["com.tencent.xinWeChat"]
        )
        let apps = [idle, stalled, chrome, music, lark]

        var tracker = AudioSourceActivityTracker()
        let t0 = ContinuousClock.now
        let probedSince = [
            lark.bundleID: t0,
            music.bundleID: t0,
            chrome.bundleID: t0,
            stalled.bundleID: t0,
        ]

        // All taps return 0.0 (as macOS does when System Audio Recording permission
        // is denied): must remain `.streamActive`, never silently dropping badges.
        let tccZero = tracker.evaluate(
            apps: apps,
            probedSince: probedSince,
            peaks: [lark.bundleID: 0, music.bundleID: 0, chrome.bundleID: 0, stalled.bundleID: nil],
            now: t0 + .milliseconds(400)
        )
        #expect(tccZero.first { $0.application.bundleID == lark.bundleID }?.activity == .streamActive)
        #expect(tccZero.first { $0.application.bundleID == chrome.bundleID }?.activity == .streamActive)
        #expect(tccZero.first { $0.application.bundleID == idle.bundleID }?.activity == .idle)

        // Real PCM arrives on Lark and Music; Chrome delivers valid digital silence (0.0);
        // Stalled never delivers a buffer (`nil`).
        let active = tracker.evaluate(
            apps: apps,
            probedSince: probedSince,
            peaks: [lark.bundleID: 0.25, music.bundleID: 0.12, chrome.bundleID: 0, stalled.bundleID: nil],
            now: t0 + .milliseconds(500)
        )
        #expect(active.map(\.application.bundleID) == [
            lark.bundleID, music.bundleID, stalled.bundleID, chrome.bundleID, idle.bundleID,
        ])
        #expect(active.first { $0.application.bundleID == chrome.bundleID }?.activity == .silentStream)
        #expect(active.first { $0.application.bundleID == stalled.bundleID }?.activity == .streamActive)

        // Lark stays `.audible` across a 1.0 s pause while receiving quiet digital silence.
        let duringPause = tracker.evaluate(
            apps: apps,
            probedSince: probedSince,
            peaks: [lark.bundleID: 0, music.bundleID: 0.15, chrome.bundleID: 0.0005, stalled.bundleID: nil],
            now: t0 + .milliseconds(1500)
        )
        if case .audible = duringPause.first(where: { $0.application.bundleID == lark.bundleID })?.activity {
            // Held across inter-word pause.
        } else {
            Issue.record("expected Lark to remain audible across a brief pause")
        }

        // Past the 1.5 s hold with continued silence, Lark drops to `.silentStream`
        // and actively sounding Music moves to first place.
        let afterHold = tracker.evaluate(
            apps: apps,
            probedSince: probedSince,
            peaks: [lark.bundleID: 0, music.bundleID: 0.18, chrome.bundleID: 0, stalled.bundleID: nil],
            now: t0 + .milliseconds(2200)
        )
        #expect(afterHold.first { $0.application.bundleID == lark.bundleID }?.activity == .silentStream)
        #expect(afterHold.first?.application.bundleID == music.bundleID)
    }

    @Test func probeCandidateCapPrefersActiveInputAndUnprobedFallsBackToStreamActive() {
        let call = AudioSourceApplication(
            bundleID: "com.apple.avconferenced", name: "FaceTime",
            isProducingAudio: true, hasActiveInput: true,
            processBundleIDs: ["com.apple.avconferenced"]
        )
        let playerA = AudioSourceApplication(
            bundleID: "com.example.a", name: "Alpha",
            isProducingAudio: true, hasActiveInput: false,
            processBundleIDs: ["com.example.a"]
        )
        let playerB = AudioSourceApplication(
            bundleID: "com.example.b", name: "Beta",
            isProducingAudio: true, hasActiveInput: false,
            processBundleIDs: ["com.example.b"]
        )
        let candidates = AudioSourceActivityTracker.probeCandidates(
            from: [playerB, playerA, call], limit: 2
        )
        #expect(candidates.map(\.bundleID) == [call.bundleID, playerA.bundleID])

        var tracker = AudioSourceActivityTracker()
        let t0 = ContinuousClock.now
        let entries = tracker.evaluate(
            apps: [playerB, playerA, call],
            probedSince: [call.bundleID: t0, playerA.bundleID: t0],
            peaks: [call.bundleID: 0.2, playerA.bundleID: 0],
            now: t0 + .milliseconds(500)
        )
        #expect(entries.first { $0.application.bundleID == playerA.bundleID }?.activity == .silentStream)
        #expect(entries.first { $0.application.bundleID == playerB.bundleID }?.activity == .streamActive)
    }

    /// Drives `AudioSourceMonitor` through the real HAL listener callback path:
    /// listener notification opens taps, new helper widens an existing tap,
    /// tap failure falls back until `refresh()` retries, listener notification
    /// closes taps when output stops, and stop→restart with an empty snapshot
    /// clears stale `currentEntries`.
    @Test @MainActor func monitorListenerPathWidensRetriesAndClearsOnEmptyRestart() async {
        final class FakeHAL: @unchecked Sendable {
            let lock = NSLock()
            var apps: [AudioSourceApplication] = []
            var listCount = 0
            var openCalls: [(bundleIDs: [String], count: Int)] = []
            var handlers: [String: @Sendable (Float) -> Void] = [:]
            var stoppedCount = 0
            var failFirstFor: Set<String> = []
            var onHALChange: (@Sendable () -> Void)?
            var listenerRemoved = 0
        }

        let hal = FakeHAL()
        let lark = AudioSourceApplication(
            bundleID: "com.larksuite.larkApp", name: "Lark",
            isProducingAudio: true, hasActiveInput: true,
            processBundleIDs: ["com.larksuite.larkApp"]
        )
        let chrome = AudioSourceApplication(
            bundleID: "com.google.Chrome", name: "Google Chrome",
            isProducingAudio: true, hasActiveInput: false,
            processBundleIDs: ["com.google.Chrome"]
        )
        let flaky = AudioSourceApplication(
            bundleID: "com.example.flaky", name: "Flaky",
            isProducingAudio: true, hasActiveInput: false,
            processBundleIDs: ["com.example.flaky"]
        )
        hal.apps = [lark, chrome, flaky]
        hal.failFirstFor = [flaky.bundleID]

        let monitor = AudioSourceMonitor(
            backend: .init(
                listApplications: {
                    hal.lock.withLock {
                        hal.listCount += 1
                        return hal.apps
                    }
                },
                openTap: { tapIDs, onPeak in
                    let owner = tapIDs.first ?? ""
                    try hal.lock.withLock {
                        hal.openCalls.append((tapIDs, hal.openCalls.count + 1))
                        if hal.failFirstFor.contains(owner) {
                            throw CallAudioError("temporary failure")
                        }
                        hal.handlers[owner] = onPeak
                    }
                    return {
                        hal.lock.withLock {
                            hal.handlers.removeValue(forKey: owner)
                            hal.stoppedCount += 1
                        }
                    }
                },
                installListeners: { onChange in
                    hal.lock.withLock { hal.onHALChange = onChange }
                    return {
                        hal.lock.withLock {
                            hal.onHALChange = nil
                            hal.listenerRemoved += 1
                        }
                    }
                }
            ),
            drainInterval: 0.02
        )
        var publishedSnapshots: [[AudioSourceEntry]] = []
        monitor.onUpdate = { publishedSnapshots.append($0) }

        monitor.start()
        defer { monitor.stop() }

        #expect(await Self.waitUntil {
            hal.lock.withLock {
                hal.handlers[lark.bundleID] != nil
                    && hal.handlers[chrome.bundleID] != nil
                    && hal.openCalls.contains { $0.bundleIDs.first == flaky.bundleID }
            }
        })
        let failedAttemptsBefore = hal.lock.withLock {
            hal.openCalls.filter { $0.bundleIDs.first == flaky.bundleID }.count
        }
        #expect(failedAttemptsBefore == 1)

        // Keep feeding real audio to Lark and digital silence to Chrome until
        // past the grace window, so a busy CI runner never lets Chrome's last
        // sample expire before the assertion tick runs.
        #expect(await Self.waitUntil(
            step: {
                hal.lock.withLock {
                    hal.handlers[lark.bundleID]?(0.35)
                    hal.handlers[chrome.bundleID]?(0)
                }
            },
            condition: {
                let larkAudible: Bool
                if case .audible(let peak) = monitor.currentEntries.first(where: { $0.application.bundleID == lark.bundleID })?.activity {
                    larkAudible = peak > 0.1
                } else {
                    larkAudible = false
                }
                let chromeSilent = monitor.currentEntries.first(where: { $0.application.bundleID == chrome.bundleID })?.activity == .silentStream
                let flakyFallback = monitor.currentEntries.first(where: { $0.application.bundleID == flaky.bundleID })?.activity == .streamActive
                return larkAudible && chromeSilent && flakyFallback
            }
        ))

        // Without refresh, flaky is not retried on ticks.
        #expect(hal.lock.withLock { hal.openCalls.filter { $0.bundleIDs.first == flaky.bundleID }.count } == 1)

        // Explicit refresh clears failure cache and retries flaky.
        _ = hal.lock.withLock { hal.failFirstFor.remove(flaky.bundleID) }
        monitor.refresh()
        #expect(await Self.waitUntil { hal.lock.withLock { hal.handlers[flaky.bundleID] != nil } })

        // New helper bundle ID arrives via HAL listener: Lark's tap must widen.
        let larkWidened = AudioSourceApplication(
            bundleID: lark.bundleID, name: lark.name,
            isProducingAudio: true, hasActiveInput: true,
            processBundleIDs: [lark.bundleID, "com.larksuite.larkApp.helper"]
        )
        let chromeIdle = AudioSourceApplication(
            bundleID: chrome.bundleID, name: chrome.name,
            isProducingAudio: false, hasActiveInput: false,
            processBundleIDs: [chrome.bundleID]
        )
        hal.lock.withLock { hal.apps = [larkWidened, chromeIdle, flaky] }
        hal.lock.withLock { hal.onHALChange }?()

        #expect(await Self.waitUntil {
            hal.lock.withLock {
                hal.handlers[chrome.bundleID] == nil
                    && hal.openCalls.contains { $0.bundleIDs.contains("com.larksuite.larkApp.helper") }
            }
        })

        // Stop tears down all taps and listeners and clears live activity to `.idle`
        // (keeping known app names so a disabled picker never reverts to raw bundle IDs);
        // restarting with an empty process list must replace those entries with `[]`.
        monitor.stop()
        #expect(await Self.waitUntil {
            hal.lock.withLock { hal.handlers.isEmpty && hal.listenerRemoved == 1 }
        })
        #expect(!monitor.currentEntries.isEmpty)
        #expect(monitor.currentEntries.allSatisfy { $0.activity == .idle })

        let listsBeforeRestart = hal.lock.withLock { hal.listCount }
        let updatesBeforeRestart = publishedSnapshots.count
        hal.lock.withLock { hal.apps = [] }
        monitor.start()
        #expect(await Self.waitUntil {
            hal.lock.withLock { hal.listCount > listsBeforeRestart }
                && monitor.currentEntries.isEmpty
                && publishedSnapshots.count > updatesBeforeRestart
                && publishedSnapshots.last?.isEmpty == true
        })
        monitor.stop()
    }

    /// Regression for P1: closing the audio panel while a HAL listener callback
    /// is actively running on the listener's own serial queue must tear down
    /// asynchronously without running listener removal on the listener queue.
    @Test @MainActor func stoppingAndReleasingDuringHALCallbackNeverDeadlocksOnListenerQueue() async {
        let listenerQueue = DispatchQueue(label: "test.audio.hal-listener")
        let key = DispatchSpecificKey<Bool>()
        listenerQueue.setSpecific(key: key, value: true)

        final class TeardownTracker: @unchecked Sendable {
            let lock = NSLock()
            var callbackEntered = false
            var tapOpened = 0
            var tapStopped = 0
            var listenerStopped = 0
            var stoppedOnListenerQueue = false
            var trigger: (@Sendable () -> Void)?
        }

        let tracker = TeardownTracker()
        let allowCallbackExit = DispatchSemaphore(value: 0)
        defer { allowCallbackExit.signal() }
        let app = AudioSourceApplication(
            bundleID: "com.example.call", name: "Call",
            isProducingAudio: true, hasActiveInput: true,
            processBundleIDs: ["com.example.call"]
        )

        var monitor: AudioSourceMonitor? = AudioSourceMonitor(
            backend: .init(
                listApplications: { [app] },
                openTap: { _, _ in
                    tracker.lock.withLock { tracker.tapOpened += 1 }
                    return { tracker.lock.withLock { tracker.tapStopped += 1 } }
                },
                installListeners: { onChange in
                    tracker.lock.withLock { tracker.trigger = onChange }
                    return {
                        let onSelf = DispatchQueue.getSpecific(key: key) == true
                        tracker.lock.withLock {
                            if onSelf { tracker.stoppedOnListenerQueue = true }
                            tracker.listenerStopped += 1
                        }
                    }
                }
            ),
            drainInterval: 0.02
        )

        monitor?.start()
        // Wait until listener, probe tap, and initial steady-state snapshot are
        // all established before tearing down.
        #expect(await Self.waitUntil {
            tracker.lock.withLock { tracker.trigger != nil && tracker.tapOpened == 1 }
                && monitor?.currentEntries.isEmpty == false
        })

        // Hold `listenerQueue` inside the callback while stopping and releasing `monitor`.
        let trigger = tracker.lock.withLock { tracker.trigger }
        listenerQueue.async {
            tracker.lock.withLock { tracker.callbackEntered = true }
            allowCallbackExit.wait()
            trigger?()
        }
        #expect(await Self.waitUntil { tracker.lock.withLock { tracker.callbackEntered } })
        monitor?.stop()
        monitor = nil
        allowCallbackExit.signal()

        #expect(await Self.waitUntil {
            tracker.lock.withLock { tracker.listenerStopped == 1 && tracker.tapStopped == 1 }
        })
        #expect(tracker.lock.withLock { !tracker.stoppedOnListenerQueue })
    }

    /// Rapid stop → start must retire only the old generation's resources and
    /// ignore any in-flight scan from the retired generation.
    @Test @MainActor func rapidStopAndRestartDoesNotTearDownNewGenerationOrLeakStaleSnapshot() async {
        final class GenHAL: @unchecked Sendable {
            let lock = NSLock()
            var listCalls = 0
            var firstScanEntered = false
            var listenerCount = 0
            var openGenerations: [Int] = []
            var stoppedGenerations: [Int] = []
            var listenerStops: [Int] = []
        }

        let hal = GenHAL()
        let releaseFirstScan = DispatchSemaphore(value: 0)
        defer { releaseFirstScan.signal() }
        let staleApp = AudioSourceApplication(
            bundleID: "com.example.stale", name: "Stale",
            isProducingAudio: true, hasActiveInput: false,
            processBundleIDs: ["com.example.stale"]
        )
        let freshApp = AudioSourceApplication(
            bundleID: "com.example.fresh", name: "Fresh",
            isProducingAudio: true, hasActiveInput: true,
            processBundleIDs: ["com.example.fresh"]
        )

        let monitor = AudioSourceMonitor(
            backend: .init(
                listApplications: {
                    let call = hal.lock.withLock { () -> Int in
                        hal.listCalls += 1
                        return hal.listCalls
                    }
                    if call == 1 {
                        hal.lock.withLock { hal.firstScanEntered = true }
                        releaseFirstScan.wait()
                        return [staleApp]
                    }
                    return [freshApp]
                },
                openTap: { tapIDs, _ in
                    let gen = tapIDs.first == staleApp.bundleID ? 1 : 2
                    hal.lock.withLock { hal.openGenerations.append(gen) }
                    return { hal.lock.withLock { hal.stoppedGenerations.append(gen) } }
                },
                installListeners: { _ in
                    let id = hal.lock.withLock { () -> Int in
                        hal.listenerCount += 1
                        return hal.listenerCount
                    }
                    return { hal.lock.withLock { hal.listenerStops.append(id) } }
                }
            ),
            drainInterval: 0.02
        )

        monitor.start()
        defer { monitor.stop() }
        #expect(await Self.waitUntil { hal.lock.withLock { hal.firstScanEntered } })

        // Stop gen 1 and immediately start gen 2 while gen 1's scan is still blocked.
        monitor.stop()
        monitor.start()
        releaseFirstScan.signal()

        #expect(await Self.waitUntil {
            monitor.currentEntries.map(\.application.bundleID) == [freshApp.bundleID]
                && hal.lock.withLock { hal.openGenerations == [2] && hal.listenerStops == [1] }
        })
        #expect(hal.lock.withLock { hal.stoppedGenerations.isEmpty })
    }

    /// Verifies `AudioSourcePopUp` behavior across open/closed states:
    /// - Exact badge strings distinguish active-input calls, plain sounding, and unconfirmed streams.
    /// - Pure peak fluctuations while closed do NOT rebuild menu items.
    /// - While open, existing rows keep order, new sounding apps append at the bottom,
    ///   disappeared apps are disabled with badges cleared, and clicking a row commits selection
    ///   even though AppKit fires `menuDidClose` before `select(_:)`.
    @Test @MainActor func audioSourcePopUpHandlesClosedCacheOpenMutationsAndSelectionCommit() async throws {
        var selected = "com.apple.avconferenced"
        let button = NSPopUpButton(frame: .zero, pullsDown: false)
        let coordinator = AudioSourcePopUp.Coordinator(
            selection: Binding(get: { selected }, set: { selected = $0 })
        )

        let lark = AudioSourceApplication(
            bundleID: "com.larksuite.larkApp", name: "Lark",
            isProducingAudio: true, hasActiveInput: true,
            processBundleIDs: ["com.larksuite.larkApp"]
        )
        let chrome = AudioSourceApplication(
            bundleID: "com.google.Chrome", name: "Google Chrome",
            isProducingAudio: true, hasActiveInput: false,
            processBundleIDs: ["com.google.Chrome"]
        )
        let spotify = AudioSourceApplication(
            bundleID: "com.spotify.client", name: "Spotify",
            isProducingAudio: true, hasActiveInput: false,
            processBundleIDs: ["com.spotify.client"]
        )

        coordinator.apply(
            entries: [
                AudioSourceEntry(application: lark, activity: .audible(peak: 0.3)),
                AudioSourceEntry(application: chrome, activity: .silentStream),
            ],
            to: button
        )
        let menu = try #require(button.menu)
        #expect(button.numberOfItems == 4)
        #expect(button.item(at: 2)?.badge?.stringValue == t("settings.audio.source.speakingInCall"))
        #expect(button.item(at: 3)?.badge == nil)
        #expect(button.item(at: 2)?.image == nil)

        // Peak-only change while closed must NOT rebuild NSMenuItem instances.
        let larkItemBefore = try #require(button.item(at: 2))
        coordinator.apply(
            entries: [
                AudioSourceEntry(application: lark, activity: .audible(peak: 0.7)),
                AudioSourceEntry(application: chrome, activity: .silentStream),
            ],
            to: button
        )
        #expect(button.item(at: 2) === larkItemBefore)

        // Open menu: menuNeedsUpdate prepares level column, menuWillOpen locks order.
        let spacer = AudioSourcePopUp.Coordinator.spacerImage
        coordinator.menuNeedsUpdate(menu)
        coordinator.menuWillOpen(menu)
        #expect(button.item(at: 2)?.image != nil)
        #expect(button.item(at: 2)?.image !== spacer)
        #expect(button.item(at: 3)?.image === spacer)

        // While open: Chrome disappears, Spotify appears and sounds, Lark becomes silent.
        // Existing order stays frozen, Spotify appends at bottom, Chrome disables.
        coordinator.apply(
            entries: [
                AudioSourceEntry(application: spotify, activity: .audible(peak: 0.5)),
                AudioSourceEntry(application: lark, activity: .silentStream),
            ],
            to: button
        )
        #expect(button.numberOfItems == 5)
        #expect(button.item(at: 2)?.representedObject as? String == lark.bundleID)
        #expect(button.item(at: 2)?.badge == nil)
        #expect(button.item(at: 2)?.image === spacer)
        #expect(button.item(at: 3)?.representedObject as? String == chrome.bundleID)
        #expect(button.item(at: 3)?.isEnabled == false)
        #expect(button.item(at: 4)?.representedObject as? String == spotify.bundleID)
        #expect(button.item(at: 4)?.badge?.stringValue == t("settings.audio.source.speaking"))
        #expect(button.item(at: 4)?.image != nil)
        #expect(button.item(at: 4)?.image !== spacer)

        // User clicks Lark (index 2): AppKit fires menuDidClose BEFORE select(_:).
        button.selectItem(at: 2)
        coordinator.menuDidClose(menu)
        coordinator.select(button)

        #expect(selected == lark.bundleID)
        #expect(button.selectedItem?.image == nil)
        #expect(await Self.waitUntil {
            button.numberOfItems == 2
                && button.item(at: 0)?.representedObject as? String == spotify.bundleID
                && button.selectedItem?.representedObject as? String == lark.bundleID
        })

        // Opening a menu that only holds an unresolved fallback bundle ID must
        // upgrade its title to the resolved app name without inserting a bogus separator.
        var fallbackSelected = lark.bundleID
        let fallbackButton = NSPopUpButton(frame: .zero, pullsDown: false)
        let fallbackCoordinator = AudioSourcePopUp.Coordinator(
            selection: Binding(get: { fallbackSelected }, set: { fallbackSelected = $0 })
        )
        fallbackCoordinator.apply(entries: [], to: fallbackButton)
        let fallbackMenu = try #require(fallbackButton.menu)
        #expect(fallbackButton.item(at: 0)?.title == lark.bundleID)

        fallbackCoordinator.menuNeedsUpdate(fallbackMenu)
        fallbackCoordinator.menuWillOpen(fallbackMenu)
        fallbackCoordinator.apply(
            entries: [
                AudioSourceEntry(application: lark, activity: .audible(peak: 0.4)),
                AudioSourceEntry(application: spotify, activity: .idle),
            ],
            to: fallbackButton
        )
        #expect(fallbackButton.numberOfItems == 2)
        #expect(fallbackButton.item(at: 0)?.title == lark.name)
        #expect(fallbackButton.item(at: 0)?.badge?.stringValue == t("settings.audio.source.speakingInCall"))
        #expect(fallbackButton.item(at: 1)?.title == spotify.name)
        fallbackCoordinator.menuDidClose(fallbackMenu)
    }

    /// Proves live updates reach an open `AudioSourcePopUp` menu while
    /// `RunLoop.main` runs strictly in `.eventTracking` mode (the real mode
    /// AppKit uses during menu tracking).
    @Test @MainActor func monitorTimerUpdatesOpenPopUpDuringEventTrackingRunLoopMode() async throws {
        var selected = "com.apple.avconferenced"
        let button = NSPopUpButton(frame: .zero, pullsDown: false)
        let coordinator = AudioSourcePopUp.Coordinator(
            selection: Binding(get: { selected }, set: { selected = $0 })
        )
        let handlerBox = Mutex<(@Sendable (Float) -> Void)?>(nil)
        let lark = AudioSourceApplication(
            bundleID: "com.larksuite.larkApp", name: "Lark",
            isProducingAudio: true, hasActiveInput: true,
            processBundleIDs: ["com.larksuite.larkApp"]
        )
        let monitor = AudioSourceMonitor(
            backend: .init(
                listApplications: { [lark] },
                openTap: { _, onPeak in
                    handlerBox.withLock { $0 = onPeak }
                    return {}
                },
                installListeners: { _ in {} }
            ),
            drainInterval: 0.02
        )
        coordinator.attach(monitor: monitor, to: button)
        monitor.start()
        defer { monitor.stop() }

        #expect(await Self.waitUntil {
            handlerBox.withLock { $0 != nil } && button.numberOfItems == 3
        })
        let menu = try #require(button.menu)
        let larkIndex = try #require(
            menu.items.firstIndex { ($0.representedObject as? String) == lark.bundleID }
        )

        coordinator.menuNeedsUpdate(menu)
        coordinator.menuWillOpen(menu)
        #expect(button.item(at: larkIndex)?.badge?.stringValue == t("settings.audio.source.active"))

        // Inject real audio and pump RunLoop strictly in `.eventTracking` mode:
        // if the timer were scheduled in `.default` mode only, this would never fire.
        let expectedBadge = t("settings.audio.source.speakingInCall")
        let spacer = AudioSourcePopUp.Coordinator.spacerImage
        let deadline = ContinuousClock.now + .seconds(3)
        while ContinuousClock.now < deadline {
            handlerBox.withLock { $0 }?(0.45)
            Self.pumpEventTrackingRunLoop(for: 0.025)
            if button.item(at: larkIndex)?.badge?.stringValue == expectedBadge,
               let image = button.item(at: larkIndex)?.image,
               image !== spacer {
                break
            }
        }

        #expect(button.item(at: larkIndex)?.badge?.stringValue == expectedBadge)
        #expect(button.item(at: larkIndex)?.image != nil)
        #expect(button.item(at: larkIndex)?.image !== spacer)
        coordinator.menuDidClose(menu)

        // Stopping the monitor while Lark is selected must clear live badges
        // while keeping "Lark" as the displayed title (never raw bundle ID).
        selected = lark.bundleID
        button.selectItem(at: larkIndex)
        monitor.stop()
        #expect(await Self.waitUntil {
            button.numberOfItems == 1
                && button.selectedItem?.title == lark.name
                && button.selectedItem?.badge == nil
        })
    }

    @MainActor
    private static func pumpEventTrackingRunLoop(for interval: TimeInterval) {
        RunLoop.main.run(mode: .eventTracking, before: Date(timeIntervalSinceNow: interval))
    }
}
