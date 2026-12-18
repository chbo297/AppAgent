//
//  RuntimeInspectProvider.swift
//  AppAgent — 宿主能力层
//
//  宿主 app 实现，向 app agent 暴露「运行时内省」能力：
//  UI 层级、类列表、方法/属性列表、属性取值、方法调用。
//  这些能力默认关闭，需宿主显式打开（HostToolset 的 runtimeToolsEnabled）。
//

import Foundation

public protocol RuntimeInspectProvider: Sendable {
    /// Providers must enforce this immutable context before collecting data or resolving targets.
    /// There is deliberately no legacy, context-free adapter.
    func uiHierarchy(context: HostInspectionContext) async -> String
    /// 列出运行时类名，可用前缀/子串过滤（如 "BM"）。
    func classList(matching filter: String?, context: HostInspectionContext) async -> [String]
    /// 列出某类的实例方法与类方法签名。
    func methodList(ofClass className: String, context: HostInspectionContext) async -> [String]
    /// 列出某类的属性（含 ivar）。
    func propertyList(ofClass className: String, context: HostInspectionContext) async -> [String]
    /// 读取当前栈顶页面（或指定对象）某 keyPath 的属性内容的字符串描述。
    func propertyValue(keyPath: String, ofClass className: String?, context: HostInspectionContext) async -> String?
    /// KVC 写：向当前栈顶页面（或指定对象）的 keyPath 设置新值，返回结果描述。
    func setPropertyValue(keyPath: String, value: String, ofClass className: String?, context: HostInspectionContext) async -> String
    /// 反射调用：className 上的 selector，参数以 JSON 数组字符串传入，返回结果描述。
    func invoke(className: String, selector: String, argumentsJSON: String, context: HostInspectionContext) async -> String

    // MARK: 按路径寻址单个视图（"0/2/1" 以 keyWindow 为根；"W1:0/2/1" 指定第 1 个 window）

    /// 带可寻址路径的视图树，便于后续按路径读改单个视图。
    func viewTree(maxDepth: Int, context: HostInspectionContext) async -> String
    /// 从某个路径开始展开视图树（path 为空或 "root" 时等同 `viewTree(maxDepth:)`）。
    /// 「先看摘要、再钻取细节」的第二步：摘要里 `⊞` 折叠节点给出的 path 直接喂给它。
    func viewSubtree(path: String, maxDepth: Int, context: HostInspectionContext) async -> String
    /// 分层摘要：以 VC 树为骨架，视图只列语义锚点（有文本 / 可交互 / 宿主自定义的视图），
    /// UIKit 包装层穿透、大子树折叠成统计并附上可二次调用的 path。
    /// 让首次调用用较少 token 拿到结构摘要，细节按需再问。
    func uiHierarchySummary(context: HostInspectionContext) async -> String
    /// 按文字找视图：返回文字、占位符或无障碍标签含 `text` 的视图路径、所在页面和是否在屏内。
    /// 摘要会折叠长列表，知道要找的文字时用它直接拿到路径，不必逐层展开。
    func findViews(text: String, context: HostInspectionContext) async -> String
    /// 某路径视图的详细信息（类名、frame、层级关系、常用属性）。
    func viewInfo(path: String, context: HostInspectionContext) async -> String
    /// 改某路径视图：frame/bounds/center/alpha/hidden/backgroundColor/text/cornerRadius 走类型化解析，
    /// 其它 key 走 KVC。返回结果描述。
    func setViewValue(path: String, key: String, value: String, context: HostInspectionContext) async -> String
    /// 对某路径视图反射调用选择器（removeFromSuperview / setNeedsLayout 等结构性修改）。
    func invokeOnView(path: String, selector: String, argumentsJSON: String, context: HostInspectionContext) async -> String

    // MARK: 模拟用户操作（语义级，不注入触摸事件）

    // 在主线程同步提交操作。若宿主回调可能换绑会话，实际改动前重查 RuntimeInspectTool.allowsUIAction。
    /// 激活某个视图：按控件类型调用它本该响应用户点击的入口。
    /// `event` 可指定 UIControl 事件名（touchUpInside / touchDown / valueChanged …），
    /// 省略时按控件类型取默认事件。返回里会说明实际走了哪条路径、页面有没有因此变化。
    @MainActor func activateView(path: String, event: String?, context: HostInspectionContext) -> String
    /// 容器级页面导航：`tab:<索引或标题>` / `pop` / `popToRoot` / `dismiss`。
    /// 走容器 VC 的公开入口并触发其 delegate 回调，宿主自己的监听逻辑照常执行。
    @MainActor func navigatePage(target: String, context: HostInspectionContext) -> String
    /// 滚动：`path` 指向（或其祖先是）UIScrollView 时改 contentOffset，否则走无障碍滚动。
    /// `direction` 取 up / down / left / right，`amount` 为屏数（默认 1）。
    @MainActor func scrollPage(path: String?, direction: String, amount: Double?, context: HostInspectionContext) -> String

    /// 纯静态判定一次反射调用会不会被拒（选择器签名 + 受限作用域白名单），**不执行、无副作用**。
    /// 返回非 nil 即拒绝理由。给授权前置校验用，避免让用户为注定失败的调用点「允许」。
    func invocationRejection(path: String?, className: String?, selector: String,
                             argumentCount: Int, context: HostInspectionContext) async -> String?
}

/// Supports structured verification of a single temporary change. Other providers
/// keep their text receipts and always return control to the model.
public protocol ViewPropertyReceiptProvider: RuntimeInspectProvider {
    func writeViewProperty(path: String, key: String, value: String, context: HostInspectionContext) async -> Tool.Output
}

public extension RuntimeInspectProvider {
    /// 默认不支持 KVC 写，需具体 provider 覆盖实现。
    func setPropertyValue(keyPath: String, value: String, ofClass className: String?, context: HostInspectionContext) async -> String {
        "Inspection denied: setPropertyValue is not supported by this runtime provider."
    }

    func viewTree(maxDepth: Int, context: HostInspectionContext) async -> String {
        await uiHierarchy(context: context)
    }

    /// 未实现分层摘要的 provider 回落到全量层级 —— 语义不丢，只是省不到 token。
    func uiHierarchySummary(context: HostInspectionContext) async -> String {
        await uiHierarchy(context: context)
    }

    func viewSubtree(path: String, maxDepth: Int, context: HostInspectionContext) async -> String {
        guard path.isEmpty || path == "root" else {
            return "Inspection denied: viewSubtree is not supported by this runtime provider."
        }
        return await viewTree(maxDepth: maxDepth, context: context)
    }

    func findViews(text: String, context: HostInspectionContext) async -> String {
        "Inspection denied: findViews is not supported by this runtime provider."
    }

    func viewInfo(path: String, context: HostInspectionContext) async -> String {
        "Inspection denied: viewInfo is not supported by this runtime provider."
    }

    func setViewValue(path: String, key: String, value: String, context: HostInspectionContext) async -> String {
        "Inspection denied: setViewValue is not supported by this runtime provider."
    }

    func invokeOnView(path: String, selector: String, argumentsJSON: String, context: HostInspectionContext) async -> String {
        "Inspection denied: invokeOnView is not supported by this runtime provider."
    }

    @MainActor func activateView(path: String, event: String?, context: HostInspectionContext) -> String {
        "Inspection denied: activateView is not supported by this runtime provider."
    }

    @MainActor func navigatePage(target: String, context: HostInspectionContext) -> String {
        "Inspection denied: navigatePage is not supported by this runtime provider."
    }

    @MainActor func scrollPage(path: String?, direction: String, amount: Double?, context: HostInspectionContext) -> String {
        "Inspection denied: scrollPage is not supported by this runtime provider."
    }

    /// 判不出来就不拦 —— 前置校验只负责挡住「确定失败」的，不负责猜。
    func invocationRejection(path: String?, className: String?, selector: String,
                             argumentCount: Int, context: HostInspectionContext) async -> String? {
        nil
    }
}
