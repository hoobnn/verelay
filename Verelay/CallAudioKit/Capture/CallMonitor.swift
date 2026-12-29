import CoreAudio
import Foundation

/// The default source retained for existing installs. Users can replace it
/// with any process registered with Core Audio.
nonisolated let callAudioBundleID = "com.apple.avconferenced"

nonisolated struct CallAudioProcess: Sendable, Equatable {
    let objectID: AudioObjectID
    let pid: pid_t
    let bundleID: String?
    let isRunningInput: Bool
    let isRunningOutput: Bool

    var isActive: Bool { isRunningInput || isRunningOutput }
}

nonisolated enum CallState: Sendable, Equatable {
    case idle
    case active(CallAudioProcess)

    var process: CallAudioProcess? {
        if case .active(let p) = self { return p }
        return nil
    }
}

/// Watches the selected application and its helpers over a call's lifetime.
///
/// Core Audio posts a notification when the process list changes or a process
/// starts/stops IO, so this listens rather than polls. A slow poll remains as a
/// backstop because the IO-state notification is not guaranteed for every
/// transition.
nonisolated final class CallMonitor: @unchecked Sendable {
    let targetBundleID: String
    private let queue = DispatchQueue(label: "call-audio-bridge.monitor")
    private var listenerBlock: AudioObjectPropertyListenerBlock?
    private var watchedProcesses: [AudioObjectID] = []
    private var processListener: AudioObjectPropertyListenerBlock?
    private var pollTimer: DispatchSourceTimer?
    private var state: CallState = .idle
    private var running = false
    private var retryRequested = false

    /// Called on an internal queue whenever the call state changes.
    private var onChange: (@Sendable (CallState) -> Void)?

    init(targetBundleID: String = callAudioBundleID) {
        self.targetBundleID = targetBundleID
    }

    func start(onChange: (@Sendable (CallState) -> Void)? = nil) {
        queue.async { [weak self] in
            guard let self, !running else { return }
            self.onChange = onChange
            running = true
            installProcessListListener()
            installPollBackstop()
            reevaluate()
        }
    }

    /// A tap can fail independently of process state. Retry on the next
    /// notification or poll even if every helper is still running.
    func requestRetry() {
        queue.async { [weak self] in
            guard let self, running else { return }
            retryRequested = true
        }
    }

    func stop() {
        // The owner releases the session as soon as stop returns. Keep the
        // monitor alive until its final listener has been unregistered.
        queue.async { [self] in
            guard running else { return }
            running = false
            retryRequested = false
            state = .idle
            onChange = nil
            pollTimer?.cancel()
            pollTimer = nil
            removeIOListener()
            if let block = processListener {
                var addr = AudioObject.address(kAudioHardwarePropertyProcessObjectList)
                AudioObjectRemovePropertyListenerBlock(
                    AudioObjectID(kAudioObjectSystemObject), &addr, queue, block
                )
                processListener = nil
            }
        }
    }

    var currentState: CallState {
        queue.sync { state }
    }

    // MARK: - listeners

    private func installProcessListListener() {
        var addr = AudioObject.address(kAudioHardwarePropertyProcessObjectList)
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.reevaluate()
        }
        let status = AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject), &addr, queue, block
        )
        if status == noErr { processListener = block }
    }

    /// The IO-state notification is per-process, so it is attached to every
    /// object rendering for the app and re-attached whenever that set changes.
    private func installIOListeners(for objectIDs: [AudioObjectID]) {
        removeIOListener()
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.reevaluate()
        }
        for objectID in objectIDs {
            var runningAddr = AudioObject.address(kAudioProcessPropertyIsRunning)
            var outputAddr = AudioObject.address(kAudioProcessPropertyIsRunningOutput)
            AudioObjectAddPropertyListenerBlock(objectID, &runningAddr, queue, block)
            AudioObjectAddPropertyListenerBlock(objectID, &outputAddr, queue, block)
        }
        listenerBlock = block
        watchedProcesses = objectIDs
    }

    private func removeIOListener() {
        guard let block = listenerBlock else { return }
        for objectID in watchedProcesses {
            var runningAddr = AudioObject.address(kAudioProcessPropertyIsRunning)
            var outputAddr = AudioObject.address(kAudioProcessPropertyIsRunningOutput)
            AudioObjectRemovePropertyListenerBlock(objectID, &runningAddr, queue, block)
            AudioObjectRemovePropertyListenerBlock(objectID, &outputAddr, queue, block)
        }
        listenerBlock = nil
        watchedProcesses = []
    }

    /// Notifications can be missed; a 2s poll bounds how long that costs us.
    private func installPollBackstop() {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(
            deadline: .now() + 2,
            repeating: 2,
            leeway: .milliseconds(200)
        )
        timer.setEventHandler { [weak self] in self?.reevaluate() }
        timer.resume()
        pollTimer = timer
    }

    // MARK: - state

    private func reevaluate() {
        guard running else { return }
        let retry = retryRequested
        retryRequested = false
        let processes = Self.processes(bundleID: targetBundleID)
        let owned = processes.map(\.objectID)
        let membershipChanged = owned != watchedProcesses
        if membershipChanged { installIOListeners(for: owned) }
        let found = Self.preferredProcess(in: processes)

        let newState: CallState
        if let found, found.isActive {
            newState = .active(found)
        } else {
            newState = .idle
        }

        guard newState != state else {
            // Same state, new helper set: the session may need a wider tap.
            if membershipChanged || retry { onChange?(newState) }
            return
        }
        state = newState
        switch newState {
        case .active(let process):
            BridgeLog.call.notice(
                "call active: pid=\(process.pid) input=\(process.isRunningInput) output=\(process.isRunningOutput)"
            )
        case .idle:
            BridgeLog.call.notice(
                "call idle (daemon \(found == nil ? "absent" : "present"))"
            )
        }
        onChange?(newState)
    }

    /// Resolved by bundle id, never by a cached pid: the daemon is restarted by
    /// launchd and its pid changes.
    ///
    /// Prefer an actively-rendering object when an app has several audio
    /// process objects — helpers included — but retain an idle one so
    /// listeners are attached before playback starts.
    static func findAudioProcess(bundleID: String) -> CallAudioProcess? {
        preferredProcess(in: processes(bundleID: bundleID))
    }

    private static func preferredProcess(in processes: [CallAudioProcess]) -> CallAudioProcess? {
        processes.first(where: \.isRunningOutput)
            ?? processes.first(where: \.isRunningInput)
            ?? processes.first
    }

    private static func processes(bundleID: String) -> [CallAudioProcess] {
        AudioProcessObject.owned(by: bundleID).map { object in
            CallAudioProcess(
                objectID: object.objectID,
                pid: object.pid,
                bundleID: object.bundleID,
                isRunningInput: object.isRunningInput,
                isRunningOutput: object.isRunningOutput
            )
        }
    }
}
