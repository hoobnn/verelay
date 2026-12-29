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
    @Test(arguments: [
        (render: 48_000.0, capture: 48_000.0, drift: 0.0),
        (render: 44_100.0, capture: 48_000.0, drift: 0.000_12),
        (render: 48_000.0, capture: 16_000.0, drift: -0.000_12),
    ])
    func removesPlaybackAndKeepsTheUser(render: Double, capture: Double, drift: Double) throws {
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
        #expect(captured.count - cleaned.count < Int(capture / 100))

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
        path.install(reference: nil) { buffer in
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
        path.install(reference: nil, onClipping: { reports.withLock { $0 += 1 } }) { _ in done.signal() }
        for index in 0..<50 {
            try enqueue([Float](repeating: 1, count: 480), into: path)
            try #require(done.wait(timeout: .now() + 5) == .success)
            if index == 5 { #expect(reports.withLock { $0 } == 0) }
        }
        #expect(reports.withLock { $0 } == 1)
        path.stop()
    }

    private func enqueue(_ samples: [Float], into path: MicrophonePath) throws {
        var samples = samples
        try samples.withUnsafeMutableBytes { bytes in
            var list = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(
                mNumberChannels: 1, mDataByteSize: UInt32(bytes.count), mData: bytes.baseAddress))
            try withUnsafePointer(to: &list) {
                path.enqueue(try #require(CapturedAudio(buffers: $0, sampleRate: 48_000, hostTime: 1)))
            }
        }
    }
}
