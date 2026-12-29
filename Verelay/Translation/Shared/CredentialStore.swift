import Foundation
import os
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

        guard let decoded = read(Stored.self, service: service).value else {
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

        var isComplete: Bool { !apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    private static let openAIService = "com.ikuyu.livetranslate-bridge.openai"

    /// The keychain's copy only, for Settings, which must not save an
    /// environment override back.
    static func loadStoredOpenAI() -> OpenAICredentials {
        read(OpenAICredentials.self, service: openAIService).value ?? OpenAICredentials()
    }

    static func loadOpenAI() -> OpenAICredentials {
        let env = environment
        guard let key = env["OPENAI_API_KEY"], !key.isEmpty else { return loadStoredOpenAI() }
        return OpenAICredentials(apiKey: key, baseURL: env["OPENAI_BASE_URL"] ?? "")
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
        let key = environment["GEMINI_API_KEY"]?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return !key.isEmpty
    }

    /// Loads only the Keychain-persisted Gemini configuration, never merging
    /// temporary environment variables, so Settings cannot accidentally save
    /// an override back to the Keychain.
    static func loadStoredGemini() -> GeminiCredentials {
        let item = read(GeminiCredentials.self, service: geminiService)
        return item.value ?? GeminiCredentials(authMode: .vertexADC, keychainReadFailed: item.status != errSecItemNotFound)
    }

    static func loadGemini() -> GeminiCredentials {
        applyingGeminiEnvironment(to: loadStoredGemini())
    }

    static func applyingGeminiEnvironment(
        to base: GeminiCredentials,
        environment: [String: String] = CredentialStore.environment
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
        let env = environment
        if let token = env["DOUBAO_ACCESS_TOKEN"] ?? env["DOUBAO_API_KEY"],
           !token.isEmpty {
            return DoubaoCredentials(appID: env["DOUBAO_APP_ID"] ?? "",
                                     accessToken: token,
                                     speakerID: env["DOUBAO_SPEAKER_ID"] ?? "",
                                     cloneSpeakerID: env["DOUBAO_CLONE_SPEAKER_ID"] ?? "")
        }
        return loadStoredDoubao()
    }

    static func loadStoredDoubao() -> DoubaoCredentials {
        read(DoubaoCredentials.self, service: doubaoService).value ?? DoubaoCredentials(appID: "", accessToken: "")
    }

    @discardableResult
    static func saveDoubao(_ credentials: DoubaoCredentials) -> Bool {
        guard let data = try? JSONEncoder().encode(credentials) else { return false }
        return write(data, service: doubaoService)
    }

    /// Settings and voice training edit different fields of the same item.
    /// Merge them under one lock, without persisting environment overrides.
    static func updateDoubao(_ edit: (inout DoubaoCredentials) -> Void) -> Bool {
        let slot = slot(for: doubaoService)
        return slot.lock.withLock {
            let item = readLocked(DoubaoCredentials.self, service: doubaoService, slot: slot)
            guard item.status == errSecItemNotFound || item.status == errSecSuccess || item.status == errSecDecode
            else { return false }
            let original = item.value ?? DoubaoCredentials(appID: "", accessToken: "")
            var value = original
            edit(&value)
            // A full save can repair an undecodable item. A voice-only
            // edit must never replace the unreadable account with blanks.
            if item.status == errSecDecode && !value.isComplete { return false }
            if value == original { return true }
            guard let data = try? JSONEncoder().encode(value) else { return false }
            return writeLocked(data, service: doubaoService, slot: slot)
        }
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
        let env = environment
        if let key = env["AGENT_API_KEY"], !key.isEmpty {
            return AgentCredentials(
                baseURL: env["AGENT_BASE_URL"] ?? AgentCredentials.defaultBaseURL,
                apiKey: key, model: env["AGENT_MODEL"] ?? ""
            )
        }
        return read(AgentCredentials.self, service: agentService).value ?? AgentCredentials()
    }

    @discardableResult
    static func saveAgent(_ credentials: AgentCredentials) -> Bool {
        guard let data = try? JSONEncoder().encode(credentials) else { return false }
        return write(data, service: agentService)
    }


    // MARK: - keychain

    /// Keychain prompts may block, so keep them off the main actor and
    /// Swift's cooperative executor. Propagate the scoped test backend.
    static func inBackground<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        #if DEBUG
        let context = testState
        #endif
        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                #if DEBUG
                let result = $testState.withValue(context, operation: work)
                #else
                let result = work()
                #endif
                continuation.resume(returning: result)
            }
        }
    }

    private final class ServiceSlot: @unchecked Sendable {
        let lock = NSLock()
        var data: Data?
        // Reads already queuing behind a prompt share its failure. A later
        // independent request sees the new generation and can retry.
        let failures = OSAllocatedUnfairLock(initialState: 0)
        var lastFailure: OSStatus?
    }

    /// Per-service process-lifetime cache and lock: serialises cache and
    /// Keychain operations for the same service so concurrent reads coalesce
    /// onto a single authorization prompt and writes cannot reorder against
    /// the cache, without blocking unrelated services.
    private static let liveSlots = OSAllocatedUnfairLock(initialState: [String: ServiceSlot]())

    private static func slot(for service: String) -> ServiceSlot {
        #if DEBUG
        let slots = testState?.slots ?? liveSlots
        #else
        let slots = liveSlots
        #endif
        return slots.withLock { table in
            if let existing = table[service] { return existing }
            let created = ServiceSlot()
            table[service] = created
            return created
        }
    }

    private static var environment: [String: String] {
        #if DEBUG
        if let override = testState?.environment { return override }
        #endif
        return ProcessInfo.processInfo.environment
    }

    private static func read<Value: Decodable>(
        _ type: Value.Type, service: String
    ) -> (status: OSStatus, value: Value?) {
        let slot = slot(for: service)
        let generation = slot.failures.withLock { $0 }
        return slot.lock.withLock {
            if let failure = slot.lastFailure, slot.failures.withLock({ $0 }) != generation {
                return (failure, nil)
            }
            return readLocked(type, service: service, slot: slot)
        }
    }

    private static func readLocked<Value: Decodable>(
        _ type: Value.Type, service: String, slot: ServiceSlot
    ) -> (status: OSStatus, value: Value?) {
        let (status, data) = slot.data.map { (errSecSuccess, $0) } ?? performRead(service: service)
        guard status == errSecSuccess, let data,
              let value = try? JSONDecoder().decode(type, from: data) else {
            let failure = status == errSecSuccess ? errSecDecode : status
            slot.data = nil
            slot.lastFailure = failure
            slot.failures.withLock { $0 &+= 1 }
            if failure != errSecItemNotFound {
                BridgeLog.socket.error("[keychain] read failed: \(service) (status=\(failure))")
            }
            return (failure, nil)
        }
        slot.data = data
        slot.lastFailure = nil
        return (errSecSuccess, value)
    }

    private static func write(_ data: Data, service: String) -> Bool {
        let slot = slot(for: service)
        return slot.lock.withLock { writeLocked(data, service: service, slot: slot) }
    }

    private static func writeLocked(_ data: Data, service: String, slot: ServiceSlot) -> Bool {
        let status = performWrite(data, service: service)
        guard status == errSecSuccess else {
            BridgeLog.socket.error("[keychain] write failed: \(service) (status=\(status))")
            return false
        }
        slot.data = data
        slot.lastFailure = nil
        BridgeLog.socket.info("[keychain] saved and cached: \(service)")
        return true
    }

    private static func delete(service: String) -> Bool {
        let slot = slot(for: service)
        slot.lock.lock()
        defer { slot.lock.unlock() }

        let status = performDelete(service: service)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            BridgeLog.socket.error("[keychain] delete failed: \(service) (status=\(status))")
            return false
        }
        slot.data = nil
        slot.lastFailure = nil
        BridgeLog.socket.info("[keychain] cleared: \(service)")
        return true
    }

    private static func performRead(service: String) -> (status: OSStatus, data: Data?) {
        #if DEBUG
        if let backend = testState?.backend { return backend.read(service) }
        #endif
        var query = baseQuery(service: service)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess else { return (status, nil) }
        return (status, item as? Data)
    }

    private static func performWrite(_ data: Data, service: String) -> OSStatus {
        #if DEBUG
        if let backend = testState?.backend { return backend.write(data, service) }
        #endif
        // Update in place when an item already exists; SecItemAdd would fail
        // with errSecDuplicateItem.
        let update = [kSecValueData as String: data]
        let status = SecItemUpdate(
            baseQuery(service: service) as CFDictionary, update as CFDictionary
        )
        guard status == errSecItemNotFound else { return status }

        var insert = baseQuery(service: service)
        insert[kSecValueData as String] = data
        insert[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        return SecItemAdd(insert as CFDictionary, nil)
    }

    private static func performDelete(service: String) -> OSStatus {
        #if DEBUG
        if let backend = testState?.backend { return backend.delete(service) }
        #endif
        return SecItemDelete(baseQuery(service: service) as CFDictionary)
    }

    #if DEBUG
    struct KeychainBackend: Sendable {
        var read: @Sendable (String) -> (status: OSStatus, data: Data?)
        var write: @Sendable (Data, String) -> OSStatus
        var delete: @Sendable (String) -> OSStatus
    }

    private struct TestState: Sendable {
        let backend: KeychainBackend
        let environment: [String: String]
        let slots = OSAllocatedUnfairLock(initialState: [String: ServiceSlot]())
    }

    @TaskLocal private static var testState: TestState?

    nonisolated(nonsending) static func withTemporaryKeychain<T>(
        _ backend: KeychainBackend,
        environment: [String: String] = [:],
        _ body: nonisolated(nonsending) () async throws -> T
    ) async rethrows -> T {
        let context = TestState(backend: backend, environment: environment)
        return try await $testState.withValue(context, operation: body)
    }
    #endif

    private static func baseQuery(service: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
    }

    private static func environmentCredentials() -> Credentials? {
        let env = environment
        guard let apiKey = env["DASHSCOPE_API_KEY"], !apiKey.isEmpty,
              let workspaceID = env["DASHSCOPE_WORKSPACE_ID"],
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
