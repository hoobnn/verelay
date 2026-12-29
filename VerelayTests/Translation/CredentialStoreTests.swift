import Foundation
import os
import Security
import Testing
@testable import Verelay

/// Verifies process-lifetime caching of Keychain credentials across the real
/// session-start and Settings flows, without touching the login Keychain.
@Suite(.serialized)
struct CredentialStoreTests {
    private final class MemoryKeychain: Sendable {
        struct State {
            var items: [String: Data] = [:]
            var totalReads = 0
            var readFailure: OSStatus?
            var rejectChanges = false
        }

        private let state = OSAllocatedUnfairLock(initialState: State())

        var totalReads: Int { state.withLock { $0.totalReads } }

        func setReadFailure(_ status: OSStatus?) {
            state.withLock { $0.readFailure = status }
        }

        func rejectChanges() {
            state.withLock { $0.rejectChanges = true }
        }

        var backend: CredentialStore.KeychainBackend {
            .init(
                read: { [self] service in
                    state.withLock { state in
                        state.totalReads += 1
                        if let failure = state.readFailure {
                            return (failure, nil)
                        }
                        guard let data = state.items[service] else {
                            return (errSecItemNotFound, nil)
                        }
                        return (errSecSuccess, data)
                    }
                },
                write: { [self] data, service in
                    state.withLock {
                        guard !$0.rejectChanges else { return errSecAuthFailed }
                        $0.items[service] = data
                        return errSecSuccess
                    }
                },
                delete: { [self] service in
                    state.withLock {
                        guard !$0.rejectChanges else { return errSecAuthFailed }
                        return $0.items.removeValue(forKey: service) == nil
                            ? errSecItemNotFound : errSecSuccess
                    }
                }
            )
        }
    }

    @MainActor
    private func makeLocalOpenAIModel(
        onStart: @escaping @Sendable () -> Void
    ) throws -> SubtitleModel {
        var created: SubtitleModel?
        SubtitleModel.withTemporaryDefaults {
            let model = SubtitleModel()
            model.provider = .openai
            model.scope = .localOnly
            model.inputDeviceUID = ""
            model.outputDeviceUID = ""
            created = model
        }
        let model = try #require(created)
        model.resolveRouteForTesting = { _, _, _ in
            .init(
                input: nil, remote: nil, local: nil,
                snapshot: .init(input: nil, remote: nil, local: nil)
            )
        }
        model.onAudioSessionStartForTesting = onStart
        return model
    }

    /// Real user path: a denied Keychain prompt must not be cached, while an
    /// approved Start caches the credential so subsequent Starts never re-query
    /// the Keychain.
    @Test @MainActor func repeatedSessionStartsCacheOnlyAfterKeychainApproval() async throws {
        let keychain = MemoryKeychain()
        await CredentialStore.withTemporaryKeychain(keychain.backend) {
            #expect(CredentialStore.saveOpenAI(.init(apiKey: "sk-cached", baseURL: "ws://127.0.0.1:1")))
        }

        try await CredentialStore.withTemporaryKeychain(keychain.backend) {
            let starts = OSAllocatedUnfairLock(initialState: 0)
            let model = try makeLocalOpenAIModel {
                starts.withLock { $0 += 1 }
            }
            defer { model.stop() }

            // Denied prompt: startup fails and failure is not cached.
            keychain.setReadFailure(errSecAuthFailed)
            model.start()
            await model.waitForStartupForTesting()
            try #require(!model.isRunning)
            #expect(model.status == .failed(t("error.noOpenAICredentials")))
            #expect(starts.withLock { $0 } == 0)
            #expect(keychain.totalReads == 1)

            // Approved prompt: succeeds and populates cache.
            keychain.setReadFailure(nil)
            model.start()
            await model.waitForStartupForTesting()
            try #require(starts.withLock { $0 } == 1)
            model.stop()
            #expect(keychain.totalReads == 2)

            // Next Start serves from cache with zero additional Keychain reads.
            model.start()
            await model.waitForStartupForTesting()
            try #require(starts.withLock { $0 } == 2)
            model.stop()
            #expect(keychain.totalReads == 2)
        }
    }

    /// Real user path across Settings and the live board: loading Settings
    /// warms the cache for Start, saving updates the cached credential without
    /// re-prompting, and clearing evicts it so Start rejects stale credentials.
    @Test @MainActor func settingsSaveAndClearStayConsistentWithSessionStart() async throws {
        let keychain = MemoryKeychain()
        try await CredentialStore.withTemporaryKeychain(keychain.backend) {
            #expect(CredentialStore.saveOpenAI(.init(apiKey: "sk-initial", baseURL: "ws://127.0.0.1:1")))
            #expect(CredentialStore.saveDoubao(.init(appID: "", accessToken: "db-1", cloneSpeakerID: "S_voice")))
            // Settings validates every provider. Keep it out of the host's Vertex ADC files.
            try #require(CredentialStore.saveGemini(.init(authMode: .apiKey, apiKey: "fixture-gemini")))
        }

        try await CredentialStore.withTemporaryKeychain(keychain.backend) {
            let settings = ProviderSettingsModel()
            await settings.load()
            let readsAfterLoad = keychain.totalReads
            #expect(readsAfterLoad == 4)
            #expect(settings.configured.contains(.openai))
            #expect(settings.configured.contains(.gemini))

            let starts = OSAllocatedUnfairLock(initialState: 0)
            let model = try makeLocalOpenAIModel {
                starts.withLock { $0 += 1 }
            }
            defer { model.stop() }

            // Start reuses the cache populated by Settings.
            model.start()
            await model.waitForStartupForTesting()
            try #require(starts.withLock { $0 } == 1)
            model.stop()
            #expect(keychain.totalReads == readsAfterLoad)

            // Saving updates the cache; Doubao's internal cloneSpeakerID read
            // also hits the cache instead of re-querying Keychain.
            settings.drafts.openai = .init(apiKey: "sk-updated", baseURL: "ws://127.0.0.1:2")
            await settings.save(.openai)
            settings.drafts.doubao.accessToken = "db-2"
            await settings.save(.doubao)
            #expect(settings.notices[.openai] == .saved)
            #expect(settings.notices[.doubao] == .saved)
            #expect(CredentialStore.loadOpenAI() == .init(apiKey: "sk-updated", baseURL: "ws://127.0.0.1:2"))
            #expect(CredentialStore.loadDoubao() == .init(appID: "", accessToken: "db-2", cloneSpeakerID: "S_voice"))

            model.start()
            await model.waitForStartupForTesting()
            try #require(starts.withLock { $0 } == 2)
            model.stop()
            #expect(keychain.totalReads == readsAfterLoad)

            // Clearing evicts the cache so the next Start fails cleanly.
            await settings.clear(.openai)
            #expect(settings.notices[.openai] == .cleared)
            model.start()
            await model.waitForStartupForTesting()
            #expect(!model.isRunning)
            #expect(model.status == .failed(t("error.noOpenAICredentials")))
            #expect(starts.withLock { $0 } == 2)
            #expect(keychain.totalReads == readsAfterLoad + 1)
        }
    }

    @Test func concurrentReadsOfOneServiceShareOneKeychainRead() async {
        let keychain = MemoryKeychain()
        await CredentialStore.withTemporaryKeychain(keychain.backend) {
            #expect(CredentialStore.saveOpenAI(.init(apiKey: "shared")))
        }
        // A fresh scope starts with an empty cache and the same backing item.
        await CredentialStore.withTemporaryKeychain(keychain.backend) {
            await withTaskGroup(of: String.self) { readers in
                for _ in 0..<16 {
                    readers.addTask { CredentialStore.loadOpenAI().apiKey }
                }
                for await key in readers { #expect(key == "shared") }
            }
            #expect(keychain.totalReads == 1)
        }
    }

    /// Keep both scopes open until both have read, even with one worker thread.
    private actor PairBarrier {
        private var waiting: CheckedContinuation<Void, Never>?

        func meet() async {
            if let waiting {
                self.waiting = nil
                waiting.resume()
            } else {
                await withCheckedContinuation { self.waiting = $0 }
            }
        }
    }

    @Test func parallelScopesIsolateBackendsCachesAndEnvironment() async {
        let fixtures = [("first", MemoryKeychain()), ("second", MemoryKeychain())]
        for (key, keychain) in fixtures {
            await CredentialStore.withTemporaryKeychain(keychain.backend) {
                #expect(CredentialStore.saveOpenAI(.init(apiKey: key)))
            }
        }
        let barrier = PairBarrier()
        await withTaskGroup(of: Void.self) { scopes in
            for (key, keychain) in fixtures {
                scopes.addTask {
                    let override = "env-" + key
                    await CredentialStore.withTemporaryKeychain(
                        keychain.backend, environment: ["OPENAI_API_KEY": override]
                    ) {
                        await barrier.meet()
                        #expect(CredentialStore.loadOpenAI().apiKey == override)
                        #expect(CredentialStore.loadStoredOpenAI().apiKey == key)
                        await barrier.meet()
                        #expect(CredentialStore.loadStoredOpenAI().apiKey == key)
                        #expect(keychain.totalReads == 1)
                    }
                }
            }
        }
    }

    @Test func failedWriteAndDeleteLeaveCachedValueIntact() async {
        let keychain = MemoryKeychain()
        await CredentialStore.withTemporaryKeychain(keychain.backend) {
            #expect(CredentialStore.saveOpenAI(.init(apiKey: "original")))
            keychain.rejectChanges()
            #expect(!CredentialStore.saveOpenAI(.init(apiKey: "replacement")))
            #expect(CredentialStore.loadOpenAI().apiKey == "original")
            #expect(!CredentialStore.clearOpenAI())
            #expect(CredentialStore.loadOpenAI().apiKey == "original")
            #expect(keychain.totalReads == 0)
        }
    }

    @Test func missingItemCanAppearInTheSameSession() async {
        let keychain = MemoryKeychain()
        await CredentialStore.withTemporaryKeychain(keychain.backend) {
            #expect(CredentialStore.loadOpenAI().apiKey.isEmpty)
            // A separate cache adds the missing item without warming the reader.
            await CredentialStore.withTemporaryKeychain(keychain.backend) {
                #expect(CredentialStore.saveOpenAI(.init(apiKey: "added")))
            }
            #expect(CredentialStore.loadOpenAI().apiKey == "added")
            #expect(CredentialStore.loadOpenAI().apiKey == "added")
            #expect(keychain.totalReads == 2)
        }
    }

    @Test func independentDoubaoEditsPreserveEachOtherAndNeverStoreEnvironmentOverrides() async {
        let keychain = MemoryKeychain()
        await CredentialStore.withTemporaryKeychain(keychain.backend, environment: [
            "DOUBAO_API_KEY": "temporary", "DOUBAO_CLONE_SPEAKER_ID": "temporary-voice",
        ]) {
            #expect(CredentialStore.saveDoubao(.init(appID: "app", accessToken: "before", speakerID: "stock")))
            async let settings = CredentialStore.inBackground {
                CredentialStore.updateDoubao { $0.accessToken = "after" }
            }
            async let voice = CredentialStore.inBackground {
                CredentialStore.updateDoubao { $0.cloneSpeakerID = "trained" }
            }
            let results = await (settings, voice)
            #expect(results.0 && results.1)
            #expect(CredentialStore.loadDoubao().accessToken == "temporary")
            #expect(CredentialStore.loadStoredDoubao().cloneSpeakerID == "trained")
            #expect(keychain.totalReads == 0)
        }
        await CredentialStore.withTemporaryKeychain(keychain.backend) {
            #expect(CredentialStore.loadDoubao() == .init(
                appID: "app", accessToken: "after", speakerID: "stock", cloneSpeakerID: "trained"
            ))
            #expect(CredentialStore.clearDoubao())
            #expect(CredentialStore.updateDoubao { $0.cloneSpeakerID = "another" })
            #expect(CredentialStore.loadStoredDoubao().accessToken.isEmpty)
        }
    }

    @Test func refusedReadCannotOverwriteTheOtherDoubaoFields() async {
        let keychain = MemoryKeychain()
        await CredentialStore.withTemporaryKeychain(keychain.backend) {
            #expect(CredentialStore.saveDoubao(.init(appID: "app", accessToken: "before", cloneSpeakerID: "voice")))
        }
        await CredentialStore.withTemporaryKeychain(keychain.backend) {
            keychain.setReadFailure(errSecAuthFailed)
            #expect(!CredentialStore.updateDoubao { $0.cloneSpeakerID = "another" })
            keychain.setReadFailure(nil)
            #expect(CredentialStore.loadStoredDoubao() == .init(
                appID: "app", accessToken: "before", cloneSpeakerID: "voice"
            ))
        }
    }

    @Test func onlyACompleteAccountCanRepairAnUnreadableDoubaoItem() async {
        let keychain = MemoryKeychain()
        var damaged = keychain.backend
        damaged.read = { _ in (errSecSuccess, Data("invalid".utf8)) }
        await CredentialStore.withTemporaryKeychain(damaged) {
            #expect(!CredentialStore.updateDoubao { $0.cloneSpeakerID = "voice" })
            #expect(CredentialStore.updateDoubao { $0.accessToken = "repaired" })
        }
        await CredentialStore.withTemporaryKeychain(keychain.backend) {
            #expect(CredentialStore.loadStoredDoubao().accessToken == "repaired")
        }
    }

    @Test func corruptDataCanBeRepairedWithoutRestarting() async throws {
        let keychain = MemoryKeychain()
        let valid = try JSONEncoder().encode(CredentialStore.GeminiCredentials(authMode: .apiKey, apiKey: "repaired"))
        let reads = OSAllocatedUnfairLock(initialState: 0)
        var backend = keychain.backend
        backend.read = { _ in
            reads.withLock { count in
                count += 1
                return (errSecSuccess, count == 1 ? Data("invalid".utf8) : valid)
            }
        }
        await CredentialStore.withTemporaryKeychain(backend) {
            #expect(CredentialStore.loadStoredGemini().keychainReadFailed)
            #expect(CredentialStore.loadStoredGemini().apiKey == "repaired")
            #expect(!CredentialStore.loadStoredGemini().keychainReadFailed)
            #expect(reads.withLock { $0 } == 2)
        }
    }
}
