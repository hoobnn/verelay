import AppKit
import AVFoundation
import Foundation
import Observation
import Synchronization

/// Drives the subtitle view: owns the call session and the translation sockets,
/// and turns their callbacks into observable state.
///
/// A call has two sides, and each gets its own socket. The far end is captured
/// from the process tap and translated into the user's language; the user is
/// captured from the microphone and translated into the far end's. The two are
/// symmetric except in what happens to the result — the far end's translation
/// is only ever read, while the user's can also be spoken back out (see
/// `TranslationPlayer`).
///
/// Everything below the model runs on Core Audio and URLSession threads, so
/// every callback hops to the main actor before touching published state. The
/// CLI did the same job with a repainted terminal block; here the "live region"
/// is just the last entry of `entries`.
@MainActor
@Observable
final class SubtitleModel {
    /// Where finished boards are kept. See `persistBoard`.
    let history: SessionHistory

    /// A model built without a history directory keeps its sessions in memory
    /// only, which is what tests and previews get: nothing they do may land
    /// in the real app's history.
    init(history: SessionHistory? = nil, agent: CallAgent? = nil) {
        self.history = history ?? SessionHistory(directory: nil)
        self.agent = agent ?? CallAgent()
        observeBoard()
        // Quitting mid-call calls no `stop()`, so the last few seconds of the
        // board would otherwise never reach the disk.
        terminationObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.stop()
                self.history.flush()
                self.endRecording()
            }
        }
    }

    @ObservationIgnored private var terminationObserver: (any NSObjectProtocol)?

    isolated deinit {
        if let terminationObserver { NotificationCenter.default.removeObserver(terminationObserver) }
        autosaveTask?.cancel()
        finishingTask?.cancel()
        finishDeadline?.cancel()
    }

    private var board = SubtitleBoard(mode: Defaults.mode)

    private func observeBoard() {
        board.onChange = { [weak self] in self?.noteBoardChanged() }
        board.onNotice = { [weak self] in self?.audioNotice = $0 }
    }

    var entries: [Entry] { board.entries }
    var visibleEntries: [VisibleEntry] { board.visibleEntries }
    var entryCount: Int { board.entryCount }
    var scrollTick: Int { board.scrollTick }

    private var currentStatus: Status = .idle
    private var startupErrorKey: String?
    private(set) var status: Status {
        get { startupErrorKey.map { .failed(t($0)) } ?? currentStatus }
        set { startupErrorKey = nil; currentStatus = newValue }
    }
    private(set) var callState: CallState = .idle
    private(set) var isRunning = false
    private(set) var isFinishing = false
    @ObservationIgnored private var readyLanes = Set<Direction>()
    @ObservationIgnored private var capturingLanes = Set<Direction>()
    @ObservationIgnored private var finishingTask: Task<Void, Never>?
    @ObservationIgnored private var finishDeadline: Task<Void, Never>?

    /// The mode the entries on the board were produced under, which is not
    /// necessarily the one `mode` now holds: the board outlives the session,
    /// and the preference can be changed once it has stopped.
    ///
    /// Views read this rather than `mode` when laying out an entry, so a board
    /// of transcripts does not start reserving room for translations the
    /// moment the user flips the picker back.
    private(set) var runningMode: SessionMode {
        get { board.mode }
        set { board.mode = newValue }
    }

    /// True while synthesised speech of our own translation is being played.
    /// Surfaced so the UI can show that the far end is currently hearing the
    /// translation rather than us.
    private(set) var isSpeaking = false

    /// Where the synthesised translation of our own speech is played. Empty
    /// means it is not played at all — subtitles only.
    ///
    /// Pointed at a loopback device that is *also* the system default input,
    /// this is what puts the translation on the call. That is the only setting
    /// in the app the user cannot be spared: the app can enumerate devices, but
    /// only the user knows which one they wired into the call.
    var outputDeviceUID = Defaults.outputDeviceUID {
        didSet { Defaults.outputDeviceUID = outputDeviceUID }
    }

    /// Which device our own speech is captured from. Empty follows the system
    /// default input.
    ///
    /// Worth setting precisely when `outputDeviceUID` points at a loopback
    /// device: that device is then the system default input, so following the
    /// default would capture our own synthesised translation instead of us.
    /// Naming the real microphone here is what makes the two coexist.
    var inputDeviceUID = Defaults.inputDeviceUID {
        didSet { Defaults.inputDeviceUID = inputDeviceUID }
    }

    /// The app/process whose rendered audio is tapped. Stored by bundle id so
    /// it survives both app and Core Audio process relaunches.
    var sourceBundleID = Defaults.sourceBundleID {
        didSet { Defaults.sourceBundleID = sourceBundleID }
    }

    /// Output used for the selected app's original and translated audio. Empty
    /// follows the current system default output.
    var remoteOutputDeviceUID = Defaults.remoteOutputDeviceUID {
        didSet { Defaults.remoteOutputDeviceUID = remoteOutputDeviceUID }
    }

    /// The four gains are live controls, not session settings: someone
    /// reaching for a volume slider is reacting to what they are hearing right
    /// now, so each change is pushed straight at the running engine rather
    /// than only stored for the next session.
    ///
    /// Each `didSet` hands the engine *only* the value that just changed, via
    /// a mirror kept outside observation. Reading the sibling properties back
    /// here instead would register an observable read inside the write that
    /// SwiftUI is still performing, and the slider's next render would write
    /// again — an invalidation loop that hangs the window on first layout.
    var ducksOriginal = Defaults.ducksOriginal {
        didSet { Defaults.ducksOriginal = ducksOriginal }
    }

    /// Keeps what we hear of the far end out of our own microphone's stream.
    var cancelsEcho = Defaults.cancelsEcho {
        didSet { Defaults.cancelsEcho = cancelsEcho }
    }

    var remoteOriginalVolume = Defaults.remoteOriginalVolume {
        didSet {
            let gain = Self.clampedVolume(remoteOriginalVolume)
            Defaults.remoteOriginalVolume = gain
            if gain == 0, gains.remoteOriginal > 0 {
                unmutedVolumes[\.remoteOriginalVolume] = gains.remoteOriginal
            }
            gains.remoteOriginal = gain
            applyRemoteVolumes()
        }
    }

    var remoteTranslationVolume = Defaults.remoteTranslationVolume {
        didSet {
            let gain = Self.clampedVolume(remoteTranslationVolume)
            Defaults.remoteTranslationVolume = gain
            if gain == 0, gains.remoteTranslation > 0 {
                unmutedVolumes[\.remoteTranslationVolume] = gains.remoteTranslation
            }
            gains.remoteTranslation = gain
            applyRemoteVolumes()
            requestSpeechIfUnmuted(.remote, gain: gain)
        }
    }

    var localOriginalVolume = Defaults.localOriginalVolume {
        didSet {
            let gain = Self.clampedVolume(localOriginalVolume)
            Defaults.localOriginalVolume = gain
            if gain == 0, gains.localOriginal > 0 {
                unmutedVolumes[\.localOriginalVolume] = gains.localOriginal
            }
            gains.localOriginal = gain
            applyLocalVolumes()
        }
    }

    var localTranslationVolume = Defaults.localTranslationVolume {
        didSet {
            let gain = Self.clampedVolume(localTranslationVolume)
            Defaults.localTranslationVolume = gain
            if gain == 0, gains.localTranslation > 0 {
                unmutedVolumes[\.localTranslationVolume] = gains.localTranslation
            }
            gains.localTranslation = gain
            agent.isOutputMuted = gain == 0
            applyLocalVolumes()
            requestSpeechIfUnmuted(.local, gain: gain)
            // Muted, the agent would go on answering into silence: muting
            // the far end's output is taking the call over.
            if gain == 0 {
                if agent.phase.isActive { audioNotice = t("agent.outputMuted") }
                agent.noteLocalSpeech()
            }
        }
    }

    /// A plain, unobserved mirror of the four gains. It exists so the apply
    /// path below never touches an observable property — see the note above.
    private struct Gains {
        var remoteOriginal = SubtitleModel.clampedVolume(Defaults.remoteOriginalVolume)
        var remoteTranslation = SubtitleModel.clampedVolume(Defaults.remoteTranslationVolume)
        var localOriginal = SubtitleModel.clampedVolume(Defaults.localOriginalVolume)
        var localTranslation = SubtitleModel.clampedVolume(Defaults.localTranslationVolume)
    }

    @ObservationIgnored private var gains = Gains()
    @ObservationIgnored private var unmutedVolumes: [ReferenceWritableKeyPath<SubtitleModel, Double>: Double] = [:]

    /// All windows and sliders share the last audible gain of each lane.
    func toggleMute(_ channel: ReferenceWritableKeyPath<SubtitleModel, Double>) {
        self[keyPath: channel] = self[keyPath: channel] > 0 ? 0 : (unmutedVolumes[channel] ?? 1)
    }

    func feedbackRisk(
        inputs: [AudioInputDevice], outputs: [AudioOutputDevice],
        defaultInput: AudioInputDevice?, defaultOutput: AudioOutputDevice?
    ) -> Bool {
        guard scope.captures(.local) else { return false }
        let input = inputDeviceUID.isEmpty ? defaultInput : inputs.first { $0.uid == inputDeviceUID }
        let local = outputDeviceUID.isEmpty ? nil : outputs.first { $0.uid == outputDeviceUID }
        let remote = remoteOutputDeviceUID.isEmpty ? defaultOutput : outputs.first { $0.uid == remoteOutputDeviceUID }
        return AudioRoutePolicy.feedsOwnOutput(
            input: input, outputs: [local, scope.captures(.remote) ? remote : nil]
        )
    }

    private func applyRemoteVolumes() {
        // While the source app was left unmuted this lane must stay silent —
        // see `replaysRemoteOriginal`. Outside a session it is `true`, so a
        // slider moved before Start is simply remembered.
        remotePlaybackPath.setVolumes(
            original: Float(replaysRemoteOriginal ? gains.remoteOriginal : 0),
            translation: Float(gains.remoteTranslation)
        )
    }

    private func applyLocalVolumes() {
        // Held, our voice has to be heard even if its slider is down.
        localPlaybackPath.setVolumes(
            original: Float(gains.localOriginal),
            translation: Float(gains.localTranslation),
            holdsTranslation: holdsOriginal
        )
    }

    // MARK: - hold to speak untranslated

    /// True while the user holds the key or button that puts their own voice
    /// on the call instead of its translation.
    enum HoldSource: Hashable { case button, shortcut, accessibility }
    private var heldSources: Set<HoldSource> = []
    var holdsOriginal: Bool { !heldSources.isEmpty }
    var accessibilityHoldsOriginal: Bool { heldSources.contains(.accessibility) }

    // An output can disappear while the user is still holding the key.
    // Keep its release handler and the upload gate alive through a rebuild.
    private var holdRouteAvailable = false
    var canHoldOriginal: Bool { holdRouteAvailable || holdsOriginal }

    private func updateHoldRoute(available: Bool) {
        let wasEnabled = canHoldOriginal
        holdRouteAvailable = available
        if !canHoldOriginal { holdHotKey.unregister() }
        else if !wasEnabled { registerHoldShortcut() }
    }

    private func endOriginalHold() {
        holdHotKey.unregister()
        holdRouteAvailable = false
        heldSources.removeAll()
        agent.isOriginalHeld = false
        uplinkPath.withholdSpeech(false)
        applyLocalVolumes()
    }

    var holdShortcut = Defaults.holdShortcut {
        didSet {
            guard holdShortcut != oldValue else { return }
            Defaults.holdShortcut = holdShortcut
            if canHoldOriginal { registerHoldShortcut() }
        }
    }

    @ObservationIgnored private let holdHotKey = HoldHotKey()

    /// Speech withheld here is never translated, so nothing of it can arrive
    /// late; a translation of what was said before is held back meanwhile
    /// and plays on afterwards.
    func setHoldsOriginal(_ holds: Bool, source: HoldSource = .button) {
        guard canHoldOriginal || !holds else { return }
        let wasHeld = holdsOriginal
        if holds { heldSources.insert(source) } else { heldSources.remove(source) }
        guard holdsOriginal != wasHeld else { return }
        if !canHoldOriginal { holdHotKey.unregister() }
        agent.isOriginalHeld = holdsOriginal
        uplinkPath.withholdSpeech(holdsOriginal)
        applyLocalVolumes()
        // The agent recognises us taking the floor from the transcript,
        // which this speech never gets.
        if holds { agent.noteLocalSpeech() }
    }

    private func registerHoldShortcut() {
        setHoldsOriginal(false, source: .shortcut)
        guard canHoldOriginal else { return }
        let registered = holdHotKey.register(holdShortcut) { [weak self] isDown in
            self?.setHoldsOriginal(isDown, source: .shortcut)
        }
        if !registered { audioNotice = t("audio.holdOriginal.shortcut.failed") }
    }

    /// Sides whose route could play translated speech but whose translation
    /// volume was zero at start, so the socket was opened text-only.
    ///
    /// Synthesised speech is the most expensive thing the service returns,
    /// and at zero volume nobody hears it. The catch is that the service
    /// rejects a second `session.update` once a session is under way
    /// (measured: "session already started"), so turning the volume back up
    /// has to reopen the session to ask for audio again.
    @ObservationIgnored private var textOnlyLanes: Set<Direction> = []
    @ObservationIgnored private var speechRequestTask: Task<Void, Never>?

    private func requestSpeechIfUnmuted(_ direction: Direction, gain: Double) {
        guard gain > 0, textOnlyLanes.contains(direction) else { return }
        // Debounced: a slider dragged up from zero writes many values, and
        // only the one it settles on should cost a reopen.
        speechRequestTask?.cancel()
        speechRequestTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(800))
            guard !Task.isCancelled, let self, self.isRunning,
                  !self.textOnlyLanes.isDisjoint(with: self.unmutedLanes) else { return }
            BridgeLog.audio.notice("translation volume raised from zero; reopening to request speech")
            self.stop(preserveRouteWatcher: true)
            self.start(preserveTranscript: true)
        }
    }

    private var unmutedLanes: Set<Direction> {
        var lanes: Set<Direction> = []
        if gains.remoteTranslation > 0 { lanes.insert(.remote) }
        if gains.localTranslation > 0 { lanes.insert(.local) }
        return lanes
    }

    private static func clampedVolume(_ value: Double) -> Double {
        min(max(value, 0), 2)
    }

    /// Whether each translated voice follows its input speaker. Our own side
    /// clones once; the selected app can contain several speakers, so its
    /// voice is refreshed for each reply.
    var clonesVoice = Defaults.clonesVoice {
        didSet { Defaults.clonesVoice = clonesVoice }
    }

    /// The translation options outlive the session: a user who subtitles
    /// Japanese calls should not re-pick Japanese at every launch. They are
    /// small, non-secret preferences, so they live in defaults — the keychain
    /// holds the credentials and nothing else.
    ///
    /// Our language: what the far end gets translated *into*, and the language
    /// we are assumed to speak.
    ///
    /// A pick here is honoured as written. If it collides with the far end's
    /// language the far end takes the language this side just vacated, which is
    /// the swap the user would otherwise have done by hand — "I speak Japanese"
    /// when they were down as Japanese can only mean the pair was the wrong way
    /// round.
    ///
    /// That rewriting only applies while translating. Transcription has
    /// nothing to translate into, so two sides on the same language is a call
    /// between two speakers of it, and swapping would be undoing a deliberate
    /// choice.
    var myLanguage = Defaults.myLanguage {
        didSet {
            guard myLanguage != oldValue else { return }
            Defaults.myLanguage = myLanguage
            guard !isSwapping, translates, myLanguage == theirLanguage else { return }
            theirLanguage = oldValue
        }
    }

    /// The far end's language: what we get translated *into*, and the language
    /// they are assumed to speak.
    ///
    /// Both languages are always known, which is what makes the app a single
    /// two-field setup: with the pair in hand, both directions are fully
    /// determined and neither needs a switch of its own. Auto-detect used to be
    /// allowed here and bought nothing — it only made the reverse direction
    /// impossible, since there was then no language to translate into.
    var theirLanguage = Defaults.theirLanguage {
        didSet {
            guard theirLanguage != oldValue else { return }
            Defaults.theirLanguage = theirLanguage
            guard !isSwapping, translates, theirLanguage == myLanguage else { return }
            myLanguage = oldValue
        }
    }

    /// Swaps the two sides in one step.
    ///
    /// Done as two plain assignments this would pass through a state where both
    /// sides read the same language, tripping the collision rule above and
    /// leaving the pair somewhere the user did not ask for. The flag suspends
    /// that rule for the duration: a swap is a complete edit, never a
    /// half-finished one, so it needs no correcting.
    func swapLanguages() {
        let mine = myLanguage
        isSwapping = true
        myLanguage = theirLanguage
        theirLanguage = mine
        isSwapping = false
    }

    /// True only inside `swapLanguages()`. See the collision rule above.
    @ObservationIgnored private var isSwapping = false

    /// Puts the pair back to the one a fresh install starts from. Reachable
    /// from Settings because a pair can have been stored wrong by an older
    /// build, and correcting it one side at a time runs into the collision rule
    /// — the half-edited state is exactly what that rule rewrites.
    func resetLanguagesToDefault() {
        isSwapping = true
        myLanguage = Defaults.initialMyLanguage
        theirLanguage = Defaults.initialTheirLanguage
        isSwapping = false
    }

    /// Whether the pair is already the default one, so the reset control can
    /// say there is nothing to undo.
    var usesDefaultLanguagePair: Bool {
        myLanguage == Defaults.initialMyLanguage
            && theirLanguage == Defaults.initialTheirLanguage
    }

    /// Whether the session translates or only writes down what it hears.
    ///
    /// Stored like the language pair and for the same reason: someone who
    /// takes notes on calls rather than translating them is doing it again
    /// next launch.
    ///
    /// Switching to transcription does not rewrite the pair. The two
    /// languages stay exactly as they were, keep pinning ASR to a known
    /// language on each side, and are still there when the user switches
    /// back.
    var mode = Defaults.mode {
        didSet {
            guard mode != oldValue else { return }
            Defaults.mode = mode
            // Transcription allows a pair the other mode cannot run on, so
            // coming back from it can land on two identical languages. Left
            // alone that is a start that fails with an error the user has no
            // obvious way to clear — the pickers would both have to move, and
            // moving one trips the collision rule. Give the far end back the
            // language it had before the pair collapsed.
            guard translates, myLanguage == theirLanguage else { return }
            theirLanguage = myLanguage == Defaults.initialTheirLanguage
                ? Defaults.initialMyLanguage
                : Defaults.initialTheirLanguage
        }
    }

    /// Whether the current mode asks the service for a translation at all.
    var translates: Bool { mode == .translate }

    /// Which sides are captured. Stored for the same reason as the mode:
    /// someone who only ever subtitles the far end is doing it again next
    /// launch.
    var scope = Defaults.scope {
        didSet {
            guard scope != oldValue else { return }
            Defaults.scope = scope
        }
    }

    /// How large the subtitle text is set. A reading preference, not a session
    /// one, so unlike the mode and the pair it stays editable mid-call: the
    /// moment someone wants it bigger is the moment they are straining to read
    /// a live line.
    var transcriptSize = Defaults.transcriptSize {
        didSet {
            guard transcriptSize != oldValue else { return }
            Defaults.transcriptSize = transcriptSize
        }
    }

    /// Whether each card carries the time its utterance began.
    ///
    /// On by default: a transcript without times answers what was said but not
    /// when, which is the question anyone rereading a call afterwards has.
    /// Switchable because during the call itself it is one more thing on a
    /// line that is still being written.
    var showsTimestamps = Defaults.showsTimestamps {
        didSet {
            guard showsTimestamps != oldValue else { return }
            Defaults.showsTimestamps = showsTimestamps
        }
    }

    /// Whether the source line is shown under a translation.
    ///
    /// Only meaningful while translating — transcription has nothing but the
    /// source, so the view ignores this and always shows it. Off suits a user
    /// who does not read the far end's language at all and for whom the source
    /// is noise; on suits one checking the translation against it.
    var showsSourceText = Defaults.showsSourceText {
        didSet {
            guard showsSourceText != oldValue else { return }
            Defaults.showsSourceText = showsSourceText
        }
    }

    /// Whether finished sessions are kept in the history. Turning it off stops
    /// new saves and leaves what is already kept alone — deleting that is a
    /// separate, explicit act.
    var savesHistory = Defaults.savesHistory {
        didSet {
            guard savesHistory != oldValue else { return }
            Defaults.savesHistory = savesHistory
            if !savesHistory {
                // Never re-import the opted-out part of this call when the
                // preference is turned back on, even across a route restart.
                allowsHistoryForCall = false
                allowsRecordingForCall = false
                autosaveTask?.cancel()
                autosaveTask = nil
                isHistoryDirty = false
                endRecording()
            }
        }
    }

    /// Whether a session's captured audio is kept beside its transcript.
    /// Read when a session starts; only takes effect while `savesHistory`
    /// is on, since a recording no history entry lists cannot be found again.
    var savesRecording = Defaults.savesRecording {
        didSet {
            guard savesRecording != oldValue else { return }
            Defaults.savesRecording = savesRecording
            if !savesRecording {
                allowsRecordingForCall = false
                guard recorder != nil else { return }
                // The first transcript can still be waiting on the service.
                // Stop writing now, decide whether the recording is orphaned
                // only once this page has ended.
                endRecording(finalize: false)
                for batcher in Array(eventBatchers.values) { batcher.flush() }
                persistBoard()
            }
        }
    }

    private(set) var isRecording = false

    /// The scope the entries on the board were produced under. Pinned at
    /// `start()` alongside `runningMode`, and read by views for the same
    /// reason — the board outlives the session that filled it.
    private(set) var runningScope = Defaults.scope

    var region: QwenTranslationClient.Config.Region = Defaults.region {
        didSet { Defaults.region = region }
    }

    /// Which service translates. Read when a session starts.
    var provider: TranslationProvider = Defaults.provider {
        didSet { Defaults.provider = provider }
    }

    /// Our language as last chosen, for settings that run without a model
    /// (training the agent's voice from a sample of us speaking it).
    static var savedMyLanguage: String { Defaults.myLanguage }

    /// The AI that can hold the call for us. See `CallAgent`.
    let agent: CallAgent

    /// Whether the next session starts with the agent answering the far end.
    var agentEnabled = Defaults.agentEnabled {
        didSet { Defaults.agentEnabled = agentEnabled }
    }

    var agentBackend = Defaults.agentBackend {
        didSet { Defaults.agentBackend = agentBackend }
    }

    var agentRealtimeVoice = Defaults.agentRealtimeVoice {
        didSet { Defaults.agentRealtimeVoice = agentRealtimeVoice }
    }

    /// What the agent may say: facts, prices, constraints, the script.
    var agentMaterials = Defaults.agentMaterials {
        didSet {
            Defaults.agentMaterials = agentMaterials
            agent.updateBrief(materials: agentMaterials, goal: agentGoal)
        }
    }

    /// What the call is for, in a sentence.
    var agentGoal = Defaults.agentGoal {
        didSet {
            Defaults.agentGoal = agentGoal
            agent.updateBrief(materials: agentMaterials, goal: agentGoal)
        }
    }

    /// Whether the chosen provider handles the languages this session uses.
    ///
    /// Transcribing, only the captured sides' languages matter; translating,
    /// both do, and the provider may also restrict which pairs it offers.
    var providerSupportsLanguages: Bool { supportsCurrentLanguages(provider) }

    func supportsCurrentLanguages(_ provider: TranslationProvider) -> Bool {
        guard translates else {
            return (!scope.captures(.remote) || provider.supports(theirLanguage))
                && (!scope.captures(.local) || provider.supports(myLanguage))
        }
        return provider.supports(myLanguage) && provider.supports(theirLanguage)
            && provider.supportsPair(myLanguage, theirLanguage)
    }

    /// Term overrides, one "source = target" pair per line. A session
    /// setting: the list is part of the `session.update` that opens each
    /// socket, and the service rejects a second update once audio has begun.
    var glossaryText = Defaults.glossary {
        didSet {
            guard glossaryText != oldValue else { return }
            Defaults.glossary = glossaryText
        }
    }

    var glossary: [String: String] { Glossary.parse(glossaryText) }

    /// Whether the microphone's upload pauses through long silences. See
    /// `SilenceGate`; the far end is always gated on digital silence.
    var gatesMicrophoneSilence = Defaults.gatesMicrophoneSilence {
        didSet { Defaults.gatesMicrophoneSilence = gatesMicrophoneSilence }
    }

    /// Translating a language into itself would echo the speaker back at
    /// themselves, so the pair has to differ. This is the app's only
    /// precondition beyond credentials.
    ///
    /// Transcription has no such precondition: the two languages are then only
    /// telling each side's ASR what it is listening to, and a call where both
    /// sides speak the same language is the ordinary case rather than a
    /// mistake. So the requirement is the mode's, not the pair's.
    var hasUsableLanguagePair: Bool { !translates || myLanguage != theirLanguage }

    /// Whether our own translation is spoken aloud. Derived rather than stored:
    /// a chosen output device *is* the request to speak, and an empty one is
    /// the request not to. One fewer switch that can contradict another.
    ///
    /// Transcription produces no translation, so there is nothing for it to
    /// speak — the device stays chosen and comes back with translation rather
    /// than being cleared behind the user's back. Capturing the far end alone
    /// is the same story from the other direction: our own side is what gets
    /// synthesised, and it is not being captured.
    var speaksTranslation: Bool {
        translates && scope.captures(.local) && !outputDeviceUID.isEmpty
            && localTranslationVolume > 0
    }

    var speaksRemoteTranslation: Bool {
        translates && scope.captures(.remote) && remoteTranslationVolume > 0
    }

    /// Whether this session replays the far end's original through our mixer,
    /// which is also what decided that the source app was muted. Route
    /// ownership is pinned at start independently of the current gain.
    /// `true` outside a session so a slider moved before Start is honoured.
    @ObservationIgnored private var replaysRemoteOriginal = true

    private var session: CallAudioSession?
    private var clients: [Direction: any LiveTranslationSession] = [:]
    @ObservationIgnored private var failedLanes = Set<Direction>()
    @ObservationIgnored private var closingSession = false
    @ObservationIgnored private var eventBatchers: [Direction: TranslationEventBatcher] = [:]
    @ObservationIgnored private var startupTask: Task<Void, Never>?
    /// A fresh start owns no board until its route passes validation.
    @ObservationIgnored private var scopeBeforeStartup: CaptureScope?
    #if DEBUG
    @ObservationIgnored var loadCredentialsForTesting: (@Sendable (TranslationProvider) -> CredentialStore.ForProvider)?
    /// The route and board lifecycle can be tested without ever opening a
    /// hardware device or connecting a placeholder credential to a provider.
    @ObservationIgnored var onAudioSessionStartForTesting: (@Sendable () -> Void)?
    @ObservationIgnored var resolveRouteForTesting: (
        @Sendable (_ inputUID: String, _ localOutputUID: String, _ remoteOutputUID: String)
            -> AudioRouteSnapshot.Resolution
    )?
    var isWatchingRoutesForTesting: Bool { routeWatcher != nil }
    func triggerRouteEvaluationForTesting() { routeWatcher?.evaluateForTesting() }
    func waitForStartupForTesting() async { await startupTask?.value }
    #endif
    @ObservationIgnored private var routeWatcher: AudioRouteWatcher?
    @ObservationIgnored private var sessionGeneration = 0
    var audioNotice: String?
    // Live routing and level hints expire when capture ends. A finalization
    // error concerns the transcript that is still on screen after Stop.
    private var finalizationNotice: String?
    var displayedAudioNotice: String? { isRunning ? audioNotice : finalizationNotice }

    func interruptTranslation() {
        agent.skipCurrentSpeech()
        remotePlaybackPath.interrupt()
        localPlaybackPath.interrupt()
    }

    /// Ensures the route watcher is listening and resolves the current
    /// endpoints on its serial queue, pinning the exact snapshot validated by
    /// `startPrepared` as the baseline for both initial starts and rebuilds.
    private func syncRouteWatcher(
        scope: CaptureScope,
        inputUID: String,
        outputUID: String,
        remoteOutputUID: String
    ) async -> AudioRouteSnapshot.Resolution? {
        let capturesLocal = scope.captures(.local)
        let capturesRemote = scope.captures(.remote)
        #if DEBUG
        let resolveOverride = resolveRouteForTesting
        #else
        let resolveOverride: (@Sendable (String, String, String) -> AudioRouteSnapshot.Resolution)? = nil
        #endif
        let watcher = routeWatcher ?? AudioRouteWatcher()
        routeWatcher = watcher
        let generation = sessionGeneration
        return await watcher.sync {
            resolveOverride?(inputUID, outputUID, remoteOutputUID)
                ?? AudioRouteSnapshot.resolve(
                    inputUID: capturesLocal ? inputUID : nil,
                    remoteUID: capturesRemote ? remoteOutputUID : nil,
                    localUID: capturesLocal && !outputUID.isEmpty ? outputUID : nil
                )
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.isRunning, !self.isFinishing, self.sessionGeneration == generation else { return }
                BridgeLog.audio.notice("selected audio endpoint changed; rebuilding routes")
                // A route event can arrive during initial validation, before
                // the previous board has been replaced by this call.
                let resume = self.scopeBeforeStartup == nil && self.boardIsOpen
                self.stop(preserveRouteWatcher: true)
                self.startConnection(preserveTranscript: resume)
            }
        }
    }

    private func stopWatchingRoutes() {
        routeWatcher?.stop()
        routeWatcher = nil
    }

    private let remotePlaybackPath = TranslationPlaybackPath()
    private let localPlaybackPath = TranslationPlaybackPath()

    /// One per direction, held outside the actor because the Core Audio IO
    /// thread feeds audio in without hopping to the main actor — that hop would
    /// add latency and risk dropping buffers on a realtime thread.
    private let downlinkPath = AudioPath(direction: .remote)
    private let uplinkPath = AudioPath(direction: .local)
    /// Ahead of both of the microphone's consumers, so neither hears an echo.
    private let microphonePath = MicrophonePath()

    // MARK: - lifecycle

    func start(preserveTranscript: Bool = false) {
        guard !isRunning else { return }
        if !preserveTranscript { captureSavingPreferences() }
        startConnection(preserveTranscript: preserveTranscript)
    }

    private func startConnection(preserveTranscript: Bool) {
        finalizationNotice = nil
        // Translating a language into itself would echo the speaker back at
        // themselves; refuse rather than running a session that cannot work.
        // Transcription is exempt — see `hasUsableLanguagePair`.
        guard hasUsableLanguagePair else {
            failStartup(StartFailure.sameLanguages.rawValue, reason: "same languages")
            return
        }
        guard providerSupportsLanguages else {
            failStartup(StartFailure.unsupportedLanguage.rawValue, reason: "unsupported language")
            return
        }

        if !preserveTranscript { agent.resetConversation() }
        scopeBeforeStartup = preserveTranscript ? nil : runningScope
        isRunning = true
        sessionGeneration &+= 1
        let generationAtStart = sessionGeneration
        audioNotice = nil
        status = .connecting
        // Updated immediately so views checking microphone ownership during
        // `.connecting` (e.g. `DiagnosticsView`) reflect the starting scope;
        // restored if validation fails or the user cancels before it finishes.
        runningScope = scope

        // Keychain inspection can synchronously cross process boundaries. Keep
        // it off the main actor so pressing Start never stalls window input.
        let provider = provider
        #if DEBUG
        let loadCredentials = loadCredentialsForTesting
        #endif
        startupTask = Task { [weak self] in
            let prepared = await CredentialStore.inBackground {
                #if DEBUG
                let credentials = loadCredentials?(provider) ?? CredentialStore.load(for: provider)
                #else
                let credentials = CredentialStore.load(for: provider)
                #endif
                // Evaluate completeness off the main actor because Vertex ADC
                // inspection reads the local credentials file.
                return (credentials: credentials, credentialErrorKey: credentials.validationErrorKey)
            }
            guard !Task.isCancelled, let self, self.isRunning,
                  self.sessionGeneration == generationAtStart else { return }
            if let errorKey = prepared.credentialErrorKey {
                self.failStartup(
                    errorKey,
                    reason: "rejected \(provider.rawValue) credentials: \(errorKey)"
                )
                return
            }
            await self.startPrepared(
                credentials: prepared.credentials,
                generationAtStart: generationAtStart,
                preserveTranscript: preserveTranscript
            )
        }
    }

    private func failStartup(_ key: String, reason: String) {
        BridgeLog.socket.error("[session-start] aborted: \(reason)")
        isRunning = false
        if let scopeBeforeStartup { runningScope = scopeBeforeStartup }
        scopeBeforeStartup = nil
        stopWatchingRoutes()
        startupTask = nil
        endOriginalHold()
        endRecording()
        boardIsOpen = false
        restorePreviousBoardIfNeeded()
        startupErrorKey = key
    }

    private func startPrepared(
        credentials: CredentialStore.ForProvider,
        generationAtStart: Int,
        preserveTranscript: Bool
    ) async {
        guard isRunning, sessionGeneration == generationAtStart, !Task.isCancelled else { return }
        let capturedScope = runningScope
        let inputUID = inputDeviceUID
        let outputUID = outputDeviceUID
        let remoteOutputUID = remoteOutputDeviceUID

        // Install/sync the route watcher first and validate the exact endpoints
        // it captured, before clearing the previous board, updating `runningMode`,
        // or opening a recording.
        guard let devices = await syncRouteWatcher(
            scope: capturedScope,
            inputUID: inputUID,
            outputUID: outputUID,
            remoteOutputUID: remoteOutputUID
        ) else { return }
        guard isRunning, sessionGeneration == generationAtStart, !Task.isCancelled else { return }

        let inputDevice = devices.input
        let localOutputDevice = devices.local
        let remoteOutputDevice = devices.remote
        if capturedScope.captures(.local) {
            guard !AudioRoutePolicy.missingExplicitInput(uid: inputUID, resolved: inputDevice) else {
                failStartup(
                    "audio.inputMissing",
                    reason: "missing input device \(inputUID)"
                )
                return
            }
            guard !AudioRoutePolicy.feedsOwnOutput(input: inputDevice, outputs: [
                outputUID.isEmpty ? nil : localOutputDevice,
                capturedScope.captures(.remote) ? remoteOutputDevice : nil,
            ]) else {
                failStartup(
                    "audio.feedbackRoute",
                    reason: "feedback audio route"
                )
                return
            }
        }
        if capturedScope.captures(.remote), !remoteOutputUID.isEmpty, remoteOutputDevice == nil {
            failStartup(
                "audio.remoteOutputMissing",
                reason: "missing remote output device \(remoteOutputUID)"
            )
            return
        }

        // Pinned for the session's lifetime. The picker is disabled while
        // running, but the entries already on the board were produced under
        // the mode that was current when they arrived, and the view reads this
        // rather than the live preference to decide how to lay them out.
        if !preserveTranscript {
            beginFreshBoard(mode: mode, previousScope: scopeBeforeStartup ?? runningScope)
            scopeBeforeStartup = nil
        }
        if capturedScope.captures(.local), !outputUID.isEmpty, localOutputDevice == nil {
            audioNotice = t("audio.outputMissing")
        }

        // A socket is opened only for a side that is actually captured. The
        // unused one is not merely left idle: an open session with no audio
        // still costs a connection and would sit there waiting for speech
        // that can never arrive.
        //
        // Translating, the far end speaks theirs and is rendered into ours.
        // Transcribing, nothing is rendered into anything — the target is
        // dropped and the same socket returns only the transcript, still with
        // its source language pinned so ASR knows what it is hearing.
        let remoteRouteReady: Bool
        if capturedScope.captures(.remote) {
            remoteRouteReady = await startPlayer(
                direction: .remote, device: remoteOutputDevice,
                originalVolume: remoteOriginalVolume,
                translationVolume: remoteTranslationVolume,
                capturesReference: capturedScope.captures(.local) && cancelsEcho
            )
        } else { remoteRouteReady = false }
        guard isRunning, sessionGeneration == generationAtStart, !Task.isCancelled else { return }
        let localRouteReady: Bool
        if capturedScope.captures(.local), !outputUID.isEmpty, localOutputDevice != nil {
            localRouteReady = await startPlayer(
                direction: .local, device: localOutputDevice,
                originalVolume: localOriginalVolume, translationVolume: localTranslationVolume
            )
        } else { localRouteReady = false }
        guard isRunning, sessionGeneration == generationAtStart, !Task.isCancelled else { return }
        textOnlyLanes = []
        if provider.supportsTextOnlyMode {
            if translates, remoteRouteReady, gains.remoteTranslation == 0 {
                textOnlyLanes.insert(.remote)
            }
            if translates, localRouteReady, gains.localTranslation == 0 {
                textOnlyLanes.insert(.local)
            }
        }

        let hangoverSeconds = provider.silenceHangoverSeconds

        if capturedScope.captures(.remote) {
            let wantsAudio = translates && remoteRouteReady
                && (!provider.supportsTextOnlyMode || gains.remoteTranslation > 0)
            let downlink = makeClient(
                direction: .remote,
                credentials: credentials,
                targetLanguage: translates ? myLanguage : nil,
                sourceLanguage: theirLanguage,
                wantsAudio: wantsAudio,
                voice: clonesVoice && wantsAudio ? .cloneEachReply : .preset
            )
            clients[.remote] = downlink
            downlinkPath.install(client: downlink, hangoverSeconds: hangoverSeconds)
            connect(downlink)
        }

        // The mirror image: we speak ours and are translated into theirs.
        // Audio is requested only when a device was chosen to play it into,
        // never while transcribing — there is no translation to speak — never
        // when our own side is not captured in the first place, and not while
        // its volume is zero on providers that support text-only mode.
        if capturedScope.captures(.local) {
            let wantsAudio = translates && localRouteReady
                && (!provider.supportsTextOnlyMode || gains.localTranslation > 0)
            let uplink = makeClient(
                direction: .local,
                credentials: credentials,
                targetLanguage: translates ? theirLanguage : nil,
                sourceLanguage: myLanguage,
                wantsAudio: wantsAudio,
                // One speaker — us — holds this stream for the whole call, so
                // cloning once and reusing the timbre is both enough and
                // steadier than re-cloning per reply. A voice trained ahead of
                // time is steadier still, and is the one the AI agent speaks
                // in, so taking over a call does not change how we sound.
                voice: wantsAudio ? localVoice(credentials) : .preset
            )
            clients[.local] = uplink
            uplinkPath.install(
                client: uplink,
                gatesMicrophone: gatesMicrophoneSilence,
                hangoverSeconds: hangoverSeconds
            )
            connect(uplink)
        }

        await beginAgentIfRequested(credentials: credentials, localRouteReady: localRouteReady,
                                    resuming: preserveTranscript)
        guard isRunning, !isFinishing, !Task.isCancelled, sessionGeneration == generationAtStart else { return }

        startupTask = nil
        updateHoldRoute(available: translates && localRouteReady)
        let session = CallAudioSession(sourceBundleID: sourceBundleID)
        session.capturesUplink = capturedScope.captures(.local)
        if capturedScope.captures(.local) { installMicrophonePath() }
        session.capturesDownlink = capturedScope.captures(.remote)
        session.uplinkDevice = inputDevice
        // Route ownership is independent of gain: zero must really mute.
        // If playback could not open, leave the source application's route intact.
        replaysRemoteOriginal = remoteRouteReady
        session.mutesDownlinkSource = replaysRemoteOriginal
        session.onDownlink = { [weak self] buffer in
            self?.forward(tapBuffer: buffer)
        }
        session.onUplink = { [weak self] buffer in
            self?.forward(micBuffer: buffer)
        }
        let generation = sessionGeneration
        session.onStateChange = { [weak self] state in
            Task { @MainActor [weak self] in
                guard let self, self.isRunning, !self.isFinishing, self.sessionGeneration == generation else { return }
                self.apply(callState: state)
            }
        }
        session.onCaptureResult = { [weak self] source, result in
            Task { @MainActor [weak self] in
                guard let self, self.isRunning, !self.isFinishing, self.sessionGeneration == generation else { return }
                self.captureResult(result, from: source == .uplink ? .local : .remote)
            }
        }
        session.onDownlinkWarning = { [weak self] warning in
            Task { @MainActor [weak self] in
                guard let self, self.isRunning, !self.isFinishing, self.sessionGeneration == generation else { return }
                let message = t("audio.downlinkDegraded")
                if warning != nil { self.audioNotice = message }
                else if self.audioNotice == message { self.audioNotice = nil }
            }
        }
        self.session = session
        #if DEBUG
        if let onAudioSessionStartForTesting {
            onAudioSessionStartForTesting()
            return
        }
        #endif
        session.start()
        apply(callState: session.currentState)
    }

    private func connect(_ client: any LiveTranslationSession) {
        #if DEBUG
        if onAudioSessionStartForTesting != nil { return }
        #endif
        client.connect()
    }

    /// Opens the playback engine, downgrading to subtitles-only rather than
    /// failing the whole session if the device cannot be opened — a missing
    /// BlackHole should not cost the user their subtitles.
    @discardableResult
    private func startPlayer(
        direction: Direction,
        device: AudioOutputDevice?,
        originalVolume: Double,
        translationVolume: Double,
        capturesReference: Bool = false
    ) async -> Bool {
        #if DEBUG
        let offline = onAudioSessionStartForTesting != nil
        #else
        let offline = false
        #endif
        let player = TranslationPlayer(manualRendering: offline)
        let generation = sessionGeneration
        let shouldDuck = direction == .remote && ducksOriginal
        if recorder != nil {
            player.onRenderedSpeech = { [weak self] pcm, timestamp in
                self?.recordTranslation(pcm, from: direction, at: timestamp)
            }
        }
        player.onWarning = { [weak self] message in
            Task { @MainActor [weak self] in
                guard let self, self.isRunning, !self.isFinishing, self.sessionGeneration == generation else { return }
                self.audioNotice = t(message)
            }
        }
        if direction == .local {
            player.onPlaybackChange = { [weak self] speaking in
                Task { @MainActor [weak self] in
                    guard let self, self.isRunning, !self.isFinishing, self.sessionGeneration == generation else { return }
                    self.isSpeaking = speaking
                }
            }
        }
        do {
            try await Task.detached(priority: .userInitiated) {
                try player.start(device: offline ? nil : device, originalVolume: Float(originalVolume),
                    translationVolume: Float(translationVolume), ducksOriginal: shouldDuck,
                    capturesReference: capturesReference)
            }.value
            guard isRunning, sessionGeneration == generation, !Task.isCancelled else {
                player.stop()
                return false
            }
            playbackPath(for: direction).install(player)
            if direction == .remote { applyRemoteVolumes() } else { applyLocalVolumes() }
            return true
        } catch {
            guard isRunning, sessionGeneration == generation, !Task.isCancelled else { return false }
            audioNotice = t("audio.outputUnavailable")
            BridgeLog.audio.error(
                "translation playback unavailable: \("\(error)")"
            )
            playbackPath(for: direction).install(nil)
            return false
        }
    }

    /// The Stop command releases both devices immediately. Give connected
    /// providers a short, bounded opportunity to finalize the last words.
    /// A route rebuild or app termination can still close synchronously.
    func finishAndStop(timeout: Duration? = nil) {
        guard isRunning, !isFinishing else { return }
        for batcher in Array(eventBatchers.values) { batcher.flush() }
        let live = clients.filter { readyLanes.contains($0.key) && !$0.value.isFailed }
        guard isRunning, let grace = live.values.map(\.liveFinishTimeout).max() else { stop(); return }
        isFinishing = true
        let generation = sessionGeneration
        stopWatchingRoutes()
        session?.stop()
        session = nil
        stopDevices()
        finishingTask = Task { [weak self, microphonePath, uplinkPath, downlinkPath] in
            guard !Task.isCancelled else { return }
            await microphonePath.finish()
            guard !Task.isCancelled else { return }
            await withTaskGroup(of: Void.self) { group in
                for (direction, client) in live {
                    let path = direction == .local ? uplinkPath : downlinkPath
                    group.addTask {
                        guard !Task.isCancelled else { return }
                        await path.flushTail()
                        guard !Task.isCancelled else { return }
                        await client.finishLive()
                    }
                }
            }
            guard !Task.isCancelled, let self, sessionGeneration == generation else { return }
            stop()
        }
        finishDeadline = Task { [weak self] in
            try? await Task.sleep(for: timeout ?? grace)
            guard !Task.isCancelled, let self, sessionGeneration == generation else { return }
            stop()
            if finalizationNotice == nil { finalizationNotice = t("audio.finalizeTimeout") }
        }
    }

    private func stopDevices(preservingHold: Bool = false) {
        startupTask?.cancel()
        startupTask = nil
        speechRequestTask?.cancel()
        speechRequestTask = nil
        textOnlyLanes.removeAll()
        if !preservingHold { endOriginalHold() }
        agent.end()
        if !isFinishing { microphonePath.stop() }
        downlinkPath.observePCM(nil)
        remotePlaybackPath.stop()
        localPlaybackPath.stop()
        replaysRemoteOriginal = true
        isSpeaking = false
    }

    func stop(preserveRouteWatcher: Bool = false) {
        guard !closingSession else { return }
        if !preserveRouteWatcher { stopWatchingRoutes() }
        guard isRunning else { return }
        closingSession = true
        defer { closingSession = false }
        finishingTask?.cancel()
        finishingTask = nil
        finishDeadline?.cancel()
        finishDeadline = nil
        session?.stop()
        session = nil
        // A final human turn belongs to the agent's takeover context as well
        // as to the transcript. Deliver it before ending the agent.
        for batcher in eventBatchers.values { batcher.flush(closing: true) }
        if isFinishing { microphonePath.stop() }
        else { stopDevices(preservingHold: preserveRouteWatcher) }
        isFinishing = false
        sessionGeneration &+= 1
        readyLanes.removeAll()
        capturingLanes.removeAll()
        if let scopeBeforeStartup {
            // The old board is already sealed. Cancelling a new start must
            // not change its end time, history, or capture scope.
            runningScope = scopeBeforeStartup
            self.scopeBeforeStartup = nil
            isRunning = false
            status = .idle
            return
        }
        for direction in Direction.allCases {
            board.finishServerEntries(direction, status: "interrupted")
            if preserveRouteWatcher { board.seal(direction) }
        }
        isRunning = false
        downlinkPath.install(client: nil)
        uplinkPath.install(client: nil)
        for client in clients.values { client.close() }
        clients.removeAll()
        eventBatchers.removeAll()
        failedLanes.removeAll()
        status = .idle
        callState = .idle
        // `runningMode` deliberately survives: the entries it describes are
        // still on the board, and they are still what that mode produced.
        boardEndedAt = .now
        persistBoard()
        // An internal restart continues the same session, and its recording.
        if !preserveRouteWatcher {
            boardIsOpen = false
            endRecording()
            restorePreviousBoardIfNeeded()
        }
    }

    /// Empties the board without touching the session, so a long call can be
    /// cleared down to the part worth reading.
    ///
    /// The board being cleared is saved first, and what arrives afterwards
    /// goes into a session of its own: clearing is the user saying "from
    /// here", and the part before it stays in the history as it was.
    func clearEntries() {
        // A final translation can still belong to an existing source line.
        guard !isFinishing else { return }
        finalizationNotice = nil
        previousBoard = nil
        for batcher in Array(eventBatchers.values) { batcher.flush() }
        persistBoard()
        let wasRecording = recorder != nil
        endRecording()
        liveSessionID = UUID()
        boardEndedAt = nil
        board.clear()
        if wasRecording && isRunning { beginRecording() }
    }

    /// The whole board as text, source line above translation, for the copy
    /// button. Incomplete utterances are included: what is on screen is what
    /// lands on the clipboard.
    ///
    /// The time is always written, even when the board is hiding it: on screen
    /// it is a density choice, but pasted into notes the transcript has lost
    /// the running session that made "when" obvious.
    var transcriptText: String {
        SessionExport.plainTurns(board.turns)
    }

    // MARK: - history

    /// The setup a board was filled under, pinned when a fresh session starts.
    ///
    /// A new start can update the live mode and scope before clearing the
    /// previous board. Save each board with the setup that produced it.
    private struct BoardSetup {
        let mode: SessionMode
        let scope: CaptureScope
        let myLanguage: String
        let theirLanguage: String
    }

    /// Nil until a real session has started: a board seeded for a preview or
    /// fed by a test is never written to the history.
    @ObservationIgnored private var boardSetup: BoardSetup?
    // A sealed board can still be exported, but cannot be autosaved again
    // after the user deletes it or changes the global history preference.
    private var boardIsOpen = false
    private var allowsHistoryForCall = false
    @ObservationIgnored private var allowsRecordingForCall = false

    /// A new start may spend time loading credentials while the previous,
    /// already sealed board remains on screen. Only protect a writable ID.
    var activeHistoryID: UUID? { boardIsOpen && allowsHistoryForCall ? liveSessionID : nil }

    /// Capture consent at Start, before the first suspension. During a call
    /// either consent can be revoked, but only another Start may grant it.
    private func captureSavingPreferences() {
        allowsHistoryForCall = savesHistory
        allowsRecordingForCall = savesHistory && savesRecording
    }

    /// The id the board is saved under. Kept across the internal restarts a
    /// route change or a volume raised from zero cause — those reopen the
    /// sockets but continue the same session — and replaced only when the
    /// board is cleared.
    private(set) var liveSessionID = UUID()

    @ObservationIgnored private var boardEndedAt: Date?
    @ObservationIgnored private var isHistoryDirty = false
    @ObservationIgnored private var autosaveTask: Task<Void, Never>?

    /// How long new text may sit unsaved. Long enough that a streaming call
    /// costs one write per interval rather than one per word, short enough
    /// that a crash loses a sentence rather than the call.
    private static let autosaveDelay: Duration = .seconds(5)

    // Configuration can be valid locally but rejected during the handshake.
    // Keep the sealed board by reference until the new call is usable. It is
    // never shared with the new recorder, agent, or history writer.
    private struct PreviousBoard {
        let board: SubtitleBoard
        let id: UUID
        let scope: CaptureScope
        let setup: BoardSetup?
        let ended: Date?
    }
    @ObservationIgnored private var previousBoard: PreviousBoard?

    private func beginFreshBoard(mode: SessionMode, previousScope: CaptureScope) {
        persistBoard()
        endRecording()
        previousBoard = board.entryCount == 0 ? nil : PreviousBoard(
            board: board, id: liveSessionID, scope: previousScope, setup: boardSetup, ended: boardEndedAt
        )
        board = SubtitleBoard(mode: mode)
        observeBoard()
        liveSessionID = UUID()
        boardEndedAt = nil
        pinBoard()
        beginRecording()
    }

    private func restorePreviousBoardIfNeeded() {
        defer { previousBoard = nil }
        guard let saved = previousBoard, board.entryCount == 0 else { return }
        board = saved.board
        liveSessionID = saved.id
        runningScope = saved.scope
        boardSetup = saved.setup
        boardEndedAt = saved.ended
    }

    private func pinBoard() {
        boardIsOpen = true
        boardSetup = BoardSetup(mode: runningMode, scope: runningScope,
                                myLanguage: myLanguage, theirLanguage: theirLanguage)
    }

    /// The board as a session record, for export — whether or not it has been
    /// or ever will be saved.
    var boardRecord: SessionRecord? {
        let setup = boardSetup ?? BoardSetup(
            mode: runningMode, scope: runningScope,
            myLanguage: myLanguage, theirLanguage: theirLanguage
        )
        return record(setup: setup)
    }

    private func record(setup: BoardSetup) -> SessionRecord? {
        // Realtime text can lead its audio by a whole turn. Pending replies
        // are visible on the live board but cannot be saved as spoken yet.
        if !agent.unheardTurns.isEmpty {
            localPlaybackPath.confirmRenderedSpeech()
        }
        let turns = board.turns(excluding: Set(agent.unheardTurns.map(\.id)))
        guard let first = turns.first, let last = turns.last else { return nil }
        let endedAt = isRunning && scopeBeforeStartup == nil ? Date.now : (boardEndedAt ?? last.startedAt)
        return SessionRecord(
            id: liveSessionID,
            startedAt: first.startedAt,
            endedAt: max(endedAt, last.startedAt),
            mode: setup.mode,
            scope: setup.scope,
            myLanguage: setup.myLanguage,
            theirLanguage: setup.theirLanguage,
            turns: turns
        )
    }

    /// Writes the board into the history under `liveSessionID`, replacing
    /// the copy saved last time.
    private func persistBoard() {
        autosaveTask?.cancel()
        autosaveTask = nil
        isHistoryDirty = false
        guard boardIsOpen, allowsHistoryForCall, let setup = boardSetup,
              let record = record(setup: setup) else { return }
        history.save(record)
    }

    /// Called from the text path, so it does as little as possible there: a
    /// flag, and at most one pending task per interval.
    private func noteBoardChanged() {
        if board.entryCount > 0 { previousBoard = nil }
        guard boardIsOpen, allowsHistoryForCall, !isHistoryDirty, boardSetup != nil else { return }
        isHistoryDirty = true
        autosaveTask = Task { [weak self] in
            try? await Task.sleep(for: Self.autosaveDelay)
            guard !Task.isCancelled else { return }
            self?.persistBoard()
        }
    }

    // MARK: - recording

    @ObservationIgnored private var recordingID: UUID?
    @ObservationIgnored private var recorder: SessionRecorder? {
        didSet {
            liveRecorder.withLock { $0 = recorder.map { ($0, .now) } }
            isRecording = recorder != nil
        }
    }

    /// `recorder` again, for the playback queues, which never hop to the
    /// main actor. Clearing the board swaps it without reopening playback.
    private nonisolated let liveRecorder = Mutex<(SessionRecorder, ContinuousClock.Instant)?>(nil)

    private nonisolated func recordTranslation(_ pcm: Data, from direction: Direction, at time: ContinuousClock.Instant) {
        guard let (recorder, start) = liveRecorder.withLock({ $0 }), time >= start else { return }
        recorder.append(pcm, to: .translation(direction), at: time)
    }

    /// Starts recording under `liveSessionID`, if the user keeps recordings.
    private func beginRecording() {
        guard allowsHistoryForCall, allowsRecordingForCall, let directory = history.directory else { return }
        let recorder = SessionRecorder(id: liveSessionID, directory: directory)
        recordingID = liveSessionID
        self.recorder = recorder
        downlinkPath.record(into: recorder)
        uplinkPath.record(into: recorder)
    }

    /// Closing a recording mid-session leaves its files available until we
    /// know whether the final board has a matching transcript.
    private func endRecording(finalize: Bool = true) {
        if let recorder {
            remotePlaybackPath.drainRenderedSpeech()
            localPlaybackPath.drainRenderedSpeech()
            self.recorder = nil
            downlinkPath.record(into: nil)
            uplinkPath.record(into: nil)
            recorder.finish()
        }
        if finalize, let id = recordingID {
            if history.record(id: id) == nil { history.deleteRecordings(for: id) }
            recordingID = nil
        }
    }

    // MARK: - audio

    /// Called on the Core Audio IO thread, never on the main actor.
    private nonisolated func forward(tapBuffer: CapturedAudio) {
        downlinkPath.enqueue(tapBuffer)
        remotePlaybackPath.enqueueOriginal(tapBuffer)
    }

    /// Likewise on the microphone's IO thread.
    private nonisolated func forward(micBuffer: CapturedAudio) {
        microphonePath.enqueue(micBuffer, holdsOriginal: uplinkPath.withholdsSpeech)
    }

    /// Without playback of our own there is nothing to cancel.
    private func installMicrophonePath() {
        let generation = sessionGeneration
        // Single source of truth: the remote player only creates a reference
        // when bidirectional echo cancellation is enabled.
        let reference = remotePlaybackPath.playbackReference
        if cancelsEcho, runningScope.captures(.remote), reference == nil {
            BridgeLog.audio.notice("echo cancellation bypassed: no remote playback reference")
        }
        microphonePath.install(
            reference: reference,
            onClipping: { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self, self.isRunning, !self.isFinishing, self.sessionGeneration == generation else { return }
                    self.audioNotice = t("audio.inputClipping")
                }
            },
            onEchoCancellationUnavailable: { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self, self.isRunning, !self.isFinishing, self.sessionGeneration == generation else { return }
                    self.audioNotice = t("audio.echoUnavailable")
                }
            },
            output: { [uplinkPath, localPlaybackPath] buffer, held in
                uplinkPath.enqueue(buffer, holdsOriginal: held)
                localPlaybackPath.enqueueOriginal(buffer, holdsOriginal: held)
            }
        )
    }

    private func captureResult(_ result: CallAudioSession.CaptureResult, from direction: Direction) {
        guard let client = clients[direction] else { return }
        switch result {
        case .started:
            capturingLanes.insert(direction)
            if readyLanes.contains(direction) { previousBoard = nil }
        case .failed(let message):
            // The microphone never opened, or an initial tap exhausted its
            // retries. A healthy capture on the other side may continue.
            eventBatchers[direction]?.flush(closing: true)
            guard isRunning else { return }
            readyLanes.remove(direction)
            failedLanes.insert(direction)
            status = .failed(message)
            stopIfAllLanesFailed()
            guard isRunning else { return }
            client.close()
            // An agent needs both sides, including the user's ability to
            // interrupt it. Retire it with the unavailable capture.
            agent.end()
            downlinkPath.observePCM(nil)
            if direction == .local {
                endOriginalHold()
                uplinkPath.install(client: nil)
            } else {
                downlinkPath.install(client: nil)
            }
        }
    }

    private func stopIfAllLanesFailed() {
        guard !clients.isEmpty, failedLanes.isSuperset(of: clients.keys),
              !closingSession, !isFinishing else { return }
        let failure = status
        stop()
        status = failure
    }

    private func apply(callState state: CallState) {
        callState = state
        guard isRunning else { return }
        // A failure reported by the capture side must survive the call-state
        // machine. Starting the tap can fail while the call itself is healthy,
        // and overwriting that with `.running` leaves the UI claiming to
        // subtitle a stream that never opened.
        if case .failed = status { return }
        // Capturing our own side alone never waits: the microphone is open
        // from the moment the session starts, so reporting "waiting for a
        // call" would describe a call this session does not need and will
        // never look for.
        guard runningScope.needsCall else {
            status = .running
            return
        }
        switch state {
        case .idle:
            status = .waitingForCall
        case .active:
            status = .running
        }
    }

    // MARK: - translation events

    private func makeClient(
        direction: Direction,
        credentials: CredentialStore.ForProvider,
        targetLanguage: String?,
        sourceLanguage: String?,
        wantsAudio: Bool,
        voice: TranslationVoice = .preset
    ) -> any LiveTranslationSession {
        let resolvedSource = sourceLanguage ?? (direction == .remote ? theirLanguage : myLanguage)
        let client = TranslationProvider.makeSession(
            credentials: credentials,
            region: region,
            sourceLanguage: resolvedSource,
            targetLanguage: targetLanguage,
            wantsAudio: wantsAudio,
            phrases: glossary,
            voice: voice,
            diagnosticLabel: direction.rawValue
        )
        let batcher = makeEventBatcher(direction: direction)
        eventBatchers[direction] = batcher
        client.onEvent = { [weak batcher] event in batcher?.submit(event) }
        return client
    }

    private func makeEventBatcher(direction: Direction) -> TranslationEventBatcher {
        let generation = sessionGeneration
        let playback = playbackPath(for: direction)
        let playbackToken = playback.token
        return TranslationEventBatcher(
            label: "com.ikuyu.verelay.events.\(direction.rawValue)"
        ) { [weak self] events in
            guard let self, self.isRunning, self.sessionGeneration == generation else { return }
            for event in events {
                guard self.sessionGeneration == generation else { break }
                self.handle(event, from: direction)
            }
            // A failure and the last transcript may share this batch.
            // Closing inside the loop would invalidate the rest of it.
            if self.sessionGeneration == generation { self.stopIfAllLanesFailed() }
        } deliverAudio: { [weak playback] data in
            playback?.enqueue(data, token: playbackToken)
        } audioEvent: { [weak playback] event in
            playback?.audioEvent(event, token: playbackToken)
        }
    }

    private nonisolated func playbackPath(
        for direction: Direction
    ) -> TranslationPlaybackPath {
        direction == .remote ? remotePlaybackPath : localPlaybackPath
    }

    private func handle(_ event: TranslationEvent, from direction: Direction) {
        observeForAgent(event, from: direction)
        board.apply(event, from: direction)
        switch event {
        case .sessionReady:
            // A service handshake alone says nothing about microphone
            // permission or a tap that is still retrying its first open.
            if capturingLanes.contains(direction) { previousBoard = nil }
            readyLanes.insert(direction)
            // The socket is up; what it is now waiting for depends on whether
            // this session needs a call. Capturing our own side alone does
            // not, and it is already capturing — saying "waiting for a call"
            // would leave that status on screen for the whole session.
            if case .connecting = status {
                status = runningScope.needsCall ? .waitingForCall : .running
            }
        case .audio(let pcm):
            // Normally intercepted by `TranslationEventBatcher` before the
            // main actor. Keep this fallback symmetric for direct test feeds.
            playbackPath(for: direction).enqueue(pcm)
        case .failed(let message):
            if isFinishing { finalizationNotice = message }
            if clients[direction]?.isFailed == true {
                failedLanes.insert(direction)
            }
            status = .failed(message)
        default:
            break
        }
    }

    /// Points the stored preferences at a throwaway defaults suite for the
    /// duration of a test, so a round-trip test cannot leave the real app's
    /// settings holding whatever the last case picked — both share this
    /// bundle's defaults domain when the tests run.
    ///
    /// Debug-only: nothing in the shipping app may redirect where the user's
    /// preferences are stored.
    #if DEBUG
    static func withTemporaryDefaults(_ body: () -> Void) {
        let name = "VerelayTests.\(UUID().uuidString)"
        guard let suite = MemoryDefaults(suiteName: name) else { return body() }
        let previous = Defaults.store
        Defaults.store = suite
        defer { Defaults.store = previous }
        body()
    }

    /// Defaults that never reach disk. A real throwaway suite left an empty
    /// plist in ~/Library/Preferences per test: removing the domain keeps the
    /// file, and cfprefsd rewrites it even after it is deleted. The typed
    /// accessors (`bool`, `string`, `double`, …) all route through these
    /// three, and the unique suite name keeps anything that slipped past them
    /// off the app's own domain.
    nonisolated private final class MemoryDefaults: UserDefaults {
        private let lock = NSLock()
        private var values: [String: Any] = [:]

        override func object(forKey defaultName: String) -> Any? { lock.withLock { values[defaultName] } }
        override func set(_ value: Any?, forKey defaultName: String) { lock.withLock { values[defaultName] = value } }
        override func removeObject(forKey defaultName: String) { set(nil, forKey: defaultName) }
    }

    /// The defaults the preferences are currently read from, so a test can
    /// seed the raw keys an older build would have written.
    static var defaultsStoreForTesting: UserDefaults { Defaults.store }

    /// Fills the board with a short two-sided exchange, so the subtitle view
    /// can be previewed as it actually looks in use.
    ///
    /// The layout — the lanes, the measure, the grouping of consecutive turns,
    /// the source line under its translation — is only visible on a board with
    /// entries on it, and a real one needs credentials and a live call. An
    /// empty preview is how a board can look wrong for a whole release without
    /// anyone seeing it.
    ///
    /// The last entry is left open on purpose: the in-progress card has its
    /// own treatment, and it is the one on screen the most.
    func seedSampleBoard(mode: SessionMode = .translate) {
        runningMode = mode
        board.seed([
            Entry(direction: .remote,
                  transcript: "Hi, thanks for taking the time today.",
                  translation: mode == .translate ? "嗨，感谢你今天抽出时间。" : "",
                  isComplete: true),
            Entry(direction: .remote,
                  transcript: "I wanted to walk through the proposal before we sign anything.",
                  translation: mode == .translate
                      ? "在签任何东西之前，我想先把方案过一遍。" : "",
                  isComplete: true),
            Entry(direction: .local,
                  transcript: "好的，我们先看第二部分的预算。",
                  translation: mode == .translate
                      ? "Sure, let's start with the budget in section two." : "",
                  isComplete: true),
            Entry(direction: .remote,
                  transcript: "That line item covers the whole quarter, not just the pilot.",
                  translation: mode == .translate
                      ? "那一项覆盖的是整个季度，而不只是试点阶段。" : "",
                  isComplete: false),
        ])
        // The history pane has the same problem the board has — nothing to
        // look at without a real call — so the sample goes there too.
        if let record = boardRecord { history.save(record) }
    }
    #endif

    /// Feeds one event through the utterance state machine without a socket.
    /// The event handling is the part worth testing; the transport is not.
    ///
    /// `mode` stands in for the one a real session would have pinned at
    /// `start()`, since these tests never open one.
    func ingestForTesting(
        _ event: TranslationEvent,
        from direction: Direction = .remote,
        mode: SessionMode = .translate,
        scope: CaptureScope = .both
    ) {
        runningMode = mode
        runningScope = scope
        handle(event, from: direction)
    }

    /// Puts the model into the state `start()` would leave it in, without
    /// opening a socket or touching Core Audio, so the status machine can be
    /// driven on its own. Status transitions are the part that differs
    /// per scope, and the part a unit test can otherwise never reach.
    ///
    /// `preserveTranscript` mirrors `start`'s: false is a fresh session with a
    /// cleared board, true the internal restart that continues the current one.
    func beginForTesting(
        mode: SessionMode = .translate,
        scope: CaptureScope = .both,
        preserveTranscript: Bool = true
    ) {
        finalizationNotice = nil
        audioNotice = nil
        isRunning = true
        status = .connecting
        let previousScope = runningScope
        runningScope = scope
        if !preserveTranscript || !boardIsOpen { captureSavingPreferences() }
        if !preserveTranscript {
            agent.resetConversation()
            beginFreshBoard(mode: mode, previousScope: previousScope)
        } else {
            runningMode = mode
            if !boardIsOpen { pinBoard() }
        }
    }

    /// Stands in for the local output `start()` would have opened.
    func installLocalPlayerForTesting(_ player: TranslationPlayer) {
        localPlaybackPath.install(player)
        holdRouteAvailable = true
        applyLocalVolumes()
    }

    /// Feeds one call-state change through the status machine.
    func applyForTesting(callState state: CallState) {
        apply(callState: state)
    }

    func reportCaptureForTesting(_ result: CallAudioSession.CaptureResult, from source: CallAudioSession.Direction) {
        session?.onCaptureResult?(source, result)
    }

    #if DEBUG
    func hasPlaybackReferenceForTesting(_ direction: Direction) -> Bool {
        playbackPath(for: direction).playbackReference != nil
    }
    #endif

}

// MARK: - call agent

extension SubtitleModel {
    /// Human speech uses the interpretation voice. Chat + TTS shares its
    /// configured agent voice; realtime speech has a separate voice.
    private func localVoice(_ credentials: CredentialStore.ForProvider) -> TranslationVoice {
        if agentEnabled, agentBackend == .doubaoRealtime {
            if clonesVoice, let trained = trainedVoiceID(credentials) { return .cloned(id: trained) }
            return clonesVoice ? .cloneOnce : .preset
        }
        if let trained = trainedVoiceID(credentials), clonesVoice || agentEnabled {
            return .cloned(id: trained)
        }
        // Without a trained voice the agent speaks the stock one; so do we.
        if agentEnabled { return .preset }
        return clonesVoice ? .cloneOnce : .preset
    }

    private func trainedVoiceID(_ credentials: CredentialStore.ForProvider) -> String? {
        guard case .doubao(let doubao) = credentials, !doubao.cloneSpeakerID.isEmpty else { return nil }
        return doubao.cloneSpeakerID
    }

    /// Starts the agent for this session if it was asked for and everything
    /// it needs is in place; otherwise says what is missing and runs the
    /// session without it, since a call that goes ahead untranslated would be
    /// worse than one without the agent.
    fileprivate func beginAgentIfRequested(
        credentials: CredentialStore.ForProvider, localRouteReady: Bool, resuming: Bool,
        loadCredentials: (@Sendable () -> (CredentialStore.AgentCredentials, CredentialStore.DoubaoCredentials))? = nil
    ) async {
        agent.end()
        agent.isOutputMuted = gains.localTranslation == 0
        downlinkPath.observePCM(nil)
        guard agentEnabled else { return }
        // Both lanes: the remote one is what it answers, and the local
        // one's output route is where its replies are played.
        guard translates, scope.captures(.remote), scope.captures(.local) else {
            audioNotice = t("agent.needsTranslation"); return
        }
        // Chat + Doubao TTS shares a Doubao-trained voice with translated
        // human speech, so only Doubao translation supports it.
        if agentBackend == .chatAndTTS {
            guard case .doubao = credentials else {
                audioNotice = t("agent.needsDoubao"); return
            }
        }
        guard localRouteReady else { audioNotice = t("agent.needsOutput"); return }
        // Replies go through the same channel as our translation; at zero
        // gain the far end would hear none of them while the board shows
        // them as said.
        guard gains.localTranslation > 0 else { audioNotice = t("agent.outputMuted"); return }
        if agentBackend == .doubaoRealtime,
           Set([myLanguage, theirLanguage]) != Set(["zh", "en"]) {
            audioNotice = t("agent.realtime.languages"); return
        }
        let generation = sessionGeneration
        let backend = agentBackend
        let load = loadCredentials ?? {
            (backend == .chatAndTTS ? CredentialStore.loadAgent() : CredentialStore.AgentCredentials(),
             CredentialStore.loadDoubao())
        }
        let (chat, speech) = await CredentialStore.inBackground(load)
        guard isRunning, !isFinishing, sessionGeneration == generation, !Task.isCancelled else { return }
        guard gains.localTranslation > 0 else { audioNotice = t("agent.outputMuted"); return }
        if agentBackend == .chatAndTTS, !chat.isComplete {
            audioNotice = t("agent.noChatCredentials"); return
        }
        guard speech.isComplete else { audioNotice = t("agent.noSpeechCredentials"); return }
        if agentBackend == .doubaoRealtime, !speech.appID.isEmpty {
            audioNotice = t("agent.realtime.needsAPIKey"); return
        }
        let speaker = speech.agentSpeakerID

        let playback = localPlaybackPath
        let playbackToken = playback.token
        // The player's output tap records the agent's rendered speech.
        agent.onAudio = nil
        agent.onSpeechEnd = nil
        agent.onInterrupt = nil
        agent.playbackSink = .init(
            enqueue: { pcm, turn, onSettled in
                playback.enqueueAgentAudio(pcm, turn: turn, token: playbackToken, onSettled: onSettled)
            },
            endTurn: { turn in
                playback.agentSpeechEnded(turn: turn, token: playbackToken)
            },
            interrupt: { throughTurn in
                playback.interruptAgent(through: throughTurn, token: playbackToken)
            },
            handBack: { playback.handBack(token: playbackToken) }
        )
        agent.onTurn = { [weak self] turn in
            guard let self else { return }
            self.board.appendAgentTurn(turn)
            if turn.hangsUp { self.audioNotice = t("agent.finished") }
        }
        agent.onTurnConfirmed = { [weak self] turn in self?.board.confirmAgentTurn(turn) }
        agent.onTurnWithdrawn = { [weak self] turn in self?.board.withdrawAgentTurn(turn) }
        agent.onTurnUpdated = { [weak self] previous, next in self?.board.updateAgentTurn(previous, to: next) }
        agent.begin(.init(
            materials: agentMaterials, goal: agentGoal,
            theirLanguage: theirLanguage, myLanguage: myLanguage,
            chat: chat, speech: speech, speakerID: speaker,
            backend: agentBackend, realtimeVoice: agentRealtimeVoice
        ), resuming: resuming)
        downlinkPath.observePCM(agent.realtimeAudioSink())
    }

    /// Feeds the agent what the call is hearing. The far end's finished
    /// sentences are what it answers; anything recognised from our own
    /// microphone means we have taken the floor.
    fileprivate func observeForAgent(_ event: TranslationEvent, from direction: Direction) {
        guard agent.phase != .off else { return }
        func localUtterance() -> String? {
            guard case .identified(let identity, _) = event else { return nil }
            if let item = identity.itemID { return "\(identity.streamID)/\(item)" }
            return identity.responseID.map { "\(identity.streamID)/response/\($0)" }
        }
        switch (direction, event.payload) {
        case (.remote, .speechStarted):
            agent.noteRemoteSpeechStarted()
        case (.remote, .transcriptComplete(let text)):
            agent.noteRemote(text)
        case (.local, .speechStarted), (.local, .transcript), (.local, .transcriptDelta):
            if !localPlaybackPath.wasOpenAtHandBack(event) { agent.noteLocalSpeech() }
        case (.local, .transcriptComplete(let text)):
            guard let id = localUtterance(), !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
            let late = localPlaybackPath.wasOpenAtHandBack(event)
            if !late { agent.noteLocalSpeech() }
            agent.noteLocalSource(id, afterHandBack: late)
        case (.local, .translationComplete(let text)):
            // Keep late text in the conversation without taking the floor
            // back from the agent for a sentence the user already finished.
            let late = localPlaybackPath.wasOpenAtHandBack(event)
            if !late { agent.noteLocalSpeech() }
            agent.noteLocal(text, utterance: localUtterance(), afterHandBack: late)
        default:
            break
        }
    }

    #if DEBUG
    /// Exercises production agent setup and playback routing with an offline
    /// player and explicit fixtures, without accessing the user's keychain.
    func beginAgentForTesting(
        chat: CredentialStore.AgentCredentials, speech: CredentialStore.DoubaoCredentials,
        player: TranslationPlayer? = nil, resuming: Bool = false
    ) async {
        localPlaybackPath.install(player)
        holdRouteAvailable = player != nil && mode == .translate
        if !resuming { agent.resetConversation() }
        await beginAgentIfRequested(credentials: .doubao(speech), localRouteReady: true,
                                    resuming: resuming, loadCredentials: { (chat, speech) })
    }

    func observeForAgentForTesting(_ event: TranslationEvent, from direction: Direction) {
        observeForAgent(event, from: direction)
    }

    /// Builds the production local `TranslationEventBatcher` wired to
    /// `localPlaybackPath` and `handle(_:from: .local)` so tests exercise the
    /// exact batching/audio split without a live socket.
    func makeLocalEventBatcherForTesting(client: (any LiveTranslationSession)? = nil) -> TranslationEventBatcher {
        let batcher = makeEventBatcher(direction: .local)
        eventBatchers[.local] = batcher
        if let client {
            clients[.local] = client
            client.onEvent = { [weak batcher] event in batcher?.submit(event) }
            uplinkPath.install(client: client)
        }
        return batcher
    }

    func feedLocalAudioForTesting(_ buffer: AVAudioPCMBuffer) {
        uplinkPath.enqueue(buffer)
        uplinkPath.drainForTesting()
    }

    func feedAgentAudioForTesting(_ buffer: AVAudioPCMBuffer) {
        downlinkPath.enqueue(buffer)
        downlinkPath.drainForTesting()
    }
    #endif
}
