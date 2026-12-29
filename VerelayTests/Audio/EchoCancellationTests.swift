import AVFoundation
import CoreAudio
import Foundation
import Synchronization
import Testing
@testable import Verelay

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
    /// Synthesize one six-second signal at a time. Running every rate and
    /// drift combination together can starve the live loopback tests of CPU.
    @Test(.serialized, arguments: [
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

    private func enqueue(_ samples: [Float], into path: MicrophonePath,
                         held: Bool = false, sampleRate: Double = 48_000) throws {
        var samples = samples
        try samples.withUnsafeMutableBytes { bytes in
            var list = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(
                mNumberChannels: 1, mDataByteSize: UInt32(bytes.count), mData: bytes.baseAddress))
            try withUnsafePointer(to: &list) {
                path.enqueue(try #require(CapturedAudio(buffers: $0, sampleRate: sampleRate, hostTime: 1)),
                             holdsOriginal: held)
            }
        }
    }
}
