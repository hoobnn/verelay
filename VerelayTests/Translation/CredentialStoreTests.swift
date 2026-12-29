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
        }

        private let state = OSAllocatedUnfairLock(initialState: State())

        var totalReads: Int { state.withLock { $0.totalReads } }

        func setReadFailure(_ status: OSStatus?) {
            state.withLock { $0.readFailure = status }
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
                    state.withLock { $0.items[service] = data }
                    return errSecSuccess
                },
                delete: { [self] service in
                    state.withLock {
                        $0.items.removeValue(forKey: service) == nil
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

    @MainActor
    private func waitUntil(
        timeout: Duration = .seconds(3),
        _ condition: @MainActor () -> Bool
    ) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while !condition() {
            guard ContinuousClock.now < deadline else { return false }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return true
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
            try #require(await waitUntil {
                !model.isRunning && model.status == .failed(t("error.noOpenAICredentials"))
            })
            #expect(keychain.totalReads == 1)

            // Approved prompt: succeeds and populates cache.
            keychain.setReadFailure(nil)
            model.start()
            try #require(await waitUntil { starts.withLock { $0 } == 1 })
            model.stop()
            #expect(keychain.totalReads == 2)

            // Next Start serves from cache with zero additional Keychain reads.
            model.start()
            try #require(await waitUntil { starts.withLock { $0 } == 2 })
            model.stop()
            #expect(keychain.totalReads == 2)
        }
    }

    /// Real user path across Settings and the live board: loading Settings
    /// warms the cache for Start, saving updates the cached credential without
    /// re-prompting, and clearing evicts it so Start rejects stale credentials.
    @Test @MainActor func settingsSaveAndClearStayConsistentWithSessionStart() async throws {
        let keychain = MemoryKeychain()
        await CredentialStore.withTemporaryKeychain(keychain.backend) {
            #expect(CredentialStore.saveOpenAI(.init(apiKey: "sk-initial", baseURL: "ws://127.0.0.1:1")))
            #expect(CredentialStore.saveDoubao(.init(appID: "", accessToken: "db-1", cloneSpeakerID: "S_voice")))
        }

        try await CredentialStore.withTemporaryKeychain(keychain.backend) {
            let settings = ProviderSettingsModel()
            await settings.load()
            let readsAfterLoad = keychain.totalReads

            let starts = OSAllocatedUnfairLock(initialState: 0)
            let model = try makeLocalOpenAIModel {
                starts.withLock { $0 += 1 }
            }
            defer { model.stop() }

            // Start reuses the cache populated by Settings.
            model.start()
            try #require(await waitUntil { starts.withLock { $0 } == 1 })
            model.stop()
            #expect(keychain.totalReads == readsAfterLoad)

            // Saving updates the cache; Doubao's internal cloneSpeakerID read
            // also hits the cache instead of re-querying Keychain.
            settings.drafts.openai = .init(apiKey: "sk-updated", baseURL: "ws://127.0.0.1:2")
            await settings.save(.openai)
            settings.drafts.doubao.accessToken = "db-2"
            await settings.save(.doubao)
            #expect(CredentialStore.loadOpenAI() == .init(apiKey: "sk-updated", baseURL: "ws://127.0.0.1:2"))
            #expect(CredentialStore.loadDoubao() == .init(appID: "", accessToken: "db-2", cloneSpeakerID: "S_voice"))

            model.start()
            try #require(await waitUntil { starts.withLock { $0 } == 2 })
            model.stop()
            #expect(keychain.totalReads == readsAfterLoad)

            // Clearing evicts the cache so the next Start fails cleanly.
            await settings.clear(.openai)
            model.start()
            try #require(await waitUntil {
                !model.isRunning && model.status == .failed(t("error.noOpenAICredentials"))
            })
            #expect(starts.withLock { $0 } == 2)
            #expect(keychain.totalReads == readsAfterLoad + 1)
        }
    }
}
