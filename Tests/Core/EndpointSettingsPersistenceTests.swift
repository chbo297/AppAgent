import Foundation
import XCTest
@testable import AppAgent

final class EndpointSettingsPersistenceTests: XCTestCase {
    private let suite = "AppAgentPersistenceTests.\(UUID().uuidString)"
    private lazy var defaults = UserDefaults(suiteName: suite)!
    private var keys: [String: String] = [:]
    private var failedAccount: String?
    private var storage: EndpointStorage {
        EndpointStorage(defaults: defaults, read: { account in
            self.keys[account]
        }, write: { value, account in
            guard self.failedAccount != account else {
                return false
            }
            self.keys[account] = value
            return true
        })
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suite)
        super.tearDown()
    }

    private let official = AppAgentEndpointSettings(
        baseURL: "https://api.openai.com/v1", apiKey: "personal-fixture",
        enabledModels: [
            .init(modelId: "primary", apiProtocol: .openaiResponses, supportsExplicitPromptCaching: true),
            .init(modelId: "fallback", apiProtocol: .openaiResponses)
        ], contextWindow: 64000, maxTokens: 1024
    )
    private let gateway = AppAgentEndpointSettings(
        baseURL: "https://example.invalid:8443/v1", apiKey: "gateway-fixture",
        customHeaders: ["X-Route": "private-fixture"],
        enabledModels: [.init(modelId: "gateway", apiProtocol: .openaiCompletions)]
    )

    func testSwitchAndReopenPreservesEachEndpointAndCredentials() throws {
        var second = gateway
        second.baseURL = "https://example.invalid:9443/v1"
        second.apiKey = "another-fixture"
        second.customHeaders = [:]
        let claude = AppAgentEndpointSettings(
            baseURL: "https://api.anthropic.com/v1", apiKey: "claude-fixture",
            enabledModels: [.init(modelId: "claude", apiProtocol: .anthropicMessages)]
        )
        for endpoint in [official, gateway, claude, second] {
            XCTAssertTrue(storage.save(endpoint))
            XCTAssertEqual(storage.load().first, endpoint)
        }
        XCTAssertEqual(storage.load(), [second, claude, gateway, official])
        var updated = official
        updated.baseURL += "/"
        updated.apiKey = "updated-fixture"
        XCTAssertTrue(storage.save(updated))
        XCTAssertEqual(storage.load(), [updated, second, claude, gateway])
        let data = try XCTUnwrap(defaults.data(forKey: AppAgentSettingsStore.storageKey))
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("fixture"))
    }

    func testRemovingOneEndpointKeepsOthersWithoutAutomaticallySwitching() throws {
        XCTAssertTrue(storage.save(official))
        XCTAssertTrue(storage.save(gateway))
        XCTAssertTrue(storage.removeEndpoint(gateway))
        XCTAssertEqual(storage.load(), [AppAgentEndpointSettings(), official])
        let encoded = try XCTUnwrap(keys[AppAgentSettingsStore.credentialsAccount])
        XCTAssertFalse(encoded.contains("gateway-fixture"))
        XCTAssertFalse(encoded.contains("private-fixture"))
        XCTAssertTrue(storage.save(gateway))
        XCTAssertTrue(storage.removeEndpoint(official))
        XCTAssertEqual(storage.load(), [gateway])
        XCTAssertTrue(storage.removeEndpoint(gateway))
        XCTAssertEqual(storage.load(), [AppAgentEndpointSettings()])
        XCTAssertTrue(keys.isEmpty)
    }

    func testRemovalRejectsStaleConfirmationAndKeychainFailure() {
        XCTAssertTrue(storage.save(official))
        var updated = official
        updated.apiKey = "updated-fixture"
        XCTAssertTrue(storage.save(updated))
        XCTAssertFalse(storage.removeEndpoint(official))
        failedAccount = AppAgentSettingsStore.credentialsAccount
        XCTAssertFalse(storage.removeEndpoint(updated))
        XCTAssertEqual(storage.load(), [updated])
    }

    func testMigrateSingleEndpointAndClearAllWithoutClearingPreferences() throws {
        var previous = official
        previous.apiKey = ""
        defaults.set(try JSONEncoder().encode(previous), forKey: AppAgentSettingsStore.storageKey)
        keys[AppAgentSettingsStore.apiKeyAccount] = official.apiKey
        defaults.set(true, forKey: AppAgentSettingsStore.alwaysShowThinkingKey)
        XCTAssertEqual(storage.load(), [official])
        failedAccount = AppAgentSettingsStore.apiKeyAccount
        XCTAssertFalse(storage.save(gateway))
        XCTAssertEqual(storage.load(), [official])
        failedAccount = nil
        XCTAssertTrue(storage.save(gateway))
        XCTAssertNil(keys[AppAgentSettingsStore.apiKeyAccount])
        XCTAssertEqual(storage.load(), [gateway, official])
        XCTAssertTrue(storage.save(AppAgentEndpointSettings()))
        XCTAssertTrue(keys.isEmpty)
        XCTAssertEqual(storage.load(), [AppAgentEndpointSettings()])
        XCTAssertTrue(defaults.bool(forKey: AppAgentSettingsStore.alwaysShowThinkingKey))
    }

    func testCredentialFailureDoesNotPublishSavedOrClearedConfiguration() {
        XCTAssertTrue(storage.save(official))
        let before = defaults.data(forKey: AppAgentSettingsStore.storageKey)
        failedAccount = AppAgentSettingsStore.credentialsAccount
        for replacement in [gateway, AppAgentEndpointSettings()] {
            XCTAssertFalse(storage.save(replacement))
            XCTAssertEqual(defaults.data(forKey: AppAgentSettingsStore.storageKey), before)
            XCTAssertEqual(storage.load(), [official])
        }
        let unreadable = EndpointStorage(defaults: defaults, read: { _ in
            nil
        }, write: { _, _ in
            XCTFail("Unreadable credentials must not be overwritten")
            return true
        })
        XCTAssertFalse(unreadable.save(gateway))
    }
}
