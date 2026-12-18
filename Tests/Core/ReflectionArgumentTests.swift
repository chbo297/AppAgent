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

final class ReflectionArgumentTests: XCTestCase {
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
