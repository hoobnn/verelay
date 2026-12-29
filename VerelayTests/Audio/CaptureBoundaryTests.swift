import AVFoundation
import CoreAudio
import Foundation
import Synchronization
import Testing
@testable import Verelay

struct CaptureBoundaryTests {
    @Test func routingTracksMembershipWhenEndpointAndChannelCountStayFixed() {
        let mic = AudioDeviceMember(uid: "mic", name: "USB Mic")
        let speaker = AudioDeviceMember(uid: "speaker", name: "Speaker")
        let loop = AudioDeviceMember(uid: "loop", name: "BlackHole 2ch")
        func route(_ inputs: [AudioDeviceMember], _ outputs: [AudioDeviceMember],
                   streams: [UInt32] = [2]) -> AudioRouteSnapshot.Resolution {
            let input = AudioInputDevice(id: 1, name: "In", uid: "in", hasOutputStreams: false, members: inputs)
            let output = AudioOutputDevice(id: 2, name: "Out", uid: "out", hasInputStreams: false, members: outputs)
            return AudioRouteSnapshot.Resolution(input: input, remote: nil, local: output, snapshot: .init(
                input: .init(id: 1, sampleRate: 48_000, alive: 1, channels: 2, streamChannels: streams),
                remote: nil, local: .init(id: 2, sampleRate: 48_000, alive: 1, channels: 2)
            )).validated()
        }
        let normal = route([mic], [loop])
        let feedback = route([loop], [loop])
        #expect(!AudioRoutePolicy.feedsOwnOutput(input: normal.input, outputs: [normal.local]))
        #expect(AudioRoutePolicy.feedsOwnOutput(input: feedback.input, outputs: [feedback.local]))
        #expect(normal.snapshot != feedback.snapshot)
        #expect(route([loop], [speaker]).snapshot != feedback.snapshot)
        #expect(route([mic], [loop], streams: [1, 1]).snapshot != normal.snapshot)
        let renamed = AudioDeviceMember(uid: "loop", name: "USB Audio")
        #expect(route([renamed], [loop]).snapshot != feedback.snapshot)
        #expect(route([mic, loop], [speaker, loop]).snapshot == route([loop, mic], [loop, speaker]).snapshot)
    }

    /// Exercise callback wraparound, including a short last slot, in both
    /// Core Audio input and AVAudioPCMBuffer layouts. Two identical 0.8 inputs
    /// must stay at 0.8 from their very first frame after silence.
    @Test(arguments: [false, true])
    func largeCallbacksStayContiguousAndNormalized(interleaved: Bool) throws {
        let layout = try #require(AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_DiscreteInOrder | 64))
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000,
                                   interleaved: interleaved, channelLayout: layout)
        let frames = 2_112
        let input = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)))
        input.frameLength = AVAudioFrameCount(frames)
        let channels = try #require(input.floatChannelData)
        for channel in 0..<(interleaved ? 1 : 64) {
            channels[channel].initialize(repeating: 0, count: interleaved ? frames * 64 : frames)
        }
        let received = Mutex<[[Float]]>([])
        let done = DispatchSemaphore(value: 0)
        let queue = RealtimeAudioQueue(label: "test.capture.large", handler: { block in
            received.withLock {
                $0.append(Array(UnsafeBufferPointer(start: block.floatChannelData![0], count: Int(block.frameLength))))
            }
            done.signal()
        }, onDrop: { _ in
            Issue.record("A complete input callback should fit")
            done.signal()
        })
        let expected = (0..<frames).map { Float(0.8) - Float($0) / 4_000 }
        for index in 0..<7 {
            if index == 1 {
                for channel in [0, 63] {
                    for frame in 0..<frames {
                        if interleaved { channels[0][frame * 64 + channel] = expected[frame] }
                        else { channels[channel][frame] = expected[frame] }
                    }
                }
            }
            if index.isMultiple(of: 2) {
                queue.enqueue(try #require(CapturedAudio(buffers: input.audioBufferList, sampleRate: 48_000)))
            } else {
                queue.enqueue(input)
            }
            try #require(done.wait(timeout: .now() + 3) == .success)
            let actual = try #require(received.withLock { $0.last })
            #expect(actual.count == frames)
            if index == 0 { #expect(actual.allSatisfy { $0 == 0 }) }
            else { #expect(actual.elementsEqual(expected)) }
        }
        #expect(received.withLock { $0.count } == 7)
    }

    @Test func fullQueueDropsAnEntireCallbackWithoutConsumingItsPartialReservation() throws {
        let layout = try #require(AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_DiscreteInOrder | 64))
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000,
                                   interleaved: true, channelLayout: layout)
        let input = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 2_112))
        let channels = try #require(input.floatChannelData)
        channels[0].initialize(repeating: 0, count: 2_112 * 64)
        let gate = DispatchSemaphore(value: 0)
        let got = DispatchSemaphore(value: 0)
        let received = Mutex<[AVAudioFrameCount]>([]), dropped = Mutex(0)
        let queue = RealtimeAudioQueue(label: "test.capture.capacity", maximumAge: 5) { block in
            received.withLock { $0.append(block.frameLength) }
            got.signal()
        } onDrop: { count in
            dropped.withLock { $0 += count }
            got.signal()
        }
        queue.perform { _ = gate.wait(timeout: .now() + 5) }
        // One single-slot callback and four three-slot ones leave room
        // for precisely two slots. Only the fifth large one should drop.
        for length: AVAudioFrameCount in [64, 2_112, 2_112, 2_112, 2_112, 2_112, 2_048] {
            input.frameLength = length
            queue.enqueue(input)
        }
        gate.signal()
        for _ in 0..<7 { try #require(got.wait(timeout: .now() + 3) == .success) }
        #expect(received.withLock { $0 } == [64, 2_112, 2_112, 2_112, 2_112, 2_048])
        #expect(dropped.withLock { $0 } == 1)
    }

    @Test func pendingDrainDoesNotSendNextGenerationToPreviousConsumer() throws {
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
        let input = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 200))
        let channels = try #require(input.floatChannelData)
        channels[0].initialize(repeating: 0, count: 200)
        let gate = DispatchSemaphore(value: 0), got = DispatchSemaphore(value: 0)
        let installed = Mutex(false), dropped = Mutex(0)
        let queue = RealtimeAudioQueue(label: "test.capture.install", maximumAge: 5) { block in
            #expect(installed.withLock { $0 })
            #expect(block.frameLength == 200)
            got.signal()
        } onDrop: { count in dropped.withLock { $0 += count } }
        queue.perform { _ = gate.wait(timeout: .now() + 5) }
        input.frameLength = 100
        queue.enqueue(input)
        queue.invalidate { installed.withLock { $0 = true } }
        input.frameLength = 200
        queue.enqueue(input)
        gate.signal()
        try #require(got.wait(timeout: .now() + 3) == .success)
        #expect(dropped.withLock { $0 } == 1)
    }

    @Test func explicitDrainCompletesEveryAcceptedCallbackBeforeReturning() async throws {
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
        let input = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 240))
        input.floatChannelData![0].initialize(repeating: 0, count: 240)
        let received = Mutex<[AVAudioFrameCount]>([])
        let queue = RealtimeAudioQueue(label: "test.capture.flush") { block in
            received.withLock { $0.append(block.frameLength) }
        } onDrop: { _ in Issue.record("The queue lost accepted input") }
        for length: AVAudioFrameCount in 1...24 {
            input.frameLength = length
            queue.enqueue(input)
            await queue.drainAccepted()
            #expect(received.withLock { $0.last } == length)
        }
        await queue.drainAccepted()
        #expect(received.withLock { $0.count } == 24)
    }

    @Test @MainActor func refreshRetriesEvenIfEarlierOpenFailsAfterTheClick() async throws {
        let attempts = Mutex(0)
        let release = DispatchSemaphore(value: 0)
        let monitor = AudioSourceMonitor(backend: .init(
            listApplications: {
                [.init(bundleID: "test.app", name: "App", isProducingAudio: true,
                       hasActiveInput: false, processBundleIDs: ["test.app"])]
            },
            openTap: { _, _ in
                if attempts.withLock({ $0 += 1; return $0 }) == 1 {
                    _ = release.wait(timeout: .now() + 5)
                    throw CallAudioError("First attempt failed")
                }
                return {}
            },
            installListeners: { _ in return {} }
        ))
        monitor.start()
        defer { release.signal(); monitor.stop() }
        try #require(await waitUntil { attempts.withLock { $0 } == 1 })
        monitor.refresh()
        release.signal()
        #expect(await waitUntil { attempts.withLock { $0 } == 2 })
    }
}
