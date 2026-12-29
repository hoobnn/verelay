import Foundation

/// One direction of live translation, whichever service is behind it.
///
/// The audio path, the subtitle board and the diagnostics replay only ever
/// need these few calls, and they all speak `TranslationEvent` — the
/// event vocabulary the board was built on. A provider that maps its own
/// protocol onto those events can therefore stand in for Model Studio without
/// the rest of the app knowing which one is running.
nonisolated protocol LiveTranslationSession: AnyObject, Sendable {
    var onEvent: (@Sendable (TranslationEvent) -> Void)? { get set }

    /// True once the session has failed or been closed; stop sending audio.
    var isFailed: Bool { get }

    func connect()

    /// 16 kHz mono Int16 PCM, in any chunk size.
    func sendAudio(_ pcm: Data)

    /// Waits for the service to accept the session configuration. False if
    /// the connection failed first.
    func waitUntilReady(timeout: TimeInterval) async -> Bool

    /// Ends the stream so the last utterance is still delivered, then closes.
    func finish() async

    /// Most live providers send an explicit close frame. Clock-driven
    /// services may need to supply a silent tail instead.
    var liveFinishTimeout: Duration { get }
    func finishLive() async

    /// Tears down at once; nothing reopens a closed session.
    func close()
}

nonisolated extension LiveTranslationSession {
    func waitUntilReady() async -> Bool { await waitUntilReady(timeout: 15) }
    var liveFinishTimeout: Duration { .seconds(2) }
    func finishLive() async { await finish() }
}

nonisolated extension QwenTranslationClient: LiveTranslationSession {}

/// Which service translates. Stored by raw value, so the spellings are fixed.
nonisolated enum TranslationProvider: String, CaseIterable, Identifiable, Sendable {
    /// Alibaba Model Studio, qwen3.8 LiveTranslate.
    case qwen
    /// Volcengine Doubao simultaneous interpretation 2.0.
    case doubao
    /// Google Gemini 4 Live Translate (Vertex AI ADC or Gemini Developer API).
    case gemini
    /// OpenAI gpt-realtime-translate.
    case openai

    var id: String { rawValue }

    /// Whether the provider can both recognise and translate into `code`.
    /// A pair outside this set is refused before connecting, rather than left
    /// for the service to reject mid-handshake. All but Doubao cover
    /// the whole menu in `Language.common`.
    func supports(_ code: String) -> Bool {
        switch self {
        case .qwen, .gemini, .openai: true
        case .doubao: DoubaoTranslationClient.supportedLanguages.contains(code)
        }
    }

    /// Whether the provider translates between these two. Doubao pivots on
    /// Chinese or English, so one side of every pair must be one of them;
    /// the others cover every pair.
    func supportsPair(_ first: String, _ second: String) -> Bool {
        switch self {
        case .qwen, .gemini, .openai: true
        case .doubao: ["zh", "en"].contains(first) || ["zh", "en"].contains(second)
        }
    }

    /// Gemini's clock-driven S2ST stream needs ~6–7 s of trailing silence when
    /// English output runs longer than Chinese input; Qwen and Doubao close
    /// turns within 3 s.
    var silenceHangoverSeconds: Double {
        switch self {
        case .gemini, .openai: 8
        case .qwen, .doubao: 3
        }
    }

    /// Whether the provider can omit audio generation to save cost when a
    /// side's translation volume starts at zero. Gemini and OpenAI always speak.
    var supportsTextOnlyMode: Bool {
        switch self {
        case .gemini, .openai: false
        case .qwen, .doubao: true
        }
    }

    var missingCredentialsKey: String {
        switch self {
        case .qwen: "error.noCredentials"
        case .doubao: "error.noDoubaoCredentials"
        case .gemini: "error.noGeminiCredentials"
        case .openai: "error.noOpenAICredentials"
        }
    }
}
