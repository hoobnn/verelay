import AVFoundation
import CoreAudio
import Foundation
import Synchronization

/// Captures the far end of a call by tapping the selected app's output.
///
/// The tap follows bundle IDs rather than process objects (macOS 26+): it is
/// created once per session, covers every helper process that renders for
/// the app, and keeps capturing when those processes exit and relaunch. So
/// the first syllable after the app resumes playing is not lost to a
/// tap/aggregate rebuild, and a muted source stays muted throughout.
///
/// A tap is not readable on its own; it has to be wrapped in an aggregate
/// device. Both objects are process-global in the Core Audio server, so they
/// outlive a crash of this process and show up in Audio MIDI Setup as debris.
/// Everything here is built around making that impossible: the ids are torn
/// down in `deinit`, on explicit `stop()`, and any stale aggregates left by a
/// previous run are swept on the next `start()`.
nonisolated final class DownlinkTap: @unchecked Sendable {
    private static let aggregatePrefix = "call-audio-bridge-agg"
    private static let tapNamePrefix = "call-audio-bridge-tap"
    private static let nextInstanceID = Atomic<UInt64>(0)

    /// Partially opened resources also tear down if any HAL step throws.
    private final class Resources {
        let gate = Gate()
        var tapID: AudioObjectID = 0
        var aggregateID: AudioObjectID = 0
        var ioProcID: AudioDeviceIOProcID?

        deinit { close() }

        func close() {
            gate.enabled.store(false, ordering: .releasing)
            if aggregateID != 0, let ioProcID {
                AudioDeviceStop(aggregateID, ioProcID)
                AudioDeviceDestroyIOProcID(aggregateID, ioProcID)
                self.ioProcID = nil
            }
            if aggregateID != 0 {
                AudioHardwareDestroyAggregateDevice(aggregateID)
                aggregateID = 0
            }
            if tapID != 0 {
                AudioHardwareDestroyProcessTap(tapID)
                tapID = 0
            }
        }
    }

    /// Only one producer may write the capture ring at a time.
    private final class Gate: Sendable { let enabled = Atomic(false) }
    private var running: Resources?
    private let lock = NSLock()

    private(set) var format: AVAudioFormat?
    private(set) var bundleIDs: [String] = []
    /// Read once at `start()`; the IO block captures the handler directly so the
    /// realtime thread never touches this object.
    var onBuffer: (@Sendable (CapturedAudio) -> Void)?

    func start(bundleIDs: [String], muteSource: Bool = false) throws {
        lock.lock()
        defer { lock.unlock() }
        guard !bundleIDs.isEmpty, !Set(bundleIDs).isSubset(of: Set(self.bundleIDs)) else { return }
        let candidate = Resources()

        Self.sweepStaleAggregates()

        let instanceID = Self.nextInstanceID.wrappingAdd(1, ordering: .relaxed).newValue
        let description = CATapDescription(stereoMixdownOfProcesses: [])
        description.bundleIDs = bundleIDs
        description.isProcessRestoreEnabled = true
        description.name = "\(Self.tapNamePrefix)-\(instanceID)-\(getpid())"
        description.isPrivate = true
        // When the original is routed through our mixer, suppress the app's
        // direct hardware path so it is heard once and the configured gain
        // applies. Diagnostics leave this at `.unmuted`.
        description.muteBehavior = muteSource ? .mutedWhenTapped : .unmuted

        var newTap: AudioObjectID = 0
        let tapStatus = AudioHardwareCreateProcessTap(description, &newTap)
        guard tapStatus == noErr, newTap != 0 else {
            throw CallAudioError.status("AudioHardwareCreateProcessTap", tapStatus)
        }
        candidate.tapID = newTap

        guard let tapUID = AudioObject.string(newTap, kAudioTapPropertyUID) else {
            throw CallAudioError("tap has no UID")
        }

        // The tap's own format is authoritative; the aggregate's stream format
        // is derived from it and can lag behind during device changes.
        var asbd = AudioStreamBasicDescription()
        var formatAddr = AudioObject.address(kAudioTapPropertyFormat)
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        let fmtStatus = AudioObjectGetPropertyData(newTap, &formatAddr, 0, nil, &size, &asbd)
        guard fmtStatus == noErr else {
            throw CallAudioError.status("read tap format", fmtStatus)
        }
        guard asbd.mFormatID == kAudioFormatLinearPCM,
              asbd.mFormatFlags & kAudioFormatFlagIsFloat != 0,
              asbd.mBitsPerChannel == 32, asbd.mChannelsPerFrame > 0 else {
            throw CallAudioError("unsupported tap format: \(asbd)")
        }

        let aggregateUID = Self.makeAggregateUID(instance: instanceID, pid: getpid())
        let aggregateDescription: [String: Any] = [
            kAudioAggregateDeviceNameKey as String: "Verelay Audio",
            kAudioAggregateDeviceUIDKey as String: aggregateUID,
            kAudioAggregateDeviceIsPrivateKey as String: 1,
            kAudioAggregateDeviceIsStackedKey as String: 0,
            kAudioAggregateDeviceTapAutoStartKey as String: 1,
            kAudioAggregateDeviceSubDeviceListKey as String: [],
            kAudioAggregateDeviceTapListKey as String: [[
                kAudioSubTapUIDKey as String: tapUID,
                kAudioSubTapDriftCompensationKey as String: 1,
            ]],
        ]

        var newAggregate: AudioObjectID = 0
        let aggStatus = AudioHardwareCreateAggregateDevice(
            aggregateDescription as CFDictionary, &newAggregate
        )
        guard aggStatus == noErr, newAggregate != 0 else {
            throw CallAudioError.status("AudioHardwareCreateAggregateDevice", aggStatus)
        }
        candidate.aggregateID = newAggregate

        let channels = Int(asbd.mChannelsPerFrame)
        let interleaved = asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved == 0
        let sampleRate = asbd.mSampleRate
        let nextFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: sampleRate,
            channels: AVAudioChannelCount(channels),
            interleaved: interleaved
        )

        let handler = onBuffer
        let gate = candidate.gate
        var procID: AudioDeviceIOProcID?
        let procStatus = AudioDeviceCreateIOProcIDWithBlock(
            &procID, newAggregate, nil
        ) { _, inputData, _, _, _ in
            guard gate.enabled.load(ordering: .acquiring), let handler, let buffer = CapturedAudio(
                buffers: inputData, sampleRate: sampleRate,
                expectedChannels: channels
            ) else { return }
            handler(buffer)
        }
        guard procStatus == noErr, let procID else {
            throw CallAudioError.status("AudioDeviceCreateIOProcID", procStatus)
        }
        candidate.ioProcID = procID

        let startStatus = AudioDeviceStart(newAggregate, procID)
        guard startStatus == noErr else {
            throw CallAudioError.status("AudioDeviceStart", startStatus)
        }
        // Leave the current tap serving audio until the replacement has
        // started. Stop the old IOProc before allowing callbacks from
        // the replacement through.
        running?.close()
        running = candidate
        format = nextFormat
        self.bundleIDs = bundleIDs
        gate.enabled.store(true, ordering: .releasing)
        BridgeLog.tap.notice(
            "tap running for \(bundleIDs.joined(separator: ",")): \(sampleRate) Hz \(channels) ch"
        )
    }

    func stop() {
        lock.lock()
        defer { lock.unlock() }
        running?.close()
        running = nil
        format = nil
        bundleIDs = []
    }

    static func makeAggregateUID(instance: UInt64, pid: pid_t) -> String {
        "\(aggregatePrefix)-\(instance)-\(pid)"
    }

    static func ownerPID(ofAggregateUID uid: String) -> pid_t? {
        guard uid.hasPrefix(aggregatePrefix + "-"),
              let pidPart = uid.split(separator: "-").last,
              let pid = pid_t(pidPart), pid > 0 else { return nil }
        return pid
    }

    /// Removes aggregates this tool created in a previous run that died before
    /// it could clean up. Only our own prefix is touched.
    static func sweepStaleAggregates() {
        let devices = AudioObject.objectList(
            AudioObjectID(kAudioObjectSystemObject),
            kAudioHardwarePropertyDevices
        )
        for device in devices {
            guard let uid = AudioObject.string(device, kAudioDevicePropertyDeviceUID),
                  let pid = ownerPID(ofAggregateUID: uid),
                  kill(pid, 0) != 0 else { continue }
            AudioHardwareDestroyAggregateDevice(device)
        }
    }
}
