import XCTest
@testable import AppAgent

actor ModelProbeGate {
    private var pending: [String: CheckedContinuation<AppAgentModelAvailability, Never>] = [:]
    private(set) var starts: [String] = []
    var isWaiting: Bool {
        !pending.isEmpty
    }

    func start(_ candidate: AppAgentModelCandidate) async -> AppAgentModelAvailability {
        starts.append(candidate.modelId)
        return await withCheckedContinuation {
            pending[candidate.modelId] = $0
        }
    }

    func finish(_ id: String, _ latency: Double?) {
        guard let request = pending.removeValue(forKey: id) else {
            XCTFail("没有正在测速的模型 \(id)")
            return
        }
        request.resume(returning: .init(candidate: .init(modelId: id, apiProtocol: .openaiResponses),
                                        isAvailable: latency != nil, firstTokenLatency: latency))
    }
}

@MainActor
final class AppAgentModelProbeTests: XCTestCase {
    func testProbeCacheScopesCredentialsRestoresPartialAndOmitsSecrets() async throws {
        let domain = "probe-tests-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        defer {
            defaults.removePersistentDomain(forName: domain)
        }
        let cache = AppAgentModelProbeCache(owner: "test", defaults: defaults)
        var settings = AppAgentEndpointSettings(baseURL: "https://fixture.example", apiKey: "secret-test-value",
                                               customHeaders: ["Example": "secret-header-value"])
        let id = settings.endpointID
        let signature = settings.probeSignature
        let a = AppAgentModelCandidate(modelId: "one", apiProtocol: .openaiResponses)
        let b = AppAgentModelCandidate(modelId: "two", apiProtocol: .openaiResponses)
        var snapshot = ModelProbeSnapshot()
        snapshot.catalog = [a, b]
        snapshot.results[a] = .init(candidate: a, isAvailable: false, failureReason: "sensitive error details")
        snapshot.running = true
        snapshot.testing = [b]
        cache.save(snapshot, endpoint: id, signature: signature)
        let restored = try XCTUnwrap(cache.load(endpoint: id, signature: signature))
        XCTAssertTrue(restored.paused)
        XCTAssertFalse(restored.running)
        XCTAssertTrue(restored.testing.isEmpty)
        XCTAssertEqual(restored.results[a]?.isAvailable, false)
        XCTAssertNil(restored.results[b])
        let encoded = try PropertyListSerialization.data(fromPropertyList: defaults.persistentDomain(forName: domain) ?? [:],
                                                        format: .binary, options: 0)
        for value in [settings.apiKey, "secret-header-value", "sensitive error details"] {
            XCTAssertNil(encoded.range(of: Data(value.utf8)))
        }
        settings.customHeaders = [:]
        XCTAssertNil(cache.load(endpoint: id, signature: settings.probeSignature))
        settings.apiKey = "changed"
        XCTAssertNil(cache.load(endpoint: id, signature: settings.probeSignature))
        AppAgentModelProbeCache.configurationChanged(endpoint: id, signature: nil, defaults: defaults)
        XCTAssertNil(cache.load(endpoint: id, signature: signature))
    }

    func testNewAgentRestoresStoppedProgressAndOnlyFinishesPendingRequests() async throws {
        let domain = "probe-resume-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        defer {
            defaults.removePersistentDomain(forName: domain)
        }
        let settings = AppAgentEndpointSettings(baseURL: "https://resume.example/v1", apiKey: "fixture",
                                               enabledModels: [.init(modelId: "fixed", apiProtocol: .openaiResponses)])
        let candidates = ["fixed", "m-1.0", "m-2.0"].map {
            AppAgentModelCandidate(modelId: $0, apiProtocol: .openaiResponses)
        }
        let cache = AppAgentModelProbeCache(owner: "fixture", defaults: defaults)
        let first = AppAgentModelProbeManager(cache: cache)
        first.updateCatalog(candidates, settings: settings, saved: true)
        let gate = ModelProbeGate()
        let started = try XCTUnwrap(first.start(settings, resume: false, limit: 1) { candidate, _ in
            await gate.start(candidate)
        })
        try await waitUntil {
            await gate.isWaiting
        }
        await gate.finish("fixed", 0.6)
        try await waitUntil {
            await gate.starts.count == 2
        }
        first.stop(settings.endpointID)
        await gate.finish("m-2.0", 0.01)
        await started.value

        let second = AppAgentModelProbeManager(cache: cache)
        let progress = try XCTUnwrap(second.restore(settings))
        XCTAssertTrue(progress.paused)
        XCTAssertEqual(progress.results.count, 1)
        XCTAssertNil(second.task)
        let remaining = ModelProbeGate()
        let resumed = try XCTUnwrap(second.start(settings, resume: true, limit: 1) { candidate, _ in
            await remaining.start(candidate)
        })
        try await waitUntil {
            await remaining.isWaiting
        }
        await remaining.finish("m-2.0", 0.5)
        try await waitUntil {
            await remaining.starts.count == 2
        }
        await remaining.finish("m-1.0", 0.3)
        await resumed.value
        let latest = try XCTUnwrap(second.restore(settings))
        XCTAssertFalse(latest.paused)
        XCTAssertFalse(latest.running)
        XCTAssertEqual(latest.results.count, 3)
        XCTAssertEqual(latest.results[candidates[0]]?.firstTokenLatency, 0.6)
        XCTAssertEqual(latest.results[candidates[2]]?.firstTokenLatency, 0.5)
    }

    func testRevocationCancelsAgentQueueAndRejectsLateProbe() async throws {
        let domain = "probe-revoke-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        defer {
            defaults.removePersistentDomain(forName: domain)
        }
        let cache = AppAgentModelProbeCache(owner: "fixture", defaults: defaults)
        let manager = AppAgentModelProbeManager(cache: cache)
        let settings = AppAgentEndpointSettings(baseURL: "https://revoke.example", apiKey: "fixture")
        let candidates = ["first", "second"].map {
            AppAgentModelCandidate(modelId: $0, apiProtocol: .openaiResponses)
        }
        manager.updateCatalog(candidates, settings: settings, saved: true)
        let gate = ModelProbeGate()
        let work = try XCTUnwrap(manager.start(settings, resume: false, limit: 1) { candidate, _ in
            await gate.start(candidate)
        })
        try await waitUntil {
            await gate.isWaiting
        }
        AppAgentModelProbeCache.configurationChanged(endpoint: settings.endpointID, signature: nil, defaults: defaults)
        NotificationCenter.default.post(name: AppAgentSettingsStore.probeScopeChanged, object: settings.endpointID)
        try await waitUntil {
            work.isCancelled
        }
        await gate.finish("first", 0.1)
        await work.value
        XCTAssertNil(manager.restore(settings))
        let calls = await gate.starts
        XCTAssertEqual(calls, ["first"])
    }

    private func waitUntil(_ ready: () async -> Bool) async throws {
        for _ in 0..<200 {
            if await ready() {
                return
            }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("探查任务没有进入受控等待")
    }
}
