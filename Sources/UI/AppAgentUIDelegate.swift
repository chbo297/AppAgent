//
//  AppAgentUIDelegate.swift
//  AppAgentUI
//

#if canImport(UIKit)
import UIKit

/// AppAgent 盖在宿主界面上的一块区域。
///
/// 宿主据此知道自己哪些内容被挡住了。坐标一律是**宿主 window 坐标系**。
public struct AppAgentOccludingArea: Equatable, Sendable {

    public enum Kind: Equatable, Sendable {
        /// 输入栏（收起态就是那颗悬浮球）。
        case inputBar

        /// 对话面板的可见区（裁切后的实际范围，不是内容画布）。
        case chatPanel

        /// 会话切换列表侧栏。
        case sessionSidebar

        /// 语音输入浮层。
        case voiceInputOverlay

        /// 等用户拍板的决策卡片。
        case decisionCard

        /// 加号面板的露出部分（图片 / 文件 / 最近照片）。
        case attachmentPanel
    }

    public let kind: Kind
    public let frame: CGRect

    /// 0…1。面板在收起过渡期间按 ease-out 淡出，别把 0.05 当成还在遮挡。
    public let opacity: CGFloat

    public init(kind: Kind, frame: CGRect, opacity: CGFloat) {
        self.kind = kind
        self.frame = frame
        self.opacity = opacity
    }
}

/// AppAgent 应用这次变化时所用的动画参数。宿主想让自己的界面跟着动，用同一份即可。
public struct AppAgentUIAnimation: Equatable, Sendable {
    /// 0 表示立即生效：手势跟手的每一帧、以及纯布局引起的变化。
    public let duration: TimeInterval
    public let options: UIView.AnimationOptions

    /// 非 nil 表示 AppAgent 用的是弹性阻尼曲线（越界回弹），值为 dampingRatio。
    public let springDamping: CGFloat?

    public var isAnimated: Bool {
        duration > 0
    }

    public static let immediate = AppAgentUIAnimation(duration: 0, options: [])

    public init(duration: TimeInterval,
                options: UIView.AnimationOptions,
                springDamping: CGFloat? = nil) {
        self.duration = duration
        self.options = options
        self.springDamping = springDamping
    }
}

/// AppAgent 展示状态发生变化的原因。
public enum AppAgentUIChangeReason: Equatable, Sendable {
    /// `viewDidLayoutSubviews` 或容器尺寸变化触发的重新布局。
    case layout

    /// 自己的输入框聚焦/失焦或键盘高度变化后的避让。
    case keyboard

    /// 收起态点 menu、手势结算判定为展开，或外部主动请求展开。
    case expand

    /// 展开态点 menu、手势结算判定为收起，或外部主动请求收起。
    case collapse

    /// 展开态从 menu 按钮起手横向拖拽 resize 的原生布局。
    case expandedResizePan

    /// 收起态从 menu 按钮起手拖拽移动的原生布局。
    case collapsedMovePan

    /// 收起态拖拽结束后的吸附落点。
    case collapsedMoveResolution

    /// 对话面板竖向移动结束，报告最终遮挡。
    case chatPanelHeightPan

    /// 加号面板展开 / 收起，或被拖动改变展示高度（输入栏随之避让）。
    case attachmentPanel

    /// 工作区展开 / 收起，或当前会话的工作区内容变得可显示 / 不可显示。
    case workspace

    /// overlay window 显示/隐藏。
    case visibility
}

/// AppAgent 当前的展示状态快照。
///
/// `areas` 是唯一真相，具体某一块的位置靠 `frame(of:)` 取；不要另存一份拷贝。
/// 三个显隐状态彼此独立：界面整体是否显示（`isWindowVisible`）、对话面板是否收成小球（`isInputBarCollapsed`）、
/// 工作区是否展开（`isWorkspaceExpanded`）。对话面板收成小球时工作区可以仍然展开、单独留在前台。
/// 绑定会话的同一份状态（再加上 App 是否 active）记在 `AISession.uiBinding`。
public struct AppAgentUIState: Equatable, Sendable {
    public let reason: AppAgentUIChangeReason
    public let animation: AppAgentUIAnimation

    /// overlay window 是否可见。为 false 时 `areas` 必然为空。
    public let isWindowVisible: Bool

    /// 输入栏收成了小球，对话面板随之收起。界面隐藏时是下次显示的样子。
    public let isInputBarCollapsed: Bool

    /// 当前会话的工作区展开（会话要显示、有可显示的内容、工作区功能开着）。不随对话面板收起；
    /// 界面隐藏时记的是下次显示时的样子。工作区铺满整屏，展开且界面可见时盖住整个宿主窗口。
    public let isWorkspaceExpanded: Bool

    /// 输入栏底部的避让高度：AppAgent 自己的输入框拉起的键盘，或加号面板（最多到它的默认高度），取大的。
    public let keyboardHeight: CGFloat
    public let areas: [AppAgentOccludingArea]

    public init(reason: AppAgentUIChangeReason,
                animation: AppAgentUIAnimation,
                isWindowVisible: Bool,
                isInputBarCollapsed: Bool,
                isWorkspaceExpanded: Bool,
                keyboardHeight: CGFloat,
                areas: [AppAgentOccludingArea]) {
        self.reason = reason
        self.animation = animation
        self.isWindowVisible = isWindowVisible
        self.isInputBarCollapsed = isInputBarCollapsed
        self.isWorkspaceExpanded = isWorkspaceExpanded
        self.keyboardHeight = keyboardHeight
        self.areas = areas
    }

    /// Workspace v3 的遮挡矩形。传入同一场景内使用单位缩放、铺满视口的网页视图。
    @MainActor func workspaceOverlays(in view: UIView, from sourceWindow: UIWindow? = nil) -> [[String: Any]] {
        areas.compactMap { area -> [String: Any]? in
            let frame: CGRect
            if let sourceWindow, let window = view.window, window !== sourceWindow {
                guard window.windowScene === sourceWindow.windowScene else {
                    return nil
                }
                frame = window.convert(area.frame, from: sourceWindow)
            } else {
                frame = area.frame
            }
            let rect = view.convert(frame, from: view.window).intersection(view.bounds)
            guard !rect.isNull, !rect.isEmpty else {
                return nil
            }
            let kind: String
            switch area.kind {
            case .inputBar:
                kind = isInputBarCollapsed ? "ball" : "inputBar"
            case .chatPanel:
                kind = "chatPanel"
            case .sessionSidebar:
                kind = "sessionSidebar"
            case .attachmentPanel:
                kind = "attachmentPanel"
            case .decisionCard:
                kind = "decisionCard"
            case .voiceInputOverlay:
                kind = "voiceInputOverlay"
            }
            return ["kind": kind, "rect": ["x": rect.minX, "y": rect.minY, "width": rect.width, "height": rect.height]]
        }
    }

    public func frame(of kind: AppAgentOccludingArea.Kind) -> CGRect? {
        areas.first { area in
            area.kind == kind
        }?.frame
    }

    /// 输入栏位置（收起态即悬浮球位置）。
    public var inputBarFrame: CGRect? {
        frame(of: .inputBar)
    }

    /// 对话面板可见区的位置与高度。面板不可见时为 nil。
    public var chatPanelFrame: CGRect? {
        frame(of: .chatPanel)
    }

    /// 所有区域的并集，方便宿主一次性判断「我这块内容是否被碰到」。
    public var occludedUnion: CGRect {
        areas.reduce(.null) { union, area in
            union.union(area.frame)
        }
    }
}

/// UI-layer events emitted by the AppAgent chat surface.
///
/// Split out from `AIAgentDelegate` on purpose: run start/stop/complete are *core*
/// concepts (they live alongside `didCompleteRun` on the agent), whereas "which session
/// is currently displayed" and "is the chat panel visible" are purely UI concepts. The
/// core `AIAgent` has no notion of a current session or panel visibility and must not
/// depend on the UI layer, so these events get their own `@MainActor` protocol driven by
/// `AgentUI`.
///
/// 这是「AppAgent 整体 ↔ 宿主」的通道：AppAgent 挡住了宿主什么、宿主要 AppAgent 让出什么。
/// 工作区页面与宿主插槽视图之间的协议是另一套，见 `AppAgentWorkspaceHost`。
@MainActor
public protocol AppAgentUIDelegate: AnyObject {
    /// 用户点击缺少模型时的配置入口。宿主返回 true 表示已接管，否则打开内置模型设置。
    func appAgentRequestModelSetup() -> Bool

    func appAgentOpenReminder(_ id: UUID)

    /// 系统查询浮层支持的方向时调用。返回非空方向集合；返回 nil 沿用 UIKit 默认值。
    /// 宿主策略变化后可调用 AgentUI.invalidateHostInterfaceOrientations()。语音面板展示期间跳过此查询。
    func appAgentSupportedInterfaceOrientations() -> UIInterfaceOrientationMask?

    /// iOS 15 自动旋转开关。iOS 16 起请通过允许的方向集合表达限制。
    func appAgentShouldAutorotate() -> Bool?

    /// The displayed session changed. `old` is the previously bound session id (nil on first bind),
    /// `new` is the now-current session id (nil if unbound).
    func appAgent(didSwitchSessionFrom old: String?, to new: String?)

    /// The chat panel (overlay window) is about to become visible.
    func appAgentChatPanelWillShow()

    /// The chat panel (overlay window) has been hidden.
    func appAgentChatPanelDidHide()

    /// AppAgent 的展示状态变了：输入栏展开/收起/位置、对话面板的位置与高度、
    /// 键盘避让，以及当前盖住宿主的所有区域。
    ///
    /// 对话面板和附件面板移动停稳后报告最终几何。输入栏或小球拖动结束后，
    /// 发布目标几何和随后的吸附动画参数。
    /// 相同遮挡去重；实时命中或查询可直接读取 AgentUI.state。
    func appAgentUIStateDidChange(_ state: AppAgentUIState)

    /// 宿主当前页面底部需要 AppAgent 让出的高度（pt），例如首页底部 tab 栏；当前页面底部没有常驻控件返回 0。
    /// 用于展开态输入栏与未保存拖拽位置的小球默认落点。
    ///
    /// AppAgent 在设置 `AgentUI.delegate` 时取一次，之后只在宿主调用
    /// `AgentUI.invalidateHostReservedBottomHeight()` 时重新取，结果缓存在
    /// `hostReservedBottomHeight`。宿主切页面后先让本方法返回新页面的值，再调用 invalidate。
    /// 配套页面展开（`navigationAccessory.isActive`）期间 AppAgent 不让出这段高度，宿主不必为此返回 0。
    func appAgentHostReservedBottomHeight() -> CGFloat
}

// Default no-op implementations so adopters implement only what they need.
public extension AppAgentUIDelegate {
    func appAgentRequestModelSetup() -> Bool {
        false
    }

    func appAgentOpenReminder(_ id: UUID) {
    }

    func appAgentSupportedInterfaceOrientations() -> UIInterfaceOrientationMask? {
        nil
    }

    func appAgentShouldAutorotate() -> Bool? {
        nil
    }

    func appAgent(didSwitchSessionFrom old: String?, to new: String?) {
    }

    func appAgentChatPanelWillShow() {
    }

    func appAgentChatPanelDidHide() {
    }

    func appAgentUIStateDidChange(_ state: AppAgentUIState) {
    }

    func appAgentHostReservedBottomHeight() -> CGFloat {
        0
    }
}

#endif
