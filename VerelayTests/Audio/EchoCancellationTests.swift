import AVFoundation
import CoreAudio
import Foundation
import Synchronization
import Testing
@testable import Verelay

/// Run one synthetic AEC simulation at a time so CPU-heavy tests never starve
/// the live loopback suites on low-core runners.
@Suite(.serialized)
struct EchoCancellationTests {
    /// A voice-like signal defined at every instant, so playback and capture
    /// can sample it on clocks and rates of their own.
    private struct Voice {
        private let partials: [(hertz: Double, phase: Double)]
        private let gain: Double

        init(seed: Double, gain: Double) {
            self.gain = gain
            partials = (0..<24).map { index in
                let scatter = (sin(Double(index) * 12.9898 + seed) * 43758.5453).magnitude
                    .truncatingRemainder(dividingBy: 1)
                return (180 + (Double(index) + scatter) * 140, scatter * 2 * .pi)
            }
        }

        func callAsFunction(_ time: Double) -> Float {
            guard time > 0 else { return 0 }
            // Syllables, each weighting the partials differently.
            let syllable = max(0, sin(2 * .pi * 3.1 * time))
            var sum = 0.0
            for (index, partial) in partials.enumerated() {
                let weight = 1 + sin(2 * .pi * 1.7 * time + Double(index) * 2.4)
                sum += weight * sin(2 * .pi * partial.hertz * time + partial.phase)
            }
            return Float(gain * syllable * sum / 12)
        }
    }

    /// A headset's crosstalk at −20 dB: gone from the result, whatever the
    /// two devices' rates and however their clocks differ, while the user's
    /// own voice over it stays.
    @Test(arguments: [
        (render: 48_000.0, capture: 48_000.0, drift: 0.0),
        (render: 44_100.0, capture: 48_000.0, drift: 0.000_12),
        (render: 48_000.0, capture: 16_000.0, drift: -0.000_12),
        (render: 48_000.0, capture: 11_025.0, drift: 0.0),
        (render: 22_050.0, capture: 48_000.0, drift: 0.0),
        (render: 48_000.0, capture: 22_050.0, drift: 0.0),
        (render: 48_000.0, capture: 48_000.0, drift: 0.0025),
        (render: 48_000.0, capture: 48_000.0, drift: -0.0025),
    ])
    func removesPlaybackAndKeepsTheUser(render: Double, capture: Double, drift: Double) async throws {
        let far = Voice(seed: 1, gain: 0.5), near = Voice(seed: 7, gain: 0.3)
        let reference = PlaybackReference(sampleRate: render, channelCount: 2)
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: capture, channels: 1))
        let canceller = try #require(EchoCanceller(format: format, reference: reference))
        let block = 512
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(block)))
        buffer.frameLength = AVAudioFrameCount(block)
        let origin = HostClock.ticks(1_000)
        let nearStart = 4.0, end = 6.0

        // Playback's own clock runs `drift` fast against the host's.
        let playRate = render * (1 + drift)
        var played = 0
        var playing = [Float](repeating: 0, count: block)
        var captured: [Float] = [], cleaned: [Float] = [], voice: [Float] = []
        for start in stride(from: 0, to: Int(end * capture), by: block) {
            // The simulated clocks advance by frame count. Let other tests
            // service real timers even with a single cooperative worker.
            await Task.yield()
            let time = Double(start) / capture
            while Double(played) / playRate < time + Double(block) / capture + 0.02 {
                for index in 0..<block { playing[index] = far(Double(played + index) / playRate) }
                playing.withUnsafeBufferPointer { samples in
                    reference.write(
                        frames: block, hostTime: origin + HostClock.ticks(Double(played) / playRate)
                    ) { _ in samples.baseAddress! }
                }
                played += block
            }
            for index in 0..<block {
                let now = Double(start + index) / capture
                let own = now >= nearStart ? near(now) : 0
                voice.append(own)
                buffer.floatChannelData![0][index] = 0.1 * far(now - 0.000_4) + own
            }
            captured += UnsafeBufferPointer(start: buffer.floatChannelData![0], count: block)
            if let output = canceller.process(buffer, hostTime: origin + HostClock.ticks(time)) {
                #expect(output.format == format)
                cleaned += UnsafeBufferPointer(start: output.floatChannelData![0], count: Int(output.frameLength))
            }
        }
        #expect(!canceller.failed)
        try #require(captured.count - cleaned.count < Int((capture / 100).rounded()))

        func level(_ samples: [Float], _ from: Double, _ to: Double) -> Double {
            let range = samples[Int(from * capture)..<Int(to * capture)]
            return 10 * log10(range.reduce(0) { $0 + Double($1 * $1) } / Double(range.count) + 1e-12)
        }
        #expect(level(captured, 2, 3.9) - level(cleaned, 2, 3.9) > 20)
        #expect(abs(level(cleaned, 4.2, 5.8) - level(voice, 4.2, 5.8)) < 3)
    }

    @Test func passesTheMicrophoneThroughWithoutPlayback() throws {
        let path = MicrophonePath()
        let heard = Mutex<[Float]>([])
        let done = DispatchSemaphore(value: 0)
        path.install(reference: nil) { buffer, _ in
            heard.withLock { $0 += UnsafeBufferPointer(
                start: buffer.floatChannelData![0], count: Int(buffer.frameLength)) }
            done.signal()
        }
        let samples = (0..<300).map { Float($0) / 1_000 }
        try enqueue(samples, into: path)
        try #require(done.wait(timeout: .now() + 5) == .success)
        #expect(heard.withLock { $0 } == samples)
        path.stop()
    }

    @Test func reportsSustainedClippingOnce() throws {
        let path = MicrophonePath()
        let reports = Mutex(0)
        let done = DispatchSemaphore(value: 0)
        path.install(reference: nil, onClipping: { reports.withLock { $0 += 1 } }) { _, _ in done.signal() }
        for index in 0..<50 {
            try enqueue([Float](repeating: 1, count: 480), into: path)
            try #require(done.wait(timeout: .now() + 5) == .success)
            if index == 5 { #expect(reports.withLock { $0 } == 0) }
        }
        #expect(reports.withLock { $0 } == 1)
        path.stop()
    }

    @Test func holdEdgesSurviveEchoCancellationBlockBoundaries() throws {
        let path = MicrophonePath()
        let lengths = Mutex<[Int]>([])
        let done = DispatchSemaphore(value: 0)
        path.install(reference: PlaybackReference(sampleRate: 48_000, channelCount: 2)) { buffer, held in
            lengths.withLock { $0.append((held ? -1 : 1) * Int(buffer.frameLength)) }
            done.signal()
        }
        defer { path.stop() }
        // The first AEC block includes audio from both sides of three edges.
        for size in [120, -48, 64, -248, -480, 480] {
            try enqueue([Float](repeating: 0.2, count: abs(size)), into: path, held: size < 0)
        }
        for _ in 0..<6 { try #require(done.wait(timeout: .now() + 3) == .success) }
        #expect(lengths.withLock { $0 } == [120, -48, 64, -248, -480, 480])
    }

    @Test(arguments: [false, true])
    func bothHoldEdgesBlockTheAPMFilterTailOnlyWhenEnabled(cancelsEcho: Bool) throws {
        let path = MicrophonePath()
        let results = Mutex<[(Bool, Float)]>([])
        let done = DispatchSemaphore(value: 0)
        let reference = cancelsEcho ? PlaybackReference(sampleRate: 48_000, channelCount: 2) : nil
        path.install(reference: reference) { buffer, held in
            let samples = UnsafeBufferPointer(start: buffer.floatChannelData![0], count: Int(buffer.frameLength))
            let peak = samples.reduce(Float.zero) { max($0, abs($1)) }
            results.withLock { $0.append((held, peak)) }
            done.signal()
        }
        defer { path.stop() }
        // A 10 ms switch back and forth restarts the tail guard on each
        // edge. Sustained speech resumes after three complete AEC frames.
        let blocks = [false, false, false, false, true, false, true, true, true, true,
                      false, false, false, false]
        let step = 10 * Double.pi / 480
        let tone = (0..<480).map { Float(0.5 * cos(step * Double($0))) }
        for held in blocks {
            try enqueue(tone, into: path, held: held)
            try #require(done.wait(timeout: .now() + 3) == .success)
        }
        let samples = results.withLock { $0 }
        #expect(samples.map { $0.0 } == blocks)
        for (index, result) in samples.enumerated() {
            if cancelsEcho && ((4...8).contains(index) || (10...12).contains(index)) {
                #expect(result.1 == 0)
            } else {
                #expect(result.1 > 0.01)
            }
        }
    }

    @Test func reinstallDropsPendingSamplesAndHoldState() throws {
        let path = MicrophonePath()
        let lengths = Mutex<[Int]>([])
        let done = DispatchSemaphore(value: 0)
        let reference = PlaybackReference(sampleRate: 48_000, channelCount: 2)
        let receive: MicrophonePath.Output = { buffer, held in
            lengths.withLock { $0.append((held ? -1 : 1) * Int(buffer.frameLength)) }
            done.signal()
        }
        defer { path.stop() }
        path.install(reference: reference, output: receive)
        // 120 held frames remain queued in the old canceller.
        try enqueue([Float](repeating: 0.2, count: 600), into: path, held: true)
        try #require(done.wait(timeout: .now() + 3) == .success)
        path.stop()
        path.install(reference: reference, output: receive)
        try enqueue([Float](repeating: 0, count: 480), into: path, held: false)
        try #require(done.wait(timeout: .now() + 3) == .success)
        #expect(lengths.withLock { $0 } == [-480, 480])
    }

    @Test(arguments: [false, true])
    func finishDrainsPartialBlocksUnderTheirCapturedHoldState(cancelsEcho: Bool) async throws {
        let path = MicrophonePath()
        let lengths = Mutex<[Int]>([])
        let reference = cancelsEcho ? PlaybackReference(sampleRate: 48_000, channelCount: 2) : nil
        let receive: MicrophonePath.Output = { buffer, held in
            lengths.withLock { $0.append((held ? -1 : 1) * Int(buffer.frameLength)) }
        }
        path.install(reference: reference, output: receive)
        // The last 201 frames contain two edges and need padding for APM.
        // Do not wait for the dispatch source to deliver the callbacks.
        for size in [480, -113, 33, -55] {
            try enqueue([Float](repeating: 0.2, count: abs(size)), into: path, held: size < 0)
        }
        await path.finish()
        #expect(lengths.withLock { $0 } == [480, -113, 33, -55])
        try enqueue([Float](repeating: 0.9, count: 480), into: path)
        await path.finish()
        #expect(lengths.withLock { $0 } == [480, -113, 33, -55])
        path.install(reference: reference, output: receive)
        try enqueue([Float](repeating: 0.3, count: 117), into: path, sampleRate: 22_050)
        await path.finish()
        #expect(lengths.withLock { $0 } == [480, -113, 33, -55, 117])
    }

    @Test func immediateStopDoesNotFlushAnAbortedAECBlock() async throws {
        let path = MicrophonePath()
        path.install(reference: PlaybackReference(sampleRate: 48_000, channelCount: 2)) { _, _ in
            Issue.record("Aborted microphone input reached the consumer")
        }
        try enqueue([Float](repeating: 0.4, count: 120), into: path, held: true)
        path.stop()
        await path.finish()
    }

    @Test func unsupportedEchoFormatNotifiesOnceAndKeepsAudio() throws {
        let path = MicrophonePath()
        let reports = Mutex(0), frames = Mutex(0)
        let done = DispatchSemaphore(value: 0)
        path.install(reference: PlaybackReference(sampleRate: 48_000, channelCount: 2),
                     onEchoCancellationUnavailable: { reports.withLock { $0 += 1 } }) { buffer, _ in
            frames.withLock { $0 += Int(buffer.frameLength) }
            done.signal()
        }
        defer { path.stop() }
        for _ in 0..<2 {
            try enqueue([Float](repeating: 0.2, count: 160), into: path, sampleRate: 4_000)
            try #require(done.wait(timeout: .now() + 3) == .success)
        }
        #expect(reports.withLock { $0 } == 1)
        #expect(frames.withLock { $0 } == 320)
    }

    @Test(arguments: [UInt64(0), 1, 2, 3, 4])
    func survivesTimestampJitterAndRecoversAfterTimelineJump(seed: UInt64) async throws {
        let result = try await runEchoLoop(
            render: 48_000, capture: 48_000, block: 512, end: 6.5, voiceSeed: 3,
            jitter: (capture: 0.0035, render: 0.0025, seed: seed),
            drop: (at: 3.5, frames: 2_880, isRender: false)
        )
        // Sustained ±3.5 ms capture / ±2.5 ms render HAL jitter must stay locked
        // without FM wobble or false resyncs, then recover from a +60 ms jump.
        #expect(level(result.captured, rate: 48_000, 1.8, 3.4) - level(result.cleaned, rate: 48_000, 1.8, 3.4) > 20)
        #expect(level(result.captured, rate: 48_000, 5.2, 6.4) - level(result.cleaned, rate: 48_000, 5.2, 6.4) > 20)
    }

    @Test(arguments: [
        (rate: 48_000.0, block: 128, captureDrop: 128, renderDrop: 0),
        (rate: 48_000.0, block: 512, captureDrop: 192, renderDrop: 0),
        (rate: 48_000.0, block: 512, captureDrop: 256, renderDrop: 0),
        (rate: 48_000.0, block: 512, captureDrop: 512, renderDrop: 0),
        (rate: 48_000.0, block: 512, captureDrop: 0, renderDrop: 512),
        (rate: 44_100.0, block: 4_096, captureDrop: 4_096, renderDrop: 0),
    ])
    func recoversQuicklyFromSingleBufferDrop(rate: Double, block: Int, captureDrop: Int, renderDrop: Int) async throws {
        let drop = captureDrop > 0
            ? (at: 2.6, frames: captureDrop, isRender: false)
            : (at: 2.6, frames: renderDrop, isRender: true)
        let result = try await runEchoLoop(
            render: rate, capture: rate, block: block, end: 4.5, voiceSeed: 5, drop: drop
        )
        #expect(level(result.captured, rate: rate, 1.5, 2.5) - level(result.cleaned, rate: rate, 1.5, 2.5) > 20)
        // Measure the first second immediately after the drop so a slow
        // resync window cannot hide behind a delayed measurement window.
        #expect(level(result.captured, rate: rate, 2.6, 3.6) - level(result.cleaned, rate: rate, 2.6, 3.6) > 20)
    }

    @Test func ignoresIsolatedTimestampSpikesAndTracksDriftOnLargeBuffers() async throws {
        // 4096 frames at 44.1 kHz (~93 ms, ~9 AEC blocks per callback) with a +30 ms
        // timestamp outlier on every third callback. Per-callback median rejection
        // ignores the spikes; per-block counting or unweighted smoothing fails.
        let spiked = try await runEchoLoop(
            render: 44_100, capture: 44_100, block: 4_096, end: 5.0, voiceSeed: 11,
            spike: (startAt: 1.8, every: 3, seconds: 0.030)
        )
        #expect(level(spiked.captured, rate: 44_100, 2.2, 4.8) - level(spiked.cleaned, rate: 44_100, 2.2, 4.8) > 20)

        // Low callback rate (16 kHz / 2048 frames = 128 ms/callback) with +2500 ppm
        // drift must lock based on elapsed time before hitting resync loops.
        let drifted = try await runEchoLoop(
            render: 48_000, capture: 16_000, block: 2_048, drift: 0.0025, end: 6.0, voiceSeed: 1
        )
        #expect(level(drifted.captured, rate: 16_000, 2.2, 5.8) - level(drifted.cleaned, rate: 16_000, 2.2, 5.8) > 20)

        // Low callback rate with modest jitter and zero drift must never latch a
        // spurious early slope into repeated resyncs.
        let jittered = try await runEchoLoop(
            render: 48_000, capture: 16_000, block: 2_048, end: 12.0, voiceSeed: 1,
            jitter: (capture: 0.0005, render: 0.0005, seed: 26)
        )
        #expect(level(jittered.captured, rate: 16_000, 2.0, 7.0) - level(jittered.cleaned, rate: 16_000, 2.0, 7.0) > 20)
        #expect(level(jittered.captured, rate: 16_000, 7.0, 11.8) - level(jittered.cleaned, rate: 16_000, 7.0, 11.8) > 20)

        // Combining low callback rate, real drift, and modest jitter must lock
        // onto the drift rate instead of looping resyncs.
        let driftedJitter = try await runEchoLoop(
            render: 48_000, capture: 16_000, block: 2_048, drift: 0.0025, end: 12.0, voiceSeed: 1,
            jitter: (capture: 0.0005, render: 0.0005, seed: 26)
        )
        #expect(level(driftedJitter.captured, rate: 16_000, 2.0, 11.8) - level(driftedJitter.cleaned, rate: 16_000, 2.0, 11.8) > 19)

        // Much larger render buffers (16 kHz / 2048 frames = 128 ms) than
        // capture buffers (48 kHz / 512 frames = 10.7 ms): one bad playback
        // anchor is read ~12 times consecutively and must not trip either fast
        // tail or median resync.
        let renderSpiked = try await runEchoLoop(
            render: 16_000, capture: 48_000, block: 512, renderBlock: 2_048, end: 5.0, voiceSeed: 11,
            renderSpike: (startAt: 2.5, every: 20, seconds: 0.030)
        )
        #expect(level(renderSpiked.captured, rate: 48_000, 2.5, 4.0) - level(renderSpiked.cleaned, rate: 48_000, 2.5, 4.0) > 22)
    }

    @Test func defersSmallBufferReadsAndSurvivesNegativeTimestampSkew() async throws {
        // Non-stationary gliding syllables with pauses: neither stationary noise
        // suppression nor periodic phase prediction can mask causality/underrun loss.
        let rate = 48_000.0
        let totalSamples = Int(4.5 * rate)
        var far = [Float](repeating: 0, count: totalSamples)
        var rng: UInt64 = 0x9e3779b97f4a7c15
        func nextUnit() -> Double {
            rng = rng &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Double(rng >> 11) / Double(1 << 53)
        }
        var phase = 0.0
        var i = 0
        while i < totalSamples {
            let active = Int((0.06 + 0.14 * nextUnit()) * rate)
            let pause = Int((0.02 + 0.06 * nextUnit()) * rate)
            let f0Start = 110 + 180 * nextUnit()
            let f0End = 110 + 180 * nextUnit()
            for k in 0..<min(active, totalSamples - i) {
                let u = Double(k) / Double(max(active, 1))
                phase += 2 * .pi * (f0Start + (f0End - f0Start) * u) / rate
                let env = sin(.pi * u)
                let voiced = (1...6).reduce(0.0) { $0 + sin(Double($1) * phase) / Double($1) }
                let burst = k < 960 ? (nextUnit() * 2 - 1) * 0.4 : 0
                far[i + k] = Float(0.35 * env * (voiced + burst))
            }
            i += active + pause
        }
        let block = 64
        let reference = PlaybackReference(sampleRate: rate, channelCount: 2)
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1))
        let canceller = try #require(EchoCanceller(format: format, reference: reference))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(block)))
        buffer.frameLength = AVAudioFrameCount(block)
        let origin = HostClock.ticks(1_000)
        let end = 4.0
        let skewSamples = Int((0.006_0 * rate).rounded()) // -6.0 ms negative skew
        var played = 0
        var playing = [Float](repeating: 0, count: block)
        var captured: [Float] = [], cleaned: [Float] = []

        // Synchronous block-by-block pacing where `newest` sits only ~1.3 ms
        // ahead of capture (64-frame low-latency output or brief render lag),
        // leaving several milliseconds of the requested lead window unrendered.
        for start in stride(from: 0, to: Int(end * rate), by: block) {
            await Task.yield()
            let captureStart = Double(start) / rate
            let captureEnd = Double(start + block) / rate
            while Double(played + block) / rate <= captureEnd + 0.0013 {
                for index in 0..<block { playing[index] = far[played + index] }
                playing.withUnsafeBufferPointer { samples in
                    reference.write(frames: block, hostTime: origin + HostClock.ticks(Double(played) / rate)) { _ in
                        samples.baseAddress!
                    }
                }
                played += block
            }
            for index in 0..<block {
                buffer.floatChannelData![0][index] = 0.1 * far[start + index + skewSamples]
            }
            captured += UnsafeBufferPointer(start: buffer.floatChannelData![0], count: block)
            if let output = canceller.process(buffer, hostTime: origin + HostClock.ticks(captureStart)) {
                cleaned += UnsafeBufferPointer(start: output.floatChannelData![0], count: Int(output.frameLength))
            }
        }
        if let tail = canceller.finish() {
            cleaned += UnsafeBufferPointer(start: tail.floatChannelData![0], count: Int(tail.frameLength))
        }

        #expect(cleaned.count == captured.count)
        #expect(level(captured, rate: rate, 2.0, 3.8) - level(cleaned, rate: rate, 2.0, 3.8) > 20)
    }

    @Test func clippingThresholdTracksDurationAcrossBufferSizes() throws {
        // 30 blocks of 64 frames at 48 kHz is only 40 ms — must not fire.
        let smallPath = MicrophonePath()
        let smallReports = Mutex(0)
        let smallDone = DispatchSemaphore(value: 0)
        smallPath.install(reference: nil, onClipping: { smallReports.withLock { $0 += 1 } }) { _, _ in
            smallDone.signal()
        }
        defer { smallPath.stop() }
        for index in 0..<160 {
            try enqueue([Float](repeating: 1, count: 64), into: smallPath)
            try #require(smallDone.wait(timeout: .now() + 3) == .success)
            if index == 29 { #expect(smallReports.withLock { $0 } == 0) }
        }
        #expect(smallReports.withLock { $0 } == 1)

        // 6 blocks of 2048 frames at 48 kHz is 256 ms (> 200 ms) — must fire.
        let largePath = MicrophonePath()
        let largeReports = Mutex(0)
        let largeDone = DispatchSemaphore(value: 0)
        largePath.install(reference: nil, onClipping: { largeReports.withLock { $0 += 1 } }) { _, _ in
            largeDone.signal()
        }
        defer { largePath.stop() }
        for _ in 0..<6 {
            try enqueue([Float](repeating: 1, count: 2_048), into: largePath)
            try #require(largeDone.wait(timeout: .now() + 3) == .success)
        }
        #expect(largeReports.withLock { $0 } == 1)

        // Sparse isolated full-scale spikes (5 samples over 10,240 frames) must
        // not alarm regardless of IO buffer size.
        for chunk in [64, 2_048] {
            let sparsePath = MicrophonePath()
            let sparseReports = Mutex(0)
            let sparseDone = DispatchSemaphore(value: 0)
            sparsePath.install(reference: nil, onClipping: { sparseReports.withLock { $0 += 1 } }) { _, _ in
                sparseDone.signal()
            }
            defer { sparsePath.stop() }
            var audio = [Float](repeating: 0.1, count: 10_240)
            for index in stride(from: 100, to: audio.count, by: 2_048) { audio[index] = 1 }
            for offset in stride(from: 0, to: audio.count, by: chunk) {
                try enqueue(Array(audio[offset..<(offset + chunk)]), into: sparsePath)
                try #require(sparseDone.wait(timeout: .now() + 3) == .success)
            }
            #expect(sparseReports.withLock { $0 } == 0)
        }
    }

    @Test func deferredBlocksPreserveHoldEdgesAcrossFormatChanges() async throws {
        let rate = 48_000.0
        let origin = HostClock.ticks(1_000)
        let reference = PlaybackReference(sampleRate: rate, channelCount: 2)
        let refSamples = [Float](repeating: 0.2, count: 480)
        refSamples.withUnsafeBufferPointer { ptr in
            reference.write(frames: 480, hostTime: origin) { _ in ptr.baseAddress! }
        }

        // First: deferred multi-edge block releases intact once render catches up.
        let path = MicrophonePath()
        let delivered = Mutex<[(frames: Int, channels: Int, held: Bool)]>([])
        path.install(reference: reference) { buffer, held in
            delivered.withLock {
                $0.append((Int(buffer.frameLength), Int(buffer.format.channelCount), held))
            }
        }
        // Only 10 ms of playback is written, so the first 480 frames (straddling
        // 3 hold edges) are deferred waiting for the 10 ms lead window.
        var cursor = 0
        for size in [120, -48, 64, -248] {
            let count = abs(size)
            let host = origin + HostClock.ticks(Double(cursor) / rate)
            try enqueue([Float](repeating: 0.2, count: count), into: path, held: size < 0, hostTime: host)
            cursor += count
        }
        // Switch from 1 ch to 2 ch while the complete 480-frame block is deferred.
        try enqueue([Float](repeating: 0.2, count: 480), into: path,
                    held: false, channels: 2, hostTime: origin + HostClock.ticks(Double(cursor) / rate))
        await path.finish()

        let runs = delivered.withLock { $0 }
        #expect(runs.map(\.frames) == [120, 48, 64, 248, 480])
        #expect(runs.map(\.channels) == [1, 1, 1, 1, 2])
        #expect(runs.map(\.held) == [false, true, false, true, false])
    }

    @Test func stalledRenderStopsDeferringAndReportsMissingReferenceBounds() throws {
        let rate = 48_000.0
        let reference = PlaybackReference(sampleRate: rate, channelCount: 2)
        let origin = HostClock.ticks(1_000)
        let samples = [Float](repeating: 0.25, count: 480)
        samples.withUnsafeBufferPointer { ptr in
            reference.write(frames: 480, hostTime: origin) { _ in ptr.baseAddress! }
        }
        // Reading before the retained window or past `newest` zeroes the output
        // and reports exact overrun/underrun frame counts.
        for (position, expectedOverrun, expectedUnderrun) in [(-20.0, 16, 0), (500.0, 0, 16)] {
            var outL = [Float](repeating: 1, count: 16), outR = [Float](repeating: 1, count: 16)
            let missing = outL.withUnsafeMutableBufferPointer { l in
                outR.withUnsafeMutableBufferPointer { r in
                    reference.read(from: position, step: 1, frames: 16) { $0 == 0 ? l.baseAddress! : r.baseAddress! }
                }
            }
            #expect(missing.overrun == expectedOverrun && missing.underrun == expectedUnderrun)
            #expect(outL.allSatisfy { $0 == 0 } && outR.allSatisfy { $0 == 0 })
        }

        // Once playback stalls past the await-render gap, EchoCanceller must
        // stop deferring and drain every complete block without waiting for finish().
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1))
        let canceller = try #require(EchoCanceller(format: format, reference: reference))
        let block = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 480))
        block.frameLength = 480
        block.floatChannelData![0].initialize(repeating: 0.1, count: 480)
        var emitted = 0
        var deferredInitially = false
        for index in 0..<10 {
            let host = origin + HostClock.ticks(Double(index) * 0.01)
            if let cleaned = canceller.process(block, hostTime: host) {
                emitted += Int(cleaned.frameLength)
            } else if index == 0 {
                deferredInitially = true
            }
            #expect((index + 1) * 480 - emitted <= 2 * 480)
        }
        #expect(deferredInitially)
        #expect(emitted == 4_800)

        // Large capture callbacks (e.g. 16 kHz / 2048 frames = 128 ms) exceed the
        // 20 ms deferral budget and must emit all complete 10 ms blocks immediately
        // rather than holding speech until the next 128 ms callback arrives.
        let slowRef = PlaybackReference(sampleRate: rate, channelCount: 2)
        let refChunk = [Float](repeating: 0.2, count: 6_208) // ~129.3 ms (1.3 ms ahead of 128 ms)
        refChunk.withUnsafeBufferPointer { ptr in
            slowRef.write(frames: refChunk.count, hostTime: origin) { _ in ptr.baseAddress! }
        }
        let slowFormat = try #require(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
        let slowCanceller = try #require(EchoCanceller(format: slowFormat, reference: slowRef))
        let largeBlock = try #require(AVAudioPCMBuffer(pcmFormat: slowFormat, frameCapacity: 2_048))
        largeBlock.frameLength = 2_048
        largeBlock.floatChannelData![0].initialize(repeating: 0.1, count: 2_048)
        let immediate = try #require(slowCanceller.process(largeBlock, hostTime: origin))
        #expect(immediate.frameLength == 1_920)
    }

    @Test @MainActor
    func playbackReferenceIsAllocatedOnlyForBidirectionalEchoCancellation() async throws {
        let player = TranslationPlayer(manualRendering: true)
        try player.start(device: nil)
        #expect(player.playbackReference == nil)
        player.stop()

        try player.start(device: nil, capturesReference: true)
        #expect(player.playbackReference != nil)
        player.stop()

        let remoteDev = AudioOutputDevice(id: 1, name: "Headphones", uid: "hp", hasInputStreams: false)
        let localDev = AudioOutputDevice(id: 2, name: "BlackHole", uid: "bh", hasInputStreams: true)
        let micDev = AudioInputDevice(id: 3, name: "Mic", uid: "mic", hasOutputStreams: false)
        let cases: [(SubtitleModel.CaptureScope, Bool, Bool)] = [
            (.both, true, true),
            (.both, false, false),
            (.remoteOnly, true, false),
        ]
        for (scope, cancelsEcho, expectedRemoteRef) in cases {
            let capturesLocal = scope.captures(.local)
            let capturesRemote = scope.captures(.remote)
            var created: SubtitleModel?
            SubtitleModel.withTemporaryDefaults {
                let model = SubtitleModel()
                model.scope = scope
                model.cancelsEcho = cancelsEcho
                model.inputDeviceUID = "mic"
                model.outputDeviceUID = "bh"
                model.remoteOutputDeviceUID = "hp"
                created = model
            }
            let model = try #require(created)
            let started = Mutex(false)
            model.loadCredentialsForTesting = { _ in
                .openai(.init(apiKey: "key", baseURL: "ws://127.0.0.1:1"))
            }
            model.resolveRouteForTesting = { _, _, _ in
                .init(
                    input: capturesLocal ? micDev : nil,
                    remote: capturesRemote ? remoteDev : nil,
                    local: capturesLocal ? localDev : nil,
                    snapshot: .init(
                        input: capturesLocal ? .init(id: 3, sampleRate: 48_000, alive: 1, channels: 1) : nil,
                        remote: capturesRemote ? .init(id: 1, sampleRate: 48_000, alive: 1, channels: 2) : nil,
                        local: capturesLocal ? .init(id: 2, sampleRate: 48_000, alive: 1, channels: 2) : nil
                    )
                )
            }
            model.onAudioSessionStartForTesting = { started.withLock { $0 = true } }
            model.start()
            defer { model.stop() }
            await model.waitForStartupForTesting()
            try #require(started.withLock { $0 })
            #expect(model.hasPlaybackReferenceForTesting(.remote) == expectedRemoteRef)
            #expect(!model.hasPlaybackReferenceForTesting(.local))
        }
    }

    private func level(_ samples: [Float], rate: Double, _ from: Double, _ to: Double) -> Double {
        let start = Int(from * rate), stop = min(samples.count, Int(to * rate))
        let range = samples[start..<stop]
        return 10 * log10(range.reduce(0) { $0 + Double($1 * $1) } / Double(range.count) + 1e-12)
    }

    private func runEchoLoop(
        render: Double,
        capture: Double,
        block: Int,
        renderBlock: Int = 512,
        drift: Double = 0,
        end: Double,
        voiceSeed: Double,
        jitter: (capture: Double, render: Double, seed: UInt64)? = nil,
        drop: (at: Double, frames: Int, isRender: Bool)? = nil,
        spike: (startAt: Double, every: Int, seconds: Double)? = nil,
        renderSpike: (startAt: Double, every: Int, seconds: Double)? = nil
    ) async throws -> (captured: [Float], cleaned: [Float]) {
        let far = Voice(seed: voiceSeed, gain: 0.5)
        let reference = PlaybackReference(sampleRate: render, channelCount: 2)
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: capture, channels: 1))
        let canceller = try #require(EchoCanceller(format: format, reference: reference))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(block)))
        buffer.frameLength = AVAudioFrameCount(block)
        let origin = HostClock.ticks(1_000)
        let playRate = render * (1 + drift)

        var rng: UInt64 = 0x517cc1b727220a95 &+ (jitter?.seed ?? 0) &* 0x9e3779b97f4a7c15
        func jitterTicks(_ maxSeconds: Double) -> Int64 {
            guard maxSeconds > 0 else { return 0 }
            rng = rng &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            let unit = Double(rng >> 11) / Double(1 << 53) * 2 - 1
            return Int64(Double(HostClock.ticks(maxSeconds)) * unit)
        }
        func shifted(_ base: UInt64, by delta: Int64) -> UInt64 {
            delta >= 0 ? base &+ UInt64(delta) : base &- UInt64(-delta)
        }

        var played = 0
        var renderCallback = 0
        var playing = [Float](repeating: 0, count: renderBlock)
        var captured: [Float] = [], cleaned: [Float] = []
        var captureStart = 0
        var dropped = false
        var callback = 0
        while Double(captureStart) / capture < end {
            await Task.yield()
            let captureOffset = (dropped && drop?.isRender == false) ? Double(drop!.frames) / capture : 0
            let wall = Double(captureStart) / capture + captureOffset
            if let drop, !drop.isRender, !dropped, wall >= drop.at {
                dropped = true
                continue
            }
            while Double(played) / playRate < wall + Double(block) / capture + 0.03 {
                if let drop, drop.isRender, !dropped, Double(played) / playRate >= drop.at {
                    dropped = true
                    played += drop.frames
                    continue
                }
                let renderWall = Double(played) / playRate
                let renderExtra = (renderSpike.map {
                    renderWall >= $0.startAt && renderCallback % $0.every == 0 ? $0.seconds : 0
                }) ?? 0
                for index in 0..<renderBlock { playing[index] = far(Double(played + index) / playRate) }
                let host = shifted(origin + HostClock.ticks(renderWall + renderExtra),
                                   by: jitterTicks(jitter?.render ?? 0))
                playing.withUnsafeBufferPointer { samples in
                    reference.write(frames: renderBlock, hostTime: host) { _ in samples.baseAddress! }
                }
                played += renderBlock
                renderCallback += 1
            }
            for index in 0..<block {
                buffer.floatChannelData![0][index] = 0.1 * far(wall + Double(index) / capture - 0.000_4)
            }
            captured += UnsafeBufferPointer(start: buffer.floatChannelData![0], count: block)
            let extra = (spike.map { wall >= $0.startAt && callback % $0.every == 0 ? $0.seconds : 0 }) ?? 0
            let host = shifted(origin + HostClock.ticks(wall + extra), by: jitterTicks(jitter?.capture ?? 0))
            if let output = canceller.process(buffer, hostTime: host) {
                cleaned += UnsafeBufferPointer(start: output.floatChannelData![0], count: Int(output.frameLength))
            }
            captureStart += block
            callback += 1
        }
        #expect(!canceller.failed)
        return (captured, cleaned)
    }

    private func enqueue(_ samples: [Float], into path: MicrophonePath,
                         held: Bool = false, sampleRate: Double = 48_000,
                         channels: Int = 1, hostTime: UInt64 = 1) throws {
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: sampleRate,
                                                channels: AVAudioChannelCount(channels)))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)))
        buffer.frameLength = AVAudioFrameCount(samples.count)
        let data = try #require(buffer.floatChannelData)
        for channel in 0..<channels {
            samples.withUnsafeBufferPointer { data[channel].update(from: $0.baseAddress!, count: samples.count) }
        }
        path.enqueue(try #require(CapturedAudio(buffers: buffer.audioBufferList, sampleRate: sampleRate,
                                                hostTime: hostTime)),
                     holdsOriginal: held)
    }
}
