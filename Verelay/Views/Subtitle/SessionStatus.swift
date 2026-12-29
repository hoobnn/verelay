import SwiftUI

struct StatusPill: View {
    let status: SubtitleModel.Status
    let callState: CallState
    let isSpeaking: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var compactLabel: String {
        if case .failed = status { return t("empty.failed.title") }
        return status.label
    }

    var body: some View {
        HStack(spacing: Theme.spacing6) {
            Indicator(color: color)

            Text(compactLabel)
                .font(.App.label)
                .foregroundStyle(color)
                .lineLimit(1)

            // While synthesised speech is playing, the far end is hearing the
            // translation rather than us — worth saying, because nothing else
            // on screen distinguishes it from a silent moment.
            if isSpeaking {
                Label(t("status.speaking"), systemImage: "speaker.wave.2.fill")
                    .labelStyle(.iconOnly)
                    .font(.system(size: 10))
                    .foregroundStyle(color)
                    .symbolEffect(.variableColor.iterative, isActive: !reduceMotion)
                    .help(t("status.speaking"))
                    .transition(.opacity.combined(with: .scale(scale: 0.8)))
            }
        }
        .padding(.vertical, 2)
        // The tapped process's pid used to sit here, in the app's most
        // prominent readout. It is a debugging fact — the diagnostics pane
        // states it in full — and in the status bar it read as an error code
        // attached to a healthy session.
        .help(pidHelp ?? status.label)
        .animation(Theme.quick, value: color)
        .animation(Theme.quick, value: isSpeaking)
        // One element rather than four: the dot, the label, the speaking
        // symbol and the pid are one readout, and read separately the dot
        // and the symbol are unlabelled images.
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(status.label)
        .accessibilityValue(isSpeaking ? t("status.speaking") : "")
    }

    /// The pid moves into the tooltip: available to anyone who wants it,
    /// absent from the line everyone else reads.
    private var pidHelp: String? {
        guard case .active(let process) = callState else { return nil }
        return "\(status.label) · \(t("status.pid", process.pid))"
    }

    private var color: Color {
        switch status {
        case .idle: return .secondary
        case .waitingForCall, .connecting: return Theme.pending
        case .running: return Theme.live
        case .failed: return Theme.failure
        }
    }
}

/// A quiet status marker. The adjacent label carries the state without animation.
private struct Indicator: View {
    let color: Color

    var body: some View {
        Circle().fill(color).frame(width: 6, height: 6)
            .accessibilityHidden(true)
    }
}

// MARK: - empty state

struct EmptyState: View {
    let status: SubtitleModel.Status
    /// The mode Start would begin, so the idle screen describes what is about
    /// to happen rather than what the other mode would have done.
    let mode: SubtitleModel.SessionMode
    /// Likewise the scope, which decides whether there is a call to answer at
    /// all — the microphone alone needs none.
    let scope: SubtitleModel.CaptureScope

    var body: some View {
        // The system's empty-state view: its type scale, spacing and symbol
        // weight match every other empty window on the Mac, and it reads as
        // one element to VoiceOver without further work.
        ContentUnavailableView {
            Label(title, systemImage: symbol)
        } description: {
            Text(message)
        }
        .frame(maxWidth: 440)
    }

    private var symbol: String {
        switch status {
        case .idle: return "text.bubble"
        case .connecting: return "antenna.radiowaves.left.and.right"
        case .waitingForCall: return "phone.badge.waveform"
        case .running: return "waveform"
        case .failed: return "exclamationmark.triangle"
        }
    }

    private var title: String {
        switch status {
        case .idle: return t("empty.idle.title")
        case .connecting: return t("empty.connecting.title")
        case .waitingForCall: return t("empty.waitingForCall.title")
        case .running: return t("empty.running.title")
        case .failed: return t("empty.failed.title")
        }
    }

    var idleMessageKey: String {
        switch (scope, mode) {
        case (.both, .translate): "empty.idle.message"
        case (.both, .transcribe): "empty.idle.message.transcribe"
        case (.localOnly, .translate): "empty.idle.message.localOnly"
        case (.localOnly, .transcribe): "empty.idle.message.localOnly.transcribe"
        case (.remoteOnly, .translate): "empty.idle.message.remoteOnly"
        case (.remoteOnly, .transcribe): "empty.idle.message.remoteOnly.transcribe"
        }
    }

    private var message: String {
        switch status {
        case .idle: return t(idleMessageKey)
        case .connecting: return t("empty.connecting.message")
        case .waitingForCall: return t("empty.waitingForCall.message")
        case .running: return t("empty.running.message")
        case .failed(let message): return message
        }
    }
}
