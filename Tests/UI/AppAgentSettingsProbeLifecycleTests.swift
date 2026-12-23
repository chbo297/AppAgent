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

    private func imported(_ previous: AppAgentModelCandidate? = nil) -> AppAgentSettingsViewController {
        let settings = AppAgentEndpointSettings(baseURL: "https://gateway.example/v1", apiKey: "fixture-key",
                                                customHeaders: ["X-Source": "fixture"])
        let page = AppAgentSettingsViewController(importing: settings, preferredModelID: " preferred ",
                                                  previousModel: previous)
        page.loadViewIfNeeded()
        page.view.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        page.view.layoutIfNeeded()
        return page
    }

    func testImportOnlyTestsRecommendedProtocolsAndSavesAfterConfirmation() async throws {
        let page = imported()
        let chat = AppAgentModelCandidate(modelId: "preferred", apiProtocol: .openaiCompletions)
        let response = AppAgentModelCandidate(modelId: "preferred", apiProtocol: .openaiResponses)
        let other = AppAgentModelCandidate(modelId: "other", apiProtocol: .anthropicMessages)
        XCTAssertNil(page.probeTask)
        XCTAssertFalse(try endpointField(page, row: 0).isUserInteractionEnabled)
        let key = page.tableView(table(page), cellForRowAt: IndexPath(row: 1, section: 0))
        XCTAssertEqual(key.accessibilityLabel, "API Key 已填入")
        XCTAssertFalse(key.detailTextLabel?.text?.contains("fixture-key") == true)
        XCTAssertFalse(key.contentView.subviews.contains {
            $0 is UITextField
        })
        XCTAssertEqual(page.numberOfSections(in: table(page)), 2)
        page.pageProbe.discover = { settings, _ in
            XCTAssertEqual(settings.customHeaders["Cache-Control"], "no-cache")
            return [other, response, chat, chat]
        }
        page.pageProbe.probe = { candidates, settings, report in
            XCTAssertEqual(candidates, [response, chat])
            XCTAssertEqual(settings.apiKey, "fixture-key")
            XCTAssertEqual(settings.customHeaders, ["X-Source": "fixture"])
            report(.init(candidate: response, isAvailable: true, toolCheck: .unconfirmed("no tool")))
            report(.init(candidate: chat, isAvailable: true, toolCheck: .verified))
        }
        var written: AppAgentEndpointSettings?
        var applied: AppAgentEndpointSettings?
        page.saveConfiguration = {
            written = $0
            return true
        }
        page.onSave = {
            applied = $0
        }
        page.viewDidAppear(false)
        await page.probeTask?.value
        page.viewDidAppear(false)
        XCTAssertNil(page.probeTask)
        XCTAssertNil(written)
        XCTAssertNil(applied)
        XCTAssertEqual(modelNames(page).count, 3)
        let save = try XCTUnwrap(page.navigationItem.rightBarButtonItem)
        XCTAssertTrue(save.isEnabled)
        _ = try XCTUnwrap(save.target as? NSObject).perform(try XCTUnwrap(save.action))
        XCTAssertEqual(applied?.enabledModels, [.init(modelId: chat.modelId, apiProtocol: chat.apiProtocol)])
        XCTAssertEqual(applied?.customHeaders, ["X-Source": "fixture"])
        XCTAssertEqual(applied, written)
    }

    func testManualChoiceWinsOverLateRecommendation() async throws {
        let old = AppAgentModelCandidate(modelId: "old", apiProtocol: .openaiResponses)
        let manual = AppAgentModelCandidate(modelId: "preferred", apiProtocol: .openaiCompletions)
        let page = imported(old)
        let gate = AvailabilityGate()
        page.pageProbe.discover = { _, _ in
            [manual, old]
        }
        page.pageProbe.probe = { candidates, _, report in
            XCTAssertEqual(candidates, [old])
            await gate.probe(onResult: report)
        }
        page.viewDidAppear(false)
        let task = try XCTUnwrap(page.probeTask)
        try await waitUntil {
            await gate.isWaiting
        }
        XCTAssertEqual(modelNames(page), ["old", "preferred"])
        page.tableView(table(page), didSelectRowAt: IndexPath(row: 1, section: 1))
        await gate.finish(.init(candidate: old, isAvailable: true, toolCheck: .verified))
        await task.value
        var selected: [AppAgentModelRef] = []
        page.saveConfiguration = {
            selected = $0.enabledModels
            return true
        }
        let save = try XCTUnwrap(page.navigationItem.rightBarButtonItem)
        _ = try XCTUnwrap(save.target as? NSObject).perform(try XCTUnwrap(save.action))
        XCTAssertEqual(selected, [.init(modelId: manual.modelId, apiProtocol: manual.apiProtocol)])
    }

    func testImportDoesNotProbeWholeCatalogOrPreselectUnverifiedModel() async throws {
        let other = AppAgentModelCandidate(modelId: "other", apiProtocol: .openaiResponses)
        let page = imported()
        page.pageProbe.discover = { _, _ in
            [other]
        }
        page.pageProbe.probe = { _, _, _ in
            XCTFail("No matching recommendation")
        }
        page.viewDidAppear(false)
        await page.probeTask?.value
        XCTAssertEqual(modelNames(page), ["other"])
        let save = try XCTUnwrap(page.navigationItem.rightBarButtonItem)
        XCTAssertFalse(save.isEnabled)
        let preferred = AppAgentModelCandidate(modelId: "preferred", apiProtocol: .openaiResponses)
        page.pageProbe.discover = { _, _ in
            [preferred]
        }
        page.pageProbe.probe = { candidates, _, report in
            XCTAssertEqual(candidates, [preferred])
            report(.init(candidate: preferred, isAvailable: true, toolCheck: .unconfirmed("not verified")))
        }
        page.runProbe(refetchList: true)
        await page.probeTask?.value
        XCTAssertFalse(save.isEnabled)
    }

    func testImportFailureIsRetryableAndDismissalDropsLateResult() async throws {
        let page = imported()
        page.pageProbe.discover = { _, _ in
            throw AppAgentModelDiscovery.DiscoveryError.http(status: 401, body: "private body")
        }
        page.viewDidAppear(false)
        await page.probeTask?.value
        let header = try XCTUnwrap(page.tableView(table(page), viewForHeaderInSection: 1))
        let status = try XCTUnwrap(header.subviews.first {
            $0.accessibilityIdentifier == "appagent_import_status"
        } as? UILabel)
        XCTAssertTrue(status.text?.contains("重新授权") == true)
        XCTAssertFalse(status.text?.contains("private body") == true)
        XCTAssertNil(page.presentedViewController)
        let gate = DiscoveryGate()
        page.pageProbe.discover = { _, _ in
            try await gate.discover()
        }
        page.saveConfiguration = { _ in
            XCTFail("Cancelled draft")
            return false
        }
        page.runProbe(refetchList: true)
        let task = try XCTUnwrap(page.probeTask)
        try await waitUntil {
            await gate.isWaiting
        }
        let cancel = try XCTUnwrap(page.navigationItem.leftBarButtonItem)
        _ = try XCTUnwrap(cancel.target as? NSObject).perform(try XCTUnwrap(cancel.action))
        await gate.finish([.init(modelId: "preferred", apiProtocol: .openaiResponses)])
        await task.value
        XCTAssertTrue(task.isCancelled)
        XCTAssertEqual(modelNames(page), [])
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
        controller.pageProbe.discover = { _, _ in
            try await gate.discover()
        }
        controller.pageProbe.probe = { _, _, _ in
        }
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
        controller.pageProbe.discover = { _, _ in
            try await gate.discover()
        }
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

    func testReleasingDraftEditorCancelsPageProbeBeforeNetworkReturns() async throws {
        let gate = AvailabilityGate()
        let candidate = AppAgentModelCandidate(modelId: "draft", apiProtocol: .openaiResponses)
        weak var released: AppAgentSettingsViewController?
        let task: Task<Void, Never>
        do {
            let page = makeController(models: [
                .init(modelId: candidate.modelId, apiProtocol: candidate.apiProtocol)
            ])
            released = page
            page.pageProbe.probe = { _, _, report in
                await gate.probe(onResult: report)
            }
            page.runProbe(refetchList: false)
            task = try XCTUnwrap(page.probeTask)
            try await waitUntil {
                await gate.isWaiting
            }
        }
        await Task.yield()
        XCTAssertNil(released)
        XCTAssertTrue(task.isCancelled)
        await gate.finish(.init(candidate: candidate, isAvailable: true))
        await task.value
    }

    func testEditingCredentialsDiscardsLateAvailabilityAndClearsOldStatus() async throws {
        let candidate = AppAgentModelCandidate(modelId: "existing-model", apiProtocol: .openaiCompletions)
        let gate = AvailabilityGate()
        let controller = makeController(models: [
            .init(modelId: candidate.modelId, apiProtocol: candidate.apiProtocol)
        ])
        controller.pageProbe.probe = { _, _, report in
            await gate.probe(onResult: report)
        }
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

        controller.pageProbe.discover = { _, _ in
            try await gate.discover()
        }
        controller.pageProbe.probe = { _, _, _ in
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
        controller.pageProbe.probe = { _, _, report in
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

    func testFailedImmediateSaveRestoresSelectionBeforeRetry() {
        let page = AppAgentSettingsViewController(settings: .init(
            baseURL: "https://gateway.example/v1", apiKey: "fixture",
            enabledModels: [.init(modelId: "first", apiProtocol: .openaiResponses),
                            .init(modelId: "second", apiProtocol: .openaiResponses)]
        ))
        page.appliesChangesImmediately = true
        var attempts = 0
        var published: [[String]] = []
        page.saveConfiguration = { _ in
            attempts += 1
            return attempts == 2
        }
        page.onSave = {
            published.append($0.enabledModels.map(\.modelId))
        }
        page.loadViewIfNeeded()
        let list = table(page)
        let first = IndexPath(row: 0, section: 1)
        page.tableView(list, didSelectRowAt: first)
        XCTAssertTrue(published.isEmpty)
        XCTAssertEqual(modelNames(page), ["first", "second"])
        page.tableView(list, didSelectRowAt: first)
        XCTAssertEqual(attempts, 2)
        XCTAssertEqual(published, [["second"]])
    }

    func testSavedModelsKeepFirstConfigurationPerProtocolWhenOpenedAndSaved() throws {
        let primary = AppAgentModelRef(
            modelId: "shared", apiProtocol: .openaiResponses, supportsExplicitPromptCaching: true,
            inputModalities: ["text"]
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
        controller.pageProbe.discover = { _, _ in
            [backup, chat, primary, chat, responses, responses]
        }
        controller.pageProbe.probe = { candidates, _, _ in
            XCTAssertEqual(candidates, [primary, backup])
        }
        for _ in 0..<2 {
            controller.runProbe(refetchList: true)
            let task = try XCTUnwrap(controller.probeTask)
            await task.value
            XCTAssertEqual(modelNames(controller), ["primary", "backup", "shared", "shared"])
        }

        controller.pageProbe.probe = { candidates, _, report in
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
        controller.pageProbe.discover = { _, _ in
            candidates
        }
        controller.pageProbe.probe = { _, _, report in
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
        controller.pageProbe.discover = { _, _ in
            candidates
        }
        controller.pageProbe.probe = { _, _, report in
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
            controller.pageProbe.discover = { settings, protocols in
                XCTAssertEqual(settings.baseURL, expectedURL)
                XCTAssertEqual(settings.apiKey, "personal-fixture")
                XCTAssertTrue(settings.customHeaders.isEmpty)
                XCTAssertEqual(protocols, [proto])
                return [.init(modelId: "discovered", apiProtocol: proto)]
            }
            controller.pageProbe.probe = { _, _, _ in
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
        let header = controller.tableView(table(controller), viewForHeaderInSection: 1) as? AppAgentModelListHeader
        return try XCTUnwrap(header?.search)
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
        controller.pageProbe.discover = { _, _ in
            candidates
        }
        controller.pageProbe.probe = { _, _, _ in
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
        controller.pageProbe.discover = { _, _ in
            [responses, chat]
        }
        controller.pageProbe.probe = { _, _, _ in
        }
        controller.runProbe(refetchList: true)
        await controller.probeTask?.value
        try filter("chat", in: controller)
        controller.pageProbe.probe = { candidates, _, report in
            XCTAssertEqual(candidates, [responses])
            report(.init(candidate: responses, isAvailable: true, firstTokenLatency: 0.2))
        }
        controller.runProbe(refetchList: false, selectedOnly: true)
        await controller.probeTask?.value
        let gate = AvailabilityGate()
        controller.pageProbe.probe = { candidates, _, report in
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

    func testLiveSetupHidesLaterStepsUntilSuccessfulLoad() async throws {
        let page = AppAgentSettingsViewController(settings: .init(baseURL: "https://api.openai.com/v1"))
        page.appliesChangesImmediately = true
        page.loadViewIfNeeded()
        let list = table(page)
        XCTAssertNil(page.navigationItem.rightBarButtonItem?.customView)
        XCTAssertEqual(page.numberOfSections(in: list), 2)
        XCTAssertNil(page.tableView(list, viewForHeaderInSection: 1))
        XCTAssertEqual(page.tableView(list, numberOfRowsInSection: 1), 0)
        let cell = page.tableView(list, cellForRowAt: IndexPath(row: 1, section: 0))
        let load = try XCTUnwrap(cell.contentView.subviews.compactMap {
            $0 as? UIButton
        }.first)
        XCTAssertNil(load.configuration?.image)
        XCTAssertEqual(load.configuration?.title, "加载")
        XCTAssertFalse(load.isEnabled)
        let key = try endpointField(page, row: 0)
        key.text = "fixture"
        try invokeRegisteredAction(key, for: .editingChanged)
        XCTAssertTrue(load.isEnabled)
        page.pageProbe.discover = { _, _ in
            throw AppAgentModelDiscovery.DiscoveryError.emptyResult
        }
        try invokeRegisteredAction(load)
        let failed = try XCTUnwrap(page.probeTask)
        await failed.value
        XCTAssertEqual(page.tableView(list, numberOfRowsInSection: 1), 0)
        XCTAssertEqual(page.tableView(list, viewForHeaderInSection: 1)?.accessibilityIdentifier, "appagent_load_error")
        XCTAssertTrue(load.isEnabled)
        page.pageProbe.discover = { _, _ in
            [.init(modelId: "sample", apiProtocol: .openaiResponses)]
        }
        page.probeLiveModel = { candidate, _ in
            .init(candidate: candidate, isAvailable: true)
        }
        try invokeRegisteredAction(load)
        let success = try XCTUnwrap(page.probeTask)
        await success.value
        XCTAssertEqual(modelNames(page), ["sample"])
        XCTAssertEqual(page.tableView(list, numberOfRowsInSection: 0), 0)
    }

    func testIconOnlyKeyVisibilityAnnouncesActionAndConcealsOnServiceChange() throws {
        let page = AppAgentSettingsViewController(settings: .init(baseURL: "https://api.openai.com/v1"))
        page.appliesChangesImmediately = true
        page.loadViewIfNeeded()
        let field = try endpointField(page, row: 0)
        let button = try XCTUnwrap(field.rightView as? UIButton)
        XCTAssertEqual(field.rightViewMode, .never)
        field.text = "test-only"
        try invokeRegisteredAction(field, for: .editingChanged)
        XCTAssertEqual(field.rightViewMode, .always)
        XCTAssertTrue(field.isSecureTextEntry)
        XCTAssertNil(button.configuration?.title)
        XCTAssertEqual(button.accessibilityLabel, "显示 API Key")
        func checkTouchArea() {
            field.frame = CGRect(x: 0, y: 0, width: 320, height: 44)
            field.setNeedsLayout()
            field.layoutIfNeeded()
            XCTAssertGreaterThanOrEqual(button.bounds.width, 72)
            XCTAssertGreaterThanOrEqual(button.bounds.height, 44)
        }
        checkTouchArea()
        XCTAssertEqual(button.configuration?.image, UIImage(systemName: "eye.slash"))
        XCTAssertEqual(button.accessibilityValue, "已隐藏")
        try invokeRegisteredAction(button)
        XCTAssertFalse(field.isSecureTextEntry)
        XCTAssertNil(button.configuration?.title)
        XCTAssertEqual(button.accessibilityLabel, "隐藏 API Key")
        checkTouchArea()
        XCTAssertEqual(button.configuration?.image, UIImage(systemName: "eye"))
        XCTAssertEqual(button.accessibilityValue, "已显示")
        try invokeRegisteredAction(button)
        XCTAssertTrue(field.isSecureTextEntry)
        XCTAssertEqual(field.text, "test-only")
        try invokeRegisteredAction(button)
        NotificationCenter.default.post(name: UIApplication.willResignActiveNotification, object: UIApplication.shared)
        XCTAssertTrue(field.isSecureTextEntry)
        try invokeRegisteredAction(button)
        try choose(.claude, in: table(page))
        XCTAssertTrue(field.isSecureTextEntry)
        XCTAssertEqual(field.text, "")
        try choose(.openAI, in: table(page))
        XCTAssertTrue(field.isSecureTextEntry)
        XCTAssertEqual(field.text, "test-only")
        field.text = ""
        try invokeRegisteredAction(field, for: .editingChanged)
        XCTAssertEqual(field.rightViewMode, .never)
    }

    func testSwitchingTabsCancelsAuthorizedLoadAndKeepsCredentialsIsolated() async throws {
        let settings = AppAgentEndpointSettings(baseURL: "https://gateway.example/v1", apiKey: "host-test-only",
                                                customHeaders: ["X-Test": "fixture"])
        let page = AppAgentSettingsViewController(authorizedCustomEndpoint: settings, displayName: "Work")
        let gate = DiscoveryGate()
        page.saveConfiguration = { _ in
            XCTFail("No selection made")
            return false
        }
        page.pageProbe.discover = { _, _ in
            try await gate.discover()
        }
        page.loadViewIfNeeded()
        let list = table(page)
        page.viewDidAppear(false)
        let task = try XCTUnwrap(page.probeTask)
        try await waitUntil {
            await gate.isWaiting
        }
        try choose(.openAI, in: list)
        await gate.finish([.init(modelId: "late-host-result", apiProtocol: .openaiResponses)])
        await task.value
        XCTAssertTrue(task.isCancelled)
        XCTAssertEqual(page.tableView(list, numberOfRowsInSection: 1), 0)
        let personal = try endpointField(page, row: 0)
        XCTAssertNotEqual(personal.text, settings.apiKey)
        XCTAssertTrue(personal.isUserInteractionEnabled)
        personal.text = "personal-test-only"
        try invokeRegisteredAction(personal, for: .editingChanged)
        page.pageProbe.discover = { request, _ in
            XCTAssertTrue(request.customHeaders.isEmpty)
            XCTAssertEqual(request.apiKey, "personal-test-only")
            throw AppAgentModelDiscovery.DiscoveryError.emptyResult
        }
        page.runProbe(refetchList: true)
        let personalLoad = try XCTUnwrap(page.probeTask)
        await personalLoad.value
        try choose(.custom, in: list)
        XCTAssertEqual(try endpointField(page, row: 0).text, settings.baseURL)
        let mask = try endpointField(page, row: 1)
        XCTAssertFalse(mask.isUserInteractionEnabled)
        XCTAssertNil(mask.rightView)
        XCTAssertFalse(mask.text?.contains(settings.apiKey) == true)
    }

    func testAuthorizedDraftDoesNotBecomeAnEditablePresetAtTheSameURL() throws {
        let settings = AppAgentEndpointSettings(baseURL: AppAgentModelService.openAI.baseURL, apiKey: "host-only")
        let page = AppAgentSettingsViewController(authorizedCustomEndpoint: settings, displayName: "Work")
        page.loadViewIfNeeded()
        let list = table(page)
        try choose(.openAI, in: list)
        let key = try endpointField(page, row: 0)
        XCTAssertTrue(key.isUserInteractionEnabled)
        XCTAssertFalse(key.hasText)
        key.text = "personal"
        try invokeRegisteredAction(key, for: .editingChanged)
        try choose(.custom, in: list)
        let masked = try endpointField(page, row: 1)
        XCTAssertFalse(masked.isUserInteractionEnabled)
        XCTAssertFalse(masked.text?.contains("personal") == true)
    }

    func testAuthorizedCustomEndpointUsesCustomFieldsAndAutomaticallyLoadsOnce() async throws {
        let gate = DiscoveryGate()
        let settings = AppAgentEndpointSettings(baseURL: "https://gateway.example/v1", apiKey: "fixture-key",
                                                customHeaders: ["X-Test": "fixture"])
        let page = AppAgentSettingsViewController(authorizedCustomEndpoint: settings, displayName: "Work")
        page.saveConfiguration = { _ in
            XCTFail("No model selected")
            return false
        }
        page.pageProbe.discover = { request, protocols in
            XCTAssertEqual(request.apiKey, "fixture-key")
            XCTAssertEqual(request.customHeaders["X-Test"], "fixture")
            XCTAssertEqual(protocols, AppAgentModelDiscovery.defaultCandidateProtocols)
            return try await gate.discover()
        }
        page.probeLiveModel = { candidate, _ in
            .init(candidate: candidate, isAvailable: true)
        }
        page.loadViewIfNeeded()
        let list = table(page)
        let picker = try XCTUnwrap(list.tableHeaderView as? AppAgentModelServicePicker)
        let choices = try XCTUnwrap(picker.arrangedSubviews.last as? UIStackView)
        let custom = choices.arrangedSubviews[AppAgentModelService.custom.rawValue]
        XCTAssertTrue(custom.accessibilityTraits.contains(.selected))
        XCTAssertEqual(page.tableView(list, numberOfRowsInSection: 0), 3)
        let address = try endpointField(page, row: 0)
        XCTAssertEqual(address.text, settings.baseURL)
        XCTAssertFalse(address.isUserInteractionEnabled)
        let key = try endpointField(page, row: 1)
        XCTAssertFalse(key.isUserInteractionEnabled)
        XCTAssertFalse(key.text?.contains(settings.apiKey) == true)
        page.viewDidAppear(false)
        let task = try XCTUnwrap(page.probeTask)
        try await waitUntil {
            await gate.isWaiting
        }
        XCTAssertEqual(page.tableView(list, numberOfRowsInSection: 1), 0)
        await gate.finish([.init(modelId: "verified", apiProtocol: .openaiCompletions)])
        await task.value
        XCTAssertEqual(modelNames(page), ["verified"])
        XCTAssertTrue(list.tableHeaderView === picker)
        try choose(.claude, in: list)
        XCTAssertFalse(custom.accessibilityTraits.contains(.selected))
        try choose(.custom, in: list)
        XCTAssertTrue(custom.accessibilityTraits.contains(.selected))
        XCTAssertEqual(modelNames(page), ["verified"])
        page.viewDidAppear(false)
        XCTAssertNil(page.probeTask)
    }

    func testExpandingConnectionKeepsFilteredModelsAndActiveProbe() async throws {
        let page = AppAgentSettingsViewController(settings: .init(
            baseURL: "https://example.test/v1", apiKey: "fixture",
            enabledModels: [.init(modelId: "primary", apiProtocol: .openaiResponses),
                            .init(modelId: "backup", apiProtocol: .openaiResponses)]))
        page.appliesChangesImmediately = true
        page.saveConfiguration = { _ in
            XCTFail("Toggling the form must not change the selection")
            return false
        }
        page.loadViewIfNeeded()
        let list = table(page)
        func disclosure() throws -> UIButton {
            let header = try XCTUnwrap(page.tableView(list, viewForHeaderInSection: 0) as? UIStackView)
            return try XCTUnwrap(header.arrangedSubviews.first as? UIButton)
        }
        let gate = ModelProbeGate()
        page.probeLiveModel = { candidate, _ in
            if candidate.modelId == "backup" {
                return await gate.start(candidate)
            }
            return .init(candidate: candidate, isAvailable: true)
        }
        page.runProbe(refetchList: false)
        let task = try XCTUnwrap(page.probeTask)
        try await waitUntil {
            await gate.isWaiting
        }
        try filter("backup", in: page)
        let closed = try disclosure()
        XCTAssertEqual(closed.configuration?.image, UIImage(systemName: "chevron.right"))
        XCTAssertEqual(page.tableView(list, numberOfRowsInSection: 0), 0)
        try invokeRegisteredAction(closed)
        XCTAssertEqual(page.tableView(list, numberOfRowsInSection: 0), 3)
        XCTAssertEqual(try disclosure().configuration?.image, UIImage(systemName: "chevron.down"))
        XCTAssertEqual(page.tableView(list, numberOfRowsInSection: 1), 2)
        XCTAssertEqual(try searchField(page).text, "backup")
        XCTAssertFalse(task.isCancelled)
        await gate.finish("backup", 0.12)
        await task.value
        XCTAssertEqual(try disclosure().accessibilityValue, "已展开")
        let result = page.tableView(list, cellForRowAt: IndexPath(row: 0, section: 1))
        XCTAssertEqual(result.textLabel?.text, "backup")
        XCTAssertEqual((result.editingAccessoryView as? UILabel)?.text, "120 ms")
        try invokeRegisteredAction(disclosure())
        XCTAssertEqual(try disclosure().configuration?.image, UIImage(systemName: "chevron.right"))
        XCTAssertEqual(try searchField(page).text, "backup")
        try filter("", in: page)
        XCTAssertEqual(modelNames(page), ["primary", "backup"])
    }

    func testLiveKeyLoadsBeforeApplyingAndPreservesModelOrder() async throws {
        let old = AppAgentEndpointSettings(baseURL: "https://example.test/v1", apiKey: "old",
                                          enabledModels: [.init(modelId: "fixed", apiProtocol: .openaiResponses)])
        let page = AppAgentSettingsViewController(settings: old)
        page.appliesChangesImmediately = true
        var writes = [AppAgentEndpointSettings]()
        page.saveConfiguration = {
            writes.append($0)
            return true
        }
        page.loadViewIfNeeded()
        let list = table(page)
        let header = try XCTUnwrap(page.tableView(list, viewForHeaderInSection: 0) as? UIStackView)
        try invokeRegisteredAction(try XCTUnwrap(header.arrangedSubviews.first as? UIButton))
        let key = try endpointField(page, row: 1)
        let cell = page.tableView(list, cellForRowAt: IndexPath(row: 2, section: 0))
        let load = try XCTUnwrap(cell.contentView.subviews.compactMap {
            $0 as? UIButton
        }.first)
        XCTAssertEqual(load.configuration?.title, "加载")
        page.pageProbe.discover = { settings, _ in
            guard settings.apiKey == "new" else {
                throw AppAgentModelDiscovery.DiscoveryError.emptyResult
            }
            return ["m-4.9", "fixed", "m-4.10", "m-7.5B"].map {
                .init(modelId: $0, apiProtocol: .openaiResponses)
            }
        }
        page.probeLiveModel = { candidate, _ in
            XCTAssertNotEqual(candidate.modelId, "fixed", "刷新目录仅自动检测新增项")
            return .init(candidate: candidate, isAvailable: true, imageCheck: .verified)
        }
        for value in ["invalid", "new"] {
            key.text = value
            try invokeRegisteredAction(key, for: .editingChanged)
            XCTAssertTrue(writes.isEmpty)
            try invokeRegisteredAction(load)
            let task = try XCTUnwrap(page.probeTask)
            await task.value
            if value == "invalid" {
                XCTAssertTrue(writes.isEmpty)
            }
        }
        XCTAssertEqual(writes.count, 1)
        XCTAssertEqual(writes.first?.apiKey, "new")
        XCTAssertEqual(writes.first?.enabledModels, old.enabledModels)
        XCTAssertEqual(modelNames(page), ["fixed", "m-4.10", "m-4.9", "m-7.5B"])
        let second = IndexPath(row: 1, section: 1)
        XCTAssertFalse(page.tableView(list, canMoveRowAt: second))
        page.tableView(list, didSelectRowAt: second)
        XCTAssertTrue(page.tableView(list, canMoveRowAt: second))
        page.tableView(list, moveRowAt: second, to: IndexPath(row: 0, section: 1))
        XCTAssertEqual(writes.last?.enabledModels.map(\.modelId), ["m-4.10", "fixed"])
    }

    func testLiveFirstLoadShowsModelsAndAllowsSelectionDuringProbing() async throws {
        let page = AppAgentSettingsViewController(settings: .init(baseURL: "https://example.test/v1"))
        page.appliesChangesImmediately = true
        var saved: AppAgentEndpointSettings?
        page.saveConfiguration = {
            saved = $0
            return true
        }
        page.loadViewIfNeeded()
        let key = try endpointField(page, row: 1)
        key.text = "fixture"
        try invokeRegisteredAction(key, for: .editingChanged)
        let gate = ModelProbeGate()
        page.pageProbe.discover = { _, _ in
            ["base", "model-3.5", "model-5.1"].map {
                .init(modelId: $0, apiProtocol: .openaiResponses)
            }
        }
        page.probeLiveModel = { candidate, _ in
            await gate.start(candidate)
        }
        page.runProbe(refetchList: true)
        let task = try XCTUnwrap(page.probeTask)
        try await waitUntil {
            await gate.starts.count == 3
        }
        XCTAssertNil(saved)
        XCTAssertEqual(modelNames(page), ["model-5.1", "model-3.5", "base"])
        page.tableView(table(page), didSelectRowAt: IndexPath(row: 1, section: 1))
        XCTAssertEqual(saved?.enabledModels.first?.modelId, "model-3.5")
        let action = try liveAction(page)
        await gate.finish("model-5.1", 0.4)
        await gate.finish("base", 0.1)
        try await waitUntil {
            action.configuration?.title == "停止 2/3"
        }
        XCTAssertEqual(modelNames(page), ["model-3.5", "model-5.1", "base"])
        let row = page.tableView(table(page), cellForRowAt: IndexPath(row: 2, section: 1))
        XCTAssertEqual((row.editingAccessoryView as? UILabel)?.text, "100 ms")
        XCTAssertEqual(row.detailTextLabel?.numberOfLines, 1)
        XCTAssertNotNil(page.probeTask)
        await gate.finish("model-3.5", 1.1)
        await task.value
        XCTAssertEqual(modelNames(page), ["model-3.5", "base", "model-5.1"])
        let finished = page.tableView(table(page), cellForRowAt: IndexPath(row: 1, section: 1))
        XCTAssertEqual(finished.detailTextLabel?.numberOfLines, 0)
    }

    private func livePage(_ ids: [String], gate: ModelProbeGate, limit: Int) -> AppAgentSettingsViewController {
        let page = AppAgentSettingsViewController(settings: .init(baseURL: "https://example.test/v1", apiKey: "fixture"))
        page.appliesChangesImmediately = true
        page.liveProbeLimit = limit
        page.saveConfiguration = { _ in
            true
        }
        page.pageProbe.discover = { _, _ in
            ids.map {
                .init(modelId: $0, apiProtocol: .openaiResponses)
            }
        }
        page.probeLiveModel = { candidate, _ in
            await gate.start(candidate)
        }
        page.loadViewIfNeeded()
        page.runProbe(refetchList: true)
        return page
    }

    func testLiveQueueFollowsSelectionDragAndDeselectionAtEveryVacancy() async throws {
        let gate = ModelProbeGate()
        let page = livePage(["plain", "v-4.9", "v-4.10", "v-3.0", "v-2.0", "v-1.0"], gate: gate, limit: 2)
        let task = try XCTUnwrap(page.probeTask)
        try await waitUntil {
            await gate.starts.count == 2
        }
        let first = await gate.starts
        XCTAssertEqual(Set(first), ["v-4.10", "v-4.9"])
        let list = table(page)
        func tap(_ name: String) throws {
            let index = try XCTUnwrap(modelNames(page).firstIndex(of: name))
            page.tableView(list, didSelectRowAt: IndexPath(row: index, section: 1))
        }
        try tap("v-1.0")
        try tap("plain")
        page.tableView(list, moveRowAt: IndexPath(row: 1, section: 1), to: IndexPath(row: 0, section: 1))
        XCTAssertFalse(page.tableView(list, canMoveRowAt: IndexPath(row: 2, section: 1)))
        await gate.finish("v-4.10", 0.9)
        try await waitUntil {
            await gate.starts.count == 3
        }
        let third = await gate.starts.last
        XCTAssertEqual(third, "plain")
        try tap("v-1.0")
        try filter("v-", in: page)
        await gate.finish("plain", 1.2)
        try await waitUntil {
            await gate.starts.count == 4
        }
        let fourth = await gate.starts.last
        XCTAssertEqual(fourth, "v-3.0")
        try tap("v-1.0")
        await gate.finish("v-3.0", 0.2)
        try await waitUntil {
            await gate.starts.count == 5
        }
        let fifth = await gate.starts.last
        XCTAssertEqual(fifth, "v-1.0")
        XCTAssertEqual(modelNames(page), ["v-1.0", "v-4.10", "v-4.9", "v-3.0", "v-2.0"])
        await gate.finish("v-4.9", nil)
        try await waitUntil {
            await gate.starts.count == 6
        }
        try filter("", in: page)
        XCTAssertEqual(modelNames(page), ["plain", "v-1.0", "v-4.10", "v-4.9", "v-3.0", "v-2.0"])
        await gate.finish("v-2.0", 0.1)
        await gate.finish("v-1.0", 1.3)
        await task.value
        XCTAssertEqual(modelNames(page), ["plain", "v-1.0", "v-2.0", "v-3.0", "v-4.10", "v-4.9"])
        let all = await gate.starts
        XCTAssertEqual(all.count, Set(all).count)
    }

    func testRetestKeepsPreviousOrderThroughSelectionSearchAndPause() async throws {
        let gate = ModelProbeGate()
        let page = livePage(["v-3.0", "v-2.0", "v-1.0"], gate: gate, limit: 3)
        let first = try XCTUnwrap(page.probeTask)
        try await waitUntil {
            await gate.starts.count == 3
        }
        await gate.finish("v-3.0", 0.3)
        await gate.finish("v-2.0", 0.2)
        await gate.finish("v-1.0", 0.1)
        await first.value
        let previous = ["v-1.0", "v-2.0", "v-3.0"]
        XCTAssertEqual(modelNames(page), previous)

        page.liveProbeLimit = 1
        let action = try liveAction(page)
        try invokeRegisteredAction(action)
        let retest = try XCTUnwrap(page.probeTask)
        try await waitUntil {
            await gate.starts.count == 4
        }
        XCTAssertEqual(modelNames(page), previous)
        await gate.finish("v-3.0", 0.05)
        try await waitUntil {
            await gate.starts.count == 5
        }
        try filter("v-2", in: page)
        page.tableView(table(page), didSelectRowAt: IndexPath(row: 0, section: 1))
        try filter("", in: page)
        let pinned = ["v-2.0", "v-1.0", "v-3.0"]
        XCTAssertEqual(modelNames(page), pinned)
        try invokeRegisteredAction(action)
        XCTAssertEqual(modelNames(page), pinned)
        await gate.finish("v-2.0", 0.01)
        await retest.value

        try invokeRegisteredAction(action)
        let resumed = try XCTUnwrap(page.probeTask)
        try await waitUntil {
            await gate.starts.count == 6
        }
        XCTAssertEqual(modelNames(page), pinned)
        await gate.finish("v-2.0", 0.4)
        try await waitUntil {
            await gate.starts.count == 7
        }
        await gate.finish("v-1.0", 0.2)
        await resumed.value
        XCTAssertEqual(modelNames(page), ["v-2.0", "v-3.0", "v-1.0"])
    }

    func testLiveResultsWaitForHighlightedRowWithoutDelayingQueue() async throws {
        let gate = ModelProbeGate()
        let page = livePage(["v-4.0", "v-3.0", "v-2.0"], gate: gate, limit: 2)
        let task = try XCTUnwrap(page.probeTask)
        try await waitUntil {
            await gate.starts.count == 2
        }
        let list = table(page)
        let path = IndexPath(row: 0, section: 1)
        page.tableView(list, didHighlightRowAt: path)
        await gate.finish("v-3.0", 0.2)
        try await waitUntil {
            await gate.starts.count == 3
        }
        XCTAssertEqual(modelNames(page), ["v-4.0", "v-3.0", "v-2.0"])
        await gate.finish("v-2.0", 0.1)
        await gate.finish("v-4.0", 0.3)
        await task.value
        XCTAssertEqual(modelNames(page), ["v-4.0", "v-3.0", "v-2.0"])
        page.tableView(list, didUnhighlightRowAt: path)
        try await waitUntil {
            self.modelNames(page) == ["v-2.0", "v-3.0", "v-4.0"]
        }
    }

    func testLiveSameNameDifferentProtocolsKeepDistinctTimingsAndSelections() async throws {
        let page = AppAgentSettingsViewController(settings: .init(baseURL: "https://example.test/v1", apiKey: "fixture"))
        page.appliesChangesImmediately = true
        var saved: AppAgentEndpointSettings?
        page.saveConfiguration = {
            saved = $0
            return true
        }
        page.pageProbe.discover = { _, _ in
            [.init(modelId: "same", apiProtocol: .openaiResponses),
             .init(modelId: "same", apiProtocol: .openaiCompletions),
             .init(modelId: "same", apiProtocol: .openaiResponses)]
        }
        page.probeLiveModel = { candidate, _ in
            .init(candidate: candidate, isAvailable: true,
                  firstTokenLatency: candidate.apiProtocol == .openaiResponses ? 0.55 : 0.12)
        }
        page.loadViewIfNeeded()
        page.runProbe(refetchList: true)
        let task = try XCTUnwrap(page.probeTask)
        await task.value
        XCTAssertEqual(modelNames(page), ["same", "same"])
        let list = table(page)
        let first = IndexPath(row: 0, section: 1)
        let fastest = page.tableView(list, cellForRowAt: first)
        XCTAssertEqual((fastest.editingAccessoryView as? UILabel)?.text, "120 ms")
        page.tableView(list, didSelectRowAt: first)
        XCTAssertEqual(saved?.enabledModels.first?.apiProtocol, .openaiCompletions)
        try choose(.openAI, in: list)
        try choose(.custom, in: list)
        let restored = page.tableView(list, cellForRowAt: first)
        XCTAssertTrue(restored.detailTextLabel?.text?.contains("默认") == true)
        try filter("responses", in: page)
        XCTAssertEqual(modelNames(page), ["same"])
        let slower = page.tableView(list, cellForRowAt: first)
        XCTAssertEqual((slower.editingAccessoryView as? UILabel)?.text, "550 ms")
    }

    func testLiveResumeSkipsFinishedModelsAndRejectsLateResult() async throws {
        let gate = ModelProbeGate()
        let page = livePage(["a-4.0", "b-3.0", "c-2.0"], gate: gate, limit: 1)
        let first = try XCTUnwrap(page.probeTask)
        try await waitUntil {
            await gate.isWaiting
        }
        await gate.finish("a-4.0", 0.3)
        try await waitUntil {
            await gate.starts.count == 2
        }
        let header = try XCTUnwrap(page.tableView(table(page), viewForHeaderInSection: 1))
        let buttons = header.subviews.flatMap(\.subviews).flatMap(\.subviews)
        let button = try XCTUnwrap(buttons.first {
            $0.accessibilityIdentifier == "appagent_test_list"
        } as? UIButton)
        XCTAssertEqual(button.configuration?.title, "停止 1/3")
        try invokeRegisteredAction(button)
        XCTAssertEqual(button.configuration?.title, "继续测速")
        let resumed = ModelProbeGate()
        page.probeLiveModel = { candidate, _ in
            await resumed.start(candidate)
        }
        try invokeRegisteredAction(button)
        let second = try XCTUnwrap(page.probeTask)
        try await waitUntil {
            await resumed.isWaiting
        }
        await gate.finish("b-3.0", 0.01)
        await first.value
        XCTAssertEqual(button.configuration?.title, "停止 1/3")
        await resumed.finish("b-3.0", 0.5)
        try await waitUntil {
            await resumed.starts.count == 2
        }
        await resumed.finish("c-2.0", 0.2)
        await second.value
        let calls = await resumed.starts
        XCTAssertEqual(calls, ["b-3.0", "c-2.0"])
        XCTAssertEqual(modelNames(page), ["c-2.0", "a-4.0", "b-3.0"])
        XCTAssertEqual(button.configuration?.title, "测速")
    }

    private func closeLivePage(_ page: AppAgentSettingsViewController) throws {
        let close = try XCTUnwrap(page.navigationItem.leftBarButtonItem)
        let target = try XCTUnwrap(close.target as? NSObject)
        _ = target.perform(try XCTUnwrap(close.action))
    }

    private func liveAction(_ page: AppAgentSettingsViewController) throws -> UIButton {
        let header = try XCTUnwrap(page.tableView(table(page), viewForHeaderInSection: 1))
        let buttons = header.subviews.flatMap(\.subviews).flatMap(\.subviews)
        return try XCTUnwrap(buttons.first {
            $0.accessibilityIdentifier == "appagent_test_list"
        } as? UIButton)
    }

    func testAgentKeepsTestingAfterEditorReleaseAndReattachesWithoutNewRequests() async throws {
        let agent = AIAgent()
        let gate = ModelProbeGate()
        let address = "https://\(UUID().uuidString).example/v1"
        let settings = AppAgentEndpointSettings(baseURL: address, apiKey: "mock-only")
        var saved: AppAgentEndpointSettings?
        weak var released: AppAgentSettingsViewController?
        do {
            let page = AppAgentSettingsViewController(authorizedCustomEndpoint: settings, displayName: "Test")
            released = page
            page.useModelProbes(of: agent)
            page.saveConfiguration = {
                saved = $0
                return true
            }
            page.pageProbe.discover = { _, _ in
                ["v-4.0", "v-3.0", "v-2.0", "v-1.0"].map {
                    .init(modelId: $0, apiProtocol: .openaiResponses)
                }
            }
            page.liveProbeLimit = 1
            page.probeLiveModel = { candidate, _ in
                await gate.start(candidate)
            }
            page.loadViewIfNeeded()
            page.viewDidAppear(false)
            try await waitUntil {
                await gate.isWaiting
            }
            page.tableView(table(page), didSelectRowAt: IndexPath(row: 3, section: 1))
            try closeLivePage(page)
        }
        try await waitUntil {
            released == nil
        }
        let task = try XCTUnwrap(agent.modelProbes.task)
        XCTAssertFalse(task.isCancelled)
        await gate.finish("v-4.0", 0.4)
        try await waitUntil {
            await gate.starts.count == 2
        }
        await gate.finish("v-1.0", 0.5)
        try await waitUntil {
            await gate.starts.count == 3
        }
        let applied = try XCTUnwrap(saved)
        defer {
            AppAgentModelProbeCache.configurationChanged(endpoint: applied.endpointID, signature: nil)
        }
        let second = AppAgentSettingsViewController(settings: applied)
        second.appliesChangesImmediately = true
        second.useModelProbes(of: agent)
        second.pageProbe.discover = { _, _ in
            XCTFail("Reopen must reuse the catalog")
            return []
        }
        second.loadViewIfNeeded()
        second.viewDidAppear(false)
        XCTAssertEqual(try liveAction(second).configuration?.title, "停止 2/4")
        XCTAssertEqual(modelNames(second), ["v-1.0", "v-4.0", "v-3.0", "v-2.0"])
        await gate.finish("v-3.0", 0.2)
        try await waitUntil {
            await gate.starts.count == 4
        }
        XCTAssertEqual(modelNames(second), ["v-1.0", "v-4.0", "v-3.0", "v-2.0"])
        try closeLivePage(second)
        await gate.finish("v-2.0", 0.1)
        await task.value
        let starts = await gate.starts
        XCTAssertEqual(starts, ["v-4.0", "v-1.0", "v-3.0", "v-2.0"])

        // 模拟进程重建。授权入口也只恢复缓存，无隐式流量。
        let fresh = AIAgent()
        let last = AppAgentSettingsViewController(authorizedCustomEndpoint: applied, displayName: "Test")
        last.useModelProbes(of: fresh)
        var restoredSelections = [AppAgentEndpointSettings]()
        last.saveConfiguration = { _ in
            true
        }
        last.onSave = {
            restoredSelections.append($0)
        }
        last.pageProbe.discover = { _, _ in
            XCTFail("No automatic refresh")
            return []
        }
        last.loadViewIfNeeded()
        last.viewDidAppear(false)
        last.viewDidAppear(false)
        XCTAssertEqual(restoredSelections, [applied])
        XCTAssertNil(last.probeTask)
        XCTAssertEqual(try liveAction(last).configuration?.title, "测速")
        XCTAssertEqual(modelNames(last), ["v-1.0", "v-2.0", "v-3.0", "v-4.0"])
        let row = last.tableView(table(last), cellForRowAt: IndexPath(row: 1, section: 1))
        XCTAssertEqual((row.editingAccessoryView as? UILabel)?.text, "100 ms")
        last.pageProbe.discover = { _, _ in
            ["v-4.0", "v-3.0", "v-2.0", "v-1.0", "new-6.0"].map {
                .init(modelId: $0, apiProtocol: .openaiResponses)
            }
        }
        let refreshed = Locked(wrappedValue: [String]())
        last.probeLiveModel = { candidate, _ in
            refreshed.mutate {
                $0.append(candidate.modelId)
            }
            return .init(candidate: candidate, isAvailable: true, imageCheck: .verified)
        }
        last.runProbe(refetchList: true)
        await last.probeTask?.value
        XCTAssertEqual(refreshed.wrappedValue, ["new-6.0"])
        XCTAssertEqual(modelNames(last), ["v-1.0", "v-2.0", "v-3.0", "v-4.0", "new-6.0"])
    }

    func testAgentReleaseCancelsBatchEvenWhileEditorAndRequestAreAlive() async throws {
        let gate = ModelProbeGate()
        var agent: AIAgent? = AIAgent()
        weak var manager = agent?.modelProbes
        let page = AppAgentSettingsViewController(settings: .init(baseURL: "https://release.example", apiKey: "fixture"))
        page.useModelProbes(of: try XCTUnwrap(agent))
        page.appliesChangesImmediately = true
        page.liveProbeLimit = 1
        page.pageProbe.discover = { _, _ in
            ["first", "second"].map {
                .init(modelId: $0, apiProtocol: .openaiResponses)
            }
        }
        page.probeLiveModel = { candidate, _ in
            await gate.start(candidate)
        }
        page.loadViewIfNeeded()
        page.runProbe(refetchList: true)
        try await waitUntil {
            await gate.isWaiting
        }
        let work = try XCTUnwrap(manager?.task)
        agent = nil
        XCTAssertNil(manager)
        XCTAssertTrue(work.isCancelled)
        await gate.finish("first", 0.12)
        await work.value
        let starts = await gate.starts
        XCTAssertEqual(starts, ["first"])
        XCTAssertNil(page.probeTask)
    }

    func testPendingSetupReopensBeforeFirstSelectionAndExplicitStopCancels() async throws {
        let agent = AIAgent()
        let settings = AppAgentEndpointSettings(baseURL: "https://draft.example", apiKey: "fixture")
        let page = AppAgentSettingsViewController(settings: settings)
        page.useModelProbes(of: agent)
        page.appliesChangesImmediately = true
        page.liveProbeLimit = 1
        page.saveConfiguration = { _ in
            XCTFail("No selection yet")
            return false
        }
        let gate = ModelProbeGate()
        page.pageProbe.discover = { _, _ in
            ["first", "second"].map {
                .init(modelId: $0, apiProtocol: .openaiResponses)
            }
        }
        page.probeLiveModel = { candidate, _ in
            await gate.start(candidate)
        }
        page.loadViewIfNeeded()
        page.runProbe(refetchList: true)
        try await waitUntil {
            await gate.isWaiting
        }
        try closeLivePage(page)
        let reopened = AppAgentSettingsViewController(settings: .init(baseURL: settings.baseURL))
        reopened.appliesChangesImmediately = true
        reopened.useModelProbes(of: agent)
        reopened.loadViewIfNeeded()
        XCTAssertEqual(try liveAction(reopened).configuration?.title, "停止 0/2")
        let work = try XCTUnwrap(agent.modelProbes.task)
        weak var retired = agent.modelProbes
        agent.stopModelProbes()
        XCTAssertNil(retired)
        XCTAssertTrue(work.isCancelled)
        XCTAssertNil(agent.modelProbes.pendingSetup)
        XCTAssertNil(agent.modelProbes.restore(settings))
        await gate.finish("first", 0.3)
        await work.value
        XCTAssertNil(agent.modelProbes.restore(settings))
    }

    func testChoosingUntestedDraftChecksOnlyThatModelAndSharesItAfterSaving() async throws {
        let settings = AppAgentEndpointSettings(baseURL: "https://\(UUID().uuidString).invalid", apiKey: "fixture")
        let agent = AIAgent()
        let page = AppAgentSettingsViewController(settings: settings)
        page.useModelProbes(of: agent)
        page.saveConfiguration = { _ in
            true
        }
        let selected = AppAgentModelCandidate(modelId: "first", apiProtocol: .openaiResponses)
        page.pageProbe.discover = { _, _ in
            [selected, .init(modelId: "second", apiProtocol: .openaiResponses)]
        }
        page.pageProbe.probe = { candidates, _, report in
            XCTAssertEqual(candidates, [selected])
            report(.init(candidate: selected, isAvailable: true, toolCheck: .verified, imageCheck: .verified))
        }
        page.loadViewIfNeeded()
        page.runProbe(refetchList: true)
        await page.probeTask?.value
        page.tableView(table(page), didSelectRowAt: IndexPath(row: 0, section: 1))
        await page.probeTask?.value
        XCTAssertNil(agent.modelProbes.restore(settings))
        let save = try XCTUnwrap(page.navigationItem.rightBarButtonItem)
        _ = try XCTUnwrap(save.target as? NSObject).perform(try XCTUnwrap(save.action))
        XCTAssertEqual(agent.modelProbes.restore(settings)?.results[selected]?.imageCheck, .verified)
    }

    func testImageFilterCombinesWithSearchWithoutChangingGlobalSelection() async throws {
        let page = AppAgentSettingsViewController(settings: .init(baseURL: "https://example.test/v1", apiKey: "fixture"))
        page.appliesChangesImmediately = true
        var selections = [String]()
        page.saveConfiguration = {
            selections = $0.enabledModels.map(\.modelId)
            return true
        }
        page.pageProbe.discover = { _, _ in
            ["basic", "photo", "other"].map {
                .init(modelId: $0, apiProtocol: .openaiResponses)
            }
        }
        page.probeLiveModel = { candidate, _ in
            .init(candidate: candidate, isAvailable: true, toolCheck: .verified,
                  imageCheck: candidate.modelId == "basic" ? .unsupported : .verified)
        }
        page.loadViewIfNeeded()
        page.runProbe(refetchList: true)
        await page.probeTask?.value
        let list = table(page)
        let header = try XCTUnwrap(page.tableView(list, viewForHeaderInSection: 1) as? AppAgentModelListHeader)
        func connectionSummary() throws -> String? {
            let area = try XCTUnwrap(page.tableView(list, viewForHeaderInSection: 0) as? UIStackView)
            return try XCTUnwrap(area.arrangedSubviews.first as? UIButton).configuration?.subtitle
        }
        XCTAssertEqual(try connectionSummary(), "已加载 3 个模型")
        let first = IndexPath(row: 0, section: 1)
        page.tableView(list, didSelectRowAt: first)
        let hint = try XCTUnwrap(header.arrangedSubviews.first {
            $0.accessibilityIdentifier == "appagent_image_hint"
        } as? UILabel)
        XCTAssertEqual(try connectionSummary(), "已启用 1 个模型")
        XCTAssertTrue(hint.text?.contains("至少") == true)
        try invokeRegisteredAction(header.imageFilter)
        XCTAssertEqual(modelNames(page), ["photo", "other"])
        try filter("photo", in: page)
        XCTAssertEqual(modelNames(page), ["photo"])
        let item = page.tableView(list, cellForRowAt: first)
        XCTAssertTrue(item.accessibilityLabel?.contains("支持图片") == true)
        page.tableView(list, didSelectRowAt: first)
        XCTAssertEqual(selections, ["basic", "photo"])
        XCTAssertEqual(try connectionSummary(), "已启用 2 个模型")
        XCTAssertTrue(hint.text?.contains("1 个") == true)
        try filter("", in: page)
        try invokeRegisteredAction(header.imageFilter)
        XCTAssertEqual(modelNames(page), ["basic", "photo", "other"])
        XCTAssertEqual(selections, ["basic", "photo"])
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
