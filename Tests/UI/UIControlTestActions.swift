#if canImport(UIKit)
import UIKit
import XCTest

/// 无 UIApplication 的 XCTest 无法通过 sendActions 派发事件，按控件实际注册的签名调用。
@MainActor
func invokeRegisteredAction(_ control: UIControl, for event: UIControl.Event = .touchUpInside,
                            to explicitTarget: NSObject? = nil) throws {
    let target = try XCTUnwrap(explicitTarget ?? control.allTargets.first as? NSObject)
    let action = try XCTUnwrap(control.actions(forTarget: target, forControlEvent: event)?.first)
    let selector = NSSelectorFromString(action)
    let method = try XCTUnwrap(class_getInstanceMethod(type(of: target), selector))

    // 除去 self 和 _cmd。双参数回调必须显式传入 nil，模拟没有触摸事件的操作。
    switch method_getNumberOfArguments(method) - 2 {
    case 0:
        _ = target.perform(selector)
    case 1:
        _ = target.perform(selector, with: control)
    case 2:
        _ = target.perform(selector, with: control, with: nil)
    default:
        XCTFail("不支持的控件回调签名 \(action)")
    }
}
#endif
