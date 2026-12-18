#if canImport(UIKit)
import XCTest
import UIKit
@testable import AppAgent

@MainActor
final class AppAgentSettingsProbeLifecycleTests: XCTestCase {
    private actor DiscoveryGate {
        private var continuation: CheckedContinuation<[AppAgentModelCandidate], Error>?
        var isWaiting: Bool { continuation != nil }

        func discover() async throws -> [AppAgentModelCandidate] {
            try await withCheckedThrowingContinuation { continuation = $0 }
        }

        func finish(_ candidates: [AppAgentModelCandidate]) {
            continuation?.resume(returning: candidates)
            continuation = nil
        }

        func fail() {
            continuation?.resume(throwing: AppAgentModelDiscovery.DiscoveryError.emptyResult)
            continuation = nil
        }
    }

    private actor AvailabilityGate {
        private var continuation: CheckedContinuation<Void, Never>?
        private var onResult: (@Sendable (AppAgentModelAvailability) -> Void)?
        var isWaiting: Bool { continuation != nil }

        func probe(onResult: @escaping @Sendable (AppAgentModelAvailability) -> Void) async {
            self.onResult = onResult
            await withCheckedContinuation { continuation = $0 }
        }

        func finish(_ result: AppAgentModelAvailability) {
            onResult?(result)
            onResult = nil
            continuation?.resume()
            continuation = nil
        }
    }

    func testHostSettingsOpensModelsDirectlyAndForwardsSave() throws {
        var result: AppAgentEndpointSettings?
        let navigation = AgentUI.settingsNavigationController {
            result = $0
        }
        XCTAssertEqual(navigation.viewControllers.count, 1)
        let page = try XCTUnwrap(navigation.topViewController as? AppAgentSettingsViewController)
        page.onSave?(AppAgentEndpointSettings())
        XCTAssertEqual(result, AppAgentEndpointSettings())
    }

    func testEditingEndpointDiscardsLateDiscoveryModels() async throws {
        let gate = DiscoveryGate()
        let controller = makeController()
        controller.discoverModelCandidates = { _, _ in try await gate.discover() }
        controller.probeModelAvailability = { _, _, _ in }
        controller.runProbe(refetchList: true)
        let task = try XCTUnwrap(controller.probeTask)
        try await waitUntil { await gate.isWaiting }

        let field = try endpointField(controller, row: 0)
        field.text = "https://replacement.example/v1"
        try invokeRegisteredAction(field, for: .editingChanged)
        await gate.finish([.init(modelId: "stale-model", apiProtocol: .openaiCompletions)])
        await task.value

        XCTAssertTrue(task.isCancelled)
        XCTAssertNil(controller.probeTask)
        XCTAssertEqual(controller.tableView(table(controller), numberOfRowsInSection: 1), 1,
                       "旧端点返回的模型不能出现在新端点的候选列表")
    }

    func testCancelDiscardsLateDiscoveryFailure() async throws {
        let gate = DiscoveryGate()
        let controller = makeController()
        controller.discoverModelCandidates = { _, _ in try await gate.discover() }
        controller.runProbe(refetchList: true)
        let task = try XCTUnwrap(controller.probeTask)
        try await waitUntil { await gate.isWaiting }

        let cancel = try XCTUnwrap(controller.navigationItem.leftBarButtonItem)
        let target = try XCTUnwrap(cancel.target as? NSObject)
        _ = target.perform(try XCTUnwrap(cancel.action))
        await gate.fail()
        await task.value

        XCTAssertTrue(task.isCancelled)
        XCTAssertNil(controller.probeTask)
        XCTAssertNil(controller.presentedViewController, "关闭后不能再弹出迟到的探查失败对话框")
    }

    func testEditingCredentialsDiscardsLateAvailabilityAndClearsOldStatus() async throws {
        let candidate = AppAgentModelCandidate(modelId: "existing-model", apiProtocol: .openaiCompletions)
        let gate = AvailabilityGate()
        let controller = makeController(models: [
            .init(modelId: candidate.modelId, apiProtocol: candidate.apiProtocol)
        ])
        controller.probeModelAvailability = { _, _, report in await gate.probe(onResult: report) }
        controller.runProbe(refetchList: false)
        let task = try XCTUnwrap(controller.probeTask)
        try await waitUntil { await gate.isWaiting }

        let field = try endpointField(controller, row: 1)
        field.text = "replacement-key"
        try invokeRegisteredAction(field, for: .editingChanged)
        await gate.finish(.init(candidate: candidate, isAvailable: true, firstTokenLatency: 0.1))
        await task.value

        let row = controller.tableView(table(controller), cellForRowAt: IndexPath(row: 0, section: 1))
        XCTAssertTrue(task.isCancelled)
        XCTAssertTrue(row.detailTextLabel?.attributedText?.string.contains("未实测") == true,
                      "旧凭据的成功结果不能让新凭据显示绿灯")
    }

    func testConfirmedClearDiscardsLateDiscoveryAndPublishesEmptyConfiguration() async throws {
        let gate = DiscoveryGate()
        let controller = makeController(models: [.init(modelId: "existing", apiProtocol: .openaiCompletions)])
        var clearCalls = 0
        var saved: AppAgentEndpointSettings?
        controller.clearConfiguration = {
            clearCalls += 1
            return true
        }
        controller.onSave = {
            saved = $0
        }
        let confirmation = controller.makeClearConfirmation()
        XCTAssertEqual(confirmation.actions.map(\.style), [.cancel, .destructive])
        XCTAssertEqual(clearCalls, 0, "Presenting confirmation must not clear anything")
        XCTAssertNil(saved)
        XCTAssertTrue(try endpointField(controller, row: 1).isSecureTextEntry)
        let keyField = try endpointField(controller, row: 1)
        let visibility = try XCTUnwrap(keyField.rightView as? UIButton)
        try invokeRegisteredAction(visibility, for: .touchUpInside)
        XCTAssertFalse(keyField.isSecureTextEntry)
        XCTAssertEqual(keyField.text, "original-key")

        controller.discoverModelCandidates = { _, _ in
            try await gate.discover()
        }
        controller.probeModelAvailability = { _, _, _ in
            XCTFail("Cleared discovery must never begin availability requests")
        }
        controller.runProbe(refetchList: true)
        let task = try XCTUnwrap(controller.probeTask)
        try await waitUntil {
            await gate.isWaiting
        }
        controller.clearModelConfiguration()
        await gate.finish([.init(modelId: "stale", apiProtocol: .openaiCompletions)])
        await task.value

        XCTAssertTrue(task.isCancelled)
        XCTAssertNil(controller.probeTask)
        XCTAssertEqual(clearCalls, 1)
        let empty = try XCTUnwrap(saved)
        XCTAssertFalse(empty.isUsable)
        XCTAssertEqual(empty.baseURL, "")
        XCTAssertEqual(empty.apiKey, "")
        XCTAssertTrue(empty.enabledModels.isEmpty)
        XCTAssertTrue(empty.customHeaders.isEmpty)
        XCTAssertEqual(try endpointField(controller, row: 0).text, "")
        XCTAssertEqual(try endpointField(controller, row: 1).text, "")
        XCTAssertTrue(keyField.isSecureTextEntry)
        XCTAssertEqual(controller.tableView(table(controller), numberOfRowsInSection: 1), 1)
    }

    func testClearDiscardsLateAvailability() async throws {
        let candidate = AppAgentModelCandidate(modelId: "existing", apiProtocol: .openaiCompletions)
        let gate = AvailabilityGate()
        let controller = makeController(models: [.init(modelId: candidate.modelId, apiProtocol: candidate.apiProtocol)])
        controller.clearConfiguration = {
            true
        }
        controller.probeModelAvailability = { _, _, report in
            await gate.probe(onResult: report)
        }
        controller.runProbe(refetchList: false)
        let task = try XCTUnwrap(controller.probeTask)
        try await waitUntil {
            await gate.isWaiting
        }
        controller.clearModelConfiguration()
        await gate.finish(.init(candidate: candidate, isAvailable: true, firstTokenLatency: 0.1))
        await task.value
        XCTAssertTrue(task.isCancelled)
        XCTAssertNil(controller.probeTask)
        XCTAssertEqual(controller.tableView(table(controller), numberOfRowsInSection: 1), 1)
    }

    func testPersistenceFailuresKeepDraftAndDoNotPublishSuccess() throws {
        for clearing in [false, true] {
            let controller = makeController(models: [.init(modelId: "existing", apiProtocol: .openaiCompletions)])
            controller.onSave = { _ in
                XCTFail("Persistence failure must not be published to the runtime")
            }
            var attempts = 0
            controller.saveConfiguration = { _ in
                attempts += 1
                return false
            }
            controller.clearConfiguration = {
                attempts += 1
                return false
            }
            if clearing {
                controller.clearModelConfiguration()
            } else {
                let save = try XCTUnwrap(controller.navigationItem.rightBarButtonItem)
                let target = try XCTUnwrap(save.target as? NSObject)
                _ = target.perform(try XCTUnwrap(save.action))
            }
            XCTAssertEqual(attempts, 1)
            XCTAssertEqual(try endpointField(controller, row: 1).text, "original-key")
            XCTAssertEqual(controller.tableView(table(controller), numberOfRowsInSection: 1), 2)
        }
    }

    func testSavedModelsKeepFirstConfigurationPerProtocolWhenOpenedAndSaved() throws {
        let primary = AppAgentModelRef(
            modelId: "shared", apiProtocol: .openaiResponses, supportsExplicitPromptCaching: true
        )
        let fallback = AppAgentModelRef(modelId: "other", apiProtocol: .anthropicMessages)
        let chat = AppAgentModelRef(modelId: "shared", apiProtocol: .openaiCompletions)
        let duplicate = AppAgentModelRef(modelId: " shared ", apiProtocol: .openaiResponses)
        let controller = makeController(models: [primary, fallback, duplicate, chat, chat])
        XCTAssertEqual(modelNames(controller), ["shared", "other", "shared"])

        var saved: AppAgentEndpointSettings?
        controller.saveConfiguration = {
            saved = $0
            return true
        }
        let save = try XCTUnwrap(controller.navigationItem.rightBarButtonItem)
        let target = try XCTUnwrap(save.target as? NSObject)
        _ = target.perform(try XCTUnwrap(save.action))
        XCTAssertEqual(saved?.enabledModels, [primary, fallback, chat])
    }

    func testDiscoveryMergesEachModelAndProtocolOnceWithoutChangingSelection() async throws {
        let primary = AppAgentModelCandidate(modelId: "primary", apiProtocol: .openaiResponses)
        let backup = AppAgentModelCandidate(modelId: "backup", apiProtocol: .anthropicMessages)
        let chat = AppAgentModelCandidate(modelId: "shared", apiProtocol: .openaiCompletions)
        let responses = AppAgentModelCandidate(modelId: "shared", apiProtocol: .openaiResponses)
        let controller = makeController(models: [primary, backup].map {
            AppAgentModelRef(modelId: $0.modelId, apiProtocol: $0.apiProtocol)
        })
        controller.discoverModelCandidates = { _, _ in
            [backup, chat, primary, chat, responses, responses]
        }
        controller.probeModelAvailability = { candidates, _, _ in
            XCTAssertEqual(candidates, [primary, backup])
        }
        for _ in 0..<2 {
            controller.runProbe(refetchList: true)
            let task = try XCTUnwrap(controller.probeTask)
            await task.value
            XCTAssertEqual(modelNames(controller), ["primary", "backup", "shared", "shared"])
        }

        controller.probeModelAvailability = { candidates, _, report in
            XCTAssertEqual(candidates, [primary, backup, chat, responses])
            for candidate in candidates {
                report(.init(candidate: candidate, isAvailable: true, firstTokenLatency: 0.1))
            }
        }
        controller.runProbe(refetchList: false)
        let retest = try XCTUnwrap(controller.probeTask)
        await retest.value
        for row in 2...3 {
            let cell = controller.tableView(table(controller), cellForRowAt: IndexPath(row: row, section: 1))
            XCTAssertTrue(cell.accessibilityLabel?.hasSuffix("未启用") == true)
            XCTAssertTrue(cell.accessibilityLabel?.contains("文本可用") == true)
        }
    }

    func testProbeKeepsSelectedPriorityAndSortsUnselectedByMeasuredLatency() async throws {
        let names = ["primary", "fallback", "slow", "fast", "failed", "unknown", "tied"]
        let candidates = names.map {
            AppAgentModelCandidate(modelId: $0, apiProtocol: .openaiCompletions)
        }
        let controller = makeController(models: candidates.map {
            AppAgentModelRef(modelId: $0.modelId, apiProtocol: $0.apiProtocol)
        })
        let list = table(controller)
        for row in 2..<names.count {
            controller.tableView(list, didSelectRowAt: IndexPath(row: row, section: 1))
        }
        // 用户将未选项拖到最前；重新探查应恢复已选置前，但保留 primary/fallback 顺序。
        controller.tableView(list, moveRowAt: IndexPath(row: 2, section: 1),
                             to: IndexPath(row: 0, section: 1))
        controller.discoverModelCandidates = { _, _ in
            candidates
        }
        controller.probeModelAvailability = { _, _, report in
            // 回包顺序故意与耗时顺序不同；已选项即便失败，也不能被取消或降级。
            report(.init(candidate: candidates[2], isAvailable: true, firstTokenLatency: 2))
            report(.init(candidate: candidates[6], isAvailable: true, firstTokenLatency: 0.1))
            report(.init(candidate: candidates[1], isAvailable: true, firstTokenLatency: 0.01))
            report(.init(candidate: candidates[0], isAvailable: false, failureReason: "offline"))
            report(.init(candidate: candidates[3], isAvailable: true, firstTokenLatency: 0.1))
            report(.init(candidate: candidates[4], isAvailable: false, failureReason: "offline"))
            report(.init(candidate: candidates[5], isAvailable: true))
        }
        controller.runProbe(refetchList: false)
        XCTAssertEqual(modelNames(controller).prefix(2), ["primary", "fallback"])
        let task = try XCTUnwrap(controller.probeTask)
        await task.value
        XCTAssertEqual(modelNames(controller), ["primary", "fallback", "fast", "tied", "slow", "failed", "unknown"])

        var saved: AppAgentEndpointSettings?
        controller.saveConfiguration = {
            saved = $0
            return true
        }
        let save = try XCTUnwrap(controller.navigationItem.rightBarButtonItem)
        let target = try XCTUnwrap(save.target as? NSObject)
        _ = target.perform(try XCTUnwrap(save.action))
        XCTAssertEqual(saved?.enabledModels.map(\.modelId), ["primary", "fallback"])
    }

    func testDiscoveryWithoutSelectionSortsFastestFirstWithoutAutoSelecting() async throws {
        let candidates = ["slow", "fast", "failed"].map {
            AppAgentModelCandidate(modelId: $0, apiProtocol: .openaiCompletions)
        }
        let controller = makeController()
        controller.discoverModelCandidates = { _, _ in
            candidates
        }
        controller.probeModelAvailability = { _, _, report in
            report(.init(candidate: candidates[0], isAvailable: true, firstTokenLatency: 3))
            report(.init(candidate: candidates[2], isAvailable: false, failureReason: "offline"))
            report(.init(candidate: candidates[1], isAvailable: true, firstTokenLatency: 0.2))
        }
        controller.runProbe(refetchList: true)
        let task = try XCTUnwrap(controller.probeTask)
        await task.value
        XCTAssertEqual(modelNames(controller), ["slow", "fast", "failed"])
        for row in candidates.indices {
            let cell = controller.tableView(table(controller), cellForRowAt: IndexPath(row: row, section: 1))
            XCTAssertTrue(cell.accessibilityLabel?.hasSuffix("未启用") == true)
        }
        // 重测走同一排序规则。
        controller.runProbe(refetchList: false)
        let retest = try XCTUnwrap(controller.probeTask)
        await retest.value
        XCTAssertEqual(modelNames(controller), ["fast", "slow", "failed"])
    }

    func testReopeningCustomEndpointCanSwitchBackToSavedOpenAI() throws {
        let gateway = AppAgentEndpointSettings(
            baseURL: "https://gateway.example/v1", apiKey: "gateway-fixture",
            customHeaders: ["X-Route": "gateway"],
            enabledModels: [.init(modelId: "company", apiProtocol: .openaiCompletions)]
        )
        let official = AppAgentEndpointSettings(
            baseURL: "https://api.openai.com/v1", apiKey: "personal-fixture",
            enabledModels: [.init(modelId: "personal", apiProtocol: .openaiResponses)]
        )
        let afterRemoval = AppAgentSettingsViewController(endpoints: [AppAgentEndpointSettings(), official])
        afterRemoval.loadViewIfNeeded()
        XCTAssertEqual(try endpointField(afterRemoval, row: 0).text, official.apiKey)
        XCTAssertEqual(modelNames(afterRemoval), ["personal"])
        var second = gateway
        second.baseURL = "https://gateway.example:9443/v1"
        second.apiKey = "second-fixture"
        let controller = AppAgentSettingsViewController(endpoints: [gateway, official, second])
        controller.loadViewIfNeeded()
        let list = table(controller)
        XCTAssertEqual(modelNames(controller), ["company"])
        let picker = try XCTUnwrap(list.tableHeaderView as? AppAgentModelServicePicker)
        let header = try XCTUnwrap(controller.tableView(list, viewForHeaderInSection: 0))
        XCTAssertFalse(picker.endpointsButton.isDescendant(of: picker))
        XCTAssertTrue(picker.endpointsButton.isDescendant(of: header))
        XCTAssertEqual(picker.endpointsButton.menu?.children.count, 3)
        picker.onSelectEndpoint?(second.endpointID)
        XCTAssertEqual(try endpointField(controller, row: 1).text, second.apiKey)
        picker.onSelectEndpoint?("")
        XCTAssertEqual(try endpointField(controller, row: 1).text, "")
        XCTAssertEqual(modelNames(controller), [])
        picker.onSelectEndpoint?(gateway.endpointID)
        XCTAssertEqual(try endpointField(controller, row: 1).text, gateway.apiKey)
        try choose(.openAI, in: list)
        let key = try endpointField(controller, row: 0)
        XCTAssertTrue(key.isSecureTextEntry)
        XCTAssertEqual(key.text, official.apiKey)
        XCTAssertEqual(modelNames(controller), ["personal"])
        var saved: AppAgentEndpointSettings?
        controller.saveConfiguration = {
            saved = $0
            return true
        }
        let save = try XCTUnwrap(controller.navigationItem.rightBarButtonItem)
        let target = try XCTUnwrap(save.target as? NSObject)
        _ = target.perform(try XCTUnwrap(save.action))
        XCTAssertEqual(saved, official)
    }

    func testOfficialPresetsIsolateCredentialsAndSaveNativeModel() async throws {
        let host = AppAgentEndpointSettings(
            baseURL: "https://gateway.example/v1", apiKey: "host-fixture",
            customHeaders: ["X-Route": "gateway"],
            enabledModels: [.init(modelId: "primary", apiProtocol: .openaiResponses, supportsExplicitPromptCaching: true)],
            contextWindow: 64000, maxTokens: 1024
        )
        for preset in [AppAgentModelService.openAI, .claude] {
            let controller = AppAgentSettingsViewController(settings: host)
            controller.loadViewIfNeeded()
            let list = table(controller)
            try choose(preset, in: list)
            let key = try endpointField(controller, row: 0)
            XCTAssertTrue(key.isSecureTextEntry)
            XCTAssertEqual(key.text, "")
            XCTAssertEqual(modelNames(controller), [])
            key.text = "personal-fixture"
            try invokeRegisteredAction(key, for: .editingChanged)
            let proto: APIProtocol = preset == .openAI ? .openaiResponses : .anthropicMessages
            let expectedURL = preset == .openAI ? "https://api.openai.com/v1" : "https://api.anthropic.com/v1"
            controller.discoverModelCandidates = { settings, protocols in
                XCTAssertEqual(settings.baseURL, expectedURL)
                XCTAssertEqual(settings.apiKey, "personal-fixture")
                XCTAssertTrue(settings.customHeaders.isEmpty)
                XCTAssertEqual(protocols, [proto])
                return [.init(modelId: "discovered", apiProtocol: proto)]
            }
            controller.probeModelAvailability = { _, _, _ in
            }
            controller.runProbe(refetchList: true)
            await controller.probeTask?.value
            controller.tableView(list, didSelectRowAt: IndexPath(row: 0, section: 1))
            try choose(.custom, in: list)
            var saved: AppAgentEndpointSettings?
            controller.saveConfiguration = {
                saved = $0
                return true
            }
            let save = try XCTUnwrap(controller.navigationItem.rightBarButtonItem)
            let target = try XCTUnwrap(save.target as? NSObject)
            _ = target.perform(try XCTUnwrap(save.action))
            XCTAssertEqual(saved, host)

            try choose(preset, in: list)
            _ = target.perform(try XCTUnwrap(save.action))
            XCTAssertEqual(saved?.baseURL, expectedURL)
            XCTAssertEqual(saved?.apiKey, "personal-fixture")
            XCTAssertEqual(saved?.enabledModels, [.init(modelId: "discovered", apiProtocol: proto)])
            XCTAssertEqual(saved?.customHeaders, [:])
        }
    }

    func testCustomEndpointEditsOnlyReleaseHostCredentialsForSameOrigin() throws {
        let controller = AppAgentSettingsViewController(settings: .init(
            baseURL: "https://gateway.example/v1", apiKey: "fixture", customHeaders: ["X-Route": "tenant"],
            enabledModels: [.init(modelId: "primary", apiProtocol: .openaiResponses)]
        ))
        controller.loadViewIfNeeded()
        let url = try endpointField(controller, row: 0)
        let key = try endpointField(controller, row: 1)
        for address in ["https://gateway.example/other", "https://other.example/v1"] {
            url.text = address
            try invokeRegisteredAction(url, for: .editingChanged)
            try invokeRegisteredAction(url, for: .editingDidEnd)
            let sameOrigin = address.contains("gateway.example")
            XCTAssertEqual(key.text, sameOrigin ? "fixture" : "")
            if !sameOrigin {
                key.text = "replacement"
                try invokeRegisteredAction(key, for: .editingChanged)
            }
            var saved: AppAgentEndpointSettings?
            controller.saveConfiguration = {
                saved = $0
                return true
            }
            let save = try XCTUnwrap(controller.navigationItem.rightBarButtonItem)
            let target = try XCTUnwrap(save.target as? NSObject)
            _ = target.perform(try XCTUnwrap(save.action))
            XCTAssertEqual(saved?.customHeaders, sameOrigin ? ["X-Route": "tenant"] : [:])
        }
    }

    private func searchField(_ controller: AppAgentSettingsViewController) throws -> UISearchTextField {
        let header = controller.tableView(table(controller), viewForHeaderInSection: 1) as? UIStackView
        return try XCTUnwrap(header?.arrangedSubviews.last as? UISearchTextField)
    }

    private func filter(_ query: String, in controller: AppAgentSettingsViewController) throws {
        let field = try searchField(controller)
        field.text = query
        try invokeRegisteredAction(field, for: .editingChanged)
    }

    func testModelSearchRanksMatchesAndSavesSelectionOrderAcrossQueries() async throws {
        let ids = ["agpt", "vendor/gpt-base", "GPT-mini", "GPT", "Tag-xl", "different"]
        let controller = makeController(models: [.init(modelId: "primary", apiProtocol: .openaiResponses)])
        let candidates = ids.map {
            AppAgentModelCandidate(modelId: $0, apiProtocol: .openaiResponses)
        }
        controller.discoverModelCandidates = { _, _ in
            candidates
        }
        controller.probeModelAvailability = { _, _, _ in
        }
        controller.runProbe(refetchList: true)
        await controller.probeTask?.value
        let list = table(controller)
        let first = IndexPath(row: 0, section: 1)
        let second = IndexPath(row: 1, section: 1)
        try filter("  GpT ", in: controller)
        let ranked = ["GPT", "GPT-mini", "vendor/gpt-base", "agpt"]
        XCTAssertEqual(modelNames(controller), ranked)
        XCTAssertFalse(controller.tableView(list, canMoveRowAt: first))
        controller.tableView(list, didSelectRowAt: second)
        controller.tableView(list, didSelectRowAt: first)
        XCTAssertEqual(modelNames(controller), ranked)
        try filter("Tag", in: controller)
        controller.tableView(list, didSelectRowAt: first)
        try filter("gpt mini responses", in: controller)
        XCTAssertEqual(modelNames(controller), ["GPT-mini"])
        controller.tableView(list, didSelectRowAt: first)
        controller.tableView(list, didSelectRowAt: first)
        try filter("absent", in: controller)
        XCTAssertTrue(modelNames(controller).isEmpty)
        var saved: AppAgentEndpointSettings?
        controller.saveConfiguration = {
            saved = $0
            return true
        }
        let save = try XCTUnwrap(controller.navigationItem.rightBarButtonItem)
        let target = try XCTUnwrap(save.target as? NSObject)
        _ = target.perform(try XCTUnwrap(save.action))
        let expected = ["primary", "GPT", "Tag-xl", "GPT-mini"]
        XCTAssertEqual(saved?.enabledModels.map(\.modelId), expected)
        try filter("", in: controller)
        XCTAssertEqual(Array(modelNames(controller).prefix(4)), expected)
        XCTAssertTrue(controller.tableView(list, canMoveRowAt: first))
        controller.tableView(list, moveRowAt: second, to: first)
        _ = target.perform(try XCTUnwrap(save.action))
        XCTAssertEqual(saved?.enabledModels.first?.modelId, "GPT")
        try filter("tag", in: controller)
        try choose(.openAI, in: list)
        XCTAssertEqual(try searchField(controller).text, "")
        try choose(.custom, in: list)
        XCTAssertEqual(Array(modelNames(controller).prefix(2)), ["GPT", "primary"])
    }

    func testScopedProbeUsesModelAndProtocolAndIgnoresLateResultsAfterStop() async throws {
        let responses = AppAgentModelCandidate(modelId: "same", apiProtocol: .openaiResponses)
        let chat = AppAgentModelCandidate(modelId: "same", apiProtocol: .openaiCompletions)
        let controller = makeController(models: [.init(modelId: "same", apiProtocol: .openaiResponses)])
        controller.discoverModelCandidates = { _, _ in
            [responses, chat]
        }
        controller.probeModelAvailability = { _, _, _ in
        }
        controller.runProbe(refetchList: true)
        await controller.probeTask?.value
        try filter("chat", in: controller)
        controller.probeModelAvailability = { candidates, _, report in
            XCTAssertEqual(candidates, [responses])
            report(.init(candidate: responses, isAvailable: true, firstTokenLatency: 0.2))
        }
        controller.runProbe(refetchList: false, selectedOnly: true)
        await controller.probeTask?.value
        let gate = AvailabilityGate()
        controller.probeModelAvailability = { candidates, _, report in
            XCTAssertEqual(candidates, [chat])
            await gate.probe(onResult: report)
        }
        controller.runProbe(refetchList: false)
        let task = try XCTUnwrap(controller.probeTask)
        try filter("responses", in: controller)
        try await waitUntil {
            await gate.isWaiting
        }
        let header = try XCTUnwrap(controller.tableView(table(controller), viewForHeaderInSection: 1))
        let buttons = header.subviews.flatMap(\.subviews).flatMap(\.subviews)
        let stop = try XCTUnwrap(buttons.first(where: {
            $0.accessibilityIdentifier == "appagent_test_list"
        }) as? UIButton)
        XCTAssertTrue(stop.currentTitle?.contains("停止") == true)
        try invokeRegisteredAction(stop)
        XCTAssertTrue(task.isCancelled)
        await gate.finish(.init(candidate: chat, isAvailable: true, firstTokenLatency: 0.1))
        await task.value
        try filter("", in: controller)
        let first = controller.tableView(table(controller), cellForRowAt: IndexPath(row: 0, section: 1))
        let second = controller.tableView(table(controller), cellForRowAt: IndexPath(row: 1, section: 1))
        XCTAssertTrue(first.accessibilityLabel?.contains("文本可用") == true)
        XCTAssertTrue(second.accessibilityLabel?.contains("未实测") == true)
    }

    private func choose(_ service: AppAgentModelService, in table: UITableView) throws {
        let picker = try XCTUnwrap(table.tableHeaderView as? AppAgentModelServicePicker)
        let choices = try XCTUnwrap(picker.arrangedSubviews.last as? UIStackView)
        let button = try XCTUnwrap(choices.arrangedSubviews[service.rawValue] as? UIButton)
        try invokeRegisteredAction(button)
    }

    private func modelNames(_ controller: AppAgentSettingsViewController) -> [String] {
        let list = table(controller)
        let count = controller.tableView(list, numberOfRowsInSection: 1) - 1
        return (0..<count).map {
            controller.tableView(list, cellForRowAt: IndexPath(row: $0, section: 1)).textLabel?.text ?? ""
        }
    }

    private func makeController(models: [AppAgentModelRef] = []) -> AppAgentSettingsViewController {
        let controller = AppAgentSettingsViewController(settings: .init(
            baseURL: "https://original.example/v1", apiKey: "original-key", enabledModels: models
        ))
        controller.loadViewIfNeeded()
        controller.view.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        controller.view.layoutIfNeeded()
        return controller
    }

    private func table(_ controller: AppAgentSettingsViewController) -> UITableView {
        controller.view.subviews.compactMap { $0 as? UITableView }.first!
    }

    private func endpointField(_ controller: AppAgentSettingsViewController, row: Int) throws -> UITextField {
        let cell = controller.tableView(table(controller), cellForRowAt: IndexPath(row: row, section: 0))
        return try XCTUnwrap(cell.contentView.subviews.compactMap { $0 as? UITextField }.first)
    }

    private func waitUntil(_ ready: () async -> Bool) async throws {
        for _ in 0..<200 {
            if await ready() { return }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("探查任务没有进入受控等待")
    }
}
#endif
