import CoreAudio
import Foundation

/// Only selected endpoints participate, so creating our private process-tap
/// aggregate does not trigger a recovery loop. Read on a utility worker.
///
/// IO buffer size is deliberately not part of it: other apps (a DAW, a
/// conferencing client) resize a shared device's buffer routinely, the
/// engines absorb that on their own, and treating it as a route change tore
/// down the whole session — translation sockets included.
nonisolated struct AudioRouteSnapshot: Equatable, Sendable {
    struct Endpoint: Equatable, Sendable {
        let id: AudioDeviceID
        let sampleRate: Double
        let alive: UInt32
        let channels: UInt32
        var streamChannels: [UInt32] = []
        var uid: String?
        var memberUIDs: Set<String> = []
        var loopbackUIDs: Set<String> = []

        var isLive: Bool { alive != 0 && channels > 0 }

        /// The aggregate can keep the same id and channel count while the
        /// active devices, including a loopback in the output path, change.
        func live(uid: String?, members: [AudioDeviceMember]?, loopbacks: Set<String> = []) -> Self? {
            guard isLive else { return nil }
            var endpoint = self
            endpoint.uid = uid
            endpoint.memberUIDs = Set(members?.map(\.uid) ?? [])
            endpoint.loopbackUIDs = loopbacks
            return endpoint
        }
    }

    struct Resolution: Sendable {
        var input: AudioInputDevice?
        var remote: AudioOutputDevice?
        var local: AudioOutputDevice?
        var snapshot: AudioRouteSnapshot

        /// Drops endpoints whose snapshot already reports offline or zero
        /// channels, so callers and watcher baselines agree on liveness and
        /// the watcher never attaches HAL listeners to a dead device ID.
        func validated() -> Self {
            let liveInput = snapshot.input?.live(
                uid: input?.uid, members: input?.members, loopbacks: input?.loopbackUIDs ?? []
            )
            let liveRemote = snapshot.remote?.live(uid: remote?.uid, members: remote?.members)
            let liveLocal = snapshot.local?.live(uid: local?.uid, members: local?.members)
            return Self(
                input: liveInput != nil ? input : nil,
                remote: liveRemote != nil ? remote : nil,
                local: liveLocal != nil ? local : nil,
                snapshot: AudioRouteSnapshot(input: liveInput, remote: liveRemote, local: liveLocal)
            )
        }
    }

    let input: Endpoint?
    let remote: Endpoint?
    let local: Endpoint?

    static func resolve(
        inputUID: String?,
        remoteUID: String?,
        localUID: String?
    ) -> Resolution {
        let input = inputUID.flatMap { uid in
            uid.isEmpty ? AudioInputDevice.systemDefault : AudioInputDevice.named(uid: uid)
        }
        let remote = remoteUID.flatMap { uid in
            uid.isEmpty ? AudioOutputDevice.systemDefault : AudioOutputDevice.named(uid: uid)
        }
        let local = localUID.flatMap { AudioOutputDevice.named(uid: $0) }
        let snapshot = from(input: input, remote: remote, local: local)
        return Resolution(input: input, remote: remote, local: local, snapshot: snapshot)
    }

    static func from(
        input: AudioInputDevice?,
        remote: AudioOutputDevice?,
        local: AudioOutputDevice?
    ) -> Self {
        Self(input: endpoint(input?.id, input: true),
             remote: endpoint(remote?.id, input: false),
             local: endpoint(local?.id, input: false))
    }

    static func endpoint(_ id: AudioDeviceID?, input: Bool) -> Endpoint? {
        guard let id else { return nil }
        let scope = input ? kAudioObjectPropertyScopeInput : kAudioObjectPropertyScopeOutput
        // Every stream, not the first: a member joining or leaving an
        // aggregate changes the stream list and leaves stream one as it was.
        let streams = AudioObject.streamChannels(id, scope: scope)
        return Endpoint(id: id,
            sampleRate: AudioObject.value(id, kAudioDevicePropertyNominalSampleRate, default: 0.0),
            alive: AudioObject.value(id, kAudioDevicePropertyDeviceIsAlive, default: UInt32(0)),
            channels: streams.reduce(0, +), streamChannels: streams)
    }
}

/// Watches the selected endpoints through Core Audio property listeners and
/// reports a changed snapshot once, after a short debounce: unplugging a
/// headset fires several notifications (device list, default device, alive)
/// that describe one event. A slow poll backstops listeners that never fire,
/// for example on a device that was absent when they were attached.
nonisolated final class AudioRouteWatcher: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.ikuyu.verelay.route-watch", qos: .utility)
    private var resolve: (@Sendable () -> AudioRouteSnapshot.Resolution)?
    private var onChange: (@Sendable (AudioRouteSnapshot.Resolution) -> Void)?
    private var previous: AudioRouteSnapshot?
    private var block: AudioObjectPropertyListenerBlock?
    private var watchedDevices: [AudioDeviceID] = []
    private var pending: DispatchWorkItem?
    private var backstop: DispatchSourceTimer?
    private var running = false
    private var stopped = false

    private static let systemSelectors = [
        kAudioHardwarePropertyDevices,
        kAudioHardwarePropertyDefaultInputDevice,
        kAudioHardwarePropertyDefaultOutputDevice,
    ]
    private static let deviceSelectors = [
        kAudioDevicePropertyDeviceIsAlive,
        kAudioDevicePropertyNominalSampleRate,
        kAudioDevicePropertyStreamConfiguration,
        kAudioAggregateDevicePropertyActiveSubDeviceList,
    ]

    deinit { detach() }

    /// Starts HAL listeners if not yet running and resolves the live endpoints
    /// on the watcher's serial queue, establishing the exact snapshot that
    /// future route changes compare against. Calling this again during an
    /// internal rebuild re-syncs the baseline without reinstalling listeners.
    func sync(
        _ resolve: @escaping @Sendable () -> AudioRouteSnapshot.Resolution,
        onChange: @escaping @Sendable () -> Void
    ) async -> AudioRouteSnapshot.Resolution? {
        await withCheckedContinuation { continuation in
            queue.async { [self] in
                let resolved = configure(resolve) { _ in onChange() }
                continuation.resume(returning: resolved)
            }
        }
    }

    /// Delivers the initial resolution and every subsequent change in order
    /// on the watcher queue. A meter can follow the actual resolved device
    /// without performing a second HAL lookup on the main actor.
    func observe(
        _ resolve: @escaping @Sendable () -> AudioRouteSnapshot.Resolution,
        onChange: @escaping @Sendable (AudioRouteSnapshot.Resolution) -> Void = { _ in }
    ) {
        queue.async { [self] in
            if let initial = configure(resolve, onChange: onChange) { onChange(initial) }
        }
    }

    private func configure(
        _ resolve: @escaping @Sendable () -> AudioRouteSnapshot.Resolution,
        onChange: @escaping @Sendable (AudioRouteSnapshot.Resolution) -> Void
    ) -> AudioRouteSnapshot.Resolution? {
        guard !stopped else { return nil }
        if !running {
            running = true
            let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in self?.schedule() }
            self.block = block
            for selector in Self.systemSelectors {
                var address = AudioObject.address(selector)
                AudioObjectAddPropertyListenerBlock(
                    AudioObjectID(kAudioObjectSystemObject), &address, queue, block)
            }
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now() + 5, repeating: 5, leeway: .seconds(1))
            timer.setEventHandler { [weak self] in self?.evaluate() }
            timer.resume()
            backstop = timer
        }
        pending?.cancel()
        pending = nil
        // A rebuild can change the endpoints. Refresh the reader
        // and the session that owns its callbacks together.
        self.resolve = resolve
        self.onChange = onChange
        let resolved = resolve().validated()
        previous = resolved.snapshot
        watch(resolved.snapshot)
        return resolved
    }

    // HAL can block. The owner invalidates callbacks before yielding the
    // main actor, so teardown need not wait for a pending device read.
    func stop() { queue.async { [self] in detach() } }

    #if DEBUG
    func evaluateForTesting() { queue.async { [self] in evaluate() } }
    #endif

    private func schedule() {
        pending?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.evaluate() }
        pending = work
        queue.asyncAfter(deadline: .now() + .milliseconds(300), execute: work)
    }

    private func evaluate() {
        guard running, let resolve else { return }
        let resolved = resolve().validated()
        let snapshot = resolved.snapshot
        watch(snapshot)
        guard snapshot != previous else { return }
        previous = snapshot
        onChange?(resolved)
    }

    private func watch(_ snapshot: AudioRouteSnapshot) {
        let devices = Array(Set([snapshot.input?.id, snapshot.remote?.id, snapshot.local?.id]
            .compactMap { $0 })).sorted()
        guard devices != watchedDevices, let block else { return }
        unwatchDevices()
        for device in devices {
            for selector in Self.deviceSelectors {
                var address = AudioObject.address(selector, scope: kAudioObjectPropertyScopeWildcard)
                AudioObjectAddPropertyListenerBlock(device, &address, queue, block)
            }
        }
        watchedDevices = devices
    }

    private func unwatchDevices() {
        guard let block else { return }
        for device in watchedDevices {
            for selector in Self.deviceSelectors {
                var address = AudioObject.address(selector, scope: kAudioObjectPropertyScopeWildcard)
                AudioObjectRemovePropertyListenerBlock(device, &address, queue, block)
            }
        }
        watchedDevices = []
    }

    private func detach() {
        stopped = true
        guard running else { return }
        running = false
        pending?.cancel()
        pending = nil
        backstop?.cancel()
        backstop = nil
        unwatchDevices()
        if let block {
            for selector in Self.systemSelectors {
                var address = AudioObject.address(selector)
                AudioObjectRemovePropertyListenerBlock(
                    AudioObjectID(kAudioObjectSystemObject), &address, queue, block)
            }
        }
        block = nil
        previous = nil
        resolve = nil
        onChange = nil
    }
}

nonisolated enum AudioRoutePolicy {
    static func missingExplicitInput(uid: String, resolved: AudioInputDevice?) -> Bool {
        !uid.isEmpty && resolved == nil
    }
    /// Whether the input would read back what the app plays: a loopback
    /// (itself, or a member of an aggregate) that is also one of the outputs
    /// (itself, or a member of a multi-output device).
    static func feedsOwnOutput(input: AudioInputDevice?, outputs: [AudioOutputDevice?]) -> Bool {
        guard let input else { return false }
        let played = outputs.compactMap { $0 }.reduce(into: Set<String>()) { $0.formUnion($1.routeUIDs) }
        return !input.loopbackUIDs.isDisjoint(with: played)
    }
}
