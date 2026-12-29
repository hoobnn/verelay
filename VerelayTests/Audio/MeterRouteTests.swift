import CoreAudio
import Foundation
import Synchronization
import Testing
@testable import Verelay

@MainActor
struct MeterRouteTests {
    /// The watcher, permission prompt, microphone, and process tap are all
    /// local substitutes. Keep old callbacks to exercise late delivery.
    private nonisolated final class Hardware: Sendable {
        typealias Backend = DiagnosticsModel.MeterBackend
        struct State: Sendable {
            var permission: AudioCapturePermission.State = .granted
            var prompts: [@Sendable (Bool) -> Void] = []
            var selections: [String] = []
            var watchers: [@Sendable (AudioInputDevice?) -> Void] = []
            var removed = 0
            var inputs: [AudioDeviceID] = []
            var closed: [AudioDeviceID] = []
            var taps: [String] = []
            var closedTaps: [String] = []
            var tapPeaks: [Backend.Record] = []
            var micPeaks: [Backend.Record] = []
        }

        private let storage = Mutex(State())
        var state: State { storage.withLock { $0 } }

        func send(_ device: AudioInputDevice?, observer: Int? = nil) {
            let watchers = state.watchers
            watchers[observer ?? watchers.count - 1](device)
        }

        func grant(_ index: Int) {
            storage.withLock { $0.permission = .granted }
            state.prompts[index](true)
        }

        func requirePermission() {
            storage.withLock { $0.permission = .undetermined }
        }

        var backend: Backend {
            Backend(
                watchInput: { [self] uid, report in
                    storage.withLock {
                        $0.selections.append(uid)
                        $0.watchers.append(report)
                    }
                    return { [self] in storage.withLock { $0.removed += 1 } }
                },
                permission: { [self] in state.permission },
                request: { [self] callback in storage.withLock { $0.prompts.append(callback) } },
                openInput: { [self] input, report in
                    #expect(!Thread.isMainThread)
                    storage.withLock {
                        $0.inputs.append(input.id)
                        $0.micPeaks.append(report)
                    }
                    return { [self] in storage.withLock { $0.closed.append(input.id) } }
                },
                openTap: { [self] source, report in
                    #expect(!Thread.isMainThread)
                    storage.withLock {
                        $0.taps.append(source)
                        $0.tapPeaks.append(report)
                    }
                    return { [self] in storage.withLock { $0.closedTaps.append(source) } }
                }
            )
        }
    }

    private func input(_ id: AudioDeviceID, uid: String?) -> AudioInputDevice {
        AudioInputDevice(id: id, name: "Test input", uid: uid, hasOutputStreams: false)
    }

    private func eventually(_ predicate: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(3)
        while !predicate(), ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        return predicate()
    }

    @Test func unplugKeepsTheTapButNeverFallsBackToAnUnselectedMicrophone() async throws {
        let hardware = Hardware()
        let model = DiagnosticsModel(meterBackend: hardware.backend)
        model.startMetering(sourceBundleID: "call", inputDeviceUID: "usb")
        defer { model.stopMetering() }
        hardware.send(nil)
        try #require(await eventually { model.missingMeterInput && hardware.state.taps == ["call"] })
        hardware.state.tapPeaks[0](0.7)
        try #require(await eventually { model.downlinkPeak > 0 })
        #expect(hardware.state.inputs.isEmpty)
        hardware.send(input(1, uid: "default"))
        hardware.send(input(2, uid: "usb"))
        try #require(await eventually { !model.missingMeterInput && hardware.state.inputs == [2] })
        hardware.state.micPeaks[0](0.8)
        try #require(await eventually { model.uplinkPeak > 0 })
        hardware.send(nil)
        try #require(await eventually { model.missingMeterInput && hardware.state.closed == [2] })
        // USB returns under a new ID. The previous ID now denotes another mic.
        hardware.send(input(2, uid: "other"))
        hardware.send(input(9, uid: "usb"))
        try #require(await eventually { hardware.state.inputs == [2, 9] })
        hardware.state.micPeaks[0](0.9)
        hardware.state.tapPeaks[0](1)
        // Sample this frame synchronously: the next timer tick applies
        // decay even when the test task has not been scheduled yet.
        model.drainMeter()
        #expect(model.downlinkPeak == 1)
        #expect(model.uplinkPeak == 0)
        #expect(hardware.state.taps == ["call"])
        #expect(hardware.state.closedTaps.isEmpty)
        #expect(hardware.state.prompts.isEmpty)
    }

    @Test func defaultChangesAndSessionHandoffsResolveTheLatestSelection() async throws {
        let hardware = Hardware()
        let model = DiagnosticsModel(meterBackend: hardware.backend)
        model.startMetering(sourceBundleID: "call")
        defer { model.stopMetering() }
        hardware.send(input(1, uid: "builtin"))
        try #require(await eventually { hardware.state.inputs == [1] })
        hardware.send(input(4, uid: "headset"))
        try #require(await eventually { hardware.state.inputs == [1, 4] })
        model.updateMetering(sourceBundleID: "call", inputDeviceUID: "usb", sessionOwnsInput: true)
        hardware.send(input(5, uid: "usb"))
        try #require(await eventually { hardware.state.closed == [1, 4] })
        model.updateMetering(sourceBundleID: "call", inputDeviceUID: "usb", sessionOwnsInput: false)
        hardware.send(input(1, uid: "builtin"), observer: 0)
        hardware.send(input(5, uid: "usb"), observer: 1)
        hardware.send(nil)
        try #require(await eventually { model.missingMeterInput })
        #expect(hardware.state.inputs == [1, 4])
        hardware.send(input(8, uid: "usb"))
        try #require(await eventually { hardware.state.inputs == [1, 4, 8] })
        model.updateMetering(sourceBundleID: "other", inputDeviceUID: "usb", sessionOwnsInput: false)
        try #require(await eventually { hardware.state.taps == ["call", "other"] })
        model.stopMetering()
        hardware.send(input(9, uid: "usb"))
        try #require(await eventually { hardware.state.closed == [1, 4, 8] && hardware.state.closedTaps.count == 2 })
        #expect(hardware.state.selections == ["", "usb", "usb"])
        #expect(hardware.state.removed == 3)
        #expect(hardware.state.inputs == [1, 4, 8])
        #expect(!model.missingMeterInput)
    }

    @Test func delayedPermissionRechecksTheUIDAndCannotReopenAfterStop() async throws {
        let hardware = Hardware()
        hardware.requirePermission()
        let model = DiagnosticsModel(meterBackend: hardware.backend)
        model.startMetering(inputDeviceUID: "usb")
        defer { model.stopMetering() }
        hardware.send(nil)
        try #require(await eventually { model.missingMeterInput })
        #expect(hardware.state.prompts.isEmpty)
        hardware.send(input(2, uid: "usb"))
        try #require(await eventually { hardware.state.prompts.count == 1 })
        hardware.send(nil)
        hardware.grant(0)
        try #require(await eventually { hardware.state.selections == ["usb", "usb"] })
        hardware.send(input(2, uid: "builtin"))
        try #require(await eventually { model.missingMeterInput })
        #expect(hardware.state.inputs.isEmpty)
        hardware.send(input(3, uid: "usb"))
        try #require(await eventually { hardware.state.inputs == [3] })
        hardware.requirePermission()
        model.updateMetering(sourceBundleID: "call", inputDeviceUID: "headset", sessionOwnsInput: false)
        hardware.send(input(8, uid: "headset"))
        try #require(await eventually { hardware.state.prompts.count == 2 })
        model.stopMetering()
        hardware.grant(1)
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            DispatchQueue.main.async { done.resume() }
        }
        #expect(hardware.state.selections == ["usb", "usb", "headset"])
        #expect(hardware.state.inputs == [3])
        #expect(!model.isMetering)
    }

    @Test func pickerDefaultsTrackTheCurrentDeviceListWithoutCollidingWithMissingUIDs() {
        let microphone = input(1, uid: "built-in")
        let usb = input(2, uid: "usb")
        let unknown = input(3, uid: nil)
        let speaker = AudioOutputDevice(id: 4, name: "Speaker", uid: "speaker", hasInputStreams: false)
        let first = AudioRoutingDevices(inputs: [microphone, usb, unknown], outputs: [speaker],
                                        defaultInputID: 2, defaultOutputID: 4)
        #expect(first.inputs == [microphone, usb])
        #expect(first.defaultInput == usb)
        #expect(first.defaultOutput == speaker)
        let unplugged = AudioRoutingDevices(inputs: [microphone], defaultInputID: 1, defaultOutputID: 4)
        #expect(unplugged.defaultInput == microphone)
        #expect(unplugged.defaultOutput == nil)
        #expect(first != unplugged)
    }
}
