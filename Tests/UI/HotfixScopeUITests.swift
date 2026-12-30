#if canImport(UIKit) && canImport(JavaScriptCore)
import XCTest
import UIKit
#if canImport(AppAgentObjCSupport)
import AppAgentObjCSupport
#endif
@testable import AppAgent

final class HotfixScopeUITests: XCTestCase {
    @MainActor
    func testEditBridgeFindsExactVisibleTextAndRestoresOnlyOwnedChanges() throws {
        let root = UIView(frame: CGRect(x: 0, y: 0, width: 320, height: 100))
        let label = UILabel(frame: root.bounds)
        label.text = "Original"
        root.addSubview(label)
        let other = UILabel(frame: root.bounds)
        other.text = "Original"
        root.addSubview(other)
        XCTAssertThrowsError(try DefaultRuntimeInspectProvider.editableView(in: root, text: "Original"))
        other.isHidden = true
        let script = """
            var label = appagent.uiFind("root", "Original");
            var restore = appagent.uiEdit(label, {
                text: "Changed",
                alpha: 0.5
            });
            var changed = appagent.uiFind("root", "Changed");
            appagent.uiSet("0", "alpha", "0.8");
            restore();
            changed ? "ok" : "missing";
            """
        XCTAssertEqual(DefaultHotfixProvider.evaluate(script, root: root), "ok")
        XCTAssertEqual(label.text, "Original")
        XCTAssertEqual(label.alpha, 0.8, accuracy: 0.001)
        XCTAssertNil(try DefaultRuntimeInspectProvider.editableView(in: root, text: "Orig"))
        let bad = DefaultHotfixProvider.evaluate("""
            appagent.uiEdit(appagent.uiFind("root", "Original"), {
                text: "Wrong",
                alpha: -1
            });
            """, root: root)
        XCTAssertTrue(bad.hasPrefix("JS error:"), bad)
        XCTAssertEqual(label.text, "Original")
        HostInspectionUIKit.markAppAgentOwned(label)
        XCTAssertNil(try DefaultRuntimeInspectProvider.editableView(in: root, text: "Original"))
        XCTAssertThrowsError(try NativeViewEdit(view: label, changes: ["text": .string("Wrong")]))
    }

    @MainActor
    func testRenderedTextAndPlaceholdersAreSearchableButNotEditableLabels() throws {
        let root = UIView(frame: CGRect(x: 0, y: 0, width: 320, height: 100))
        let field = UITextField(frame: root.bounds)
        field.placeholder = "Placeholder"
        root.addSubview(field)
        let previous = DefaultRuntimeInspectProvider.renderedText
        defer {
            DefaultRuntimeInspectProvider.renderedText = previous
        }
        DefaultRuntimeInspectProvider.renderedText = {
            $0 === root ? "Rendered" : nil
        }
        let report = DefaultRuntimeInspectProvider.findReport(text: "Rendered", roots: [(root, "root")])
        XCTAssertTrue(report.contains("[root]"), report)
        for text in ["Placeholder", "Rendered"] {
            XCTAssertNil(try DefaultRuntimeInspectProvider.editableView(in: root, text: text))
        }
    }

    @MainActor
    func testSeparateProvidersIsolateSameNamedSlotsAndEvents() async {
        let saved = DefaultHotfixProvider()
        let temporary = DefaultHotfixProvider()
        let context = HostInspectionContext(sceneIdentifier: "test")
        let first = saved.applySynchronously(name: "same", javascript: """
            appagent.onEvent("enter", function () {
                return false;
            });
            """, applyMode: "instant", summary: "saved")
        XCTAssertTrue(first.success)
        let visible = await temporary.list(context: context)
        XCTAssertTrue(visible.isEmpty)
        let probe = await temporary.remove(name: "same", context: context)
        XCTAssertFalse(probe)
        let second = await temporary.apply(name: "same", javascript: "'temp'", applyMode: "instant",
                                           summary: "temp", context: context)
        XCTAssertTrue(second.success)
        let cleared = await temporary.remove(name: "same", context: context)
        XCTAssertTrue(cleared)
        let original = await saved.list(context: context)
        XCTAssertEqual(original.first?.summary, "saved")
        XCTAssertEqual(original.first?.enabled, true)
        XCTAssertFalse(saved.deliverEvent("enter", toPatch: "same"))
        let removed = await saved.remove(name: "same", context: context)
        XCTAssertTrue(removed)
        XCTAssertTrue(saved.deliverEvent("enter", toPatch: "same"))
    }

    func testRuntimeInstallReportsItsLifetimeAndRejectsRestartBeforeReplacing() async throws {
        let provider = DefaultHotfixProvider()
        let tool = HotfixTool(provider: provider)
        let session = AISession(id: "runtime-patch")
        session.inspectionSceneIdentifier = "test-scene"
        let patch: [String: JSONValue] = [
            "op": .string("apply"), "name": .string("demo"), "javascript": .string("'ok'")
        ]
        let applied = try await tool.execute(arguments: patch, session: session)
        guard case .json(let result) = applied else {
            return XCTFail(applied.stringValue)
        }
        XCTAssertEqual(result["applyMode"], .string("instant"))
        XCTAssertEqual(result["needsRestart"], .bool(false))
        XCTAssertEqual(result["saved"], .bool(false))
        XCTAssertEqual(result["lifetime"], .string("current_process"))

        var restart = patch
        restart["applyMode"] = .string("restart")
        restart["javascript"] = .string("throw Error('should not execute')")
        let rejected = try await tool.execute(arguments: restart, session: session)
        guard case .error(let reason) = rejected else {
            return XCTFail("Unsupported timing must be explicit")
        }
        XCTAssertTrue(reason.contains("restart"))
        let syncResult = await provider.applySynchronously(
            name: "demo", javascript: "1", applyMode: "restart", summary: ""
        )
        XCTAssertFalse(syncResult.success)
        let context = HostInspectionContext(sceneIdentifier: "test-scene")
        let slots = await provider.list(context: context)
        XCTAssertEqual(slots.count, 1)
        XCTAssertEqual(slots.first?.enabled, true)
        let toggled = try await tool.execute(arguments: [
            "op": .string("set_enabled"), "name": .string("demo"), "enabled": .bool(true)
        ], session: session)
        guard case .json(let status) = toggled else {
            return XCTFail(toggled.stringValue)
        }
        XCTAssertEqual(status["saved"], .bool(false))
        XCTAssertEqual(status["lifetime"], .string("current_process"))
        let fresh = await DefaultHotfixProvider().list(context: context)
        XCTAssertTrue(fresh.isEmpty)
    }

    @MainActor
    func testUITreeIsTextAndNativeSubviewTraversalUsesObjects() {
        let root = UIView()
        root.addSubview(UILabel())
        let output = DefaultHotfixProvider.evaluate("typeof appagent.uiTree(2)", root: root)
        XCTAssertEqual(output, "string")
        let invalid = DefaultHotfixProvider.evaluate("appagent.uiTree(2).find(Boolean);", root: root)
        XCTAssertTrue(invalid.hasPrefix("JS error: TypeError:"), invalid)
        let valid = DefaultHotfixProvider.evaluate("""
            var parent = appagent.newObject("UIView");
            var child = appagent.newObject("UILabel");
            appagent.call(parent, "addSubview:", [child]);
            var views = appagent.call(parent, "subviews", []);
            views.find(function (item) {
                return appagent.call(item, "isKindOfClass:", ["UILabel"]);
            }) === child;
            """, root: root)
        XCTAssertEqual(valid, "true")
    }

    @MainActor
    func testIgnoredBridgeFailuresFailTheWholeEvaluation() {
        let root = UIView()
        let secret = UIView()
        HostInspectionUIKit.markAppAgentOwned(secret)
        let hostView = UIView()
        root.addSubview(secret)
        root.addSubview(hostView)
        let cases: [(call: String, scope: HostInspectionScope, reason: String)] = [
            ("appagent.uiSet('99', 'alpha', '0')", .host, "no view"),
            ("appagent.uiInvoke('99', 'setNeedsLayout', '[]')", .host, "no view"),
            ("appagent.uiInfo('99')", .host, "no view"),
            ("appagent.uiSet('0', 'alpha', '0')", .host, "in scope"),
            ("appagent.uiInvoke('0', 'setNeedsLayout', '[]')", .host, "in scope"),
            ("appagent.uiInvoke('1', 'description', '[]')", .host, "requires all scope"),
            ("appagent.uiInvoke('root', 'setNeedsLayout', '[]')", .host, "out-of-scope subtree"),
            ("appagent.uiInvoke('1', 'absentHotfixSelector', '[]')", .all, "not found"),
            ("appagent.uiInvoke('1', 'setTag:', '[7]')", .all, "not an object"),
            ("appagent.uiInvoke('1', 'setNeedsLayout', '[7]')", .all, "takes 0"),
            ("appagent.uiInvoke('1', 'setNeedsLayout', '{}')", .all, "JSON array"),
            ("appagent.uiInvoke('1', 'setBackgroundColor:', '[42]')", .all, "Invoke failed"),
            ("appagent.uiSet('1', 'alpha', 'invalid')", .host, "Invalid alpha"),
            ("appagent.uiInvoke('1', 'setValue:forKey:', '[1,\"absentHotfixKey\"]')", .all, "Invoke failed")
        ]
        for item in cases {
            // Cover both the bare bridge return and ignored/caught return followed by success text.
            for script in [item.call, "try { \(item.call); } catch (_) {} 'patched';"] {
                let output = DefaultHotfixProvider.evaluate(
                    script, inspection: .init(scope: item.scope), root: root
                )
                XCTAssertTrue(output.hasPrefix("JS error: bridge:"), "\(script): \(output)")
                XCTAssertTrue(output.contains(item.reason), output)
            }
        }
        XCTAssertEqual(secret.alpha, 1)
        XCTAssertEqual(hostView.alpha, 1)
        XCTAssertEqual(hostView.tag, 0)
        XCTAssertNil(hostView.backgroundColor)
    }

    @MainActor
    func testRejectsInvalidColorBeforeEnteringUIKit() throws {
        let hostView = UIView()
        XCTAssertThrowsError(try AppAgentMethodHook.invoke(target: hostView, selector: "setBackgroundColor:", arguments: [42])) { error in
            XCTAssertTrue(error.localizedDescription.contains("expects UIColor"), error.localizedDescription)
        }
        XCTAssertThrowsError(try AppAgentMethodHook.invoke(target: hostView, selector: "setValue:forKey:",
                                                          arguments: [42, "backgroundColor"])) { error in
            XCTAssertTrue(error.localizedDescription.contains("expects UIColor"), error.localizedDescription)
        }
        XCTAssertNil(hostView.backgroundColor)
        _ = try AppAgentMethodHook.invoke(target: hostView, selector: "setBackgroundColor:", arguments: [UIColor.red])
        XCTAssertEqual(hostView.backgroundColor, .red)
    }

    @MainActor
    func testBridgeFailureLatchSurvivesLaterSuccessAndResultConversionButDoesNotLeak() {
        let root = UIView()
        let failed = DefaultHotfixProvider.evaluate("""
            appagent.uiInvoke('root', 'description', '[]');
            appagent.uiSet('root', 'alpha', '0.5');
            'patched';
            """, root: root)
        XCTAssertTrue(failed.hasPrefix("JS error: bridge:"), failed)
        XCTAssertTrue(failed.contains("requires all scope"), failed)
        // Failure reporting is not a transaction/rollback; subsequent allowed writes still run.
        XCTAssertEqual(root.alpha, 0.5)
        let converted = DefaultHotfixProvider.evaluate("""
            ({ toString: function() {
                appagent.uiInvoke('root', 'description', '[]');
                return 'patched';
            } });
            """, root: root)
        XCTAssertTrue(converted.hasPrefix("JS error: bridge:"), converted)
        let success = DefaultHotfixProvider.evaluate("""
            appagent.uiSet('root', 'alpha', '1');
            appagent.uiInvoke('root', 'setNeedsLayout', '[]');
            'patched';
            """, root: root)
        XCTAssertEqual(success, "patched")
        XCTAssertEqual(root.alpha, 1)
        XCTAssertTrue(DefaultHotfixProvider.evaluate("throw new Error('broken');", root: root)
            .hasPrefix("JS error:"))
    }

    func testApplyAndReenableCannotHideLookupFailureWithPatchedResult() async {
        // An unavailable explicit scene exercises the real lookup path without creating UIWindow.
        let context = HostInspectionContext(sceneIdentifier: "missing-hotfix-scene-\(UUID())")
        let provider = DefaultHotfixProvider()
        let calls = [
            "appagent.uiSet('root', 'alpha', '0')",
            "appagent.uiInvoke('root', 'description', '[]')",
            "appagent.uiInfo('root')",
            "appagent.uiTree(2)"
        ]
        for (index, call) in calls.enumerated() {
            let name = "bridge-failure-\(index)"
            let applied = await provider.apply(
                name: name, javascript: "\(call); 'patched';", applyMode: "instant",
                summary: "retained slot", context: context
            )
            XCTAssertFalse(applied.success)
            XCTAssertTrue(applied.message.hasPrefix("JS error: bridge:"), applied.message)

            // Retain failed source for retry without advertising an active patch.
            let stored = await provider.list(context: context)
            XCTAssertEqual(stored.map(\.name), [name])
            XCTAssertEqual(stored.first?.enabled, false)
            let disabled = await provider.setEnabled(name: name, enabled: false, context: context)
            XCTAssertTrue(disabled)
            let reenabled = await provider.setEnabled(name: name, enabled: true, context: context)
            XCTAssertFalse(reenabled)
            let afterReplay = await provider.list(context: context)
            XCTAssertEqual(afterReplay.first?.enabled, false)
            let removed = await provider.remove(name: name, context: context)
            XCTAssertTrue(removed)
        }
        let success = await provider.apply(name: "pure-js", javascript: "'patched'", applyMode: "instant",
                                           summary: "", context: context)
        XCTAssertTrue(success.success)
        let replayed = await provider.setEnabled(name: "pure-js", enabled: true, context: context)
        XCTAssertTrue(replayed)
    }

    func testFailedInstallAndReplacementRemainDisabledUntilSuccess() async {
        let context = HostInspectionContext(sceneIdentifier: "hotfix-test")
        let provider = DefaultHotfixProvider()
        let failed = await provider.applySynchronously(
            name: "sample", javascript: "throw Error('failure')", applyMode: "instant", summary: ""
        )
        XCTAssertFalse(failed.success)
        let initial = await provider.list(context: context)
        XCTAssertEqual(initial.first?.enabled, false)

        for success in [true, false, true] {
            let result = await provider.apply(
                name: "sample", javascript: success ? "'ok'" : "missingFunction()",
                applyMode: "instant", summary: "", context: context
            )
            let listed = await provider.list(context: context)
            XCTAssertEqual(result.success, success)
            XCTAssertEqual(listed.map(\.enabled), [success])
        }
    }

    func testPatchSlotsCannotBeReadReplacedOrReplayedFromNarrowerScope() async {
        let provider = DefaultHotfixProvider()
        let sdk = HostInspectionContext(scope: .appagent, sceneIdentifier: "A")
        let host = HostInspectionContext(sceneIdentifier: "A")
        let all = HostInspectionContext(scope: .all, sceneIdentifier: "A")
        let applied = await provider.apply(name: "sdk", javascript: "'original'", applyMode: "instant",
                                           summary: "private", context: sdk)
        XCTAssertTrue(applied.success)
        let hidden = await provider.list(context: host)
        XCTAssertTrue(hidden.isEmpty)
        let replaced = await provider.apply(name: "sdk", javascript: "'replacement'", applyMode: "instant",
                                            summary: "host", context: host)
        XCTAssertFalse(replaced.success)
        let enabled = await provider.setEnabled(name: "sdk", enabled: true, context: host)
        let disabled = await provider.setEnabled(name: "sdk", enabled: false, context: host)
        let removed = await provider.remove(name: "sdk", context: host)
        XCTAssertFalse(enabled)
        XCTAssertFalse(disabled)
        XCTAssertFalse(removed)
        let visible = await provider.list(context: all)
        XCTAssertEqual(visible.first?.summary, "private")
        let allowed = await provider.setEnabled(name: "sdk", enabled: true, context: all)
        XCTAssertTrue(allowed)
        let wrongScene = await provider.list(context: .init(scope: .all, sceneIdentifier: "B"))
        XCTAssertTrue(wrongScene.isEmpty)
        let cleaned = await provider.remove(name: "sdk", context: sdk)
        XCTAssertTrue(cleaned)
    }
}
#endif
