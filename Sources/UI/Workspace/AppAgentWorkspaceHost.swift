//
//  AppAgentWorkspaceHost.swift
//  AppAgent — 工作区的宿主接入协议
//
//  工作区的窗口、容器、页面、状态、落盘和显隐时机全部归 AppAgent（见 `AgentWorkspaceUI`）。
//  工作区显示在 AppAgent 自己的窗口里（宿主窗口之上、对话面板之下），宿主不提供界面层级。
//  宿主只做两件事：
//   1. 可选实现 `AppAgentWorkspaceHost`：扩展是否开启、页面按钮能调哪些动作；
//   2. 想在页面 H5 下方放自己的视图时，声明插槽（`workspaceSlots`）并按名字提供 `AppAgentWorkspaceSlotView`。
//  本文件之外的工作区类型，宿主都不需要实现。
//

#if canImport(UIKit)
import UIKit

/// 插槽视图：宿主放在工作区页面 H5 下方的原生视图。插槽铺满整个页面（含状态栏、刘海、底部输入栏下面），同一时间只显示一个。
///
/// 每个 AgentUI 的每个插槽名只有一个视图：SDK 第一次需要时向宿主要一次，之后哪个页面在前台就 `bind` 给哪个页面，
/// 切会话只换数据。SDK 负责把它铺满页面、决定触摸给 H5 还是给它。视图里画什么、怎么操作，是宿主自己的事。
///
/// 安全区：插槽能画满整屏，但四边有一部分被挡住或不适合放内容——顶部状态栏 / 刘海、横屏时左右的刘海与圆角、
/// 底部系统手势区加 AppAgent 输入栏。SDK 经 `safeAreaDidChange(_:)` 告诉插槽这四边各占多少；
/// 背景类内容（如底图）照常铺满，可交互控件、视野适配、居中都应留在安全区以内。
@MainActor
public protocol AppAgentWorkspaceSlotView: AnyObject, Sendable {

    /// 视图本体。SDK 直接写 frame 铺满页面，不加约束。
    var view: UIView {
        get
    }

    /// 换成某个会话的内容。
    ///
    /// - Parameters:
    ///   - session: 这次绑定的数据所有者；回写调用该 Session，不通过当前 UI 查找。
    ///   - content: 业务展示数据，经 `AISession.updateSlotContent` 写回。
    ///   - state: 交互 / 视图配置，经 `AISession.updateSlotState` 写回。
    /// 同一页面的数据变化也会调用；宿主应按差异应用，不重置未变的交互。
    /// - Throws: 恢复失败。页面随之打开失败。
    func bind(session: AISession, content: [String: String], state: [String: String]) throws

    /// 页面离开前台：回写仍针对原 Session，随后解除绑定。之后可能 bind 别的会话。
    func unbind()

    /// 不再使用（功能关闭、内存告警）：释放视图占用的资源。
    func dispose()

    /// 插槽四边被挡住的宽度（pt，视图自身坐标）：系统安全区（状态栏、刘海、横屏左右、底部手势区）加底部输入栏。
    /// 挂上页面后、视图尺寸或安全区变化（旋转、分屏、输入栏长高）时调用，调用时视图 frame 已是新尺寸。默认不处理。
    func safeAreaDidChange(_ insets: UIEdgeInsets)

    /// 截工作区（`screenshot target=workspace`）时这个插槽的画面。默认 nil：SDK 直接截视图本身，普通 UIKit 内容足够。
    /// 内容由 OpenGL / Metal 等引擎直接绘制、普通截图拿不到时，宿主返回引擎自己的截图，SDK 按插槽 frame 铺到 H5 下面。
    func snapshotImage() -> UIImage?
}

/// 可选扩展接入点：`ui.workspace.configure(host: host)`；nil 移除扩展，纯 H5 不要求实现此协议。
@MainActor
public protocol AppAgentWorkspaceHost: AnyObject {

    /// 宿主扩展当前是否开启（默认 true）。关闭只停用插槽/页面动作，不关闭 SDK 的 H5 工作区。
    /// 开关变化后再调 `configure(host:)`，不会创建视图；下一次 UI 刷新按新配置展示。
    func workspaceIsEnabled() -> Bool

    /// 宿主提供的插槽。空数组表示只有 H5 层。
    var workspaceSlots: [AppAgentWorkspaceSlot] {
        get
    }

    /// 创建某个插槽的视图。SDK 在第一次需要显示这个插槽时调用一次，dispose 之后需要时再调。
    /// - Throws: 宿主没有这个插槽，或视图创建失败。页面随之打开失败。
    func makeWorkspaceSlotView(named name: String) throws -> any AppAgentWorkspaceSlotView

    /// 页面能否调用这个宿主动作。`invoke` 和 `send` 共用这份名单。
    func workspaceCanPerformPageAction(_ name: String) -> Bool

    /// 这个动作是否需要露出宿主界面（如打开页面）。工作区在宿主受理后收起，并将对话界面收成小球。
    /// 取信息这类不改界面的动作返回 false，页面保持显示。默认 true。
    func workspacePageActionHidesWorkspace(_ name: String) -> Bool

    /// 执行页面调用的宿主动作。`invoke` 时结果原样回给页面（12 秒内）；`send` 时结果丢弃。
    func workspacePerformPageAction(_ name: String, params: JSONValue) async -> Tool.Output
}

/// 不关心安全区的插槽视图（纯背景）不必实现；普通 UIKit 内容的插槽不必提供截图。
public extension AppAgentWorkspaceSlotView {

    func safeAreaDidChange(_ insets: UIEdgeInsets) {
    }

    func snapshotImage() -> UIImage? {
        nil
    }
}

/// 只要纯 H5 页面的宿主不必实现插槽和页面动作。
public extension AppAgentWorkspaceHost {

    func workspaceIsEnabled() -> Bool {
        true
    }

    var workspaceSlots: [AppAgentWorkspaceSlot] {
        []
    }

    func makeWorkspaceSlotView(named name: String) throws -> any AppAgentWorkspaceSlotView {
        throw AppAgentWorkspaceH5Error.invalid("this app provides no workspace slot named \(name)")
    }

    func workspaceCanPerformPageAction(_ name: String) -> Bool {
        false
    }

    func workspacePageActionHidesWorkspace(_ name: String) -> Bool {
        true
    }

    func workspacePerformPageAction(_ name: String, params: JSONValue) async -> Tool.Output {
        .error("this app provides no page actions")
    }
}

#endif
