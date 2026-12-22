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

/// 插槽视图：宿主放在工作区页面 H5 下方的原生视图。插槽默认铺满页面，开启 supportsDOMAnchor 后可由页面指定矩形，同一时间只显示一个。
///
/// 每个 AgentUI 的每个插槽名只有一个视图：SDK 第一次需要时向宿主要一次，之后哪个页面在前台就 `bind` 给哪个页面，
/// 切会话只换数据。SDK 负责设置位置、尺寸和裁剪、决定触摸给 H5 还是给它。视图里画什么、怎么操作，是宿主自己的事。
///
/// 安全区：插槽能画满整屏，但四边有一部分被挡住或不适合放内容——顶部状态栏 / 刘海、横屏时左右的刘海与圆角、
/// 底部系统手势区。SDK 经 `safeAreaDidChange(_:)` 告诉插槽这四边各占多少；
/// 背景类内容（如底图）照常铺满，可交互控件、视野适配、居中都应留在安全区以内。
@MainActor
public protocol AppAgentWorkspaceSlotView: AnyObject, Sendable {

    /// 视图本体。SDK 直接写 frame，不加约束。
    var view: UIView {
        get
    }

    /// 需要窗口才能预绘的插槽可选用。视图初始隐藏，由插槽在绑定并就绪后显示。
    var preloadsInWindow: Bool {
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
    func bind(_ context: WorkspaceSlotContext) throws

    /// App 暂时失活时，将当前交互状态写回绑定的 Session。返回已应用的完整插槽 state，沿用原状态时返回 nil。
    func saveInteractionState() -> [String: String]?

    /// 页面撤下：回写仍针对原 Session，随后解除绑定。之后可能 bind 别的会话。
    func unbind()

    /// The mounted page can receive interaction. Release display-only subscriptions when false.
    /// A slot can remain bound while the app is inactive.
    func workspaceActivityDidChange(isActive: Bool)

    /// 不再使用（功能关闭、内存告警）：释放视图占用的资源。
    func dispose()

    /// 插槽四边被挡住的宽度（pt，视图自身坐标）：系统安全区及矩形裁剪区域。
    /// 挂上页面后、视图尺寸或安全区变化（旋转、分屏）时调用，调用时视图 frame 已是新尺寸。默认不处理。
    func safeAreaDidChange(_ insets: UIEdgeInsets)

    /// 异步绘制的插槽在当前内容可以取图后返回 true。此检查不应触发绘制。
    var isSnapshotReady: Bool {
        get
    }

    /// 截工作区（`screenshot target=workspace`）时这个插槽的画面。默认 nil：SDK 直接截视图本身，普通 UIKit 内容足够。
    /// 内容由 OpenGL / Metal 等引擎直接绘制、普通截图拿不到时，宿主返回引擎自己的截图，SDK 按插槽 frame 铺到 H5 下面。
    /// 引擎取图失败时抛错，避免退回到缺少图层的普通视图截图。
    func snapshotImage() throws -> UIImage?

    /// 允许在可见玻璃上采样此插槽的真实画面。需要裁剪或脱敏的插槽保留默认值。
    var allowsLiveGlassCapture: Bool { get }
}

/// A bottom panel's committed position in the slot's view coordinates.
public struct AppAgentWorkspaceSheetPosition: Sendable, Equatable {
    public enum Detent: String, Sendable {
        case collapsed, half, full, custom
    }

    public let detent: Detent
    public let top: CGFloat
    public let collapsedTop: CGFloat
    public let changedByUser: Bool
    /// Geometry always applies. A slot may opt out of following a user transition.
    public internal(set) var allowsFollowing = true
}

/// Optional preference and layout callback for slots displayed under a Workspace bottom panel.
@MainActor
public protocol AppAgentWorkspaceSheetSlot: AppAgentWorkspaceSlotView {
    /// Apply the viewport-sized defaults to the document's first standard bottom panel.
    var prefersViewportSheet: Bool {
        get
    }

    /// The previous document's panel geometry stops applying when a new document is mounted.
    func workspaceSheetLayoutWillChange()

    /// Called on initial layout, geometry changes and the resolved target at release.
    /// A final correction is sent only when the actual landing differs.
    /// nil indicates that there is no viewport-sized panel.
    func workspaceSheetDidChange(_ position: AppAgentWorkspaceSheetPosition?)
}

public extension AppAgentWorkspaceSheetSlot {
    func workspaceSheetLayoutWillChange() {
    }
}

/// One channel per mounted slot binding. A retained channel becomes inert on detach.
@MainActor
public final class AppAgentWorkspaceSlotChannel {
    let id = UUID().uuidString
    var receive: ((String, JSONValue, HostEvent?) -> Void)?

    public func emit(_ name: String, payload: JSONValue, modelEvent: HostEvent? = nil) {
        receive?(name, payload, modelEvent)
    }
}

/// Optional capability for native views that participate in workspace messaging.
@MainActor
public protocol AppAgentWorkspaceInteractiveSlot: AppAgentWorkspaceSlotView {
    func connect(_ channel: AppAgentWorkspaceSlotChannel)
    func handleCommand(_ name: String, arguments: [String: JSONValue]) throws -> JSONValue
}

/// A native review of an immutable proposal. The host resolves all labels and effects from
/// authoritative data. Check isCurrent and business preconditions before each write.
@MainActor
public struct AppAgentWorkspaceChange {
    public typealias IsCurrent = @MainActor () -> Bool
    public typealias Apply = @MainActor (@escaping IsCurrent) async -> Tool.Output
    public let title: String
    public let details: String
    let apply: Apply

    public init(title: String, details: String, apply: @escaping Apply) {
        self.title = title
        self.details = details
        self.apply = apply
    }
}

/// Opt-in only. This path is independent of the invoke/send allowlist. Preparation is read-only.
@MainActor
public protocol AppAgentWorkspaceChangeHost: AppAgentWorkspaceHost {
    func prepareWorkspaceChange(_ name: String, params: JSONValue, session: AISession) throws -> AppAgentWorkspaceChange
}

/// 可选扩展接入点：`ui.workspace.configure(host: host)`；nil 移除扩展，纯 H5 不要求实现此协议。
@MainActor
public protocol AppAgentWorkspaceHost: AnyObject {

    /// 宿主扩展当前是否开启（默认 true）。关闭只停用插槽/页面动作，不关闭 SDK 的 H5 工作区。
    /// 开关变化后再调 `configure(host:)`，不会创建视图；下一次 UI 刷新按新配置展示。
    func workspaceIsEnabled() -> Bool

    /// Optional user-facing title for an in-flight tool in the Workspace progress card.
    func workspaceProgressTitle(for call: AIAgentMessage.ToolCall) -> String?

    /// Bundled host UI code for the Workspace main document, after the Workspace bridge is installed.
    func workspaceDocumentScripts() -> [String]

    /// Opt in to direct HTTP(S) images. Does not grant script, navigation or fetch access.
    var workspaceAllowsRemoteImages: Bool { get }

    /// Named runtime images for HTML img elements; the host resolves only its own published names.
    func workspacePNG(named name: String) async -> Data?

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

    /// 该动作的实际回执是否要求让出屏幕。可用于区分开页、仅列举入口和待选择等结果。
    func workspacePageActionShouldRevealHostInterface(_ name: String, result: Tool.Output) -> Bool

    /// This action uses withHostPageOpening and has a bounded timeout in the host.
    /// The H5 bridge only delivers its result to the originating document.
    func workspacePageActionUsesHostOpening(_ name: String) -> Bool

    /// 执行页面调用的宿主动作。`invoke` 时结果原样回给页面（12 秒内）；`send` 时结果丢弃。
    func workspacePerformPageAction(_ name: String, params: JSONValue) async -> Tool.Output

    /// The originating session stays fixed across asynchronous host work.
    func workspacePerformPageAction(_ name: String, params: JSONValue, session: AISession) async -> Tool.Output
}

/// 不关心安全区的插槽视图（纯背景）不必实现；普通 UIKit 内容的插槽不必提供截图。
public extension AppAgentWorkspaceSlotView {
    func bind(_ context: WorkspaceSlotContext) throws {
        try bind(session: context.owner, content: context.content, state: context.local)
    }

    func bind(session: AISession, content: [String: String], state: [String: String]) throws {
        throw SessionWorkspaceError("Implement bind(_:) for the workspace slot")
    }


    var preloadsInWindow: Bool {
        false
    }

    func workspaceActivityDidChange(isActive: Bool) {
    }

    func saveInteractionState() -> [String: String]? {
        nil
    }

    func safeAreaDidChange(_ insets: UIEdgeInsets) {
    }

    var isSnapshotReady: Bool {
        true
    }

    var allowsLiveGlassCapture: Bool {
        false
    }

    func snapshotImage() -> UIImage? {
        nil
    }
}

/// 只要纯 H5 页面的宿主不必实现插槽和页面动作。
public extension AppAgentWorkspaceHost {

    func workspaceProgressTitle(for call: AIAgentMessage.ToolCall) -> String? {
        nil
    }

    func workspaceDocumentScripts() -> [String] {
        []
    }

    var workspaceAllowsRemoteImages: Bool { false }

    func workspacePNG(named name: String) async -> Data? {
        nil
    }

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

    func workspacePageActionShouldRevealHostInterface(_ name: String, result: Tool.Output) -> Bool {
        true
    }

    func workspacePageActionUsesHostOpening(_ name: String) -> Bool {
        false
    }

    func workspacePerformPageAction(_ name: String, params: JSONValue, session: AISession) async -> Tool.Output {
        await workspacePerformPageAction(name, params: params)
    }

    func workspacePerformPageAction(_ name: String, params: JSONValue) async -> Tool.Output {
        .error("this app provides no page actions")
    }
}


/// A capability for exactly one mounted slot. Keeping it after unbind grants no writes.
@MainActor
public final class WorkspaceSlotContext {
    public let id: String
    let owner: AISession
    private let generation: UUID
    private let run: UUID?
    private weak var channel: AppAgentWorkspaceSlotChannel?

    init(id: String, session: AISession, channel: AppAgentWorkspaceSlotChannel) {
        self.id = id
        owner = session
        (_, run, _, generation) = session.workspaceWindowContents()
        self.channel = channel
    }

    public var isCurrent: Bool {
        channel?.receive != nil && owner.workspaceWindowContents().3 == generation
    }
    public var local: [String: String] { isCurrent ? owner.displayedWorkspace.slots[id]?.state ?? [:] : [:] }
    public var shared: [String: String] { isCurrent ? owner.displayedWorkspace.shared : [:] }
    public var content: [String: String] { isCurrent ? owner.displayedWorkspace.slots[id]?.content ?? [:] : [:] }
    public var data: [String: String] { isCurrent ? owner.displayedWorkspace.boundData(for: id) : [:] }

    public func updateState(shared: [String: String?] = [:], local: [String: String?] = [:]) throws {
        guard isCurrent, !owner.isHistoryReadOnly else { throw SessionWorkspaceError("Slot unavailable") }
        _ = try owner.withWorkspaceBinding(run) {
            try owner.updateWorkspace { window in
                guard self.isCurrent else { throw SessionWorkspaceError("Slot detached") }
                for (key, value) in shared { window.shared[key] = value }
                for (key, value) in local { window.slots[self.id]?.state[key] = value }
            }
        }
    }

    public func setCachedData(_ value: String?, for key: String, matching inputs: [String: String]) throws {
        guard isCurrent, !owner.isHistoryReadOnly else { throw SessionWorkspaceError("Slot unavailable") }
        _ = try owner.withWorkspaceBinding(run) {
            try owner.updateWorkspace { window in
                guard self.isCurrent, window.bindingKeys[self.id]?.contains(key) != false else {
                    throw SessionWorkspaceError("Unavailable slot binding")
                }
                try window.setCachedData(value, for: key, matching: inputs)
            }
        }
    }

    public func emit(_ name: String, payload: JSONValue, modelEvent: HostEvent? = nil) {
        if isCurrent { channel?.emit(name, payload: payload, modelEvent: modelEvent) }
    }
}
#endif
