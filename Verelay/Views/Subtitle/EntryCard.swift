import SwiftUI

/// One utterance, set as a subtitle rather than drawn as a chat bubble.
///
/// The old card wrapped every line in a filled, bordered, shadowed box with a
/// header above it. On a board that is mostly text, that chrome outweighed the
/// words: six visual elements per utterance, of which one was the utterance.
///
/// What remains is what actually distinguishes the two sides — a coloured rail
/// on the lane's inner edge, the indent, and a small label that only appears
/// when the speaker changes. Everything else is type: the translation large and
/// full-weight, the source small and quiet beneath it. The eye lands on the
/// words because there is nothing else to land on.
///
/// Both directions still share one timeline rather than getting a column each:
/// a conversation is interleaved, and who answered whom is what is lost when
/// the two sides scroll independently.
/// Also how the history pane sets a saved session, so a call reads the same
/// afterwards as it did live.
struct EntryCard: View {
    let entry: SubtitleModel.Entry

    /// Whether this card is expected to carry a translation under its
    /// transcript. Transcribing there is none, so the transcript stops being a
    /// caption above the real content and becomes the content — read at full
    /// weight rather than in the secondary style it wears while translating.
    let showsTranslation: Bool

    /// How large the two text lines are set. Only these scale: the label and
    /// the timestamp stay put, so raising the size enlarges the words rather
    /// than the whole row uniformly.
    let size: SubtitleModel.TranscriptSize

    /// Whether the time the utterance began is written beside the label.
    let showsTime: Bool

    /// Whether the source line is kept under a translation. Ignored when
    /// there is no translation to keep it under — hiding it there would leave
    /// an empty row.
    let showsSource: Bool

    /// True when the row directly above came from the same side, in which
    /// case the label is dropped: on a run of turns from one speaker it
    /// repeats a fact the rail already carries, and the repetition is what
    /// makes a long board look busier than the conversation was.
    let continuesRun: Bool

    /// The line length this row is set to, passed in rather than recomputed
    /// per row: it is the same for every row on the board, and the board is
    /// redrawn many times a second while text streams in.
    let measure: CGFloat

    var speakerName: String { entry.isAgent ? t("agent.label") : entry.direction.label }

    private var isLocal: Bool { entry.direction == .local }
    private var accent: Color { Theme.lane(isLocal) }

    /// Whether the source line is actually drawn. It always is while
    /// transcribing — it is the only line there is.
    private var drawsTranscript: Bool {
        guard entry.hasTranscript else { return false }
        return showsSource || !showsTranslation || !entry.hasTranslation
    }

    /// Whether the source is being shown *under* a translation rather than as
    /// the content itself, which is what decides its weight and colour.
    private var transcriptIsSecondary: Bool {
        showsTranslation && entry.hasTranslation
    }

    var body: some View {
        HStack(alignment: .top, spacing: Theme.spacing12) {
            // The rail goes on the speaker's own side — the far end's turns
            // are railed left, ours right — so it lands against the margin
            // the turn is aligned to instead of cutting through the middle
            // of the board.
            if isLocal { text } else { rail }
            if isLocal { rail } else { text }
        }
        // The turn sits on its own side of the board: the far end left, us
        // right, the way a conversation is laid out everywhere else.
        //
        // Two frames, and the order matters. The first caps the row at the
        // measure, so a long turn wraps rather than running the full width
        // of a wide window. The second claims the board and pushes the
        // capped row to its speaker's edge.
        //
        // What makes this read correctly is that the row is sized to fit its
        // text — the `Text` views inside report their own width, and nothing
        // here forces the row to fill the measure it is merely allowed. A
        // frame with `maxWidth` is a ceiling, not a demand. Getting that
        // wrong is what left a three-word line starting in the middle of the
        // window with its rail nowhere near either side: the row had claimed
        // the whole measure and aligned *that* to the edge, not the words.
        .frame(maxWidth: measure, alignment: isLocal ? .trailing : .leading)
        .frame(maxWidth: .infinity, alignment: isLocal ? .trailing : .leading)
        // Who spoke is carried visually by the rail, the colour and the side
        // of the board — none of which survives into VoiceOver, so the
        // speaker is named in the label instead. `.contain` keeps the two text runs
        // individually selectable inside the row.
        .accessibilityElement(children: .contain)
        .accessibilityLabel(speakerName)
    }

    /// The rail. It replaces the card's border, its fill and its shadow all
    /// at once: one 3 pt stroke down the turn's outer edge says whose turn it
    /// is and how tall the turn was, and it is the only non-text mark the row
    /// draws.
    ///
    /// It brightens while the text is still streaming, so the live line is
    /// findable without a second background behind it.
    private var rail: some View {
        Capsule()
            .fill(accent.opacity(entry.isComplete ? 0.45 : 1))
            .frame(width: 3)
            .animation(Theme.quick, value: entry.isComplete)
    }

    /// The label and the words, aligned to the turn's own side so a wrapped
    /// line stays flush with the margin the row sits against.
    private var text: some View {
        VStack(alignment: isLocal ? .trailing : .leading, spacing: Theme.spacing4) {
            if !continuesRun { speakerLabel }
            lines
        }
    }

    @ViewBuilder
    private var lines: some View {
        // The translation first and largest: it is what the reader is here
        // for. The source follows as a caption, which is the relationship
        // between them — the old layout put the source on top, where it read
        // as the heading of the sentence below it.
        if entry.hasTranslation {
            Text(entry.translation)
                .font(.system(size: size.primary, weight: .regular))
                .foregroundStyle(.primary)
                .textSelection(.enabled)
                .lineSpacing(size.primary * 0.28)
                // A wrapped turn is ragged on the side away from its margin,
                // so each side's text is set toward its own edge.
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
        }

        if let status = entry.responseStatus, status != "completed", status != "in_progress" {
            Label(t("subtitles.responseInterrupted"), systemImage: "exclamationmark.bubble")
                .font(.App.caption).foregroundStyle(Theme.pending)
        }
        if drawsTranscript {
            Text(entry.transcript)
                .font(.system(
                    size: transcriptIsSecondary ? size.secondary : size.primary,
                    weight: .regular
                ))
                .foregroundStyle(transcriptIsSecondary ? .secondary : .primary)
                .textSelection(.enabled)
                .lineSpacing(
                    (transcriptIsSecondary ? size.secondary : size.primary) * 0.24
                )
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, transcriptIsSecondary ? Theme.spacing2 : 0)
        }
    }

    /// Who is speaking, and when. Set as an eyebrow rather than as a titled
    /// header: it is a tag on the turn, not a heading over it.
    private var speakerLabel: some View {
        HStack(spacing: Theme.spacing6) {
            // The name keeps the rail's side and the time follows it
            // outward, so on our turns the pair reads inward from the right
            // margin rather than trailing off toward the board's middle.
            if isLocal, showsTime { timeLabel }

            Text(speakerName)
                .font(.App.eyebrow)
                .textCase(.uppercase)
                .tracking(0.6)
                .foregroundStyle(accent)

            if !isLocal, showsTime { timeLabel }
        }
    }

    private var timeLabel: some View {
        Text(entry.timeLabel)
            .font(.App.numeric)
            .foregroundStyle(.secondary)
    }
}
