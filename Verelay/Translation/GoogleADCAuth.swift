import Foundation

/// Refreshes and caches OAuth2 access tokens from a local `authorized_user`
/// Google Application Default Credentials file without shelling out to `gcloud`.
actor GoogleADCAuth {
    nonisolated struct TokenResult: Sendable, Equatable {
        let token: String
        let resourceProject: String
        let quotaProject: String?
        let expiresAt: Date
    }

    nonisolated enum Failure: Sendable, Equatable {
        case fileNotFound
        case fileUnreadable
        case invalidJSON
        case unsupportedCredentialType(String)
        case missingFields
        case missingProject
        case networkError
        case invalidResponse
        case tokenRevoked(String)
        case temporarilyUnavailable(Int)
        case rejected(String)

        /// Network drops and 5xx/429 responses may recover on retry; invalid
        /// files, unsupported credential types, and `invalid_grant` will not.
        var isTransient: Bool {
            switch self {
            case .networkError, .invalidResponse, .temporarilyUnavailable:
                true
            case .fileNotFound, .fileUnreadable, .invalidJSON, .unsupportedCredentialType,
                 .missingFields, .missingProject, .tokenRevoked, .rejected:
                false
            }
        }

        var localizationKey: String {
            switch self {
            case .fileNotFound: "error.gemini.adc.fileNotFound"
            case .fileUnreadable: "error.gemini.adc.fileUnreadable"
            case .invalidJSON: "error.gemini.adc.invalidJSON"
            case .unsupportedCredentialType: "error.gemini.adc.unsupportedType"
            case .missingFields: "error.gemini.adc.missingFields"
            case .missingProject: "error.gemini.adc.missingProject"
            case .networkError: "error.gemini.adc.networkError"
            case .invalidResponse: "error.gemini.adc.invalidResponse"
            case .tokenRevoked: "error.gemini.adc.tokenRevoked"
            case .temporarilyUnavailable: "error.gemini.adc.temporarilyUnavailable"
            case .rejected: "error.gemini.adc.rejected"
            }
        }

        var localizationArgument: String? {
            switch self {
            case .unsupportedCredentialType(let value), .tokenRevoked(let value), .rejected(let value):
                value
            case .temporarilyUnavailable(let status):
                String(status)
            case .fileNotFound, .fileUnreadable, .invalidJSON, .missingFields,
                 .missingProject, .networkError, .invalidResponse:
                nil
            }
        }

        var fallbackDescription: String {
            switch self {
            case .fileNotFound:
                "ADC file not found. Run `gcloud auth application-default login`."
            case .fileUnreadable:
                "Cannot read the ADC file."
            case .invalidJSON:
                "Invalid ADC JSON file."
            case .unsupportedCredentialType(let credType):
                "Unsupported ADC credential type '\(credType)'; only local 'authorized_user' ADC is supported."
            case .missingFields:
                "ADC file is missing client_id, client_secret, or refresh_token."
            case .missingProject:
                "No Google Cloud project configured. Set a Project ID in Settings "
                    + "or run `gcloud auth application-default set-quota-project`."
            case .networkError:
                "OAuth token request failed due to a network error."
            case .invalidResponse:
                "Invalid OAuth server response."
            case .tokenRevoked(let code):
                "ADC token expired or revoked (\(code)). Run `gcloud auth application-default login`."
            case .temporarilyUnavailable(let status):
                "OAuth token endpoint temporarily unavailable (HTTP \(status))."
            case .rejected(let code):
                "ADC token refresh rejected (\(code))."
            }
        }

        /// Resolves the localized message for UI and runtime error banners,
        /// falling back to English when compiled in a standalone CLI without
        /// an app `.lproj` bundle.
        @MainActor
        var localizedMessage: String {
            let template = L10n.string(localizationKey)
            guard template != localizationKey else { return fallbackDescription }
            if let arg = localizationArgument {
                return t(localizationKey, arg)
            }
            return template
        }
    }

    nonisolated struct Inspection: Sendable, Equatable {
        let isUsable: Bool
        let resourceProject: String?
        let failure: Failure?
    }

    nonisolated struct AuthError: LocalizedError, Sendable {
        let failure: Failure
        var isTransient: Bool { failure.isTransient }
        var errorDescription: String? { failure.fallbackDescription }
    }

    private nonisolated struct ADCFile: Decodable {
        let type: String?
        let client_id: String?
        let client_secret: String?
        let refresh_token: String?
        let quota_project_id: String?
    }

    private nonisolated struct TokenResponse: Decodable {
        let access_token: String?
        let expires_in: Double?
        let error: String?
    }

    private nonisolated struct LoadedADC: Sendable, Equatable {
        let clientID: String
        let clientSecret: String
        let refreshToken: String
        let resourceProject: String
        let quotaProject: String?
    }

    private nonisolated struct CacheKey: Hashable, Sendable {
        let path: String
        let projectOverride: String
    }

    private static let poolLock = NSLock()
    private nonisolated(unsafe) static var pool: [CacheKey: GoogleADCAuth] = [:]

    private static let defaultTokenEndpoint = URL(string: "https://oauth2.googleapis.com/token")!
    private static let refreshMarginSeconds: TimeInterval = 300

    private let adcFilePath: String
    private let projectOverride: String
    private let tokenEndpoint: URL
    private let session: URLSession

    private var cached: (identity: LoadedADC, result: TokenResult)?
    private var inFlight: (identity: LoadedADC, task: Task<TokenResult, Error>)?

    init(
        adcFilePath: String? = nil,
        projectOverride: String = ""
    ) {
        let env = ProcessInfo.processInfo.environment
        self.adcFilePath = Self.resolveADCPath(override: adcFilePath, environment: env)
        self.projectOverride = projectOverride.trimmingCharacters(in: .whitespacesAndNewlines)
        self.tokenEndpoint = Self.defaultTokenEndpoint
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 20
        self.session = URLSession(configuration: config)
    }

    #if DEBUG
    init(
        adcFilePath: String?,
        projectOverride: String,
        tokenEndpoint: URL,
        session: URLSession
    ) {
        let env = ProcessInfo.processInfo.environment
        self.adcFilePath = Self.resolveADCPath(override: adcFilePath, environment: env)
        self.projectOverride = projectOverride.trimmingCharacters(in: .whitespacesAndNewlines)
        self.tokenEndpoint = tokenEndpoint
        self.session = session
    }
    #endif

    /// Shares one actor per credential configuration so downlink and uplink
    /// reuse cached tokens and coalesce simultaneous refreshes.
    nonisolated static func shared(projectOverride: String = "") -> GoogleADCAuth {
        let env = ProcessInfo.processInfo.environment
        let path = resolveADCPath(environment: env)
        let key = CacheKey(
            path: path,
            projectOverride: projectOverride.trimmingCharacters(in: .whitespacesAndNewlines)
        )
        poolLock.lock()
        defer { poolLock.unlock() }
        if let existing = pool[key] { return existing }
        let created = GoogleADCAuth(adcFilePath: path, projectOverride: key.projectOverride)
        pool[key] = created
        return created
    }

    nonisolated static func resolveADCPath(
        override: String? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> String {
        let trimmedOverride = override?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !trimmedOverride.isEmpty {
            return (trimmedOverride as NSString).expandingTildeInPath
        }
        if let envPath = environment["GOOGLE_APPLICATION_CREDENTIALS"]?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !envPath.isEmpty {
            return (envPath as NSString).expandingTildeInPath
        }
        if let configDir = environment["CLOUDSDK_CONFIG"]?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !configDir.isEmpty {
            let expanded = (configDir as NSString).expandingTildeInPath
            return URL(fileURLWithPath: expanded)
                .appendingPathComponent("application_default_credentials.json").path
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/gcloud/application_default_credentials.json").path
    }

    /// Reads the ADC file locally without touching the network.
    nonisolated static func inspect(
        adcFilePath: String? = nil,
        projectOverride: String = "",
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Inspection {
        let path = resolveADCPath(override: adcFilePath, environment: environment)
        do {
            let parsed = try loadADCFile(
                at: path,
                projectOverride: projectOverride,
                environment: environment
            )
            return Inspection(
                isUsable: true,
                resourceProject: parsed.resourceProject,
                failure: nil
            )
        } catch let error as AuthError {
            return Inspection(isUsable: false, resourceProject: nil, failure: error.failure)
        } catch {
            return Inspection(isUsable: false, resourceProject: nil, failure: .fileUnreadable)
        }
    }

    func accessToken() async throws -> TokenResult {
        // Reload the small local JSON file first so replacing credentials or
        // switching quota project immediately invalidates cached tokens.
        let loaded = try Self.loadADCFile(
            at: adcFilePath,
            projectOverride: projectOverride,
            environment: ProcessInfo.processInfo.environment
        )
        if let cached,
           cached.identity == loaded,
           cached.result.expiresAt > Date().addingTimeInterval(Self.refreshMarginSeconds) {
            return cached.result
        }
        if let existing = inFlight, existing.identity == loaded {
            return try await existing.task.value
        }
        // Unstructured so cancelling one direction does not abort a shared
        // refresh the sibling direction is also awaiting.
        let task = Task<TokenResult, Error> {
            try await self.performRefresh(loaded)
        }
        inFlight = (loaded, task)
        do {
            let result = try await task.value
            if inFlight?.identity == loaded {
                inFlight = nil
                cached = (loaded, result)
            }
            return result
        } catch {
            if inFlight?.identity == loaded { inFlight = nil }
            throw error
        }
    }

    /// Evicts the cache only when it still holds the rejected token, so two
    /// directions reporting the same stale token trigger only one refresh.
    func invalidateIfCurrent(_ rejectedToken: String) {
        if cached?.result.token == rejectedToken {
            cached = nil
        }
    }

    private static func loadADCFile(
        at path: String,
        projectOverride: String,
        environment: [String: String]
    ) throws -> LoadedADC {
        guard FileManager.default.fileExists(atPath: path) else {
            throw AuthError(failure: .fileNotFound)
        }
        let data: Data
        do {
            data = try Data(contentsOf: URL(fileURLWithPath: path))
        } catch {
            throw AuthError(failure: .fileUnreadable)
        }
        let file: ADCFile
        do {
            file = try JSONDecoder().decode(ADCFile.self, from: data)
        } catch {
            throw AuthError(failure: .invalidJSON)
        }
        let credType = file.type ?? "unknown"
        guard credType == "authorized_user" else {
            throw AuthError(failure: .unsupportedCredentialType(credType))
        }
        guard let clientID = file.client_id, !clientID.isEmpty,
              let clientSecret = file.client_secret, !clientSecret.isEmpty,
              let refreshToken = file.refresh_token, !refreshToken.isEmpty else {
            throw AuthError(failure: .missingFields)
        }

        let trimmedProject = projectOverride.trimmingCharacters(in: .whitespacesAndNewlines)
        let envProject = environment["GOOGLE_CLOUD_PROJECT"]?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let adcQuota = file.quota_project_id?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let resourceProject = !trimmedProject.isEmpty
            ? trimmedProject
            : (!envProject.isEmpty ? envProject : adcQuota)
        guard !resourceProject.isEmpty else {
            throw AuthError(failure: .missingProject)
        }

        let envQuota = environment["GOOGLE_CLOUD_QUOTA_PROJECT"]?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let resolvedQuota = !envQuota.isEmpty ? envQuota : adcQuota
        return LoadedADC(
            clientID: clientID,
            clientSecret: clientSecret,
            refreshToken: refreshToken,
            resourceProject: resourceProject,
            quotaProject: resolvedQuota.isEmpty ? nil : resolvedQuota
        )
    }

    private func performRefresh(_ loaded: LoadedADC) async throws -> TokenResult {
        var request = URLRequest(url: tokenEndpoint)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data(Self.formEncoded([
            ("client_id", loaded.clientID),
            ("client_secret", loaded.clientSecret),
            ("refresh_token", loaded.refreshToken),
            ("grant_type", "refresh_token"),
        ]).utf8)

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            throw AuthError(failure: .networkError)
        }

        guard let http = response as? HTTPURLResponse else {
            throw AuthError(failure: .invalidResponse)
        }

        let decoded = try? JSONDecoder().decode(TokenResponse.self, from: data)
        if http.statusCode == 200, let token = decoded?.access_token, !token.isEmpty {
            let lifetime = max(60, decoded?.expires_in ?? 3600)
            return TokenResult(
                token: token,
                resourceProject: loaded.resourceProject,
                quotaProject: loaded.quotaProject,
                expiresAt: Date().addingTimeInterval(lifetime)
            )
        }

        let oauthError = (decoded?.error ?? "").lowercased()
        if oauthError == "invalid_grant" || oauthError == "unauthorized_client" || oauthError == "invalid_client" {
            throw AuthError(failure: .tokenRevoked(oauthError))
        }
        if http.statusCode >= 500 || http.statusCode == 429 || http.statusCode == 408 {
            throw AuthError(failure: .temporarilyUnavailable(http.statusCode))
        }
        let codeLabel = oauthError.isEmpty ? "HTTP \(http.statusCode)" : oauthError
        throw AuthError(failure: .rejected(codeLabel))
    }

    private static let formAllowed: CharacterSet = {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return allowed
    }()

    private static func formEncoded(_ pairs: [(String, String)]) -> String {
        pairs.map { key, value in
            let k = key.addingPercentEncoding(withAllowedCharacters: formAllowed) ?? key
            let v = value.addingPercentEncoding(withAllowedCharacters: formAllowed) ?? value
            return "\(k)=\(v)"
        }.joined(separator: "&")
    }
}

extension CredentialStore.GeminiCredentials {
    /// Kept beside `GoogleADCAuth` so `CredentialStore.swift` stays free of
    /// ADC dependencies when non-Gemini replay scripts compile it standalone.
    nonisolated var isComplete: Bool {
        guard !keychainReadFailed else { return false }
        switch authMode {
        case .vertexADC:
            return GoogleADCAuth.inspect(projectOverride: projectID).isUsable
        case .apiKey:
            return !apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }
}
