import CoreAudio
import Foundation
import Synchronization

nonisolated enum AudioSourceActivity: Equatable, Sendable {
    /// No active Core Audio output stream.
    case idle
    /// Output stream is running, without a settled PCM probe.
    case streamActive
    /// Probed via process tap and confirmed digitally silent.
    case silentStream
    /// Probed via process tap and carrying real audio (`peak` in 0...1 linear).
    case audible(peak: Float)
}

nonisolated struct AudioSourceEntry: Equatable, Sendable {
    let application: AudioSourceApplication
    let activity: AudioSourceActivity
}

/// Evaluates raw HAL snapshots plus per-app PCM peaks into stable display
/// activity and priority ordering.
nonisolated struct AudioSourceActivityTracker: Sendable {
    /// −50 dBFS separates real audio from digital silence and −70 dBFS floor noise.
    static let audibleThreshold: Float = 0.00316
    /// Avoids flashing `.silentStream` before the first tap buffers arrive.
    static let silenceGrace: Duration = .milliseconds(250)
    /// Reverts to `.streamActive` if a probe stops delivering PCM callbacks.
    static let sampleStaleDuration: Duration = .milliseconds(500)
    /// Bridges natural pauses between words while someone is speaking.
    static let holdDuration: Duration = .milliseconds(1500)
    static let maxProbedApps = 6

    private var lastAudible: [String: ContinuousClock.Instant] = [:]
    private var lastSampled: [String: ContinuousClock.Instant] = [:]
    private var smoothedPeaks: [String: Float] = [:]
    /// macOS returns `noErr` with all-zero tap buffers when System Audio
    /// Recording permission is denied. Requiring at least one non-zero sample
    /// before demoting streams to `.silentStream` avoids dropping every badge
    /// for users who have not granted capture permission yet.
    private var hasObservedAudio = false

    static func probeCandidates(
        from apps: [AudioSourceApplication],
        limit: Int = maxProbedApps
    ) -> [AudioSourceApplication] {
        guard limit > 0 else { return [] }
        return Array(
            apps.filter(\.isProducingAudio)
                .sorted { lhs, rhs in
                    if lhs.hasActiveInput != rhs.hasActiveInput {
                        return lhs.hasActiveInput && !rhs.hasActiveInput
                    }
                    return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
                }
                .prefix(limit)
        )
    }

    mutating func evaluate(
        apps: [AudioSourceApplication],
        probedSince: [String: ContinuousClock.Instant],
        peaks: [String: Float?],
        now: ContinuousClock.Instant
    ) -> [AudioSourceEntry] {
        let liveIDs = Set(apps.map(\.bundleID))
        lastAudible = lastAudible.filter { liveIDs.contains($0.key) }
        lastSampled = lastSampled.filter { liveIDs.contains($0.key) }
        smoothedPeaks = smoothedPeaks.filter { liveIDs.contains($0.key) }

        // Check for any non-zero PCM first so all apps in the same tick see
        // an updated `hasObservedAudio` regardless of input array order.
        for app in apps where app.isProducingAudio && probedSince[app.bundleID] != nil {
            if let sampled = peaks[app.bundleID] ?? nil, sampled > 0 {
                hasObservedAudio = true
            }
        }

        let entries = apps.map { app -> AudioSourceEntry in
            let id = app.bundleID
            guard app.isProducingAudio else {
                lastAudible.removeValue(forKey: id)
                lastSampled.removeValue(forKey: id)
                smoothedPeaks.removeValue(forKey: id)
                return AudioSourceEntry(application: app, activity: .idle)
            }
            guard let startedAt = probedSince[id] else {
                lastSampled.removeValue(forKey: id)
                smoothedPeaks.removeValue(forKey: id)
                return AudioSourceEntry(application: app, activity: .streamActive)
            }

            let sampled = peaks[id] ?? nil
            if let rawPeak = sampled {
                lastSampled[id] = now
                let clamped = max(0, rawPeak)
                smoothedPeaks[id] = Self.decayed(smoothedPeaks[id] ?? 0, toward: clamped)
                if clamped > Self.audibleThreshold {
                    lastAudible[id] = now
                }
            } else {
                smoothedPeaks[id] = Self.decayed(smoothedPeaks[id] ?? 0, toward: 0)
            }

            if let last = lastAudible[id], now - last <= Self.holdDuration {
                return AudioSourceEntry(application: app, activity: .audible(peak: smoothedPeaks[id] ?? 0))
            }
            if hasObservedAudio,
               let lastSample = lastSampled[id],
               now - lastSample <= Self.sampleStaleDuration,
               now - startedAt >= Self.silenceGrace {
                return AudioSourceEntry(application: app, activity: .silentStream)
            }
            return AudioSourceEntry(application: app, activity: .streamActive)
        }

        return entries.sorted { lhs, rhs in
            let lr = Self.rank(lhs)
            let rr = Self.rank(rhs)
            if lr != rr { return lr < rr }
            return lhs.application.name.localizedStandardCompare(rhs.application.name) == .orderedAscending
        }
    }

    mutating func reset() {
        lastAudible.removeAll()
        lastSampled.removeAll()
        smoothedPeaks.removeAll()
        hasObservedAudio = false
    }

    private static func rank(_ entry: AudioSourceEntry) -> Int {
        switch entry.activity {
        case .audible: return entry.application.hasActiveInput ? 0 : 1
        case .streamActive: return entry.application.hasActiveInput ? 2 : 3
        case .silentStream: return 4
        case .idle: return 5
        }
    }

    /// Below −60 dBFS the level icon is already minimal; snap to zero so silent
    /// frames stop churning downstream state.
    private static func decayed(_ current: Float, toward peak: Float) -> Float {
        let next = max(peak, current * 0.6)
        return next < 0.001 ? 0 : next
    }
}

/// Watches Core Audio processes and briefly taps active output candidates
/// (`.unmuted`) so the source picker separates genuinely sounding apps from
/// open-but-silent output streams.
nonisolated final class AudioSourceMonitor: @unchecked Sendable {
    struct Backend: Sendable {
        let listApplications: @Sendable () -> [AudioSourceApplication]
        let openTap: @Sendable ([String], @escaping @Sendable (Float) -> Void) throws -> @Sendable () -> Void
        let installListeners: @Sendable (@escaping @Sendable () -> Void) -> @Sendable () -> Void

        static let live = Backend(
            listApplications: { AudioSourceApplication.available() },
            openTap: { bundleIDs, onPeak in
                let tap = DownlinkTap()
                tap.onBuffer = { buffer in onPeak(buffer.peak) }
                try tap.start(bundleIDs: bundleIDs, muteSource: false)
                return { tap.stop() }
            },
            installListeners: { onChange in
                let watcher = LiveHALWatcher(onChange: onChange)
                watcher.start()
                return { watcher.stop() }
            }
        )
    }

    /// Lock-free peak slot written from the audio IO thread. Uses `UInt32.max`
    /// (a NaN bit pattern) as a sentinel so "no callback received" stays
    /// distinct from a genuine `0.0` digital-silence buffer.
    private final class PeakBox: @unchecked Sendable {
        private static let noSample = UInt32.max
        private let peak = Atomic<UInt32>(noSample)

        func record(_ value: Float) {
            guard !value.isNaN else { return }
            let desired = max(0, value).bitPattern
            var current = peak.load(ordering: .relaxed)
            while current == Self.noSample || desired > current {
                let result = peak.compareExchange(
                    expected: current, desired: desired, ordering: .relaxed
                )
                if result.exchanged { return }
                current = result.original
            }
        }

        func drain() -> Float? {
            let raw = peak.exchange(Self.noSample, ordering: .acquiringAndReleasing)
            return raw == Self.noSample ? nil : Float(bitPattern: raw)
        }
    }

    private struct ActiveProbe {
        let bundleIDs: Set<String>
        let startedAt: ContinuousClock.Instant
        let peak: PeakBox
        let stop: @Sendable () -> Void
    }

    private struct TeardownResources: Sendable {
        let removeListeners: (@Sendable () -> Void)?
        let stopProbes: [(id: String, stop: @Sendable () -> Void)]
        var isEmpty: Bool { removeListeners == nil && stopProbes.isEmpty }
    }

    private let backend: Backend
    private let drainInterval: TimeInterval
    private let queue = DispatchQueue(label: "com.ikuyu.verelay.source-monitor", qos: .userInitiated)
    private let stateLock = NSLock()

    private var running = false
    private var generation: UInt64 = 0
    private var hasSnapshot = false
    private var reconcilePending = false
    private var retryFailedProbes = false
    private var apps: [AudioSourceApplication] = []
    private var probes: [String: ActiveProbe] = [:]
    private var failedBundleIDs: Set<String> = []
    private var removeListeners: (@Sendable () -> Void)?
    private var tracker = AudioSourceActivityTracker()

    @MainActor private var drainTimer: Timer?
    @MainActor private var hasPublishedCurrentRun = false
    @MainActor private(set) var currentEntries: [AudioSourceEntry] = []
    @MainActor var onUpdate: (([AudioSourceEntry]) -> Void)?

    init(backend: Backend = .live, drainInterval: TimeInterval = 0.1) {
        self.backend = backend
        self.drainInterval = drainInterval
    }

    deinit {
        let resources = stateLock.withLock { drainResourcesLocked() }
        scheduleTeardown(resources)
    }

    @MainActor
    func setPassiveApplications(_ applications: [AudioSourceApplication]) {
        guard !stateLock.withLock({ running }) else { return }
        let entries = applications.map {
            AudioSourceEntry(
                application: $0,
                activity: $0.isProducingAudio ? .streamActive : .idle
            )
        }
        currentEntries = entries
        onUpdate?(entries)
    }

    @MainActor
    func start() {
        let token: UInt64? = stateLock.withLock {
            guard !running else { return nil }
            running = true
            generation &+= 1
            hasSnapshot = false
            reconcilePending = false
            retryFailedProbes = false
            apps = []
            failedBundleIDs.removeAll()
            tracker.reset()
            return generation
        }
        guard let token else { return }

        hasPublishedCurrentRun = false
        BridgeLog.tap.info("source monitor started")

        // `.common` mode keeps ticking while an NSPopUpButton tracks its menu.
        let timer = Timer(timeInterval: drainInterval, repeats: true) { [weak self] timer in
            guard let self else { timer.invalidate(); return }
            MainActor.assumeIsolated { self.tickOnMain(token: token) }
        }
        timer.tolerance = min(0.02, drainInterval * 0.25)
        RunLoop.main.add(timer, forMode: .common)
        drainTimer = timer

        queue.async { [weak self] in
            self?.beginWatching(token: token)
        }
    }

    @MainActor
    func stop() {
        drainTimer?.invalidate()
        drainTimer = nil

        let resources: TeardownResources? = stateLock.withLock {
            guard running else { return nil }
            running = false
            generation &+= 1
            hasSnapshot = false
            reconcilePending = false
            apps = []
            return drainResourcesLocked()
        }
        guard let resources else { return }

        hasPublishedCurrentRun = false
        // Keep known app identities so a disabled picker keeps showing the
        // selected app's name while live badges/peaks are cleared immediately.
        let idleEntries = currentEntries.map {
            AudioSourceEntry(application: $0.application, activity: .idle)
        }
        if idleEntries != currentEntries {
            currentEntries = idleEntries
            onUpdate?(idleEntries)
        }
        BridgeLog.tap.info("source monitor stopped")
        scheduleTeardown(resources)
    }

    @MainActor
    func refresh() {
        let token: UInt64? = stateLock.withLock {
            guard running else { return nil }
            // Clear failures when the next scan starts. An openTap still
            // running on the worker can fail after this button press.
            retryFailedProbes = true
            return generation
        }
        guard let token else { return }
        enqueueReconcile(token: token)
    }

    // MARK: - queue work

    private func beginWatching(token: UInt64) {
        guard isCurrent(token) else { return }
        let remove = backend.installListeners { [weak self] in
            self?.enqueueReconcile(token: token)
        }
        let installed = stateLock.withLock { () -> Bool in
            guard running, generation == token else { return false }
            removeListeners = remove
            return true
        }
        guard installed else { remove(); return }
        // Already on `queue`; run the initial reconcile inline so startup does
        // not split across an extra async hop.
        reconcile(token: token)
    }

    private func enqueueReconcile(token: UInt64) {
        let shouldEnqueue: Bool = stateLock.withLock {
            guard running, generation == token, !reconcilePending else { return false }
            reconcilePending = true
            return true
        }
        guard shouldEnqueue else { return }
        queue.async { [weak self] in
            self?.reconcile(token: token)
        }
    }

    private func reconcile(token: UInt64) {
        let stillCurrent: Bool = stateLock.withLock {
            guard running, generation == token else { return false }
            reconcilePending = false
            if retryFailedProbes {
                retryFailedProbes = false
                failedBundleIDs.removeAll()
            }
            return true
        }
        guard stillCurrent else { return }

        let snapshot = backend.listApplications()
        let candidates = AudioSourceActivityTracker.probeCandidates(from: snapshot)
        let candidateIDs = Set(candidates.map(\.bundleID))

        let plan: (
            toStop: [(id: String, reason: String, stop: @Sendable () -> Void)],
            toOpen: [(bundleID: String, tapIDs: [String])]
        )? = stateLock.withLock {
            guard running, generation == token else { return nil }
            apps = snapshot
            failedBundleIDs.formIntersection(candidateIDs)

            var toStop: [(id: String, reason: String, stop: @Sendable () -> Void)] = []
            for (id, existing) in probes where !candidateIDs.contains(id) {
                probes.removeValue(forKey: id)
                toStop.append((id, "closed", existing.stop))
            }

            var toOpen: [(bundleID: String, tapIDs: [String])] = []
            for candidate in candidates {
                let id = candidate.bundleID
                if failedBundleIDs.contains(id) { continue }
                let wanted = candidate.processBundleIDs.isEmpty ? [id] : candidate.processBundleIDs
                if let existing = probes[id] {
                    if Set(wanted).isSubset(of: existing.bundleIDs) { continue }
                    probes.removeValue(forKey: id)
                    toStop.append((id, "widening", existing.stop))
                }
                toOpen.append((id, wanted))
            }
            return (toStop, toOpen)
        }
        guard let plan else { return }

        for item in plan.toStop {
            item.stop()
            BridgeLog.tap.info("source probe tap \(item.reason) for \(item.id)")
        }

        for item in plan.toOpen {
            guard isCurrent(token) else { return }
            let box = PeakBox()
            do {
                let stopTap = try backend.openTap(item.tapIDs) { [box] peak in
                    box.record(peak)
                }
                let probe = ActiveProbe(
                    bundleIDs: Set(item.tapIDs),
                    startedAt: ContinuousClock.now,
                    peak: box,
                    stop: stopTap
                )
                let kept = stateLock.withLock { () -> Bool in
                    guard running, generation == token else { return false }
                    probes[item.bundleID] = probe
                    return true
                }
                if !kept {
                    stopTap()
                    return
                }
                BridgeLog.tap.info(
                    "source probe tap opened for \(item.bundleID) (\(item.tapIDs.joined(separator: ",")))"
                )
            } catch {
                stateLock.withLock {
                    guard running, generation == token else { return }
                    _ = failedBundleIDs.insert(item.bundleID)
                }
                BridgeLog.tap.notice(
                    "source probe tap skipped for \(item.bundleID): \("\(error)")"
                )
            }
        }

        // Publish only after initial probe taps are installed so the UI does
        // not briefly flash every active stream as unprobed.
        stateLock.withLock {
            guard running, generation == token else { return }
            hasSnapshot = true
        }
    }

    @MainActor
    private func tickOnMain(token: UInt64) {
        let now = ContinuousClock.now
        let evaluated: [AudioSourceEntry]? = stateLock.withLock {
            guard running, generation == token, hasSnapshot else { return nil }
            var probedSince: [String: ContinuousClock.Instant] = [:]
            var peaks: [String: Float?] = [:]
            probedSince.reserveCapacity(probes.count)
            peaks.reserveCapacity(probes.count)
            for (id, probe) in probes {
                probedSince[id] = probe.startedAt
                peaks[id] = probe.peak.drain()
            }
            return tracker.evaluate(
                apps: apps, probedSince: probedSince, peaks: peaks, now: now
            )
        }
        guard let evaluated else { return }
        guard !hasPublishedCurrentRun || evaluated != currentEntries else { return }
        hasPublishedCurrentRun = true
        currentEntries = evaluated
        onUpdate?(evaluated)
    }

    private func isCurrent(_ token: UInt64) -> Bool {
        stateLock.withLock { running && generation == token }
    }

    private func drainResourcesLocked() -> TeardownResources {
        let remove = removeListeners
        removeListeners = nil
        let stops = probes.map { (id: $0.key, stop: $0.value.stop) }
        probes.removeAll()
        failedBundleIDs.removeAll()
        tracker.reset()
        return TeardownResources(removeListeners: remove, stopProbes: stops)
    }

    /// Runs blocking HAL teardown on the worker queue with only the retired
    /// generation's closures, never touching a newer `start()` or capturing `self`.
    private func scheduleTeardown(_ resources: TeardownResources) {
        guard !resources.isEmpty else { return }
        queue.async {
            resources.removeListeners?()
            for item in resources.stopProbes {
                item.stop()
                BridgeLog.tap.info("source probe tap closed for \(item.id)")
            }
        }
    }
}

/// Core Audio listener set for `AudioSourceMonitor`: watches process list
/// membership plus each process object's input/output IO flags, with a 2s poll
/// backstop for transitions HAL does not notify.
private nonisolated final class LiveHALWatcher: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.ikuyu.verelay.source-hal-watch", qos: .utility)
    private let onChange: @Sendable () -> Void
    private var listBlock: AudioObjectPropertyListenerBlock?
    private var ioBlock: AudioObjectPropertyListenerBlock?
    private var watched: [AudioObjectID] = []
    private var backstop: DispatchSourceTimer?
    private var active = false

    init(onChange: @escaping @Sendable () -> Void) {
        self.onChange = onChange
    }

    func start() {
        queue.async { [self] in
            guard !active else { return }
            active = true
            var listAddr = AudioObject.address(kAudioHardwarePropertyProcessObjectList)
            let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
                guard let self, self.active else { return }
                self.syncProcessListeners()
                self.onChange()
            }
            if AudioObjectAddPropertyListenerBlock(
                AudioObjectID(kAudioObjectSystemObject), &listAddr, queue, block
            ) == noErr {
                listBlock = block
            }
            syncProcessListeners()
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now() + 2, repeating: 2, leeway: .milliseconds(200))
            timer.setEventHandler { [weak self] in
                guard let self, self.active else { return }
                self.syncProcessListeners()
                self.onChange()
            }
            timer.resume()
            backstop = timer
        }
    }

    func stop() {
        // Async teardown avoids deadlocking if ever triggered from this queue.
        queue.async {
            guard self.active else { return }
            self.active = false
            self.backstop?.cancel()
            self.backstop = nil
            self.detachIOListeners()
            if let block = self.listBlock {
                var listAddr = AudioObject.address(kAudioHardwarePropertyProcessObjectList)
                AudioObjectRemovePropertyListenerBlock(
                    AudioObjectID(kAudioObjectSystemObject), &listAddr, self.queue, block
                )
                self.listBlock = nil
            }
        }
    }

    private func syncProcessListeners() {
        guard active else { return }
        let ids = AudioObject.objectList(
            AudioObjectID(kAudioObjectSystemObject),
            kAudioHardwarePropertyProcessObjectList
        )
        guard ids != watched else { return }
        detachIOListeners()
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            guard let self, self.active else { return }
            self.onChange()
        }
        for id in ids {
            var outAddr = AudioObject.address(kAudioProcessPropertyIsRunningOutput)
            var inAddr = AudioObject.address(kAudioProcessPropertyIsRunningInput)
            AudioObjectAddPropertyListenerBlock(id, &outAddr, queue, block)
            AudioObjectAddPropertyListenerBlock(id, &inAddr, queue, block)
        }
        ioBlock = block
        watched = ids
    }

    private func detachIOListeners() {
        guard let block = ioBlock else { return }
        for id in watched {
            var outAddr = AudioObject.address(kAudioProcessPropertyIsRunningOutput)
            var inAddr = AudioObject.address(kAudioProcessPropertyIsRunningInput)
            AudioObjectRemovePropertyListenerBlock(id, &outAddr, queue, block)
            AudioObjectRemovePropertyListenerBlock(id, &inAddr, queue, block)
        }
        ioBlock = nil
        watched = []
    }
}
