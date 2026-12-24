import Foundation
import Security

/// Stores the Model Studio and Doubao credentials in the login keychain.
///
/// The CLI read these from `.env`, which a bundled app cannot do: it has no
/// project directory to walk up from, and shipping a file with the key beside
/// the binary defeats the point. The keychain also survives reinstalls and
/// keeps the key out of any backup of the app's container.
///
/// The environment is still consulted first so a debug run from Xcode can
/// override the stored value with a scheme variable.
nonisolated struct CredentialStore {
    struct Credentials: Sendable, Equatable {
        var apiKey: String
        var workspaceID: String

        var isComplete: Bool { !apiKey.isEmpty && !workspaceID.isEmpty }
    }

    /// One keychain item holds both fields; they are useless apart.
    ///
    /// Spelled with the original bundle identifier rather than the current
    /// product name: renaming it would strand the credentials already stored
    /// under the old service, forcing everyone to re-enter their key.
    private static let service = "com.ikuyu.livetranslate-bridge.dashscope"
    private static let account = "default"

    static func load() -> Credentials {
        if let fromEnvironment = environmentCredentials() { return fromEnvironment }

        guard let data = read(service: service),
              let decoded = try? JSONDecoder().decode(Stored.self, from: data)
        else {
            return Credentials(apiKey: "", workspaceID: "")
        }
        return Credentials(apiKey: decoded.apiKey, workspaceID: decoded.workspaceID)
    }

    @discardableResult
    static func save(_ credentials: Credentials) -> Bool {
        guard let data = try? JSONEncoder().encode(
            Stored(apiKey: credentials.apiKey, workspaceID: credentials.workspaceID)
        ) else { return false }
        return write(data, service: service)
    }

    @discardableResult
    static func clear() -> Bool { delete(service: service) }

    /// Whichever provider's credentials a session needs.
    enum ForProvider: Sendable, Equatable {
        case gemini(GeminiCredentials)
        case qwen(Credentials)
        case doubao(DoubaoCredentials)
        case openai(OpenAICredentials)
    }

    static func load(for provider: TranslationProvider) -> ForProvider {
        switch provider {
        case .gemini: .gemini(loadGemini())
        case .qwen: .qwen(load())
        case .doubao: .doubao(loadDoubao())
        case .openai: .openai(loadOpenAI())
        }
    }

    // MARK: - OpenAI

    struct OpenAICredentials: Sendable, Equatable, Codable {
        var apiKey: String = ""
        /// A gateway that forwards the realtime endpoints; empty for OpenAI.
        var baseURL: String = ""

        var isComplete: Bool { !apiKey.isEmpty }
    }

    private static let openAIService = "com.ikuyu.livetranslate-bridge.openai"

    /// The keychain's copy only, for Settings, which must not save an
    /// environment override back.
    static func loadStoredOpenAI() -> OpenAICredentials {
        read(service: openAIService)
            .flatMap { try? JSONDecoder().decode(OpenAICredentials.self, from: $0) } ?? OpenAICredentials()
    }

    static func loadOpenAI() -> OpenAICredentials {
        let environment = ProcessInfo.processInfo.environment
        guard let key = environment["OPENAI_API_KEY"], !key.isEmpty else { return loadStoredOpenAI() }
        return OpenAICredentials(apiKey: key, baseURL: environment["OPENAI_BASE_URL"] ?? "")
    }

    @discardableResult
    static func saveOpenAI(_ credentials: OpenAICredentials) -> Bool {
        guard let data = try? JSONEncoder().encode(credentials) else { return false }
        return write(data, service: openAIService)
    }

    @discardableResult
    static func clearOpenAI() -> Bool { delete(service: openAIService) }

    // MARK: - Gemini

    struct GeminiCredentials: Sendable, Equatable, Codable {
        static let defaultVoiceName = "Fola"

        enum AuthMode: String, CaseIterable, Identifiable, Sendable, Codable {
            case vertexADC
            case apiKey
            var id: String { rawValue }
        }

        var authMode: AuthMode = .vertexADC
        /// Optional Google Cloud Resource Project override; empty uses
        /// `GOOGLE_CLOUD_PROJECT` or the ADC file's `quota_project_id`.
        var projectID: String = ""
        /// Used only when `authMode == .apiKey`.
        var apiKey: String = ""
        /// Preset voice name when voice cloning is off; empty defaults to `Fola`.
        var voiceName: String = GeminiCredentials.defaultVoiceName
        /// Whether input speech already in the target language is echoed back.
        var echoTargetLanguage: Bool = false
        /// Set when an existing Keychain entry cannot be read or decoded so
        /// startup never falls back silently from API Key mode to Vertex ADC.
        fileprivate(set) var keychainReadFailed: Bool = false

        enum CodingKeys: String, CodingKey {
            case authMode, projectID, apiKey, voiceName, echoTargetLanguage
        }

        init(
            authMode: AuthMode = .vertexADC,
            projectID: String = "",
            apiKey: String = "",
            voiceName: String = GeminiCredentials.defaultVoiceName,
            echoTargetLanguage: Bool = false,
            keychainReadFailed: Bool = false
        ) {
            self.authMode = authMode
            self.projectID = projectID
            self.apiKey = apiKey
            self.voiceName = voiceName
            self.echoTargetLanguage = echoTargetLanguage
            self.keychainReadFailed = keychainReadFailed
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            authMode = try container.decodeIfPresent(AuthMode.self, forKey: .authMode) ?? .vertexADC
            projectID = try container.decodeIfPresent(String.self, forKey: .projectID) ?? ""
            apiKey = try container.decodeIfPresent(String.self, forKey: .apiKey) ?? ""
            voiceName = try container.decodeIfPresent(String.self, forKey: .voiceName)
                ?? Self.defaultVoiceName
            echoTargetLanguage = try container.decodeIfPresent(Bool.self, forKey: .echoTargetLanguage)
                ?? false
            keychainReadFailed = false
        }
    }

    private static let geminiService = "com.ikuyu.livetranslate-bridge.gemini"

    static var geminiAPIKeyFromEnvironment: Bool {
        let key = ProcessInfo.processInfo.environment["GEMINI_API_KEY"]?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return !key.isEmpty
    }

    /// Loads only the Keychain-persisted Gemini configuration, never merging
    /// temporary environment variables, so Settings cannot accidentally save
    /// an override back to the Keychain.
    static func loadStoredGemini() -> GeminiCredentials {
        let (status, data) = readStatus(service: geminiService)
        return decodeGeminiKeychainItem(status: status, data: data)
    }

    static func loadGemini() -> GeminiCredentials {
        applyingGeminiEnvironment(to: loadStoredGemini())
    }

    static func decodeGeminiKeychainItem(status: OSStatus, data: Data?) -> GeminiCredentials {
        if status == errSecItemNotFound {
            return GeminiCredentials(authMode: .vertexADC)
        }
        guard status == errSecSuccess, let data,
              let decoded = try? JSONDecoder().decode(GeminiCredentials.self, from: data) else {
            return GeminiCredentials(authMode: .vertexADC, keychainReadFailed: true)
        }
        return decoded
    }

    static func applyingGeminiEnvironment(
        to base: GeminiCredentials,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> GeminiCredentials {
        guard let key = environment["GEMINI_API_KEY"]?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !key.isEmpty else {
            return base
        }
        var effective = base
        effective.authMode = .apiKey
        effective.apiKey = key
        effective.keychainReadFailed = false
        return effective
    }

    @discardableResult
    static func saveGemini(_ credentials: GeminiCredentials) -> Bool {
        guard let data = try? JSONEncoder().encode(credentials) else { return false }
        return write(data, service: geminiService)
    }

    @discardableResult
    static func clearGemini() -> Bool { delete(service: geminiService) }

    // MARK: - Doubao

    /// Volcengine speech console credentials, kept apart from Model Studio's
    /// so switching providers never costs the other provider's key.
    struct DoubaoCredentials: Sendable, Equatable, Codable {
        /// Empty when the console issued a single API key instead.
        var appID: String
        /// The Access Token that goes with `appID`, or the API key alone.
        var accessToken: String
        /// A stock speaker for when voice cloning is off. Empty lets the
        /// service decide.
        var speakerID: String = ""
        /// A voice trained from the user's own sample (`S_…`, from the
        /// console's voice cloning). When set, both the AI agent and the
        /// user's own translated speech use it, so taking over a call never
        /// changes how "you" sound.
        var cloneSpeakerID: String = ""

        var isComplete: Bool { !accessToken.isEmpty }

        /// AI replies and our translated speech share the selected timbre.
        /// A trained voice is optional; an empty setup uses the same stock
        /// default as the interpretation client.
        var agentSpeakerID: String {
            for candidate in [cloneSpeakerID, speakerID] {
                let trimmed = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { return trimmed }
            }
            return DoubaoTranslationClient.defaultSpeakerID
        }

        init(appID: String, accessToken: String, speakerID: String = "",
             cloneSpeakerID: String = "") {
            self.appID = appID
            self.accessToken = accessToken
            self.speakerID = speakerID
            self.cloneSpeakerID = cloneSpeakerID
        }

        /// Tolerates items saved before a field existed.
        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            appID = try container.decodeIfPresent(String.self, forKey: .appID) ?? ""
            accessToken = try container.decodeIfPresent(String.self, forKey: .accessToken) ?? ""
            speakerID = try container.decodeIfPresent(String.self, forKey: .speakerID) ?? ""
            cloneSpeakerID = try container.decodeIfPresent(String.self, forKey: .cloneSpeakerID) ?? ""
        }
    }

    private static let doubaoService = "com.ikuyu.livetranslate-bridge.doubao"

    static func loadDoubao() -> DoubaoCredentials {
        let environment = ProcessInfo.processInfo.environment
        if let token = environment["DOUBAO_ACCESS_TOKEN"] ?? environment["DOUBAO_API_KEY"],
           !token.isEmpty {
            return DoubaoCredentials(appID: environment["DOUBAO_APP_ID"] ?? "",
                                     accessToken: token,
                                     speakerID: environment["DOUBAO_SPEAKER_ID"] ?? "",
                                     cloneSpeakerID: environment["DOUBAO_CLONE_SPEAKER_ID"] ?? "")
        }
        guard let data = read(service: doubaoService),
              let decoded = try? JSONDecoder().decode(DoubaoCredentials.self, from: data)
        else { return DoubaoCredentials(appID: "", accessToken: "") }
        return decoded
    }

    @discardableResult
    static func saveDoubao(_ credentials: DoubaoCredentials) -> Bool {
        guard let data = try? JSONEncoder().encode(credentials) else { return false }
        return write(data, service: doubaoService)
    }

    @discardableResult
    static func clearDoubao() -> Bool { delete(service: doubaoService) }

    // MARK: - AI agent

    /// An OpenAI-compatible chat completions endpoint for the call agent.
    /// Defaults to Volcengine Ark, where Doubao's chat models live.
    struct AgentCredentials: Sendable, Equatable, Codable {
        static let defaultBaseURL = "https://ark.cn-beijing.volces.com/api/v3"

        var baseURL: String = AgentCredentials.defaultBaseURL
        var apiKey: String = ""
        /// A model name, or an Ark endpoint ID (`ep-…`).
        var model: String = ""
        /// What was entered for the platforms not in use, by `ChatPlatform`,
        /// so trying another one does not cost the first one's key.
        var others: [String: Account] = [:]

        struct Account: Sendable, Equatable, Codable {
            var baseURL: String
            var apiKey: String
            var model: String
        }

        var isComplete: Bool { !apiKey.isEmpty && !model.isEmpty && URL(string: baseURL) != nil }

        var platform: ChatPlatform { ChatPlatform(baseURL: baseURL) }

        mutating func select(_ next: ChatPlatform) {
            let current = platform
            guard next != current else { return }
            others[current.rawValue] = Account(baseURL: baseURL, apiKey: apiKey, model: model)
            let account = others.removeValue(forKey: next.rawValue)
                ?? Account(baseURL: next.baseURL, apiKey: "", model: next.models.first ?? "")
            baseURL = account.baseURL
            apiKey = account.apiKey
            model = account.model
        }
    }

    private static let agentService = "com.ikuyu.livetranslate-bridge.agent"

    static func loadAgent() -> AgentCredentials {
        let environment = ProcessInfo.processInfo.environment
        if let key = environment["AGENT_API_KEY"], !key.isEmpty {
            return AgentCredentials(
                baseURL: environment["AGENT_BASE_URL"] ?? AgentCredentials.defaultBaseURL,
                apiKey: key, model: environment["AGENT_MODEL"] ?? ""
            )
        }
        guard let data = read(service: agentService),
              let decoded = try? JSONDecoder().decode(AgentCredentials.self, from: data)
        else { return AgentCredentials() }
        return decoded
    }

    @discardableResult
    static func saveAgent(_ credentials: AgentCredentials) -> Bool {
        guard let data = try? JSONEncoder().encode(credentials) else { return false }
        return write(data, service: agentService)
    }

    @discardableResult
    static func clearAgent() -> Bool { delete(service: agentService) }

    // MARK: - keychain

    private static func read(service: String) -> Data? {
        let (status, data) = readStatus(service: service)
        return status == errSecSuccess ? data : nil
    }

    private static func readStatus(service: String) -> (status: OSStatus, data: Data?) {
        var query = baseQuery(service: service)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess else { return (status, nil) }
        return (status, item as? Data)
    }

    private static func write(_ data: Data, service: String) -> Bool {
        // Update in place when an item already exists; SecItemAdd would fail
        // with errSecDuplicateItem.
        let update = [kSecValueData as String: data]
        let status = SecItemUpdate(
            baseQuery(service: service) as CFDictionary, update as CFDictionary
        )
        if status == errSecSuccess { return true }
        guard status == errSecItemNotFound else { return false }

        var insert = baseQuery(service: service)
        insert[kSecValueData as String] = data
        insert[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        return SecItemAdd(insert as CFDictionary, nil) == errSecSuccess
    }

    private static func delete(service: String) -> Bool {
        let status = SecItemDelete(baseQuery(service: service) as CFDictionary)
        return status == errSecSuccess || status == errSecItemNotFound
    }

    private static func baseQuery(service: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
    }

    private static func environmentCredentials() -> Credentials? {
        let environment = ProcessInfo.processInfo.environment
        guard let apiKey = environment["DASHSCOPE_API_KEY"], !apiKey.isEmpty,
              let workspaceID = environment["DASHSCOPE_WORKSPACE_ID"],
              !workspaceID.isEmpty else { return nil }
        return Credentials(apiKey: apiKey, workspaceID: workspaceID)
    }

    private struct Stored: Codable {
        let apiKey: String
        let workspaceID: String
    }
}

extension CredentialStore.AgentCredentials {
    /// Tolerates items saved before a field existed. In an extension so the
    /// memberwise initialiser stays.
    nonisolated init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            baseURL: try container.decodeIfPresent(String.self, forKey: .baseURL) ?? Self.defaultBaseURL,
            apiKey: try container.decodeIfPresent(String.self, forKey: .apiKey) ?? "",
            model: try container.decodeIfPresent(String.self, forKey: .model) ?? "",
            others: try container.decodeIfPresent([String: Account].self, forKey: .others) ?? [:]
        )
    }
}

/// A chat service the call agent can use. Told apart by its address alone, so
/// a setup saved before platforms existed gets the right one. Models follow
/// https://github.com/hoobnn/modelbay, the quickest to answer first.
nonisolated enum ChatPlatform: String, CaseIterable, Identifiable, Sendable {
    case ark, bailian, deepseek, minimax, openai, custom

    var id: String { rawValue }

    init(baseURL: String) {
        let host = URL(string: baseURL.trimmingCharacters(in: .whitespacesAndNewlines))?.host()?.lowercased() ?? ""
        func isUnder(_ domains: String...) -> Bool {
            domains.contains { host == $0 || host.hasSuffix("." + $0) }
        }
        self = if isUnder("volces.com") { .ark }
            else if isUnder("aliyuncs.com") { .bailian }
            else if isUnder("deepseek.com") { .deepseek }
            else if isUnder("minimax.cn", "minimaxi.com", "minimax.io") { .minimax }
            else if isUnder("openai.com") { .openai }
            else { .custom }
    }

    var baseURL: String {
        switch self {
        case .ark: CredentialStore.AgentCredentials.defaultBaseURL
        case .bailian: "https://dashscope.aliyuncs.com/compatible-mode/v1"
        case .deepseek: "https://api.deepseek.com"
        case .minimax: "https://api.minimax.cn/v1"
        case .openai: "https://api.openai.com/v1"
        case .custom: ""
        }
    }

    var console: URL? {
        switch self {
        case .ark: URL(string: "https://console.volcengine.com/ark")
        case .bailian: URL(string: "https://bailian.console.aliyun.com/")
        case .deepseek: URL(string: "https://platform.deepseek.com/api_keys")
        case .minimax: URL(string: "https://platform.minimax.cn/")
        case .openai: URL(string: "https://platform.openai.com/api-keys")
        case .custom: nil
        }
    }

    /// Suggestions only; any model the service has can be typed in.
    var models: [String] {
        switch self {
        case .ark: ["doubao-seed-2-2-turbo-261215", "doubao-seed-2-1-lite-260915",
                    "doubao-seed-2-1-pro-260915", "deepseek-v4-1-flash-261214",
                    "glm-5-3-flash-260828", "glm-5-4-261123", "kimi-k3-1-pro-261024"]
        case .bailian: ["deepseek-v4.1-flash-1214", "qwen4-35b-a3b", "qwen3.8-flash", "kimi-k3.1-pro",
                        "qwen3.8-max", "qwen4-max", "qwen3.7-plus", "glm-5.4"]
        case .deepseek: ["deepseek-flash", "deepseek-v4-pro"]
        case .minimax: ["MiniMax-M3.1-Flash", "MiniMax-M4-Highspeed", "MiniMax-M4"]
        case .openai: ["gpt-6-luna", "gpt-6.1-terra", "gpt-6.2-sol", "gpt-6.2-astra", "gpt-6.3-astra"]
        case .custom: []
        }
    }
}
