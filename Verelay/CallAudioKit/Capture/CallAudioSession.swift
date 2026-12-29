import AVFoundation
import Foundation

/// Microphone and selected-app capture have independent lifetimes. All HAL
/// lifecycle work is serialized; a late permission reply cannot reopen Stop.
///
/// The app tap is opened once at start and kept for the whole session: it
/// follows bundle IDs, so it needs neither a running process nor a rebuild
/// when playback pauses. The monitor only reports whether the app is
/// rendering, and widens the tap if a helper with a new bundle ID appears.
nonisolated final class CallAudioSession: @unchecked Sendable {
    enum Direction: String, Sendable { case downlink, uplink }
    enum CaptureResult: Sendable { case started, failed(String) }
    private let monitor: CallMonitor
    private let sourceBundleID: String
    private let downlink = DownlinkTap()
    private let uplink = UplinkCapture()
    private let control = DispatchQueue(label: "call-audio-bridge.session", qos: .userInitiated)
    private var active = false
    private var generation = 0
    private var requestedIDs: Set<String> = []
    private var tapFailures = 0
    private var hasDownlinkWarning = false
    private static let tapRetryLimit = 3
    var capturesUplink = true
    var capturesDownlink = true
    var uplinkDevice: AudioInputDevice?
    var mutesDownlinkSource = false
    var onStateChange: (@Sendable (CallState) -> Void)?
    var onDownlink: (@Sendable (CapturedAudio) -> Void)?
    var onUplink: (@Sendable (CapturedAudio) -> Void)?
    /// One initial result per requested source. A failed expansion of a
    /// running tap is a separate, recoverable warning.
    var onCaptureResult: (@Sendable (Direction, CaptureResult) -> Void)?
    /// A new helper could not be added, but the previous tap is still live.
    /// Nil clears that warning when all current helpers are covered again.
    var onDownlinkWarning: (@Sendable (String?) -> Void)?

    init(sourceBundleID: String = callAudioBundleID) {
        self.sourceBundleID = sourceBundleID
        monitor = CallMonitor(targetBundleID: sourceBundleID)
    }

    deinit { monitor.stop() }

    func start() {
        control.async { [weak self] in
            guard let self, !self.active else { return }
            self.active = true
            self.generation &+= 1
            let token = self.generation
            let downlinkHandler = self.onDownlink
            self.downlink.onBuffer = { downlinkHandler?($0) }
            let uplinkHandler = self.onUplink
            self.uplink.onBuffer = { uplinkHandler?($0) }
            if self.capturesDownlink {
                self.monitor.start { [weak self] state in
                    self?.control.async { [weak self] in
                        guard let self, self.active, self.generation == token else { return }
                        self.onStateChange?(state)
                        self.widenTapIfNeeded()
                    }
                }
                self.widenTapIfNeeded()
            }
            guard self.capturesUplink else { return }
            if case .undetermined = AudioCapturePermission.current {
                AudioCapturePermission.request { [weak self] _ in
                    self?.control.async { [weak self] in self?.openMicrophone(token: token) }
                }
            } else { self.openMicrophone(token: token) }
        }
    }

    /// Process restore covers relaunches of known bundle IDs; only a helper
    /// with an ID the tap has never seen needs a new tap.
    private func widenTapIfNeeded() {
        guard !downlink.bundleIDs.isEmpty || tapFailures <= Self.tapRetryLimit else { return }
        let wanted = AudioSourceApplication.tapBundleIDs(for: sourceBundleID)
        let ids = Set(wanted)
        if ids != requestedIDs {
            requestedIDs = ids
            tapFailures = 0
        }
        if !ids.isSubset(of: Set(downlink.bundleIDs)) {
            guard tapFailures <= Self.tapRetryLimit else { return }
            do {
                let opening = downlink.bundleIDs.isEmpty
                try downlink.start(bundleIDs: wanted, muteSource: mutesDownlinkSource)
                if opening { onCaptureResult?(.downlink, .started) }
            } catch {
                tapFailures += 1
                if !downlink.bundleIDs.isEmpty, !hasDownlinkWarning {
                    hasDownlinkWarning = true
                    onDownlinkWarning?("\(error)")
                }
                if tapFailures <= Self.tapRetryLimit {
                    BridgeLog.tap.notice("tap open failed, retry \(tapFailures): \(error)")
                    monitor.requestRetry()
                } else if downlink.bundleIDs.isEmpty {
                    // No tap survived. The owner will retire this lane and
                    // a new session or route change can try again.
                    monitor.stop()
                    onCaptureResult?(.downlink, .failed(String(describing: error)))
                }
                return
            }
        }
        tapFailures = 0
        if hasDownlinkWarning {
            hasDownlinkWarning = false
            onDownlinkWarning?(nil)
        }
    }

    private func openMicrophone(token: Int) {
        guard active, generation == token else { return }
        do {
            try uplink.start(device: uplinkDevice)
            onCaptureResult?(.uplink, .started)
        } catch {
            onCaptureResult?(.uplink, .failed(String(describing: error)))
        }
    }

    func stop() {
        control.sync {
            active = false
            generation &+= 1
            requestedIDs.removeAll()
            tapFailures = 0
            hasDownlinkWarning = false
            monitor.stop()
            downlink.stop()
            uplink.stop()
        }
    }

    var currentState: CallState { monitor.currentState }
}
