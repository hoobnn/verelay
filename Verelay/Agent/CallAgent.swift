import os
import Foundation
import Observation

nonisolated protocol CallAgentRealtimeSession: AnyObject, Sendable {
    var onEvent: (@Sendable (DoubaoRealtimeClient.Event) -> Void)? { get set }
    func connect()
    func appendAudio(_ pcm: Data)
    func cancelResponse()
    func setMuted(_ muted: Bool)
    func updateInstructions(_ instructions: String)
    func injectContext(_ items: [DoubaoRealtimeClient.ContextItem])
    func speak(_ text: String)
    func closeAfterTakeover()
    func abort()
}

extension CallAgentRealtimeSession {
    nonisolated func closeAfterTakeover() { abort() }
}

extension DoubaoRealtimeClient: CallAgentRealtimeSession {
    nonisolated func closeAfterTakeover() {
        // Let response.cancel and session.close drain in order. The agent
        // has detached already, so acknowledgements are diagnostic only.
        Task { _ = await close() }
    }
}

/// Holds up the user's side of a call on their behalf, from reference
/// material they supply, until they take over.
///
/// Realtime mode consumes the far end's PCM and returns conversational speech
/// and spoken-language subtitles. Its voice is independent of the translation
/// voice used during human takeover. The optional legacy backend answers
/// finished transcripts through a chat model and standalone TTS; that path
/// shares its selected stock or cloned voice with the user's translation.
///
/// Taking over is immediate: the moment the user starts speaking — or
/// presses Take Over — the agent stops talking, drops any reply it was
/// preparing, and stays quiet until handed the call back. What the user said
/// meanwhile is kept in its history, so it resumes knowing what was agreed.
@Observable
final class CallAgent {
    enum Backend: String, CaseIterable, Sendable {
        case doubaoRealtime
        case chatAndTTS
    }
    enum AudioDelivery: Sendable {
        /// Playback has already been confirmed.
        case played
        /// Awaiting playback. `onSettled` fires after the first rendered
        /// samples (`true`) or when dropped before playback (`false`).
        case queued
        /// Retired, over budget, or rejected by the output player.
        case rejected
    }

    /// Turn-synchronized playback interface used by `SubtitleModel` so enqueue,
    /// end-of-turn, and interrupt always coordinate around the same turn IDs.
    struct PlaybackSink: Sendable {
        var enqueue: @Sendable (_ pcm: Data, _ turn: Int, _ onSettled: @escaping @Sendable (Bool) -> Void) -> AudioDelivery
        var endTurn: @Sendable (_ turn: Int) -> Void
        var interrupt: @Sendable (_ throughTurn: Int) -> Void
        var handBack: @Sendable () -> Void
    }

    enum Phase: Equatable {
        /// No session, or the agent was not asked for.
        case off
        /// Waiting for the far end to finish speaking.
        case listening
        /// A reply is being written.
        case thinking
        /// A reply is being spoken.
        case speaking
        /// The user is talking; the agent stays quiet until handed back.
        case handedOver
        case failed(String)

        var isActive: Bool {
            switch self {
            case .listening, .thinking, .speaking: true
            default: false
            }
        }
    }

    struct Turn: Equatable {
        /// Identifies one delivery across text revisions and playback receipts.
        /// Content equality is still useful for parsing and comparing replies.
        let id = UUID()
        /// What the far end hears, in their language.
        var say: String
        /// The same, in the user's language, for the board.
        var gloss: String
        /// The model judged the call finished.
        var hangsUp: Bool

        static func == (lhs: Turn, rhs: Turn) -> Bool {
            lhs.say == rhs.say && lhs.gloss == rhs.gloss && lhs.hangsUp == rhs.hangsUp
        }
    }

    struct Config {
        var materials: String
        var goal: String
        var theirLanguage: String
        var myLanguage: String
        var chat: CredentialStore.AgentCredentials
        var speech: CredentialStore.DoubaoCredentials
        /// The voice replies are spoken in.
        var speakerID: String
        var backend: Backend = .chatAndTTS
        var realtimeVoice: String = DoubaoRealtimeClient.defaultVoice
    }

    /// Live defaults keep production requests unchanged; tests can control
    /// completion and cancellation without networking or audio playback.
    struct Services {
        var complete: @Sendable ([ChatCompletionClient.Message], CredentialStore.AgentCredentials) async throws -> String = {
            try await ChatCompletionClient.complete($0, credentials: $1)
        }
        var synthesize: @Sendable (
            String, String, String?, CredentialStore.DoubaoCredentials,
            @escaping @Sendable (Data) -> Void
        ) async throws -> Void = { text, speaker, language, credentials, onAudio in
            try await DoubaoVoiceServices.synthesize(
                text: text, speaker: speaker, language: language,
                credentials: credentials, onAudio: onAudio
            )
        }
        var sleep: @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
        var makeRealtime: @Sendable (DoubaoRealtimeClient.Config) -> any CallAgentRealtimeSession = {
            DoubaoRealtimeClient(config: $0)
        }
    }

    @ObservationIgnored private let services: Services

    init(services: Services? = nil) {
        self.services = services ?? Services()
    }

    private(set) var phase: Phase = .off
    private(set) var isRealtimeConnecting = false
    var isOutputMuted = false
    var isOriginalHeld = false
    var canHandBack: Bool {
        !isOutputMuted && !isOriginalHeld && (phase == .handedOver || isFailed) && config != nil
    }

    /// How long the far end must stay quiet after a sentence before the
    /// agent answers. Long enough not to talk over a pause mid-thought, short
    /// enough not to leave dead air on the line.
    @ObservationIgnored var replyDelay: Duration = .milliseconds(900)

    @ObservationIgnored var onTurn: ((Turn) -> Void)?
    @ObservationIgnored var onTurnUpdated: ((Turn, Turn) -> Void)?
    /// The final text was heard and will no longer be revised or withdrawn.
    @ObservationIgnored var onTurnConfirmed: ((Turn) -> Void)?
    @ObservationIgnored var onAudio: (@Sendable (Data) -> Void)?
    @ObservationIgnored var playbackSink: PlaybackSink?
    /// The current reply's audio must stop now.
    @ObservationIgnored var onInterrupt: (() -> Void)?
    /// A reply finished streaming.
    @ObservationIgnored var onSpeechEnd: (() -> Void)?
    /// A turn already shown was never heard: its speech failed or was cut
    /// off before the first sound.
    @ObservationIgnored var onTurnWithdrawn: ((Turn) -> Void)?

    @ObservationIgnored private var config: Config?
    @ObservationIgnored private var history: [ChatCompletionClient.Message] = []
    @ObservationIgnored private var unanswered: [String] = []
    /// A human reply's position is known before its translation is. Keep a
    /// short window of these positions across handbacks and route rebuilds.
    private struct LocalUtterance {
        let id: String
        var index: Int
        var translated: Bool
    }
    @ObservationIgnored private var localUtterances: [LocalUtterance] = []
    @ObservationIgnored private var handBackIndex: Int?
    /// Refer to the canonical messages so corrections also update the
    /// explicit manual instructions used for future realtime connections.
    @ObservationIgnored private var manualRecords: [Int] = []
    @ObservationIgnored private var replyTask: Task<Void, Never>?
    private struct AudioState {
        var active = true
        var heard = false
        var queued = false
        var dropped = false
    }
    private struct UnsettledTurn {
        let turnID: Int
        let turn: Turn
        /// Non-nil for Chat+TTS (already appended to `history` and removed if
        /// unheard); nil for Realtime (appended to `history` once heard).
        var historyIndex: Int?
        let state: OSAllocatedUnfairLock<AudioState>
    }
    @ObservationIgnored private var unsettledTurns: [UnsettledTurn] = []
    @ObservationIgnored private var activeReplyAudio: (turnID: Int, state: OSAllocatedUnfairLock<AudioState>)?
    /// Ownership belongs to the conversation, independent of socket health
    /// and of the temporary .off phase during a route rebuild.
    @ObservationIgnored private var userOwnsCall = false
    /// Bumped by everything that invalidates a reply in flight.
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var audioTurn = 0
    @ObservationIgnored private var lastInterruptedTurn = 0
    @ObservationIgnored private var realtime: (any CallAgentRealtimeSession)?
    @ObservationIgnored private var realtimeEpoch = 0
    @ObservationIgnored private let realtimeDelivery = OSAllocatedUnfairLock(initialState: 0)
    @ObservationIgnored private let realtimeInput = RealtimeInput()
    @ObservationIgnored private var realtimeText = ""
    @ObservationIgnored private var realtimePublished: Turn?
    @ObservationIgnored private var realtimeAudioState = OSAllocatedUnfairLock(initialState: AudioState())
    @ObservationIgnored private var realtimeAudioTurn = 0
    @ObservationIgnored private var realtimeAudioOpen = false
    @ObservationIgnored private var realtimeCommitted = false
    @ObservationIgnored private var realtimeResponseID: String?
    @ObservationIgnored private var realtimeCanceledIDs: Set<String> = []
    @ObservationIgnored private var pendingRealtimeContext: [DoubaoRealtimeClient.ContextItem] = []
    @ObservationIgnored private var realtimeAcceptsOutput = true
    @ObservationIgnored private var manualCaptureActive = false

    /// Provisional board entries, oldest first. Preserve duplicates so a
    /// later, unheard "Yes" never removes an earlier, rendered "Yes".
    var unheardTurns: [Turn] {
        var turns = unsettledTurns.compactMap { entry in
            entry.state.withLock { $0.heard } ? nil : entry.turn
        }
        if let turn = realtimePublished, !realtimeCommitted,
           !realtimeAudioState.withLock({ $0.heard }) {
            turns.append(turn)
        }
        return turns
    }

    private nonisolated final class RealtimeInput: @unchecked Sendable {
        let session = OSAllocatedUnfairLock<(any CallAgentRealtimeSession)?>(initialState: nil)
        func install(_ value: (any CallAgentRealtimeSession)?) { session.withLock { $0 = value } }
        func append(_ pcm: Data) { session.withLock { $0?.appendAudio(pcm) } }
    }

    nonisolated func appendRemoteAudio(_ pcm: Data) { realtimeInput.append(pcm) }

    func realtimeAudioSink() -> (@Sendable (Data) -> Void)? {
        guard config?.backend == .doubaoRealtime else { return nil }
        let input = realtimeInput
        return { pcm in input.append(pcm) }
    }

    /// A fresh call can skip `begin` (e.g. starting muted). Clear the previous
    /// conversation even then, before a later route rebuild can resume it.
    func resetConversation() {
        userOwnsCall = false
        history.removeAll()
        unanswered.removeAll()
        localUtterances.removeAll()
        handBackIndex = nil
        manualRecords.removeAll()
        manualCaptureActive = false
        pendingRealtimeContext.removeAll()
    }

    /// Starts a call. Replies only after the far end speaks first, which is
    /// how a call one answers goes; use `speakFirst` to open it instead.
    /// `resuming` keeps what was said so far, for a session rebuilt mid-call
    /// (an audio device came back, say) that is still the same conversation.
    func begin(_ config: Config, resuming: Bool = false) {
        let shouldInterrupt = phase.isActive || isFailed || !unsettledTurns.isEmpty
        stopActiveOutput(interrupting: shouldInterrupt)
        self.config = config
        if !resuming { resetConversation() }
        // Credentials may have been loading when the user muted output.
        if isOutputMuted || isOriginalHeld || userOwnsCall {
            userOwnsCall = true
            if config.backend == .doubaoRealtime { beginManualCapture() }
            phase = .handedOver
            return
        }
        phase = .listening
        if config.backend == .doubaoRealtime {
            startRealtime(config, resuming: resuming)
            return
        }
        // A reply the rebuild cut off is still owed.
        if resuming, phase == .listening,
           !unanswered.isEmpty || history.last?.role == .user {
            scheduleReply(after: replyDelay)
        }
    }

    func end() {
        if manualCaptureActive { flushUnanswered() }
        let shouldInterrupt = phase.isActive || isFailed || !unsettledTurns.isEmpty
        stopActiveOutput(interrupting: shouldInterrupt)
        config = nil
        phase = .off
    }

    /// Freezes any in-flight reply and realtime callbacks, interrupts the
    /// playback lane synchronously, and only then decides whether an active
    /// turn was actually heard before withdrawing it.
    private func stopActiveOutput(interrupting: Bool) {
        _ = freezeReply()
        detachRealtime()
        if interrupting { emitInterrupt(through: audioTurn) }
        settleUnsettledTurns(through: audioTurn, interrupted: interrupting)
        finishRealtimeTurn(interrupted: true)
    }

    /// Saves edits to the goal or material. Legacy replies use them next;
    /// realtime applies them to a new session on the next explicit handback.
    func updateBrief(materials: String, goal: String) {
        config?.materials = materials
        config?.goal = goal
        // Realtime edits are applied in the next explicit handback's initial
        // instructions. Updating the server session was acknowledged without
        // changing model behavior in verified calls. Never open a paid new
        // session for each keystroke in the editor.
    }

    /// Opens with a model-written greeting in legacy mode, or a literal short
    /// greeting in realtime mode, whose speech API does not infer text answers.
    func speakFirst() {
        guard phase == .listening, !isRealtimeConnecting, !isOutputMuted else { return }
        if config?.backend == .doubaoRealtime {
            realtimeAcceptsOutput = true
            // This API speaks supplied text; it does not turn a text prompt
            // into an inferred answer. Open with a literal greeting only.
            realtime?.speak(config?.theirLanguage == "en" ? "Hello." : "您好。")
            return
        }
        scheduleReply(after: .zero)
    }

    // MARK: - what the call hears

    /// The far end started a sentence. A reply still being written answers
    /// what they said before it, so it is thrown away and rewritten once
    /// they finish; one being spoken stops, rather than talk over them.
    func noteRemoteSpeechStarted() {
        if config?.backend == .doubaoRealtime { return }
        guard phase.isActive else { return }
        cancelReply(interrupting: true)
        phase = .listening
    }

    func noteRemote(_ sentence: String) {
        let text = sentence.trimmingCharacters(in: .whitespacesAndNewlines)
        guard config != nil, !text.isEmpty else { return }
        if config?.backend == .doubaoRealtime {
            // The realtime model consumes PCM itself. AST text is only used
            // to remember the human-held part while realtime input is muted.
            if manualCaptureActive { unanswered.append(text) }
            return
        }
        unanswered.append(text)
        guard phase == .listening || phase == .thinking else { return }
        scheduleReply(after: replyDelay)
    }

    /// The user started speaking: they have the floor.
    func noteLocalSpeech() {
        if phase.isActive {
            takeOver()
            return
        }
        guard phase == .handedOver || isFailed else { return }
        if isFailed && !userOwnsCall {
            // A person can take over after the connection has already failed.
            // Keep the failure visible and the manual retry available, but
            // never let a route rebuild silently give the call back.
            userOwnsCall = true
            if config?.backend == .doubaoRealtime {
                detachRealtime()
                beginManualCapture()
            }
        }
        if !unsettledTurns.isEmpty || audioTurn > lastInterruptedTurn {
            // After `hang_up = true` (`.handedOver`) or a partial TTS failure
            // (`.failed`), agent audio may still be playing or queued behind
            // draining user speech. Silence it without clearing `.failed` so
            // muting or briefly intervening still allows `handBack()` to retry
            // an unanswered question.
            interruptPendingOutput()
        }
    }

    /// Reserve a place without telling the model that untranslated text has
    /// already been heard. New questions remain separate from the old answer.
    func noteLocalSource(_ id: String, afterHandBack: Bool) {
        guard config != nil, !localUtterances.contains(where: { $0.id == id }) else { return }
        if !afterHandBack { flushUnanswered() }
        let index = afterHandBack ? handBackIndex ?? history.count : history.count
        localUtterances.append(.init(id: id, index: index, translated: false))
        if localUtterances.count > 128 { localUtterances.removeFirst() }
    }

    /// One cumulative translation can be corrected after several later turns.
    func noteLocal(_ sentence: String, utterance: String? = nil, afterHandBack: Bool = false) {
        let text = sentence.trimmingCharacters(in: .whitespacesAndNewlines)
        guard config != nil, !text.isEmpty else { return }
        if let utterance { noteLocalSource(utterance, afterHandBack: afterHandBack) }
        let slot = localUtterances.firstIndex { $0.id == utterance }
        if let slot, localUtterances[slot].translated {
            history[localUtterances[slot].index].content = text
            if isRealtimeConnecting { pendingRealtimeContext = Self.contextPairs(history) }
            return
        }
        if slot == nil && !afterHandBack { flushUnanswered() }
        let fallback = afterHandBack ? handBackIndex ?? history.count : history.count
        let index = slot.map { localUtterances[$0].index } ?? fallback
        // Two untranslated sentences can share an insertion point. Retain
        // their source order even if the second translation arrives first.
        for i in localUtterances.indices {
            let other = localUtterances[i]
            let follows = other.translated || i > (slot ?? localUtterances.count)
            if other.index > index || (other.index == index && follows) {
                localUtterances[i].index += 1
            }
        }
        if let slot { localUtterances[slot].translated = true }
        if let boundary = handBackIndex, index < boundary || (index == boundary && afterHandBack) {
            handBackIndex = boundary + 1
        }
        for i in manualRecords.indices where manualRecords[i] >= index { manualRecords[i] += 1 }
        for i in unsettledTurns.indices {
            if let tracked = unsettledTurns[i].historyIndex, tracked >= index {
                unsettledTurns[i].historyIndex = tracked + 1
            }
        }
        history.insert(.init(role: .assistant, content: text), at: index)
        rememberManualRecord(index)
        if isRealtimeConnecting { pendingRealtimeContext = Self.contextPairs(history) }
    }

    func takeOver() {
        guard config != nil, phase != .handedOver else { return }
        userOwnsCall = true
        let isRealtime = config?.backend == .doubaoRealtime
        if isRealtime {
            // Handback always creates a new paid session. Retire the old
            // one now so a late close/failure cannot reclaim the floor.
            detachRealtime(cancelResponse: true)
        }
        interruptPendingOutput()
        if isRealtime {
            finishRealtimeTurn(interrupted: true)
            beginManualCapture()
        }
        phase = .handedOver
    }

    private func beginManualCapture() {
        guard !manualCaptureActive else { return }
        if history.last?.role == .user { rememberManualRecord(history.count - 1) }
        manualCaptureActive = true
    }

    private func rememberManualRecord(_ index: Int) {
        guard !manualRecords.contains(index) else { return }
        let position = manualRecords.firstIndex { $0 > index } ?? manualRecords.endIndex
        manualRecords.insert(index, at: position)
        if manualRecords.count > 40 { manualRecords.removeFirst() }
    }

    /// Skip includes speech that is already on the board but has not yet
    /// reached the player. Leave unrelated pending questions and handoffs alone.
    func skipCurrentSpeech() {
        guard phase == .speaking else { return }
        let isRealtime = config?.backend == .doubaoRealtime
        if isRealtime {
            invalidateRealtimeOutput()
            realtime?.cancelResponse()
        }
        interruptPendingOutput()
        if isRealtime { finishRealtimeTurn(interrupted: true) }
        phase = .listening
        if !isRealtime, !unanswered.isEmpty { scheduleReply(after: replyDelay) }
    }

    func handBack() {
        guard canHandBack else { return }
        userOwnsCall = false
        playbackSink?.handBack()
        let hadUnanswered = !unanswered.isEmpty
        flushUnanswered()
        handBackIndex = history.count
        if let config, config.backend == .doubaoRealtime {
            manualCaptureActive = false
            // The provider acknowledges session.update but the live model
            // retained its original brief in verified calls. A human handback
            // explicitly starts a new model session with the updated initial
            // instructions, then restores bounded QA after ready.
            phase = .listening
            begin(config, resuming: true)
            return
        }
        // A reply that failed had already taken the far end's words into
        // the history; they are still owed an answer.
        // An opening that failed is owed too: nothing was said yet at all.
        let owed = isFailed && (history.last?.role == .user || history.isEmpty)
        phase = .listening
        if hadUnanswered || owed { scheduleReply(after: replyDelay) }
    }

    private var isFailed: Bool {
        if case .failed = phase { return true }
        return false
    }

    private func detachRealtime(cancelResponse: Bool = false) {
        realtimeEpoch &+= 1
        invalidateRealtimeOutput()
        realtimeInput.install(nil)
        realtime?.onEvent = nil
        if cancelResponse {
            realtime?.cancelResponse()
            realtime?.setMuted(true)
        }
        if cancelResponse && !isRealtimeConnecting {
            realtime?.closeAfterTakeover()
        } else {
            realtime?.abort()
        }
        realtime = nil
        isRealtimeConnecting = false
        pendingRealtimeContext = []
    }

    private func invalidateRealtimeOutput() {
        realtimeDelivery.withLock { $0 &+= 1 }
        realtimeAcceptsOutput = false
        if let id = realtimeResponseID { realtimeCanceledIDs.insert(id) }
    }

    private func startRealtime(_ config: Config, resuming: Bool) {
        guard config.speech.appID.isEmpty, config.speech.isComplete else {
            phase = .failed("Doubao realtime requires an API Key without App ID")
            return
        }
        realtimeText = ""
        realtimePublished = nil
        realtimeAudioState = OSAllocatedUnfairLock(initialState: AudioState())
        realtimeAudioTurn = 0
        realtimeAudioOpen = false
        realtimeCommitted = false
        realtimeResponseID = nil
        realtimeCanceledIDs = []
        pendingRealtimeContext = resuming ? Self.contextPairs(history) : []
        realtimeAcceptsOutput = true
        let session = services.makeRealtime(.init(
            apiKey: config.speech.accessToken, instructions: realtimeInstructions(config),
            voice: config.realtimeVoice.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? DoubaoRealtimeClient.defaultVoice
                : config.realtimeVoice.trimmingCharacters(in: .whitespacesAndNewlines)
        ))
        realtime = session
        isRealtimeConnecting = true
        realtimeInput.install(nil)
        let epoch = realtimeEpoch
        let delivery = realtimeDelivery
        session.onEvent = { [weak self] event in
            let received = delivery.withLock { $0 }
            Task { @MainActor [weak self] in
                guard let self, self.realtimeEpoch == epoch,
                      received == delivery.withLock({ $0 }),
                      self.config?.backend == .doubaoRealtime else { return }
                self.handleRealtime(event)
            }
        }
        session.connect()
    }

    private func handleRealtime(_ event: DoubaoRealtimeClient.Event) {
        switch event.kind {
        case .ready:
            isRealtimeConnecting = false
            if !pendingRealtimeContext.isEmpty {
                realtime?.injectContext(pendingRealtimeContext)
                pendingRealtimeContext = []
            }
            if phase != .handedOver { realtimeInput.install(realtime) }
        case .sourceSpeechStarted:
            guard phase != .handedOver else { return }
            interruptPendingOutput()
            finishRealtimeTurn(interrupted: true)
            realtimeResponseID = nil
            realtimeText = ""
            realtimeAudioState = OSAllocatedUnfairLock(initialState: AudioState())
            realtimeAudioTurn = 0
            realtimeCommitted = false
            realtimeAcceptsOutput = true
            phase = .listening
        case .sourceTranscript:
            guard phase != .handedOver, event.isFinal,
                  let text = event.text, !text.isEmpty else { return }
            for entry in unsettledTurns where entry.state.withLock({ $0.heard }) {
                settleTurn(entry.turnID, played: true)
            }
            history.append(.init(role: .user, content: text))
            phase = .thinking
        case .responseText, .audio, .audioComplete, .responseDone:
            guard phase != .handedOver, realtimeAcceptsOutput,
                  event.responseID.map({ !realtimeCanceledIDs.contains($0) }) ?? true else { return }
            // An initial text or audio delta can precede the first named
            // event. Attach the ID to the existing turn without losing its
            // provisional caption or an already queued playback receipt.
            if realtimeAudioTurn != 0, realtimeResponseID == nil {
                realtimeResponseID = event.responseID
            }
            let startsAnonymous = realtimeAudioTurn == 0 && event.responseID == nil
                && (event.kind == .responseText || event.kind == .audio)
            let startsNamed = event.responseID.map { realtimeResponseID != $0 } ?? false
            if startsAnonymous || startsNamed {
                if realtimeResponseID != nil {
                    if !realtimeCommitted, realtimeAudioTurn != 0 {
                        emitInterrupt(through: realtimeAudioTurn)
                    }
                    finishRealtimeTurn(interrupted: true, endOpenAudio: true)
                } else if let prevMax = unsettledTurns.map(\.turnID).max() {
                    emitInterrupt(through: prevMax)
                    settleUnsettledTurns(through: prevMax, interrupted: true)
                }
                realtimeResponseID = event.responseID
                realtimeText = ""
                realtimePublished = nil
                realtimeAudioState = OSAllocatedUnfairLock(initialState: AudioState())
                realtimeAudioTurn = nextAudioTurn()
                realtimeCommitted = false
            }
            switch event.kind {
            case .responseText:
                guard !realtimeAudioState.withLock({ $0.dropped }) else { break }
                if let text = event.text {
                    realtimeText = event.isFinal ? text : realtimeText + text
                    guard !realtimeText.isEmpty else { break }
                    let previous = realtimePublished
                    var turn = previous ?? Turn(say: realtimeText, gloss: "", hangsUp: false)
                    turn.say = realtimeText
                    realtimePublished = turn
                    if let previous { onTurnUpdated?(previous, turn) }
                    else { onTurn?(turn) }
                    phase = .speaking
                }
            case .audio:
                if let audio = event.audio, !audio.isEmpty {
                    let turnID = realtimeAudioTurn
                    let stateLock = realtimeAudioState
                    realtimeAudioOpen = true
                    phase = .speaking
                    if let playbackSink {
                        let delivery = playbackSink.enqueue(audio, turnID) { [weak self] played in
                            stateLock.withLock {
                                if played { $0.heard = true } else { $0.dropped = true }
                            }
                            if !played, Thread.isMainThread {
                                MainActor.assumeIsolated {
                                    self?.handlePlaybackSettled(turnID: turnID, played: false)
                                }
                            } else {
                                Task { @MainActor [weak self] in
                                    self?.handlePlaybackSettled(turnID: turnID, played: played)
                                }
                            }
                        }
                        stateLock.withLock { state in
                            switch delivery {
                            case .played: state.heard = true
                            case .queued: state.queued = true
                            case .rejected: break
                            }
                        }
                    } else {
                        stateLock.withLock { $0.heard = true }
                        onAudio?(audio)
                    }
                }
            case .audioComplete:
                realtimeAudioOpen = false
                emitSpeechEnd(turn: realtimeAudioTurn)
            case .responseDone:
                finishRealtimeTurn(interrupted: false, endOpenAudio: true)
                phase = .listening
            default: break
            }
        case .interrupted:
            guard phase != .handedOver else { return }
            interruptPendingOutput()
            finishRealtimeTurn(interrupted: true)
            phase = .listening
        case .failed:
            invalidateRealtimeOutput()
            realtimeInput.install(nil)
            isRealtimeConnecting = false
            interruptPendingOutput()
            finishRealtimeTurn(interrupted: true)
            phase = .failed(event.text ?? "Doubao realtime session failed")
        case .closed:
            invalidateRealtimeOutput()
            realtimeInput.install(nil)
            isRealtimeConnecting = false
            interruptPendingOutput()
            finishRealtimeTurn(interrupted: true)
            phase = .failed("Doubao realtime session closed")
        case .other:
            break
        }
    }

    private func finishRealtimeTurn(interrupted: Bool, endOpenAudio: Bool = false) {
        let turnID = realtimeAudioTurn
        if let id = realtimeResponseID { realtimeCanceledIDs.insert(id) }
        if realtimeAudioOpen {
            realtimeAudioOpen = false
            if endOpenAudio { emitSpeechEnd(turn: turnID) }
        }
        if let turn = realtimePublished, !realtimeCommitted {
            let state = realtimeAudioState.withLock { $0 }
            if state.heard {
                if !turn.say.isEmpty {
                    history.append(.init(role: .assistant, content: turn.say))
                    realtimeCommitted = true
                    onTurnConfirmed?(turn)
                }
            } else if !interrupted, state.queued, !state.dropped {
                unsettledTurns.append(.init(
                    turnID: turnID, turn: turn, historyIndex: nil, state: realtimeAudioState
                ))
            } else {
                onTurnWithdrawn?(turn)
            }
        }
        realtimePublished = nil
        realtimeAudioTurn = 0
        realtimeCommitted = false
        realtimeResponseID = nil
    }

    /// The protocol only accepts complete QA pairs. A trailing unanswered
    /// question is kept locally until the caller speaks again after handback.
    static func contextPairs(_ messages: [ChatCompletionClient.Message]) -> [DoubaoRealtimeClient.ContextItem] {
        var pairs: [DoubaoRealtimeClient.ContextItem] = []
        var question = ""
        var answer = ""
        func flush() {
            guard !question.isEmpty, !answer.isEmpty else { return }
            pairs += [.init(role: .user, text: question), .init(role: .assistant, text: answer)]
        }
        for message in messages {
            switch message.role {
            case .user:
                if !answer.isEmpty { flush(); question = ""; answer = "" }
                question = Self.combineContext(question, message.content)
            case .assistant:
                if !question.isEmpty { answer = Self.combineContext(answer, message.content) }
            case .system: break
            }
        }
        flush()
        return Self.boundedContext(pairs)
    }

    private static func boundedContext(_ items: [DoubaoRealtimeClient.ContextItem]) -> [DoubaoRealtimeClient.ContextItem] {
        // The service accepts at most twenty complete QA pairs. The byte
        // budget also bounds duplicated manual context in the instructions.
        let recent = Array(items.suffix(40))
        var pairs: [[DoubaoRealtimeClient.ContextItem]] = []
        var remaining = 16_000
        for index in stride(from: recent.count - 2, through: 0, by: -2) {
            guard index >= 0 else { break }
            var pair = Array(recent[index...index + 1])
            for offset in pair.indices {
                // Truncate at character boundaries, never inside UTF-8.
                pair[offset].text = Self.boundedText(pair[offset].text, bytes: 4_000)
            }
            let bytes = pair.reduce(0) { $0 + $1.text.utf8.count }
            guard bytes <= remaining else { break }
            remaining -= bytes
            pairs.append(pair)
        }
        return pairs.reversed().flatMap { $0 }
    }

    private static func combineContext(_ first: String, _ second: String) -> String {
        first.isEmpty ? second : first + "\n" + second
    }

    /// Keep the beginning for context and the end for a correction or the
    /// actual question. Make omissions explicit and preserve whole characters.
    private static func boundedText(_ text: String, bytes limit: Int) -> String {
        guard text.utf8.count > limit else { return text }
        let marker = "…"
        let available = limit - marker.utf8.count
        guard available > 0 else { return "" }
        var start = text.startIndex
        var used = 0
        while start < text.endIndex {
            let bytes = text[start].utf8.count
            guard used + bytes <= available / 2 else { break }
            used += bytes
            text.formIndex(after: &start)
        }
        var end = text.endIndex
        while end > start {
            let previous = text.index(before: end)
            let bytes = text[previous].utf8.count
            guard used + bytes <= available else { break }
            used += bytes
            end = previous
        }
        return text[..<start] + marker + text[end...]
    }

    private func manualContext() -> [ChatCompletionClient.Message] {
        var remaining = 16_000
        var bounded: [ChatCompletionClient.Message] = []
        for index in manualRecords.reversed() {
            var message = history[index]
            message.content = Self.boundedText(message.content, bytes: min(4_000, remaining))
            if message.content.isEmpty { continue }
            remaining -= message.content.utf8.count
            bounded.append(message)
        }
        return bounded.reversed()
    }

    private func realtimeInstructions(_ config: Config) -> String {
        let manual = manualContext().map { "\($0.role == .user ? "对方" : "用户本人")：\($0.content)" }
            .joined(separator: "\n")
        return """
        你正在替用户本人打一通电话。以用户本人的第一人称自然回答，只说\(Self.languageName(config.theirLanguage))。
        通话目标：\(config.goal)
        原始参考资料（没有的事实不要编造）：\(config.materials)
        不要朗读识别过程、说明、JSON、中文释义或双语字幕。简短回答对方，等待对方说完；不要自问自答。
        最新人工接管记录具有最高优先级：以下记录中的新决定、新时间和修正覆盖原始参考资料的旧信息。
        \(manual.isEmpty ? "（尚无人工变更）" : manual)
        """
    }

    // MARK: - replying

    private func nextAudioTurn() -> Int {
        audioTurn &+= 1
        return audioTurn
    }

    private func emitInterrupt(through turn: Int) {
        lastInterruptedTurn = max(lastInterruptedTurn, turn)
        if let playbackSink {
            playbackSink.interrupt(turn)
        } else {
            onInterrupt?()
        }
    }

    private func emitSpeechEnd(turn: Int) {
        if let playbackSink {
            playbackSink.endTurn(turn)
        } else {
            onSpeechEnd?()
        }
    }

    private func freezeReply() -> Int? {
        generation &+= 1
        replyTask?.cancel()
        replyTask = nil
        guard let active = activeReplyAudio else { return nil }
        activeReplyAudio = nil
        active.state.withLock { $0.active = false }
        return active.turnID
    }

    private func settleTurn(_ turnID: Int, played: Bool) {
        guard let position = unsettledTurns.firstIndex(where: { $0.turnID == turnID }) else { return }
        let entry = unsettledTurns.remove(at: position)
        // A rendered chunk can still be waiting for its MainActor callback
        // when interruption synchronously drops another chunk of that turn.
        if played || entry.state.withLock({ $0.heard }) {
            if entry.historyIndex == nil, !entry.turn.say.isEmpty {
                history.append(.init(role: .assistant, content: entry.turn.say))
            }
            onTurnConfirmed?(entry.turn)
        } else if let index = entry.historyIndex {
            withdraw(entry.turn, at: index)
        } else {
            onTurnWithdrawn?(entry.turn)
        }
    }

    private func handlePlaybackSettled(turnID: Int, played: Bool) {
        if unsettledTurns.contains(where: { $0.turnID == turnID }) {
            settleTurn(turnID, played: played)
            return
        }
        if !played, turnID == realtimeAudioTurn, let turn = realtimePublished,
           !realtimeCommitted, !realtimeAudioState.withLock({ $0.heard }) {
            onTurnWithdrawn?(turn)
            realtimePublished = nil
        }
    }

    private func settleUnsettledTurns(through turnLimit: Int, interrupted: Bool) {
        let candidates = unsettledTurns.filter { $0.turnID <= turnLimit }
        for entry in candidates {
            let state = entry.state.withLock { $0 }
            if state.heard {
                settleTurn(entry.turnID, played: true)
            } else if interrupted || !state.queued || state.dropped {
                settleTurn(entry.turnID, played: false)
            }
        }
    }

    private func interruptPendingOutput(through turnLimit: Int? = nil) {
        let frozen = freezeReply()
        let limit = max(turnLimit ?? audioTurn, frozen ?? 0)
        emitInterrupt(through: limit)
        settleUnsettledTurns(through: limit, interrupted: true)
    }

    private func cancelReply(interrupting: Bool = false) {
        let frozen = freezeReply()
        if interrupting {
            let limit = max(audioTurn, frozen ?? 0)
            emitInterrupt(through: limit)
            settleUnsettledTurns(through: limit, interrupted: true)
        } else if let frozen {
            settleUnsettledTurns(through: frozen, interrupted: false)
        }
    }

    private func scheduleReply(after delay: Duration) {
        if replyTask != nil { cancelReply() } else { generation &+= 1 }
        let expected = generation
        let sleep = services.sleep
        replyTask = Task { [weak self] in
            if delay > .zero { try? await sleep(delay) }
            guard !Task.isCancelled else { return }
            await self?.reply(generation: expected)
        }
    }

    private func flushUnanswered() {
        guard !unanswered.isEmpty else { return }
        history.append(.init(role: .user, content: unanswered.joined(separator: " ")))
        if manualCaptureActive { rememberManualRecord(history.count - 1) }
        unanswered.removeAll()
    }

    /// Up to twenty recent QA exchanges plus the current question. Limit
    /// UTF-8 bytes as well as count so one long transcription cannot consume
    /// the entire request. Only the wire context is windowed.
    private func chatMessages(_ config: Config) -> [ChatCompletionClient.Message] {
        var remaining = 16_000
        var recent: [ChatCompletionClient.Message] = []
        for var message in history.suffix(41).reversed() {
            message.content = Self.boundedText(message.content, bytes: 4_000)
            let bytes = message.content.utf8.count
            guard bytes <= remaining else { break }
            remaining -= bytes
            recent.append(message)
        }
        if recent.count < history.count {
            // Start at a question, never the detached answer of an older pair.
            while recent.count > 1, recent.last?.role == .assistant { recent.removeLast() }
        }

        var prompt = Self.systemPrompt(config)
        var corrections: [String] = []
        let first = history.count - recent.count
        remaining = 4_000
        for index in manualRecords.suffix(8).reversed() where index < first {
            let text = Self.boundedText(history[index].content, bytes: remaining)
            guard !text.isEmpty else { break }
            corrections.append(text)
            remaining -= text.utf8.count
        }
        if !corrections.isEmpty {
            prompt += "\n用户本人在此前接管时说过的话（按时间顺序，以最新修正为准）：\n"
                + corrections.reversed().joined(separator: "\n")
        }
        var messages = [ChatCompletionClient.Message(role: .system, content: prompt)]
        if history.isEmpty {
            messages.append(.init(role: .user, content: Self.openingCue))
        } else {
            messages.append(contentsOf: recent.reversed())
        }
        return messages
    }

    private func reply(generation expected: Int) async {
        guard let config, generation == expected else { return }
        flushUnanswered()
        phase = .thinking
        let messages = chatMessages(config)
        let raw: String
        do {
            raw = try await services.complete(messages, config.chat)
        } catch {
            guard generation == expected else { return }
            BridgeLog.socket.error("agent chat failed: \(error.localizedDescription)")
            replyTask = nil
            phase = .failed(error.localizedDescription)
            return
        }
        guard generation == expected, !Task.isCancelled else { return }
        let turn = Self.parseTurn(raw)
        guard !turn.say.isEmpty else {
            replyTask = nil
            phase = .failed("chat reply had no content")
            return
        }
        let turnIndex = history.count
        history.append(.init(role: .assistant, content: turn.say))

        let playbackSink = self.playbackSink
        let onAudio = self.onAudio
        let turnID = nextAudioTurn()
        let audioState = OSAllocatedUnfairLock(initialState: AudioState())
        unsettledTurns.append(.init(turnID: turnID, turn: turn, historyIndex: turnIndex, state: audioState))
        activeReplyAudio = (turnID, audioState)
        onTurn?(turn)
        phase = .speaking
        var failure: (any Error)?
        do {
            try await services.synthesize(
                turn.say, config.speakerID, Self.synthesisLanguage(config.theirLanguage), config.speech
            ) { [weak self] pcm in
                // Release `audioState` before entering `playbackSink.enqueue` so
                // synchronous promotion callbacks never recursively lock it.
                guard audioState.withLock({ $0.active }) else { return }
                if let playbackSink {
                    let delivery = playbackSink.enqueue(pcm, turnID) { [weak self] played in
                        audioState.withLock {
                            if played { $0.heard = true } else { $0.dropped = true }
                        }
                        if !played, Thread.isMainThread {
                            MainActor.assumeIsolated {
                                self?.handlePlaybackSettled(turnID: turnID, played: false)
                            }
                        } else {
                            Task { @MainActor [weak self] in
                                self?.handlePlaybackSettled(turnID: turnID, played: played)
                            }
                        }
                    }
                    audioState.withLock { state in
                        switch delivery {
                        case .played: state.heard = true
                        case .queued: state.queued = true
                        case .rejected: break
                        }
                    }
                } else {
                    audioState.withLock { $0.heard = true }
                    onAudio?(pcm)
                }
            }
        } catch {
            failure = error
        }
        // A canceled provider may still return. It cannot mutate the history
        // or callbacks belonging to the next reply or rebuilt conversation.
        guard generation == expected else { return }
        if activeReplyAudio?.turnID == turnID { activeReplyAudio = nil }
        let outcome = audioState.withLock { state -> (heard: Bool, queued: Bool, dropped: Bool) in
            state.active = false
            return (state.heard, state.queued, state.dropped)
        }
        if outcome.heard {
            settleTurn(turnID, played: true)
        } else if !outcome.queued || outcome.dropped {
            settleTurn(turnID, played: false)
        }
        if let failure {
            // Close the agent's playback turn so partial audio drains cleanly.
            if outcome.heard || (outcome.queued && !outcome.dropped) { emitSpeechEnd(turn: turnID) }
            BridgeLog.socket.error("agent speech failed: \(failure.localizedDescription)")
            replyTask = nil
            phase = .failed(failure.localizedDescription)
            return
        }
        emitSpeechEnd(turn: turnID)
        replyTask = nil
        userOwnsCall = turn.hangsUp
        phase = turn.hangsUp ? .handedOver : .listening
        if phase == .listening, !unanswered.isEmpty { scheduleReply(after: replyDelay) }
    }

    private func withdraw(_ turn: Turn, at index: Int) {
        // Board identity is independent of the mutable prompt history.
        defer { onTurnWithdrawn?(turn) }
        guard history.indices.contains(index), history[index].role == .assistant,
              history[index].content == turn.say else { return }
        history.remove(at: index)
        for i in manualRecords.indices where manualRecords[i] > index { manualRecords[i] -= 1 }
        for i in localUtterances.indices where localUtterances[i].index > index {
            localUtterances[i].index -= 1
        }
        if let boundary = handBackIndex, boundary > index { handBackIndex = boundary - 1 }
        for i in unsettledTurns.indices {
            if let tracked = unsettledTurns[i].historyIndex, tracked > index {
                unsettledTurns[i].historyIndex = tracked - 1
            }
        }
    }

    // MARK: - prompt

    /// Stands in for the far end's first words when the agent opens the call.
    static let openingCue = "（电话已接通，对方还没有说话。请先开口问候并说明来意。）"

    static func systemPrompt(_ config: Config) -> String {
        let theirs = languageName(config.theirLanguage)
        let mine = languageName(config.myLanguage)
        let goal = boundedText(config.goal.trimmingCharacters(in: .whitespacesAndNewlines), bytes: 2_000)
        let materials = boundedText(config.materials.trimmingCharacters(in: .whitespacesAndNewlines), bytes: 16_000)
        return """
        你正在替用户本人打一通电话。请以用户本人的第一人称说话，不要提及自己是 AI 或助手。
        通话目标：\(goal.isEmpty ? "根据参考资料，礼貌、高效地完成沟通。" : goal)
        参考资料（只依据这些信息作答；资料里没有的事实不要编造，可以说"这个我确认一下再回复您"）：
        \(materials.isEmpty ? "（无）" : materials)

        对方说\(theirs)。每次回复都用\(theirs)，口语化，一到两句话，适合在电话里直接说出口；不要使用列表、表情或括号说明。
        历史里的 assistant 消息就是你（或用户本人）已经对对方说过的话，user 消息是对方说的话。
        只输出一个 JSON 对象，不要输出其他内容：
        {"say": "用\(theirs)说给对方的话", "gloss": "把 say 翻译成\(mine)给用户本人看", "hang_up": false}
        目标已经达成、并且双方已经道别时，hang_up 设为 true。
        """
    }

    static func languageName(_ code: String) -> String {
        let names = ["zh": "中文", "en": "英语", "ja": "日语", "ko": "韩语", "fr": "法语",
                     "de": "德语", "es": "西班牙语", "ru": "俄语", "pt": "葡萄牙语", "id": "印尼语"]
        return names[code] ?? code
    }

    /// The `explicit_language` the synthesiser takes, for the languages it
    /// names; others are left for it to infer from the text.
    static func synthesisLanguage(_ code: String) -> String? {
        let codes = ["zh": "zh-cn", "en": "en", "ja": "ja", "es": "es-mx",
                     "pt": "pt-br", "id": "id", "ko": "ko"]
        return codes[code]
    }

    /// Tolerate prose and Markdown fences around a valid turn. Never pass a
    /// partial object, reasoning block, or schema error through to speech.
    static func parseTurn(_ raw: String) -> Turn {
        let text = ChatCompletionClient.withoutReasoning(raw)
        let invalid = Turn(say: "", gloss: "", hangsUp: false)
        if text.hasPrefix("[") { return invalid }
        guard let open = text.firstIndex(of: "{") else {
            guard !text.contains("}"), !text.contains("```") else { return invalid }
            return Turn(say: text, gloss: "", hangsUp: false)
        }
        guard let close = text.lastIndex(of: "}"), open < close,
              !text[..<open].contains("["), !text[close...].contains("{"),
              let object = try? JSONSerialization.jsonObject(
                  with: Data(text[open...close].utf8)) as? [String: Any],
              let say = object["say"] as? String else { return invalid }
        return Turn(
            say: say.trimmingCharacters(in: .whitespacesAndNewlines),
            gloss: (object["gloss"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines),
            hangsUp: object["hang_up"] as? Bool ?? false
        )
    }

    #if DEBUG
    var historyForTesting: [ChatCompletionClient.Message] { history }
    var unansweredForTesting: [String] { unanswered }
    var configForTesting: Config? { config }
    #endif
}
