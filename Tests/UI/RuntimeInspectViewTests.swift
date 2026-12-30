#if canImport(UIKit)
import XCTest
import UIKit
import ObjectiveC.runtime
@testable import AppAgent

/// 运行时视图寻址与取值解析（app_runtime_inspect 的 view_* 系列依赖它们）。
@MainActor
final class RuntimeInspectViewTests: XCTestCase {

    func testConfirmationWithDefaultActionCannotBeActivatedThroughChildLabel() {
        let alert = UIAlertController(title: nil, message: "Confirm?", preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        alert.addAction(UIAlertAction(title: "OK", style: .default))
        let label = UILabel()
        alert.view.addSubview(label)
        let rejection = DefaultRuntimeInspectProvider.activationRejection(for: label, requiresInteraction: false)
        XCTAssertTrue(rejection?.contains("leave this confirmation") == true)
        let ordinary = UIViewController()
        ordinary.view.addSubview(label)
        XCTAssertNil(DefaultRuntimeInspectProvider.activationRejection(for: label, requiresInteraction: false))
    }

    func testPropertyFailureIdentifiesTheFailingStep() {
        let data: NSDictionary = ["items": [UILabel()]]
        let unknown = DefaultRuntimeInspectProvider.readProperty(from: data, keyPath: "items.0.missingField.text")
        XCTAssertTrue(unknown.hasPrefix("Inspection denied:"), unknown)
        XCTAssertTrue(unknown.contains("UILabel.missingField"), unknown)

        let absent = DefaultRuntimeInspectProvider.readProperty(from: data, keyPath: "missingItem.text")
        XCTAssertTrue(absent.contains("missingItem") && absent.contains("no object"), absent)
        let invalid = DefaultRuntimeInspectProvider.readProperty(from: data, keyPath: "items.3")
        XCTAssertTrue(invalid.contains("index 3") && invalid.contains("count 1"), invalid)
    }

    func testRawKVCInvokesUndeclaredMethodButPropertyReaderMustNot() throws {
        let container = UIView()
        let probe = PropertyReadProbe()
        container.addSubview(probe)
        _ = try ObjCExceptionCatcher.performReturning {
            probe.value(forKey: "detachAndReturn")
        }
        XCTAssertNil(probe.superview, "Raw KVC executes an ordinary method before validating its result")
        XCTAssertEqual(probe.effects, 1)

        for context in [HostInspectionContext(), HostInspectionContext(scope: .all)] {
            container.addSubview(probe)
            let result = DefaultRuntimeInspectProvider.readProperty(
                from: probe, keyPath: "detachAndReturn", context: context
            )
            XCTAssertTrue(result.hasPrefix("Inspection denied:"), result)
            XCTAssertTrue(probe.superview === container)
            XCTAssertEqual(probe.effects, 1)
            let removal = DefaultRuntimeInspectProvider.readProperty(
                from: probe, keyPath: "removeFromSuperview", context: context
            )
            XCTAssertTrue(removal.hasPrefix("Inspection denied:"), removal)
            XCTAssertTrue(probe.superview === container)
        }
    }

    func testPropertyTraversalAndKVCPrefixCannotInvokeOrdinaryMethods() {
        let probe = PropertyReadProbe()
        let read = DefaultRuntimeInspectProvider.readProperty(from: probe, keyPath: "detachAndReturn.tag")
        XCTAssertTrue(read.hasPrefix("Inspection denied:"), read)
        let write = DefaultRuntimeInspectProvider.writeProperty(
            on: probe, keyPath: "detachAndReturn.tag", value: "9"
        )
        XCTAssertTrue(write.hasPrefix("Inspection denied:"), write)
        XCTAssertEqual(probe.tag, 0)
        XCTAssertEqual(probe.effects, 0)

        // KVC tries getTitle before title, even though title is a declared property.
        let title = DefaultRuntimeInspectProvider.readProperty(from: probe, keyPath: "title")
        XCTAssertEqual(title, "observed")
        XCTAssertEqual(probe.effects, 0)
    }

    func testDeclaredPropertiesGetterAliasesAndIvarsRemainReadable() throws {
        let label = UILabel(frame: CGRect(x: 1, y: 2, width: 30, height: 40))
        label.text = "visible value"
        label.tag = 7
        label.isHidden = true
        XCTAssertEqual(DefaultRuntimeInspectProvider.readProperty(from: label, keyPath: "text"), "visible value")
        XCTAssertEqual(DefaultRuntimeInspectProvider.readProperty(from: label, keyPath: "tag"), "7")
        XCTAssertEqual(DefaultRuntimeInspectProvider.readProperty(from: label, keyPath: "hidden"), "1")
        XCTAssertEqual(DefaultRuntimeInspectProvider.readProperty(from: label, keyPath: "isHidden"), "1")
        XCTAssertEqual(DefaultRuntimeInspectProvider.readProperty(from: label, keyPath: "userInteractionEnabled"), "0")
        let button = UIButton()
        button.isEnabled = false
        XCTAssertEqual(DefaultRuntimeInspectProvider.readProperty(from: button, keyPath: "enabled"), "0")
        XCTAssertEqual(DefaultRuntimeInspectProvider.readProperty(from: label, keyPath: "isFirstResponder"), "0")
        XCTAssertEqual(DefaultRuntimeInspectProvider.readProperty(from: label, keyPath: "frame"),
                       NSValue(cgRect: label.frame).description)
        let controller = UIViewController()
        XCTAssertEqual(DefaultRuntimeInspectProvider.readProperty(from: controller, keyPath: "isViewLoaded"), "0")
        XCTAssertFalse(controller.isViewLoaded)

        // A real Objective-C ivar with a colliding ordinary method must be read as storage.
        let cls: AnyClass = try XCTUnwrap(objc_allocateClassPair(NSObject.self, "PropertyIvarProbe_\(UUID().uuidString)", 0))
        XCTAssertTrue(class_addIvar(cls, "_value", MemoryLayout<Int64>.size, 3, "q"))
        let method: @convention(block) (NSObject) -> Int64 = { _ in
            999
        }
        let implementation = imp_implementationWithBlock(method)
        XCTAssertTrue(class_addMethod(cls, NSSelectorFromString("value"), implementation, "q@:"))
        objc_registerClassPair(cls)
        defer {
            imp_removeBlock(implementation)
        }
        let object = try XCTUnwrap(class_createInstance(cls, 0) as? NSObject)
        let ivar = try XCTUnwrap(class_getInstanceVariable(cls, "_value"))
        let address = Unmanaged.passUnretained(object).toOpaque().advanced(by: ivar_getOffset(ivar))
        address.storeBytes(of: Int64(42), as: Int64.self)
        XCTAssertEqual(DefaultRuntimeInspectProvider.readProperty(
            from: object, keyPath: "value", context: .init(scope: .all)
        ), "42")
    }

    func testSafePropertyToolCannotMutateInReadOnlySession() async throws {
        let container = UIView()
        let probe = PropertyReadProbe()
        container.addSubview(probe)
        let tool = RuntimeInspectTool(provider: RecordingRuntimeProvider(propertyTarget: probe))
        let session = AISession(id: UUID().uuidString, agentMask: AIAgentMask(
            profile: AIAgentProfile(autoPersist: false, toolMutationPolicy: .readOnly),
            toolCentral: ToolCentral()
        ))
        session.decisionResponders = DecisionResponderCentral()
        for key in ["removeFromSuperview", "detachAndReturn.tag", "getTitle"] {
            let arguments: [String: JSONValue] = ["op": .string("get_object_property"), "keyPath": .string(key)]
            XCTAssertEqual(tool.safetyLevel(for: arguments), .safe)
            let output = try await tool.execute(arguments: arguments, session: session)
            guard case .error(let reason) = output else {
                XCTFail("Expected rejected property read for \(key)")
                continue
            }
            XCTAssertTrue(reason.hasPrefix("Inspection denied:"), reason)
        }
        XCTAssertTrue(probe.superview === container)
        XCTAssertEqual(probe.effects, 0)
        let output = try await tool.execute(
            arguments: ["op": .string("get_object_property"), "keyPath": .string("title")], session: session
        )
        guard case .text(let text) = output else {
            return XCTFail("Declared properties must remain available in read-only sessions")
        }
        XCTAssertEqual(text, "observed")
    }

    func testActivationRejectsHiddenAndDisabledAncestorsWithoutHidingReaders() {
        let container = UIView()
        let button = UIButton()
        let label = UILabel()
        container.addSubview(button)
        button.addSubview(label)
        XCTAssertNil(DefaultRuntimeInspectProvider.activationRejection(for: button))
        XCTAssertNil(DefaultRuntimeInspectProvider.activationRejection(for: label, requiresInteraction: false))

        container.isHidden = true
        XCTAssertNotNil(DefaultRuntimeInspectProvider.activationRejection(for: label, requiresInteraction: false))
        XCTAssertTrue(DefaultRuntimeInspectProvider.view(atPath: "0", root: container) === button,
                      "Inspection must still be able to read hidden targets")
        container.isHidden = false
        container.alpha = 0.05
        button.alpha = 0.05
        XCTAssertNotNil(DefaultRuntimeInspectProvider.activationRejection(for: button))
        container.alpha = 1
        button.alpha = 1
        container.isUserInteractionEnabled = false
        XCTAssertNotNil(DefaultRuntimeInspectProvider.activationRejection(for: button))
        container.isUserInteractionEnabled = true
        button.isEnabled = false
        XCTAssertNotNil(DefaultRuntimeInspectProvider.activationRejection(for: label, requiresInteraction: false))
        button.isEnabled = true
        container.accessibilityTraits.insert(.notEnabled)
        XCTAssertNotNil(DefaultRuntimeInspectProvider.activationRejection(for: button))
        container.accessibilityTraits.remove(.notEnabled)
        XCTAssertNil(DefaultRuntimeInspectProvider.activationRejection(for: button))
    }

    /// root / 0 / 1/0 三种路径都能落到正确的视图，越界返回 nil。
    func testViewPathResolution() {
        let root = UIView(frame: CGRect(x: 0, y: 0, width: 300, height: 300))
        let first = UIView()
        let second = UIView()
        let nested = UILabel()
        second.addSubview(nested)
        root.addSubview(first)
        root.addSubview(second)

        XCTAssertTrue(DefaultRuntimeInspectProvider.view(atPath: "root", root: root) === root)
        XCTAssertTrue(DefaultRuntimeInspectProvider.view(atPath: "", root: root) === root)
        XCTAssertTrue(DefaultRuntimeInspectProvider.view(atPath: "0", root: root) === first)
        XCTAssertTrue(DefaultRuntimeInspectProvider.view(atPath: "1/0", root: root) === nested)
        XCTAssertNil(DefaultRuntimeInspectProvider.view(atPath: "9", root: root))
        XCTAssertNil(DefaultRuntimeInspectProvider.view(atPath: "1/0/0", root: root))
        XCTAssertNil(DefaultRuntimeInspectProvider.view(atPath: "abc", root: root))
    }

    /// 视图树打印带可寻址路径，并遵守 maxDepth。
    func testAddressableTreeIncludesPathsAndRespectsDepth() {
        let root = UIView(frame: CGRect(x: 0, y: 0, width: 100, height: 100))
        let child = UIView()
        let grandchild = UILabel()
        grandchild.text = "hi"
        child.addSubview(grandchild)
        root.addSubview(child)

        var deep = ""
        DefaultRuntimeInspectProvider.describeAddressable(
            view: root, path: "root", depth: 0, maxDepth: 5, into: &deep
        )
        XCTAssertTrue(deep.contains("[root]"))
        XCTAssertTrue(deep.contains("[0]"))
        XCTAssertTrue(deep.contains("[0/0]"))
        XCTAssertTrue(deep.contains("text=\"hi\""))

        var shallow = ""
        DefaultRuntimeInspectProvider.describeAddressable(
            view: root, path: "root", depth: 0, maxDepth: 1, into: &shallow
        )
        XCTAssertTrue(shallow.contains("[0]"))
        XCTAssertFalse(shallow.contains("[0/0]"))
        XCTAssertTrue(shallow.contains("more subviews"))
    }

    /// 按文字找视图：完全一致排在前面，按钮与其标题、列表行与其子标签各只报一次，
    /// 被滚动容器裁掉的行标为屏外。
    func testFindViewsRanksExactMatchesAndReportsVisibility() {
        let root = UIView(frame: CGRect(x: 0, y: 0, width: 320, height: 200))
        let list = UIScrollView(frame: root.bounds)
        list.contentSize = CGSize(width: 320, height: 800)
        root.addSubview(list)
        let row = UIView(frame: CGRect(x: 0, y: 0, width: 320, height: 44))
        row.isAccessibilityElement = true
        row.accessibilityLabel = "系统权限设置"
        let rowLabel = UILabel(frame: row.bounds)
        rowLabel.text = "系统权限设置"
        row.addSubview(rowLabel)
        list.addSubview(row)
        let farLabel = UILabel(frame: CGRect(x: 0, y: 600, width: 320, height: 44))
        farLabel.text = "系统权限设置说明"
        list.addSubview(farLabel)
        let button = UIButton(type: .system)
        button.frame = CGRect(x: 0, y: 60, width: 200, height: 44)
        button.setTitle("打开系统权限设置", for: .normal)
        button.layoutIfNeeded()
        list.addSubview(button)

        let report = DefaultRuntimeInspectProvider.findReport(text: " 系统权限设置 ", roots: [(root, "root")])
        let lines = report.split(separator: "\n").map(String.init)
        XCTAssertTrue(lines[0].contains("找到 3 个"), report)
        // 滚动视图可能自带指示条子视图，下标按实际位置取。
        let index = { (view: UIView) -> Int in
            list.subviews.firstIndex(of: view) ?? -1
        }
        XCTAssertTrue(lines[1].hasPrefix("[0/\(index(row))/0]") && lines[1].contains("屏内"), report)
        XCTAssertTrue(lines[2].hasPrefix("[0/\(index(button))]") && lines[2].contains("屏内"), report)
        XCTAssertTrue(lines[3].hasPrefix("[0/\(index(farLabel))]") && lines[3].contains("屏外"), report)

        let missing = DefaultRuntimeInspectProvider.findReport(text: "不存在", roots: [(root, "root")])
        XCTAssertTrue(missing.hasPrefix("没有文字含「不存在」"), missing)
    }

    func testFindViewsUsesDisplayedTitleBeyondSummaryLimit() {
        let root = UIView(frame: CGRect(x: 0, y: 0, width: 320, height: 400))
        for index in 0..<16 {
            let label = UILabel(frame: root.bounds)
            label.text = "Row-\(index)"
            root.addSubview(label)
        }
        let button = UIButton(frame: root.bounds)
        button.setTitle("StartDemo", for: .normal)
        button.setTitle("EndDemo", for: .selected)
        button.isSelected = true
        root.addSubview(button)
        button.layoutIfNeeded()
        let roots = [(root, "root")]
        let match = DefaultRuntimeInspectProvider.findReport(text: "enddemo", roots: roots)
        XCTAssertTrue(match.contains("[16]") && match.contains("EndDemo"), match)
        let stale = DefaultRuntimeInspectProvider.findReport(text: "StartDemo", roots: roots)
        XCTAssertTrue(stale.hasPrefix("没有"), stale)
    }

    func testCurrentViewReadbackAndReview() {
        let root = UIView(frame: CGRect(x: 0, y: 0, width: 300, height: 300))
        let label = UILabel(frame: CGRect(x: 20, y: 20, width: 100, height: 40))
        label.text = "Before"
        root.addSubview(label)

        func write(_ property: ViewPropertyReadback, _ value: String, path: String = "0") -> Tool.Output {
            DefaultRuntimeInspectProvider.writeAndVerify(path: path, property: property, value: value,
                                                        context: .init(), root: root)
        }

        guard case .json(.object(let text)) = write(.text, "After") else {
            return XCTFail("Expected a text receipt")
        }
        XCTAssertEqual(label.text, "After")
        XCTAssertEqual(text["previous"], .string("Before"))
        XCTAssertEqual(text["readback"], .string("After"))
        XCTAssertEqual(text["needsReview"], .bool(false))
        guard case .error = write(.hidden, "typo") else {
            return XCTFail("Invalid input must not change the view")
        }
        XCTAssertFalse(label.isHidden)
        guard case .json(.object(let hidden)) = write(.hidden, "YES") else {
            return XCTFail("Expected a visibility receipt")
        }
        XCTAssertTrue(label.isHidden)
        XCTAssertEqual(hidden["previous"], .string("false"))
        XCTAssertEqual(hidden["readback"], .string("true"))
        XCTAssertEqual(hidden["needsReview"], .bool(false))
        guard case .json(.object(let invisible)) = write(.text, "Off screen") else {
            return XCTFail("Expected a receipt")
        }
        XCTAssertEqual(invisible["needsReview"], .bool(true))
        guard case .error = write(.text, "Moved", path: "1") else {
            return XCTFail("Never confirm a lost target")
        }
        XCTAssertEqual(label.text, "Off screen")
        let button = UIButton(frame: label.frame)
        button.setTitle("Selected", for: .selected)
        button.isSelected = true
        root.addSubview(button)
        guard case .json(.object(let inactiveTitle)) = write(.text, "Normal", path: "1") else {
            return XCTFail("Expected a state-specific receipt")
        }
        XCTAssertEqual(inactiveTitle["needsReview"], .bool(true))
    }

    func testValueParsers() {
        XCTAssertEqual(DefaultRuntimeInspectProvider.parseRect("10, 20,30,40"), CGRect(x: 10, y: 20, width: 30, height: 40))
        XCTAssertNil(DefaultRuntimeInspectProvider.parseRect("10,20,30"))
        XCTAssertEqual(DefaultRuntimeInspectProvider.parsePoint("5,6"), CGPoint(x: 5, y: 6))
        XCTAssertNil(DefaultRuntimeInspectProvider.parsePoint("5"))
        XCTAssertEqual(DefaultRuntimeInspectProvider.parseBool("YES"), true)
        XCTAssertEqual(DefaultRuntimeInspectProvider.parseBool("1"), true)
        XCTAssertEqual(DefaultRuntimeInspectProvider.parseBool("no"), false)

        let red = DefaultRuntimeInspectProvider.parseColor("#FF0000")
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        red?.getRed(&r, green: &g, blue: &b, alpha: &a)
        XCTAssertEqual(r, 1, accuracy: 0.01)
        XCTAssertEqual(g, 0, accuracy: 0.01)
        XCTAssertEqual(a, 1, accuracy: 0.01)

        let half = DefaultRuntimeInspectProvider.parseColor("00FF0080")
        half?.getRed(&r, green: &g, blue: &b, alpha: &a)
        XCTAssertEqual(g, 1, accuracy: 0.01)
        XCTAssertEqual(a, 0.5, accuracy: 0.01)

        XCTAssertNotNil(DefaultRuntimeInspectProvider.parseColor("clear"))
        XCTAssertNil(DefaultRuntimeInspectProvider.parseColor("not-a-color"))
    }

    /// 工具层参数校验：缺 path/key/value 时明确报错，不静默成功。
    func testToolValidatesViewOpArguments() async throws {
        let tool = RuntimeInspectTool(provider: RecordingRuntimeProvider())
        let session = AISession(id: "s", title: "t")

        let missingPath = try await RuntimeInspectTool.ui(provider: RecordingRuntimeProvider())
            .execute(arguments: ["op": .string("view_info")], session: session)
        guard case .error = missingPath else { return XCTFail("expected error for missing path") }

        let missingKey = try await tool.execute(
            arguments: ["op": .string("set_view_property"), "path": .string("0")], session: session
        )
        guard case .error = missingKey else { return XCTFail("expected error for missing key") }

        let ok = try await tool.execute(
            arguments: [
                "op": .string("set_view_property"), "path": .string("0"),
                "key": .string("alpha"), "value": .string("0.5")
            ],
            session: session
        )
        guard case .text(let out) = ok else { return XCTFail("expected text output") }
        XCTAssertEqual(out, "OK. set 0.alpha=0.5")
    }

    /// 写类操作只认 `OK.` 前缀为成功。provider 的失败文案形态很多
    /// （`Invalid rect '…'`、`UIView has no text/title to set.`…），靠「失败前缀清单」
    /// 认失败漏一个就会把「没生效的修改」当成功交给模型。
    func testMutationsWithoutOKPrefixSurfaceAsErrors() async throws {
        let tool = RuntimeInspectTool(provider: FailingRuntimeProvider())
        let session = AISession(id: "s", title: "t")

        let badValue = try await tool.execute(arguments: [
            "op": .string("set_view_property"), "path": .string("0"),
            "key": .string("frame"), "value": .string("garbage")
        ], session: session)
        guard case .error(let viewSetMessage) = badValue else {
            return XCTFail("expected set_view_property failure to be an error")
        }
        XCTAssertTrue(viewSetMessage.contains("Invalid rect"))

        let badKVCWrite = try await tool.execute(arguments: [
            "op": .string("set_object_property"), "keyPath": .string("nope"), "value": .string("1")
        ], session: session)
        guard case .error = badKVCWrite else {
            return XCTFail("expected set_object_property failure to be an error")
        }
    }

    /// 读也一样：`get_object_property` 以前绕过判定直接 `.text(...)`，
    /// 于是 "Failed to read …" 会被模型当成读到的值。
    func testPropertyValueFailureSurfacesAsError() async throws {
        let tool = RuntimeInspectTool(provider: FailingRuntimeProvider())
        let session = AISession(id: "s", title: "t")

        let failed = try await tool.execute(arguments: [
            "op": .string("get_object_property"), "keyPath": .string("nope")
        ], session: session)
        guard case .error(let message) = failed else {
            return XCTFail("expected get_object_property failure to be an error")
        }
        XCTAssertTrue(message.hasPrefix("Failed to read"))
    }

    /// 反射只能传/收对象：`setTag:` 收 NSInteger、`isHidden` 返回 BOOL，
    /// 按对象指针调过去会写坏值或直接崩，所以调用前按类型编码拒掉。
    func testSelectorRejectionBlocksPrimitiveArgumentsAndReturns() {
        let view = UIView()
        XCTAssertNil(DefaultRuntimeInspectProvider.selectorRejection(
            #selector(UIView.setNeedsLayout), on: view, argCount: 0
        ))
        let primitiveArg = DefaultRuntimeInspectProvider.selectorRejection(
            NSSelectorFromString("setTag:"), on: view, argCount: 1
        )
        XCTAssertTrue(primitiveArg?.contains("not an object") == true, "got \(primitiveArg ?? "nil")")
        // 拒绝文案必须以 "(selector " 起头，工具层按这个前缀判失败。
        XCTAssertTrue(primitiveArg?.hasPrefix("(selector ") == true)
        let primitiveReturn = DefaultRuntimeInspectProvider.selectorRejection(
            NSSelectorFromString("isHidden"), on: view, argCount: 0
        )
        XCTAssertTrue(primitiveReturn?.contains("not an object") == true, "got \(primitiveReturn ?? "nil")")
        let wrongArity = DefaultRuntimeInspectProvider.selectorRejection(
            #selector(UIView.setNeedsLayout), on: view, argCount: 1
        )
        XCTAssertTrue(wrongArity?.contains("argument") == true, "got \(wrongArity ?? "nil")")
    }

    func testInvocationChecksKVCKeysBeforeDispatch() throws {
        let target = UILabel()
        target.text = "Example"
        let context = HostInspectionContext(scope: .all)
        for (selector, key) in [("valueForKey:", "retainCount"), ("valueForKeyPath:", "self.retainCount")] {
            let result = try DefaultRuntimeInspectProvider.performSelector(
                NSSelectorFromString(selector), on: target, args: [key], context: context
            )
            XCTAssertTrue((result as? String)?.hasPrefix("(selector key retainCount") == true)
        }
        let result = try DefaultRuntimeInspectProvider.performSelector(
            NSSelectorFromString("valueForKey:"), on: target, args: ["text"], context: context
        )
        XCTAssertEqual(result as? String, "Example")
    }

    func testSelectorInvocationRejectsMemoryMethodsAndReleasesNewObjects() throws {
        let view = UIView()
        let all = HostInspectionContext(scope: .all)
        for name in ["autorelease", "retain", "release", "dealloc", "init", "initWithFrame:"] {
            let rejection = DefaultRuntimeInspectProvider.selectorRejection(
                NSSelectorFromString(name), on: view, argCount: name.hasSuffix(":") ? 1 : 0, context: all
            )
            XCTAssertTrue(rejection?.hasPrefix("(selector ") == true, "\(name): \(rejection ?? "nil")")
        }

        let probe = OwnershipReturnProbe()
        try autoreleasepool {
            let token = try DefaultRuntimeInspectProvider.performSelector(
                NSSelectorFromString("newToken"), on: probe, args: [], context: all
            )
            XCTAssertTrue(token is NSObject, "got \(String(describing: token))")
        }
        XCTAssertNil(probe.lastToken, "newToken result leaked")
    }
}

private final class OwnershipReturnProbe: UIView {
    weak var lastToken: NSObject?

    @objc func newToken() -> NSObject {
        let token = NSObject()
        lastToken = token
        return token
    }
}

private final class PropertyReadProbe: UIView {
    var effects = 0
    @objc var title: String = "observed"

    @objc func detachAndReturn() -> UIView {
        effects += 1
        removeFromSuperview()
        return self
    }

    @objc func getTitle() -> String {
        effects += 1
        return "unexpected"
    }
}

/// 只记录调用的桩 provider，用于验证工具的分发与参数校验。
private struct RecordingRuntimeProvider: RuntimeInspectProvider {
    var propertyTarget: UIView?

    func uiHierarchy(context: HostInspectionContext) async -> String { "hierarchy" }
    func classList(matching filter: String?, context: HostInspectionContext) async -> [String] { ["A"] }
    func methodList(ofClass className: String, context: HostInspectionContext) async -> [String] { ["- m"] }
    func propertyList(ofClass className: String, context: HostInspectionContext) async -> [String] { ["@property p"] }
    func propertyValue(keyPath: String, ofClass className: String?, context: HostInspectionContext) async -> String? {
        guard let propertyTarget else {
            return "value"
        }
        return await DefaultRuntimeInspectProvider.readProperty(from: propertyTarget, keyPath: keyPath, context: context)
    }
    func invoke(className: String, selector: String, argumentsJSON: String, context: HostInspectionContext) async -> String { "invoked" }
    func viewTree(maxDepth: Int, context: HostInspectionContext) async -> String { "tree depth=\(maxDepth)" }
    func viewInfo(path: String, context: HostInspectionContext) async -> String { "info \(path)" }
    func setViewValue(path: String, key: String, value: String, context: HostInspectionContext) async -> String { "OK. set \(path).\(key)=\(value)" }
    func invokeOnView(path: String, selector: String, argumentsJSON: String, context: HostInspectionContext) async -> String { "view invoked" }
}

/// 全部以 provider 真实的失败文案回答，用于验证工具层的成功/失败判定。
private struct FailingRuntimeProvider: RuntimeInspectProvider {
    func uiHierarchy(context: HostInspectionContext) async -> String { "(no windows)" }
    func classList(matching filter: String?, context: HostInspectionContext) async -> [String] { [] }
    func methodList(ofClass className: String, context: HostInspectionContext) async -> [String] { ["(class not found: X)"] }
    func propertyList(ofClass className: String, context: HostInspectionContext) async -> [String] { ["(class not found: X)"] }
    func propertyValue(keyPath: String, ofClass className: String?, context: HostInspectionContext) async -> String? {
        "Failed to read \(keyPath): valueForUndefinedKey:"
    }
    func setPropertyValue(keyPath: String, value: String, ofClass className: String?, context: HostInspectionContext) async -> String {
        "Failed to set \(keyPath): setValue:forUndefinedKey:"
    }
    func invoke(className: String, selector: String, argumentsJSON: String, context: HostInspectionContext) async -> String {
        "Invoke failed: boom"
    }
    func viewTree(maxDepth: Int, context: HostInspectionContext) async -> String { "(no key window)" }
    func viewInfo(path: String, context: HostInspectionContext) async -> String { "(no view at path '\(path)')" }
    func setViewValue(path: String, key: String, value: String, context: HostInspectionContext) async -> String {
        "Invalid rect '\(value)'. Use \"x,y,width,height\"."
    }
    func invokeOnView(path: String, selector: String, argumentsJSON: String, context: HostInspectionContext) async -> String {
        "(selector \(selector) not found on UIView)"
    }
}
#endif
