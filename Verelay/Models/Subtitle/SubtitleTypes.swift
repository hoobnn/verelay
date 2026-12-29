import CoreGraphics
import Foundation
import Observation

/// The vocabulary of a session: who spoke, what is asked of the service, and
/// the turns that come of it.
extension SubtitleModel {
    /// Which side of the call an utterance came from. Both directions land on
    /// one timeline, so every entry has to say whose words it is showing.
    enum Direction: String, Hashable, Sendable, CaseIterable {
        /// The far end, captured from the process tap.
        case remote
        /// Us, captured from the microphone.
        case local

        @MainActor
        var label: String { t("direction.\(rawValue)") }

        var systemImage: String {
            switch self {
            case .remote: return "person.wave.2"
            case .local: return "mic"
            }
        }
    }

    /// What the session does with what it hears.
    ///
    /// The two modes share every part of the pipeline — the same capture, the
    /// same sockets, the same utterance state machine — and differ only in
    /// whether a translation is asked for. Transcription is therefore not a
    /// second implementation but the same one with the target language left
    /// off, which is why it can never drift out of step with translation.
    enum SessionMode: String, Hashable, Sendable, CaseIterable, Identifiable {
        /// Both sides translated into the other's language. The default.
        case translate
        /// Both sides written down in the language they were spoken in, with
        /// no translation requested and no speech synthesised.
        case transcribe

        var id: String { rawValue }

        @MainActor
        var label: String { t("mode.\(rawValue)") }

        /// What choosing this actually changes, for the setup popover. The
        /// label alone names the mode; this says what the board and the call
        /// will do differently because of it.
        @MainActor
        var explanation: String { t("mode.\(rawValue).explanation") }

        var systemImage: String {
            switch self {
            case .translate: return "character.bubble"
            case .transcribe: return "text.alignleft"
            }
        }
    }

    /// Which sides of the call are captured at all.
    ///
    /// Both is the app's reason to exist, but each half is useful alone: the
    /// far end alone is the case where our own words need no subtitling and
    /// the microphone should stay shut — no prompt, no permission, no second
    /// socket — and our own side alone is not tied to a call at all, which is
    /// what makes it usable for a meeting or for talking to oneself.
    enum CaptureScope: String, Hashable, Sendable, CaseIterable, Identifiable {
        /// The far end and us. The default.
        case both
        /// The far end only, from the process tap.
        case remoteOnly
        /// Us only, from the microphone.
        case localOnly

        var id: String { rawValue }

        @MainActor
        var label: String { t("scope.\(rawValue)") }

        /// What this scope listens to, for the setup popover — including the
        /// part that is not obvious from the name, which is whether a live
        /// call is needed at all.
        @MainActor
        var explanation: String { t("scope.\(rawValue).explanation") }

        var systemImage: String {
            switch self {
            case .both: return "person.2.wave.2"
            case .remoteOnly: return "person.wave.2"
            case .localOnly: return "mic"
            }
        }

        /// Whether this scope captures the given direction.
        func captures(_ direction: Direction) -> Bool {
            switch self {
            case .both: return true
            case .remoteOnly: return direction == .remote
            case .localOnly: return direction == .local
            }
        }

        /// Whether the process tap is opened. Only the tap needs a live call,
        /// so this is also what decides whether the session waits for one.
        var needsCall: Bool { self != .localOnly }
    }

    /// How large the subtitle text is set.
    ///
    /// Subtitles are read at a glance and often from further away than the
    /// rest of the interface — the user is on a call, not at the keyboard.
    /// One fixed size therefore fits nobody, and the system's Dynamic Type
    /// does not reach a macOS app. The scale multiplies the transcript and
    /// translation only; headers, timestamps and chrome keep their own sizes
    /// so the card does not turn into a wall of large text.
    enum TranscriptSize: String, Hashable, Sendable, CaseIterable, Identifiable {
        case small
        case medium
        case large
        case extraLarge

        var id: String { rawValue }

        @MainActor
        var label: String { t("transcriptSize.\(rawValue)") }

        /// Point size of the line the reader is there for — the translation
        /// while translating, the transcript otherwise.
        ///
        /// Medium is 15 pt, the size macOS sets body text at, so the default
        /// board reads as part of the system rather than as a presentation
        /// surface. The other three step around it.
        var primary: CGFloat {
            switch self {
            case .small: return 13
            case .medium: return 15
            case .large: return 19
            case .extraLarge: return 24
            }
        }

        /// The source line above it. Kept proportionally closer to the primary
        /// at the large end: at 24 pt an 12 pt caption reads as a different
        /// document rather than as the same sentence.
        var secondary: CGFloat {
            switch self {
            case .small: return 11
            case .medium: return 12
            case .large: return 14
            case .extraLarge: return 17
            }
        }
    }

    /// One utterance. `transcript` is the source language, `translation` the
    /// target; both arrive as cumulative snapshots until `isComplete`.
    @Observable
    final class Entry: Identifiable, Equatable {
        let id: UUID
        var direction: Direction = .remote
        var transcript: String = "" {
            didSet { refreshTextFlags() }
        }
        var translation: String = "" {
            didSet { refreshTextFlags() }
        }

        /// Whether each line holds anything a reader would see, and whether
        /// the turn as a whole does.
        ///
        /// Stored, and written only when they actually flip, rather than
        /// derived from the text on read. The board decides which rows to draw
        /// from these, and deriving them there made the board's view read
        /// every turn's text — so each streamed word on the live card
        /// invalidated the whole board, not just that card, and re-trimmed
        /// every string on it to find out nothing had changed. Written this
        /// way, a delta costs one trim of the line it touched, and the board
        /// hears about it only when a turn gains or loses its first character.
        private(set) var hasTranscript = false
        private(set) var hasTranslation = false
        private(set) var isVisible = false
        @ObservationIgnored var visibilityDidChange: ((Bool) -> Void)?

        var isComplete = false
        /// Spoken by the call agent rather than by the user.
        var isAgent = false

        /// Who the turn belongs to on the board: the agent's turns on our
        /// side are a different speaker from our own.
        var speaker: Speaker { Speaker(direction: direction, isAgent: isAgent) }
        var sourceComplete = false
        var translationComplete = false
        var responseStatus: String?
        var speechStartMS: Int?
        var speechEndMS: Int?

        /// When the utterance opened, not when it closed: what a reader
        /// scanning the board wants is when someone started speaking, and it
        /// is also the only one of the two that never moves once shown.
        let startedAt: Date

        /// Whether the entry directly above came from the same side.
        ///
        /// Stored rather than derived in the view from a neighbouring index:
        /// it only changes when an entry is added or removed, while the view
        /// redraws on every streamed delta. Keeping it here means a board of
        /// any length costs nothing per delta to lay out, and it is written
        /// in exactly one place — `liveEntry(_:)`, where the board grows.
        var continuesRun = false

        /// The complement, and the one the spacing reads: a card that opens a
        /// new speaker's run gets air above it. Not simply `!continuesRun` —
        /// the first card on the board starts no *new* run, so it takes no
        /// leading gap.
        var startsNewSpeaker = false

        init(
            id: UUID = UUID(),
            direction: Direction = .remote,
            transcript: String = "",
            translation: String = "",
            isComplete: Bool = false,
            startedAt: Date = .now,
            continuesRun: Bool = false,
            startsNewSpeaker: Bool = false
        ) {
            self.id = id
            self.direction = direction
            self.transcript = transcript
            self.translation = translation
            self.isComplete = isComplete
            self.startedAt = startedAt
            self.continuesRun = continuesRun
            self.startsNewSpeaker = startsNewSpeaker
            refreshTextFlags()
        }

        private func refreshTextFlags() {
            let transcriptVisible = Self.hasVisibleText(transcript)
            let translationVisible = Self.hasVisibleText(translation)
            // Guarded writes: observation fires on every set, equal or not.
            if hasTranscript != transcriptVisible { hasTranscript = transcriptVisible }
            if hasTranslation != translationVisible { hasTranslation = translationVisible }
            let visible = transcriptVisible || translationVisible
            if isVisible != visible {
                isVisible = visible
                visibilityDidChange?(visible)
            }
        }

        static func == (lhs: Entry, rhs: Entry) -> Bool {
            lhs.id == rhs.id
                && lhs.direction == rhs.direction
                && lhs.transcript == rhs.transcript
                && lhs.translation == rhs.translation
                && lhs.isComplete == rhs.isComplete
                && lhs.startedAt == rhs.startedAt
                && lhs.continuesRun == rhs.continuesRun
                && lhs.startsNewSpeaker == rhs.startsNewSpeaker
        }

        private static let invisibleCharacters = CharacterSet.whitespacesAndNewlines
            .union(CharacterSet(charactersIn: "\u{200B}\u{FEFF}"))

        /// Scans for the first visible character instead of trimming: no
        /// copy, and it stops at the first letter of a line that has one.
        private static func hasVisibleText(_ text: String) -> Bool {
            text.unicodeScalars.contains { !invisibleCharacters.contains($0) }
        }

        var isEmpty: Bool { !isVisible }

        /// `HH:mm:ss` in the current locale, for the card header and the
        /// copied transcript. Formatted on read rather than stored, so a
        /// language switch relabels entries already on the board.
        var timeLabel: String {
            startedAt.formatted(
                .dateTime.hour(.twoDigits(amPM: .omitted)).minute().second()
            )
        }
    }

    enum Status: Equatable {
        case idle
        case waitingForCall
        case connecting
        case running
        case failed(String)

        /// Localized on read rather than stored, so a language switch
        /// relabels a status the model is already holding.
        @MainActor
        var label: String {
            switch self {
            case .idle: return t("status.idle")
            case .waitingForCall: return t("status.waitingForCall")
            case .connecting: return t("status.connecting")
            case .running: return t("status.running")
            case .failed(let message): return t("status.failed", message)
            }
        }
    }

    /// Why a start attempt failed before any audio flowed. The service's own
    /// errors arrive as text and stay as text; these are the app's own, so
    /// they carry a key and get localized at display time.
    enum StartFailure: String, Equatable, Sendable {
        case sameLanguages = "error.sameLanguages"
        case unsupportedLanguage = "error.unsupportedLanguage"

        @MainActor
        var message: String { t(rawValue) }
    }

    nonisolated struct Speaker: Equatable, Sendable {
        let direction: Direction
        let isAgent: Bool
    }

    /// One row of the board: the turn, and how it sits against the one above.
    struct VisibleEntry: Identifiable {
        let entry: Entry
        let continuesRun: Bool
        let startsNewSpeaker: Bool

        var id: Entry.ID { entry.id }
    }
}
