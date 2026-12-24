import SwiftUI

/// What the session is, as a sentence, and the way to change it.
///
/// This replaces three captioned pickers that sat on the board permanently.
/// The setup is read far more often than it is edited — and while a session
/// runs it *cannot* be edited — so it is shown as text and edited in a
/// popover, which is what macOS does with a setting you state more than you
/// touch.
struct SessionSummaryButton: View {
    @Bindable var model: SubtitleModel
    @Binding var isPresented: Bool

    var body: some View {
        Button {
            isPresented.toggle()
        } label: {
            HStack(spacing: Theme.spacing8) {
                // The language pair leads, because it is the thing the user
                // came to set. Each side wears its own lane's colour, so the
                // bar and the board below agree on who is who.
                HStack(spacing: Theme.spacing4) {
                    Text(shortLabel(model.myLanguage))
                        .foregroundStyle(Theme.localLane)
                    Image(systemName: "arrow.left.arrow.right")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(.tertiary)
                    Text(shortLabel(model.theirLanguage))
                        .foregroundStyle(Theme.remoteLane)
                }
                .font(.App.label)

                Text(verbatim: "·").foregroundStyle(.quaternary)

                Text(model.mode.label)
                    .font(.App.caption)
                    .foregroundStyle(.secondary)

                Text(verbatim: "·").foregroundStyle(.quaternary)

                Text(model.scope.label)
                    .font(.App.caption)
                    .foregroundStyle(.secondary)

                Image(systemName: "chevron.down")
                    .font(.system(size: 8, weight: .bold))
                    .foregroundStyle(.tertiary)
            }
            .lineLimit(1)
            .padding(.vertical, Theme.spacing8)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .help(t("subtitles.setup.help") + " (⇧⌘L)")
        .accessibilityIdentifier("session.setup")
        .accessibilityLabel(t("subtitles.setup"))
        .accessibilityValue(summary)
        .popover(isPresented: $isPresented, arrowEdge: .bottom) {
            SessionSetupPopover(model: model)
        }
    }

    /// The endonym alone. `menuLabel` adds the localized name after it —
    /// right in a menu, where the two names disambiguate a long list, but in
    /// the bar "English · 英语" says the same word twice in a line that is
    /// meant to be read at a glance.
    private func shortLabel(_ code: String) -> String {
        Language.named(code)?.endonym ?? code
    }

    private func label(_ code: String) -> String {
        Language.named(code)?.menuLabel ?? code
    }

    private var summary: String {
        "\(label(model.myLanguage)) ⇄ \(label(model.theirLanguage))"
            + " · \(model.mode.label) · \(model.scope.label)"
    }
}

/// The session's three settings, laid out as a form rather than as a row of
/// compact controls — a popover has the room a header does not, so each one
/// gets its full name and an explanation of what it changes.
private struct SessionSetupPopover: View {
    @Bindable var model: SubtitleModel

    private var modeExplanation: String {
        if model.mode == .transcribe, !model.provider.supportsTextOnlyMode {
            return t("mode.transcribe.explanation.alwaysSpeaks")
        }
        return model.mode.explanation
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.spacing20) {
            Text(t("subtitles.setup"))
                .font(.App.title)

            field(t("settings.translation.languages"),
                  note: t("subtitles.setup.languages.note")) {
                LanguagePair(model: model)
            }

            field(t("subtitles.mode"), note: modeExplanation) {
                ModePicker(model: model)
            }

            field(t("subtitles.scope"), note: model.scope.explanation) {
                ScopePicker(model: model)
            }

            if model.isRunning {
                // Everything above is frozen mid-session; saying so once here
                // is clearer than three separately greyed controls with no
                // stated reason.
                Label(t("subtitles.setup.locked"), systemImage: "lock")
                    .font(.App.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(24)
        .frame(width: 370)
        // No fill or border of its own: the popover is system glass, and a
        // painted panel inside it fought the material and doubled the edge.
    }

    @ViewBuilder
    private func field(
        _ title: String,
        note: String,
        @ViewBuilder content: () -> some View
    ) -> some View {
        VStack(alignment: .leading, spacing: Theme.spacing6) {
            Text(title).font(.App.label).foregroundStyle(.secondary)
            content()
            Text(note)
                .font(.App.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

// MARK: - scope

/// Which sides of the call are captured.
///
/// Symbol *and* name, now that this lives in the setup popover rather than in
/// the header: the three symbols are only obvious once you already know the
/// three choices, and the popover has the width to simply say them.
private struct ScopePicker: View {
    @Bindable var model: SubtitleModel

    var body: some View {
        AlignedSegments(values: SubtitleModel.CaptureScope.allCases,
                        titles: SubtitleModel.CaptureScope.allCases.map(\.label),
                        selection: $model.scope, label: t("subtitles.scope"))
        .frame(width: 322, height: 28)
        .disabled(model.isRunning)
        .help(t("subtitles.scope.help"))
    }
}

// MARK: - mode

/// Translate, or only write down what was said.
///
/// A segmented control rather than a menu: there are two choices, they are
/// opposites, and which one is active should be readable without opening
/// anything — it changes what every card on the board will contain.
private struct ModePicker: View {
    @Bindable var model: SubtitleModel

    var body: some View {
        AlignedSegments(values: SubtitleModel.SessionMode.allCases,
                        titles: SubtitleModel.SessionMode.allCases.map(\.label),
                        selection: $model.mode, label: t("subtitles.mode"))
        .frame(width: 322, height: 28)
        .disabled(model.isRunning)
        .help(t("subtitles.mode.help"))
    }
}

// MARK: - language pair

/// The whole setup, in one control: my language and theirs.
///
/// The pair determines everything else — each side is translated into the
/// other, so there is no direction to choose and no reverse channel to switch
/// on. That is why this sits in the header rather than in Settings: it is not a
/// preference, it is the thing the user came to set.
///
/// Read as a sentence — mine → theirs — rather than as two captioned menus.
/// The arrow between them is what says which is which, the way a system
/// conversion control does it, so neither needs a label of its own and the
/// pair occupies one line instead of two.
private struct LanguagePair: View {
    @Bindable var model: SubtitleModel

    var body: some View {
        HStack(alignment: .bottom, spacing: Theme.spacing8) {
            picker(t("subtitles.myLanguage"), selection: $model.myLanguage)

            // Swapping is the one edit this control needs beyond the menus —
            // reaching the same state by hand means two picks and a moment of
            // both sides reading the same language. Doubling as the separator
            // that shows the direction keeps it from costing a slot.
            Button {
                withAnimation(Theme.quick) {
                    model.swapLanguages()
                }
            } label: {
                Image(systemName: "arrow.left.arrow.right")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(.secondary)
                    .frame(width: 28, height: 28)
            }
            .buttonStyle(.borderless)
            .help(t("subtitles.swapLanguages"))
            .accessibilityLabel(t("subtitles.swapLanguages"))

            picker(t("subtitles.theirLanguage"), selection: $model.theirLanguage)
        }
        .disabled(model.isRunning)
    }

    /// A bare menu. Which side it sets is said by its position around the
    /// arrow and by its tooltip, not by a caption stacked above it.
    private func picker(
        _ label: String, selection: Binding<String>
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(label).font(.App.caption).foregroundStyle(.secondary)
            AlignedLanguagePicker(selection: selection, label: label)
                .frame(width: 139, height: 28)
            .help(label)
        }
        .frame(width: 139, alignment: .leading)
    }
}
