#if canImport(UIKit) && canImport(JavaScriptCore)
import XCTest
import UIKit
@testable import AppAgent
#if canImport(AppAgentObjCSupport)
import AppAgentObjCSupport
#endif

@objc(AppAgentHookProbe)
class AppAgentHookProbe: NSObject {

    @objc dynamic func canShow() -> Bool {
        true
    }

    @objc dynamic func add(_ a: Int, to b: Int) -> Int {
        a + b
    }

    @objc dynamic func greeting(_ name: String) -> String {
        "hello \(name)"
    }

    @objc dynamic func offset(_ rect: CGRect) -> CGRect {
        rect.offsetBy(dx: 1, dy: 2)
    }

    @objc dynamic class func buildTag() -> String {
        "1"
    }
}

/// new / copy 家族的方法返回 +1 对象；反射调用方没接管就会泄漏，`lastToken` 用来观察。
@objc(AppAgentOwnershipProbe)
class AppAgentOwnershipProbe: NSObject {

    weak var lastToken: NSObject?

    @objc dynamic func newToken() -> NSObject {
        let token = NSObject()
        lastToken = token
        return token
    }

    @objc dynamic func copyToken() -> NSObject {
        let token = NSObject()
        lastToken = token
        return token
    }
}

@objc(AppAgentHookSlotProbe)
class AppAgentHookSlotProbe: NSObject {

    @objc dynamic func enabled() -> Bool {
        true
    }
}

/// 方法拦截是进程级的：每个用例结束前必须恢复，否则会串到别的用例。
final class HotfixMethodHookTests: XCTestCase {

    @MainActor
    func testInsteadReturnsBoolAndRemoveRestores() {
        let probe = AppAgentHookProbe()
        let hooks = HotfixHookSet()
        let output = DefaultHotfixProvider.evaluate("""
            appagent.hook('AppAgentHookProbe', 'canShow', 'instead', function (inv) {
                return false;
            });
            'patched';
            """, hooks: hooks)
        XCTAssertEqual(output, "patched")
        XCTAssertFalse(probe.canShow())
        hooks.removeAll()
        XCTAssertTrue(probe.canShow())
    }

    @MainActor
    func testModesReadAndWriteArgumentsAndReturnValues() {
        let probe = AppAgentHookProbe()
        let hooks = HotfixHookSet()
        let output = DefaultHotfixProvider.evaluate("""
            appagent.hook('AppAgentHookProbe', 'add:to:', 'before', function (inv) {
                inv.setArg(0, inv.args[0] * 10);
            });
            appagent.hook('AppAgentHookProbe', 'greeting:', 'instead', function (inv) {
                return inv.invokeOriginal() + '!';
            });
            appagent.hook('AppAgentHookProbe', 'offset:', 'after', function (inv) {
                var rect = inv.getReturnValue();
                rect.width = rect.width * 2;
                inv.setReturnValue(rect);
            });
            'patched';
            """, hooks: hooks)
        XCTAssertEqual(output, "patched")
        XCTAssertEqual(probe.add(1, to: 2), 12)
        XCTAssertEqual(probe.greeting("map"), "hello map!")
        XCTAssertEqual(probe.offset(CGRect(x: 0, y: 0, width: 3, height: 4)), CGRect(x: 1, y: 2, width: 6, height: 4))
        hooks.removeAll()
        XCTAssertEqual(probe.add(1, to: 2), 3)
        XCTAssertEqual(probe.greeting("map"), "hello map")
        XCTAssertEqual(probe.offset(.zero), CGRect(x: 1, y: 2, width: 0, height: 0))
    }

    @MainActor
    func testCallClassOnSwiftRootClass() {
        let name = NSStringFromClass(SwiftReflectionProbe.self)
        let output = DefaultHotfixProvider.evaluate("""
            appagent.callClass('\(name)', 'buildTag', []);
            """, hooks: HotfixHookSet())
        XCTAssertEqual(output, "swift")
    }

    @MainActor
    func testHookClassAndReflectionCalls() {
        let hooks = HotfixHookSet()
        let output = DefaultHotfixProvider.evaluate("""
            appagent.hookClass('AppAgentHookProbe', 'buildTag', 'instead', function (inv) {
                return 'patched-' + inv.invokeOriginal();
            });
            var probe = appagent.newObject('AppAgentHookProbe');
            [appagent.call(probe, 'add:to:', [2, 3]), appagent.callClass('AppAgentHookProbe', 'buildTag', [])].join(',');
            """, hooks: hooks)
        XCTAssertEqual(output, "5,patched-1")
        XCTAssertEqual(AppAgentHookProbe.buildTag(), "patched-1")
        hooks.removeAll()
        XCTAssertEqual(AppAgentHookProbe.buildTag(), "1")
    }

    /// new / copy / mutableCopy 家族照常可调，返回的 +1 由反射调用接管，调用结束后对象能释放。
    @MainActor
    func testOwnershipFamilyCallsWorkWithoutLeaking() throws {
        let output = DefaultHotfixProvider.evaluate("""
            var style = appagent.callClass('NSMutableParagraphStyle', 'new', []);
            appagent.call(style, 'setLineSpacing:', [3]);
            var frozen = appagent.call(style, 'copy', []);
            var copied = appagent.call(frozen, 'mutableCopy', []);
            appagent.call(copied, 'setLineSpacing:', [5]);
            var same = appagent.call(style, 'performSelector:', ['self']);
            [appagent.call(style, 'lineSpacing', []), appagent.call(copied, 'lineSpacing', []), appagent.call(same, 'lineSpacing', [])].join(',');
            """, hooks: HotfixHookSet())
        XCTAssertEqual(output, "3,5,3")

        let probe = AppAgentOwnershipProbe()
        for selector in ["newToken", "copyToken"] {
            try autoreleasepool {
                let token = try AppAgentMethodHook.invoke(target: probe, selector: selector, arguments: [])
                XCTAssertTrue(token is NSObject, selector)
            }
            XCTAssertNil(probe.lastToken, "\(selector) result leaked")
        }
    }

    @MainActor
    func testRejectedCallsFailTheEvaluationAndRollBackEarlierHooks() {
        let probe = AppAgentHookProbe()
        let earlierHook = """
            appagent.hook('AppAgentHookProbe', 'canShow', 'instead', function () {
                return false;
            });
            """
        let swiftClass = NSStringFromClass(SwiftReflectionProbe.self)
        let cases: [(call: String, reason: String)] = [
            ("appagent.callClass('\(swiftClass)', 'increment:', [1]);", "does not respond"),
            ("appagent.callClass('\(swiftClass)', 'buildTag', [1]);", "takes 0 arguments"),
            ("appagent.callClass('\(swiftClass)', 'buildTag', {});", "array"),
            ("appagent.call(appagent.newObject('AppAgentHookProbe'), 'canShow', 'oops');", "array"),
            ("appagent.hookClass('\(swiftClass)', 'buildTag', 'after', function () {});", "cannot forward"),
            ("appagent.hook('AppAgentHookProbe', 'initWithName:', 'after', function () {});", "init family"),
            ("appagent.hook('AppAgentHookProbe', 'add:to:', 'around', function () {});", "unknown hook mode"),
            ("appagent.hook('AppAgentMissingHookClass', 'add:to:', 'before', function () {});", "not found"),
            ("appagent.hook('NSObject', 'canShow', 'after', function () {});", "has no instance method"),
            ("appagent.hook('AppAgentHookProbe', 'canShow', 'after', function () {});", "already hooked"),
            ("appagent.call(appagent.newObject('AppAgentHookProbe'), 'add:to:', [1]);", "takes 2 arguments"),
            ("appagent.call(appagent.newObject('AppAgentHookProbe'), 'add:to:', ['a', 2]);", "argument 0"),
            ("appagent.call(appagent.newObject('AppAgentHookProbe'), 'autorelease', []);", "manages object memory"),
            ("appagent.call(appagent.newObject('AppAgentHookProbe'), 'release', []);", "manages object memory"),
            ("appagent.call(appagent.newObject('AppAgentHookProbe'), 'init', []);", "init family"),
            ("appagent.callClass('AppAgentHookProbe', 'alloc', []);", "alloc family"),
            ("appagent.call(appagent.newObject('AppAgentHookProbe'), 'performSelector:', ['dealloc']);",
             "cannot be passed as a selector argument"),
            ("appagent.call(appagent.newObject('AppAgentHookProbe'), 'performSelector:withObject:afterDelay:', ['autorelease', null, 0]);",
             "cannot be passed as a selector argument"),
            ("appagent.call(appagent.newObject('AppAgentHookProbe'), 'valueForKey:', ['autorelease']);", "key autorelease"),
            ("appagent.call(appagent.newObject('AppAgentHookProbe'), 'valueForKeyPath:', ['self.retain']);", "key retain")
        ]
        for item in cases {
            let hooks = HotfixHookSet()
            let output = DefaultHotfixProvider.evaluate(earlierHook + item.call + " 'patched';", hooks: hooks)
            XCTAssertTrue(output.hasPrefix("JS error: bridge:"), "\(item.call): \(output)")
            XCTAssertTrue(output.contains(item.reason), output)
            XCTAssertEqual(hooks.count, 0)
            XCTAssertTrue(probe.canShow(), item.call)
        }
    }

    @MainActor
    func testEventFailureIsScopedAndOnlyFalseRetries() {
        let provider = DefaultHotfixProvider()
        let script = """
            appagent.onEvent("enter", function () {
                var view = appagent.newObject("UILabel");
                appagent.call(view, "setTextColor:", [
                    {
                        class: "UIColor", selector: "whiteColor", args: []
                    }
                ]);
            });
            appagent.onEvent("throw", function () {
                throw new Error("invalid view");
            });
            appagent.onEvent("wait", function () {
                return false;
            });
            appagent.onEvent("ok", function () {
                var view = appagent.newObject("UILabel");
                var color = appagent.callClass("UIColor", "whiteColor", []);
                appagent.call(view, "setTextColor:", [color]);
                appagent.call(view, "setText:", ["text"]);
                appagent.call(view, "setText:", [null]);
            });
            """
        let applied = provider.applySynchronously(name: "events", javascript: script, applyMode: "instant", summary: "")
        XCTAssertTrue(applied.success, applied.message)
        XCTAssertEqual(applied.registeredEvents, ["enter", "ok", "throw", "wait"])
        let unused = provider.applySynchronously(name: "unused", javascript: """
            (function () {
                return {
                    enter: function () {
                        return true;
                    }
                };
            })();
            """, applyMode: "instant", summary: "")
        XCTAssertEqual(unused.registeredEvents, [])
        var errors: [String] = []

        func send(_ event: String) -> Bool {
            provider.deliverEvent(event, toPatch: "events") { message in
                errors.append(message)
            }
        }

        XCTAssertTrue(send("enter"))
        XCTAssertTrue(errors.first?.contains("setTextColor: expects UIColor") == true)
        XCTAssertTrue(send("throw"))
        XCTAssertTrue(errors.last?.contains("invalid view") == true)
        XCTAssertTrue(send("ok"))
        XCTAssertTrue(send("missing"))
        XCTAssertFalse(send("wait"))
        XCTAssertEqual(errors.count, 2)
    }

    func testSynchronousSlotIsManagedLikeAnyOtherSlot() async {
        let provider = DefaultHotfixProvider()
        let probe = AppAgentHookSlotProbe()
        let script = """
            appagent.hook('AppAgentHookSlotProbe', 'enabled', 'instead', function () {
                return false;
            });
            'patched';
            """
        let applied = await provider.applySynchronously(name: "sync", javascript: script, applyMode: "instant", summary: "")
        XCTAssertTrue(applied.success, applied.message)
        XCTAssertFalse(probe.enabled())

        // 同步入口的槽位不绑 scene，之后任何 scene 的调用都能管它。
        let context = HostInspectionContext(sceneIdentifier: "hook-scene-\(UUID())")
        let listed = await provider.list(context: context)
        XCTAssertEqual(listed.map(\.name), ["sync"])
        let disabled = await provider.setEnabled(name: "sync", enabled: false, context: context)
        XCTAssertTrue(disabled)
        XCTAssertTrue(probe.enabled())
        let reenabled = await provider.setEnabled(name: "sync", enabled: true, context: context)
        XCTAssertTrue(reenabled)
        XCTAssertFalse(probe.enabled())
        // 重新 apply 同名槽位先恢复旧拦截，不会撞上「已被拦截」。
        let replaced = await provider.apply(name: "sync", javascript: script, applyMode: "instant",
                                            summary: "", context: context)
        XCTAssertTrue(replaced.success, replaced.message)
        XCTAssertFalse(probe.enabled())
        let removed = await provider.remove(name: "sync", context: context)
        XCTAssertTrue(removed)
        XCTAssertTrue(probe.enabled())
    }
}
#endif
