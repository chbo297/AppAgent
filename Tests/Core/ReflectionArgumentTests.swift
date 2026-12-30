import XCTest
import AppAgentObjCSupport

@objc(AppAgentReflectionReadProbe)
private final class ReflectionReadProbe: NSObject {
    var reads = 0

    override func value(forKey key: String) -> Any? {
        reads += 1
        return key
    }

    @objc dynamic func accept(_ selector: Selector) -> String {
        NSStringFromSelector(selector)
    }
}

// Swift 根类可以暴露 @objc 方法，但不一定实现 NSObject 的消息转发协议。
final class SwiftReflectionProbe {
    private(set) var calls = 0

    @objc dynamic class func buildTag() -> String {
        "swift"
    }

    @objc dynamic func increment(_ value: UInt8) -> Int {
        calls += 1
        return Int(value) + 1
    }

    @objc dynamic func acceptBlock(_ callback: @escaping () -> Void) {
        calls += 1
    }

    @objc dynamic func pointer() -> UnsafeRawPointer? {
        calls += 1
        return nil
    }

    @objc dynamic func takeRange(_ range: NSRange) {
        calls += 1
    }
}

final class ReflectionArgumentTests: XCTestCase {
    func testSwiftRootClassAndInstanceUseTheirOwnMethodSignatures() throws {
        let name = NSStringFromClass(SwiftReflectionProbe.self)
        let cls: AnyClass = try XCTUnwrap(NSClassFromString(name))
        let probe = SwiftReflectionProbe()
        let tag = try AppAgentMethodHook.invoke(target: cls, selector: "buildTag", arguments: [])
        XCTAssertEqual(tag as? String, "swift")
        XCTAssertThrowsError(try AppAgentMethodHook.invoke(target: cls, selector: "increment:", arguments: [1]))
        XCTAssertThrowsError(try AppAgentMethodHook.invoke(target: probe, selector: "buildTag", arguments: []))
        XCTAssertThrowsError(try AppAgentMethodHook.invoke(target: probe, selector: "unknown", arguments: []))
        let value = try AppAgentMethodHook.invoke(target: probe, selector: "increment:", arguments: [41])
        XCTAssertEqual(value as? Int, 42)
        XCTAssertEqual(probe.calls, 1)
    }

    func testInvalidArgumentsAndUnsupportedResultsNeverEnterMethod() throws {
        let probe = SwiftReflectionProbe()
        let cases: [(String, [Any])] = [
            ("increment:", []), ("increment:", [1, 2]), ("increment:", ["1"]), ("increment:", [NSNull()]),
            ("increment:", [-1]), ("increment:", [256]), ("increment:", [1.5]), ("increment:", [Double.nan]),
            ("acceptBlock:", ["invalid"]), ("pointer", []),
            ("takeRange:", [["location": 1]]), ("takeRange:", [["location": Double.infinity, "length": 1]]),
            ("takeRange:", [["location": 1.2, "length": 2]])
        ]
        for (selector, args) in cases {
            XCTAssertThrowsError(try AppAgentMethodHook.invoke(target: probe, selector: selector, arguments: args),
                                 "\(selector) \(args)")
        }
        XCTAssertEqual(probe.calls, 0)
        _ = try AppAgentMethodHook.invoke(target: probe, selector: "takeRange:", arguments: [["location": 1, "length": 2]])
        XCTAssertEqual(probe.calls, 1)
    }

    func testPerformSelectorRejectsMismatchedInnerSignature() throws {
        let text: NSString = "safe"
        for args in [["length"], ["missing"], ["stringByAppendingString:"]] {
            XCTAssertThrowsError(try AppAgentMethodHook.invoke(target: text, selector: "performSelector:", arguments: args))
        }
        XCTAssertThrowsError(try AppAgentMethodHook.invoke(target: text, selector: "performSelector:withObject:",
                                                          arguments: ["substringFromIndex:", 1]))
        let result = try AppAgentMethodHook.invoke(target: text, selector: "performSelector:withObject:",
                                                   arguments: ["stringByAppendingString:", "!"])
        XCTAssertEqual(result as? String, "safe!")
    }

    func testRejectsUnsafeKeysBeforeReadingAnyValue() throws {
        let probe = ReflectionReadProbe()
        let batch = "dictionaryWithValuesForKeys:"
        let cases: [(String, [Any])] = [
            ("valueForKey:", ["initProbe"]),
            ("valueForKeyPath:", ["title.initProbe"]),
            (batch, [["title", "initProbe"]]),
            (batch, [["title", 12]]),
            ("performSelector:withObject:", ["valueForKey:", "initProbe"]),
            ("performSelector:withObject:", [batch, ["initProbe"]])
        ]
        for (selector, arguments) in cases {
            XCTAssertThrowsError(try AppAgentMethodHook.invoke(target: probe, selector: selector, arguments: arguments))
            XCTAssertEqual(probe.reads, 0, selector)
        }
        let direct = try AppAgentMethodHook.invoke(target: probe, selector: "performSelector:", arguments: ["self"])
        XCTAssertTrue(direct as? ReflectionReadProbe === probe)
        let values = try AppAgentMethodHook.invoke(target: probe, selector: batch, arguments: [["title", "name"]])
        XCTAssertEqual(values as? [String: String], ["title": "title", "name": "name"])
        XCTAssertEqual(probe.reads, 2)
    }

    func testHookRechecksReplacementKey() throws {
        let probe = ReflectionReadProbe()
        let hook = try AppAgentMethodHook.install(className: NSStringFromClass(ReflectionReadProbe.self),
                                                  selector: "valueForKey:", classMethod: false, mode: .before) { call in
            let rejected: Void? = try? call.setArgument("initProbe", at: 0)
            XCTAssertNil(rejected)
            let accepted: Void? = try? call.setArgument("title", at: 0)
            XCTAssertNotNil(accepted)
        }
        defer {
            hook.remove()
        }
        let value = try AppAgentMethodHook.invoke(target: probe, selector: "valueForKey:", arguments: ["name"])
        XCTAssertEqual(value as? String, "title")
        XCTAssertEqual(probe.reads, 1)
    }

    func testHookCannotSubstituteRestrictedSelector() throws {
        let probe = ReflectionReadProbe()
        let hook = try AppAgentMethodHook.install(className: NSStringFromClass(ReflectionReadProbe.self),
                                                  selector: "accept:", classMethod: false, mode: .before) { call in
            for selector in ["retainCount", "new", "valueForKey:"] {
                let accepted: Void? = try? call.setArgument(selector, at: 0)
                XCTAssertNil(accepted, selector)
            }
            let updated: Void? = try? call.setArgument("description", at: 0)
            XCTAssertNotNil(updated)
        }
        defer {
            hook.remove()
        }
        XCTAssertEqual(probe.accept(NSSelectorFromString("self")), "description")
    }
}
