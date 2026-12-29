import SwiftUI

/// The live subtitle board: the conversation, set as subtitles, with the
/// session's controls collapsed into a single bar above it.
///
/// The bar is the redesign's main move. Scope, mode and the language pair used
/// to sit on the board permanently as three captioned pickers — a settings
/// form pinned over the content, six controls deep, none of which can be
/// touched once a session is running. They are now one line that *states* the
/// session ("中文 ⇄ English · 翻译 · 双向") and opens a popover to change it,
/// so the board keeps the width and the eye keeps the words.
struct SubtitleView: View {
    @Bindable var model: SubtitleModel
    var isActive = true
    @State private var sourceName = ""
    @State private var sourceIcon: NSImage?
    @State private var confirmsClear = false
    @State private var didCopy = false
    @State private var copyFeedbackTask: Task<Void, Never>?
    @State private var log = LogModel()
    @State private var isFollowingLatest = true
    @State private var isUserScrolling = false
    @State private var isShowingSetup = false
    @State private var isShowingAudio = false
    /// Bumped by the menu bar's Jump to Latest; the scroll view, which alone
    /// holds the proxy that can scroll, acts on the change.
    @State private var jumpRequest = 0
    private let tailID = "subtitle-tail"

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// Secondary chrome recedes when the window is not key, the way the
    /// system's own title and toolbar do, so a board left open beside a call
    /// app does not compete with the window actually in use.
    @Environment(\.appearsActive) private var appearsActive

    /// Collapsed by default, and remembered: the log is a debugging surface,
    /// but someone who opened it once is usually still debugging next launch.
    @AppStorage("logPaneExpanded") private var isLogExpanded = false

    private var board: some View {
        VStack(spacing: 0) {
            transcriptWithHeader
            LogPane(model: log, isExpanded: $isLogExpanded)
                .padding(.horizontal, Theme.spacing16)
                .padding(.bottom, Theme.spacing12)
        }
    }

    private var transcriptWithHeader: some View {
        transcriptList
            // A bar, not an inset: the board scrolls on underneath it and the
            // system's scroll edge effect keeps the controls legible over the
            // words passing below — the macOS 26 control layer floating over
            // content, instead of an opaque strip and a divider cutting the
            // window in two.
            .safeAreaBar(edge: .top, spacing: 0) {
                VStack(spacing: 8) {
                    header
                    HStack(spacing: 6) {
                        Label {
                            Text(model.scope == .localOnly
                                 ? t("settings.audio.input.section") : sourceName)
                        } icon: {
                            if model.scope == .localOnly {
                                Image(systemName: "mic.fill")
                                    .foregroundStyle(Theme.localLane)
                            } else if let sourceIcon {
                                Image(nsImage: sourceIcon)
                                    .resizable()
                                    .interpolation(.high)
                                    .scaledToFit()
                                    .frame(width: 18, height: 18)
                                    .accessibilityHidden(true)
                            } else {
                                Image(systemName: "app")
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .lineLimit(1)
                        .help(model.scope == .localOnly
                              ? t("settings.audio.input.section") : sourceName)
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel(model.scope == .localOnly
                                            ? t("settings.audio.input.section") : sourceName)
                        .accessibilityIdentifier("session.source")
                        Spacer()
                        if model.holdsOriginal {
                            Label(t("audio.holdOriginal.active"), systemImage: "mic.fill")
                                .foregroundStyle(Theme.localLane)
                        }
                        StatusPill(status: model.status, callState: model.callState,
                                   isSpeaking: model.isSpeaking && !model.holdsOriginal)
                        if model.entryCount > 0 {
                            Text(t("subtitles.entryCount", model.entryCount))
                                .monospacedDigit()
                        }
                    }
                    .font(.App.caption)
                    .foregroundStyle(appearsActive ? .secondary : .tertiary)
                    .padding(.horizontal, 24)
                    .padding(.bottom, 4)
                    if let notice = model.displayedAudioNotice {
                        Label(notice, systemImage: "waveform.badge.exclamationmark")
                            .font(.App.caption)
                            .foregroundStyle(Theme.pending)
                            .padding(.horizontal, 24)
                            .accessibilityIdentifier("session.audioNotice")
                    }
                    if case .failed(let message) = model.status, model.entryCount > 0 {
                        HStack(alignment: .top, spacing: 10) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundStyle(Theme.failure)
                            Text(message).textSelection(.enabled)
                            Spacer(minLength: 0)
                            SettingsLink { Text(t("ux.settings")) }
                        }
                        .font(.App.body)
                        .padding(12)
                        .contentCard()
                        .padding(.horizontal, 16)
                    }
                }
                .padding(.bottom, 12)
            }
    }

    var body: some View {
        board
            .toolbar { if isActive { toolbarItems } }
            .focusedSceneValue(\.subtitleActions, isActive ? actions : nil)
            .focusedSceneValue(\.exportSession, isActive && model.entryCount > 0
                               ? ExportAction(key: "board", perform: exportBoard) : nil)
            .confirmationDialog(t("ux.clear.title"), isPresented: $confirmsClear,
                                titleVisibility: .visible) {
                Button(t("subtitles.clear"), role: .destructive) {
                    model.clearEntries()
                    isFollowingLatest = true
                }
                .disabled(model.isFinishing)
                .accessibilityIdentifier("transcript.confirmClear")
                Button(t("ux.cancel"), role: .cancel) { }
                    .accessibilityIdentifier("transcript.cancelClear")
            } message: {
                Text(t("ux.clear.message"))
            }
            .task(id: model.sourceBundleID) {
                let bundleID = model.sourceBundleID
                sourceIcon = nil
                sourceName = bundleID
                let identity = await Task.detached(priority: .utility) {
                    // The FaceTime audio service has no app bundle of its own.
                    let appID = bundleID == "com.apple.avconferenced"
                        ? "com.apple.FaceTime" : bundleID
                    let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: appID)
                    let name = url.map {
                        FileManager.default.displayName(atPath: $0.path)
                            .replacingOccurrences(of: ".app", with: "")
                    } ?? (bundleID == "com.apple.avconferenced" ? "FaceTime" : bundleID)
                    return (name, url)
                }.value
                guard !Task.isCancelled else { return }
                sourceName = identity.0
                // Resolve once per source change, never during streaming body updates.
                sourceIcon = identity.1.map { NSWorkspace.shared.icon(forFile: $0.path) }
            }
            .onChange(of: isActive) { _, active in
                if !active {
                    model.setHoldsOriginal(false, source: .button)
                    model.setHoldsOriginal(false, source: .accessibility)
                }
            }
            .onDisappear {
                copyFeedbackTask?.cancel()
                model.setHoldsOriginal(false, source: .accessibility)
            }
    }

    // MARK: - actions

    /// What the menu bar can do to the board. The toolbar's buttons call the
    /// same functions, so a menu command and its button never disagree.
    private var actions: SubtitleActions {
        SubtitleActions(
            canEdit: model.entryCount > 0,
            isFollowingLatest: isFollowingLatest,
            copyAll: copyAll,
            requestClear: { confirmsClear = true },
            jumpToLatest: { jumpRequest += 1 },
            showSetup: { isShowingSetup = true },
            showAudioRouting: { isShowingAudio = true }
        )
    }

    private func exportBoard() {
        guard let record = model.boardRecord else { return }
        ExportPanel.present(record)
    }

    private func copyAll() {
        guard model.entryCount > 0 else { return }
        let board = NSPasteboard.general
        board.clearContents()
        guard board.setString(model.transcriptText, forType: .string) else { return }
        didCopy = true
        copyFeedbackTask?.cancel()
        copyFeedbackTask = Task {
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            didCopy = false
        }
    }

    // MARK: - header

    /// One bar: what the session is, and the button that starts it.
    ///
    /// It floats over the board in a `safeAreaBar` rather than sitting in
    /// the window toolbar, because Start is the app's primary control during
    /// a call and the toolbar is where macOS puts things you reach for
    /// occasionally.
    ///
    /// The session's controls are glass — they are the control layer, and
    /// the board scrolls under them — grouped in one container so adjacent
    /// buttons blend and morph as Skip appears and disappears, instead of
    /// each sampling the words behind it separately.
    private var header: some View {
        HStack(spacing: Theme.spacing12) {
            SessionSummaryButton(model: model, isPresented: $isShowingSetup)

            Spacer(minLength: Theme.spacing8)

            // Skip gives up its title first when the window is too narrow.
            ViewThatFits(in: .horizontal) {
                sessionControls(compactSkip: false)
                sessionControls(compactSkip: true)
            }
        }
        .padding(.horizontal, 24)
        .padding(.top, 16)
        .padding(.bottom, 4)
    }

    private func sessionControls(compactSkip: Bool) -> some View {
        GlassEffectContainer(spacing: Theme.spacing8) {
            HStack(spacing: Theme.spacing8) {
                if model.mode == .translate {
                    AgentButton(model: model)
                }
                AudioRoutingButton(model: model, isPresented: $isShowingAudio)

                if model.isRunning, model.mode == .translate {
                    Button {
                        model.interruptTranslation()
                    } label: {
                        if compactSkip {
                            Label(t("audio.skipSpeech"), systemImage: "forward.end")
                                .labelStyle(.iconOnly)
                        } else {
                            Label(t("audio.skipSpeech"), systemImage: "forward.end")
                        }
                    }
                    .buttonStyle(.glass)
                    .help(t("audio.skipSpeech.help") + " (⌥⌘→)")
                    .transition(.opacity)
                }
                if model.canHoldOriginal {
                    HoldOriginalButton(model: model)
                        .transition(.opacity)
                }
                if model.isFinishing {
                    ProgressView().controlSize(.small).accessibilityLabel(t("status.finishing"))
                }
                TransportButton(isRunning: model.isRunning) {
                    if model.isRunning { model.finishAndStop() } else { model.start() }
                }
                .disabled(model.isFinishing)
            }
        }
        .animation(Theme.settle, value: model.isRunning)
        .animation(Theme.settle, value: model.canHoldOriginal)
    }

    @ToolbarContentBuilder
    private var toolbarItems: some ToolbarContent {
        // Pushes the reading controls to the trailing edge, away from the
        // pane switcher: navigation on one side, actions on the other.
        ToolbarSpacer(.flexible, placement: .primaryAction)
        ToolbarItemGroup(placement: .primaryAction) {
            // Reading controls, grouped into one menu rather than spread
            // across the toolbar: they are set once and then left alone, so
            // they should not each hold a permanent button beside the two
            // actions that are used repeatedly.
            DisplayMenu(model: model)

            Button(action: copyAll) {
                Label(t(didCopy ? "ux.copied" : "subtitles.copyAll"),
                      systemImage: didCopy ? "checkmark" : "document.on.document")
            }
            .disabled(model.entryCount == 0)
            .help(t(didCopy ? "ux.copied" : "subtitles.copyAll") + " (⇧⌘C)")
            // Symbol swap rather than a cut, so the confirmation reads as the
            // same button answering rather than a different one appearing.
            .contentTransition(.symbolEffect(.replace))
            .accessibilityIdentifier("transcript.copy")

            Button(action: exportBoard) {
                Label(t("export.menu"), systemImage: "square.and.arrow.up")
            }
            .disabled(model.entryCount == 0)
            .help(t("export.help") + " (⇧⌘E)")
            .accessibilityIdentifier("transcript.export")

            Button {
                confirmsClear = true
            } label: {
                Label(t("subtitles.clear"), systemImage: "eraser")
            }
            .disabled(model.entryCount == 0 || model.isFinishing)
            .help(t("subtitles.clear"))
            .accessibilityIdentifier("transcript.clear")
        }
    }

    // MARK: - list

    /// The line length the board is laid out to, which follows the reader's
    /// chosen text size rather than being one number for all four.
    private var measure: CGFloat {
        Theme.transcriptMeasure(for: model.transcriptSize.primary)
    }

    private var transcriptList: some View {
        // The lane offset depends on how much width the board actually got,
        // which only the layout knows. Read once here, around the list,
        // rather than per row: it is the same value for every turn, and the
        // board redraws many times a second while text streams in.
        GeometryReader { geometry in
            let board = min(geometry.size.width, Theme.boardMaxWidth)
            transcriptScroll(gutter: Theme.gutter(boardWidth: board))
        }
    }

    private func transcriptScroll(gutter: CGFloat) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: Theme.spacing8) {
                    // The rows are their own view so that what they read is
                    // all that redraws them. Inline, the list sat in this
                    // view's body, which also reads the session status, the
                    // speaking flag, the copy feedback and the follow state —
                    // and each of those changing rebuilt the row list and
                    // diffed every turn on the board.
                    BoardRows(model: model, measure: measure)
                    Color.clear.frame(height: 1).id(tailID)
                }
                // The gutter opens up with the window. A fixed 20 pt is a
                // reasonable margin at the minimum size and a hairline at
                // 1400, where it left the first turn apparently touching the
                // window's edge while the opposite lane had room to spare.
                .padding(.horizontal, gutter)
                .padding(.vertical, Theme.spacing20)
                // The board follows the window up to a cap, then centres in
                // what is left over.
                //
                // Both frames are needed, and in this order: the first caps
                // the board, the second claims the window's full width so the
                // capped board has something to centre within. A `maxWidth`
                // frame only positions its own content; on its own it leaves
                // the board against the leading edge.
                .frame(maxWidth: Theme.boardMaxWidth, alignment: .center)
                .frame(maxWidth: .infinity, alignment: .center)
            }
            .scrollContentBackground(.hidden)
            // Keep the latest words in view when the log changes the board's
            // height, without moving anyone reading further up the transcript.
            .onGeometryChange(for: CGFloat.self) { $0.size.height.rounded() } action: { old, new in
                guard new < old, isFollowingLatest, !isUserScrolling, model.entryCount > 0 else { return }
                proxy.scrollTo(tailID, anchor: .bottom)
            }
            .overlay {
                if model.entryCount == 0 {
                    EmptyState(
                        status: model.status,
                        mode: model.mode,
                        scope: model.scope
                    )
                    // The placeholder is a sign, not a surface: left hit-
                    // testable it sat over the full scroll area and ate the
                    // scroll and text-selection the board underneath expects
                    // the moment the first card arrives.
                    .allowsHitTesting(false)
                    .transition(.opacity)
                }
            }
            .animation(Theme.settle, value: model.entryCount == 0)
            // Scrolling back during a live call silently stops the board
            // following the newest line — correct, but until now there was no
            // way back except dragging to the bottom by hand, and on a board
            // still growing several times a second that is a moving target.
            .overlay(alignment: .bottom) {
                if !isFollowingLatest, model.entryCount > 0 {
                    JumpToLatestButton { jumpRequest += 1 }
                    .padding(.bottom, 12)
                    .transition(
                        reduceMotion
                            ? .opacity
                            : .move(edge: .bottom).combined(with: .opacity)
                    )
                }
            }
            .animation(Theme.arrive, value: isFollowingLatest)
            .onChange(of: jumpRequest) { _, _ in
                isFollowingLatest = true
                withAnimation(Theme.settle) {
                    proxy.scrollTo(tailID, anchor: .bottom)
                }
            }
            .onAppear {
                if isFollowingLatest { proxy.scrollTo(tailID, anchor: .bottom) }
            }
            .onChange(of: model.entries.last?.id) { _, id in
                guard id != nil, isFollowingLatest else { return }
                proxy.scrollTo(tailID, anchor: .bottom)
            }
            // The in-progress card grows as text streams in; following its
            // height keeps the newest words off the bottom edge.
            //
            // Driven off a coalesced tick rather than off the text itself:
            // the deltas arrive several times a second and each `scrollTo`
            // forces a layout pass over the list, so following them one for
            // one spent more time scrolling than drawing. The model raises
            // this at most once per frame's worth of deltas, which is as
            // often as the scroll position can actually change on screen.
            //
            // Read in a zero-size child, not here: a tick lands on every batch
            // of streamed text, and read in this body it re-ran the whole
            // board view that often just to issue one scroll.
            .background {
                LiveTextFollower(model: model, isFollowing: isFollowingLatest) {
                    proxy.scrollTo(tailID, anchor: .bottom)
                }
            }
            .onScrollGeometryChange(for: Bool.self) { geometry in
                geometry.contentSize.height <= geometry.containerSize.height
                    || geometry.visibleRect.maxY >= geometry.contentSize.height - 24
            } action: { _, isAtBottom in
                if isAtBottom && !isUserScrolling { isFollowingLatest = true }
            }
            .onScrollPhaseChange { _, phase, context in
                if phase == .tracking || phase == .interacting {
                    isUserScrolling = true
                    isFollowingLatest = false
                } else if phase == .idle {
                    isUserScrolling = false
                    let geometry = context.geometry
                    isFollowingLatest = geometry.contentSize.height
                        <= geometry.containerSize.height
                        || geometry.visibleRect.maxY
                            >= geometry.contentSize.height - 24
                }
            }
        }
    }
}

// MARK: - rows

/// The board's turns.
///
/// Reads only what decides which rows exist and how they are set — the
/// visible turns, the text size and the display switches. A streaming word
/// reaches none of these: it is read by the one `EntryCard` it lands in.
private struct BoardRows: View {
    let model: SubtitleModel
    let measure: CGFloat

    var body: some View {
        // Turns within a run sit close; a new speaker gets air. The rhythm is
        // what groups the board, now that no card border does it.
        ForEach(model.visibleEntries) { row in
            EntryCard(
                entry: row.entry,
                showsTranslation: model.runningMode == .translate,
                size: model.transcriptSize,
                showsTime: model.showsTimestamps,
                showsSource: model.showsSourceText,
                continuesRun: row.continuesRun,
                measure: measure
            )
                .id(row.id)
                // A turn that starts a new speaker's run gets the air; one
                // continuing a run stays tight against the card above, so the
                // board groups visually the way the conversation did.
                .padding(.top, row.startsNewSpeaker ? Theme.spacing16 : 0)
                // Cards fade in where they sit rather than sweeping in from
                // their lane's edge: on a surface that gains a line every few
                // seconds, motion reads as the board twitching.
                .transition(.opacity)
        }
    }
}

/// Keeps the newest words in view while the live card grows.
///
/// Nothing to draw; it exists so the coalesced scroll tick is observed here,
/// and only this empty view re-evaluates when it moves.
private struct LiveTextFollower: View {
    let model: SubtitleModel
    let isFollowing: Bool
    let scrollToTail: () -> Void

    var body: some View {
        Color.clear
            .onChange(of: model.scrollTick) { _, _ in
                guard isFollowing, !model.entries.isEmpty else { return }
                scrollToTail()
            }
            .accessibilityHidden(true)
    }
}

// MARK: - follow

/// Returns the board to the newest line after the reader has scrolled back.
///
/// A floating control rather than a bar: it exists only while the board is not
/// following, and it sits over the transcript instead of taking a permanent
/// strip from it.
private struct JumpToLatestButton: View {
    let action: () -> Void

    var body: some View {
        // The system's glass button: it floats over the words, reacts to the
        // pointer, and turns opaque on its own under Reduce Transparency.
        Button(action: action) {
            Label(t("subtitles.jumpToLatest"), systemImage: "arrow.down")
                .font(.App.label)
        }
        .buttonStyle(.glass)
        .controlSize(.large)
        .help(t("subtitles.jumpToLatest") + " (⌘↓)")
    }
}

/// Speaks untranslated for as long as it is pressed. Icon only: the header
/// is already full at the window's minimum width.
private struct HoldOriginalButton: View {
    let model: SubtitleModel
    /// Gesture state rather than `onEnded`, which a cancelled press skips.
    @GestureState private var isPressed = false
    @Environment(\.appearsActive) private var appearsActive

    var body: some View {
        Button { } label: {
            Label(t("audio.holdOriginal"), systemImage: model.holdsOriginal ? "mic.fill" : "mic")
                .labelStyle(.iconOnly)
        }
        .buttonStyle(.glass)
        .simultaneousGesture(
            DragGesture(minimumDistance: 0).updating($isPressed) { _, pressed, _ in pressed = true }
        )
        .onChange(of: isPressed) { _, pressed in model.setHoldsOriginal(pressed) }
        .onChange(of: appearsActive) { _, active in
            if !active { model.setHoldsOriginal(false, source: .button) }
        }
        .help(t("audio.holdOriginal") + (model.holdShortcut.symbols.map { " (\($0))" } ?? ""))
        // Assistive technologies can press but not hold, so there it toggles.
        .accessibilityAction {
            model.setHoldsOriginal(!model.accessibilityHoldsOriginal, source: .accessibility)
        }
        .onDisappear { model.setHoldsOriginal(false, source: .button) }
        .accessibilityIdentifier("session.holdOriginal")
    }
}

private struct AudioRoutingButton: View {
    @Bindable var model: SubtitleModel
    @Binding var isPresented: Bool

    var body: some View {
        Button {
            isPresented.toggle()
        } label: {
            Label(t("settings.tab.voice"), systemImage: "speaker.wave.2")
        }
        .buttonStyle(.glass)
        .help(t("menu.session.audio") + " (⇧⌘A)")
        .popover(isPresented: $isPresented, arrowEdge: .top) {
            // A height the popover may shrink below rather than one it must
            // have: five sections of routing is taller than a laptop screen
            // leaves above the header on 13-inch hardware, and a fixed 620
            // there clipped the last section instead of scrolling to it.
            AudioRoutingSettings(model: model)
                .frame(width: 520)
                .frame(minHeight: 420, idealHeight: 620, maxHeight: 620)
        }
    }
}

// MARK: - display

/// How the board is read: text size, timestamps, and whether the source line
/// is kept under a translation.
///
/// Unlike the header's controls these stay live mid-call — they change nothing
/// about the session, only what is drawn from it, and the moment someone wants
/// larger text is usually the moment a line is already streaming in.
private struct DisplayMenu: View {
    @Bindable var model: SubtitleModel

    var body: some View {
        Menu {
            Picker(t("display.size"), selection: $model.transcriptSize) {
                ForEach(SubtitleModel.TranscriptSize.allCases) { size in
                    Text(size.label).tag(size)
                }
            }
            .pickerStyle(.inline)

            Divider()

            Toggle(t("display.timestamps"), isOn: $model.showsTimestamps)

            // Nothing to hide while transcribing: the source line is the only
            // line, so the switch would blank the board.
            Toggle(t("display.sourceText"), isOn: $model.showsSourceText)
                .disabled(model.runningMode == .transcribe)
        } label: {
            Label(t("display.menu"), systemImage: "textformat.size")
        }
        // Icon-only: the header below already runs to the window's minimum
        // width, and a labelled menu here is what pushes the toolbar into its
        // overflow chevron — taking Start with it, which is the one control
        // that must never need a resize to reach.
        .labelStyle(.iconOnly)
        .menuIndicator(.hidden)
        .help(t("display.menu.help"))
    }
}

// MARK: - transport

private struct TransportButton: View {
    let isRunning: Bool
    let action: () -> Void

    var body: some View {
        Group {
            // The window's one prominent action is Start; once running, Stop
            // steps back to plain glass so the board, not the button, is what
            // the eye returns to during a call.
            if isRunning {
                Button(action: action) { label }
                    .buttonStyle(.glass)
            } else {
                Button(action: action) { label }
                    .buttonStyle(.glassProminent)
            }
        }
        .controlSize(.large)
        // ⌘↩ lives on the Session menu, which is where it is discoverable.
        .help((isRunning ? t("menu.session.stop") : t("menu.session.start")) + " (⌘↩)")
        .accessibilityIdentifier("session.transport")
    }

    private var label: some View {
        Label(isRunning ? t("subtitles.stop") : t("subtitles.start"),
              systemImage: isRunning ? "stop.fill" : "play.fill")
            .font(.App.label)
            .frame(minWidth: 54)
    }
}

// The seeded previews call into a DEBUG-only helper on the model, so they
// have to be compiled out of a release build alongside it.
#if DEBUG
#Preview("Translating") {
    let model = SubtitleModel()
    model.seedSampleBoard()
    return SubtitleView(model: model)
        .background { AppCanvas() }
        .frame(width: 900, height: 620)
}

#Preview("Transcribing") {
    let model = SubtitleModel()
    model.seedSampleBoard(mode: .transcribe)
    return SubtitleView(model: model)
        .background { AppCanvas() }
        .frame(width: 900, height: 620)
}

/// The largest size against the narrowest window the app allows: the two ends
/// the measure and the lane indent have to survive together.
#Preview("Extra large, narrow") {
    let model = SubtitleModel()
    model.seedSampleBoard()
    model.transcriptSize = .extraLarge
    return SubtitleView(model: model)
        .background { AppCanvas() }
        .frame(width: 720, height: 620)
}

// No preview for the accessibility surfaces: `accessibilityReduceMotion`,
// `accessibilityReduceTransparency` and `colorSchemeContrast` are all
// read-only environment values derived from the system, so a preview cannot
// inject them. The opaque fallbacks are checked by turning "Reduce motion",
// "Reduce transparency" and "Increase contrast" on in System Settings ›
// Accessibility › Display with the app running.

#endif

#Preview("Empty") {
    SubtitleView(model: SubtitleModel())
        .background { AppCanvas() }
        .frame(width: 720, height: 520)
}
