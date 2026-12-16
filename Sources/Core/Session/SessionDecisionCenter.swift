//
//  SessionDecisionCenter.swift
//  AppAgent
//
//  「有个决定待用户拍板」这件事的唯一入口。
//
//  为什么要有这一层：工具（Core）不该知道谁来回答。AppAgent 自带完整 UI，
//  面板挂载时本来就能在对话列表里弹卡片，不该强迫宿主 app 去实现一套
//  continuation 异步管道；但 headless 集成（没有 AppAgent UI）又必须有兜底。
//  所以按责任链找人回答：
//
//    1. 宿主策略（AIAgentDelegate，非交互）—— 企业要「内网一律禁止，别问用户」在这里拦
//    2. AppAgent 自己的 UI（DecisionResponder）—— 默认路径，宿主零代码
//    3. 兜底 deny —— 没人能回答时不放行，安全性不因为改成「问用户」而下降
//

import Foundation

/// 待用户拍板的请求。UI 侧据此渲染卡片，三个场景共用一个控件。
public enum DecisionRequest: Sendable, Equatable {
    /// Agent 想访问私有网络地址。
    case privateNetworkAccess(host: String, url: String)
    /// 工具想执行 sensitive/dangerous 操作。
    case toolAuthorization(tool: String, safetyLevel: Tool.SafetyLevel, detail: String?)
    /// 请用户从给定选项中选择。允许自定义输入时，可传空选项作为开放式提问。
    case clarification(question: String, choices: [String], allowsCustomInput: Bool)
    case reminder(AppReminderPlan)

    /// Explicit SDK access; an approval is capped to this turn, not the session.
    case appAgentInspection(scope: HostInspectionScope, isMutation: Bool)
    /// 调用需要宿主登记的一项权限（如「修改 App 运行时」）。可以单次、本会话或始终允许。
    case permission(AppAgentPermission, tool: String, detail: String?)

    /// 卡片标题，UI 不必自己 switch。
    public var title: String {
        switch self {
        case .privateNetworkAccess: return "允许访问内网？"
        case .toolAuthorization(let tool, _, _): return "允许执行 \(tool)？"
        case .reminder(let plan):
            return plan.title
        case .clarification: return "需要你确认"
        case .appAgentInspection: return "允许检查 AppAgent 自身？"
        case .permission(let permission, _, _):
            return "允许「\(permission.title)」？"
        }
    }

    /// 卡片正文。
    public var message: String {
        switch self {
        case .privateNetworkAccess(let host, let url):
            return "Agent 想要访问 \(host)。这是内网/本机地址，可能暴露你当前网络里的私有服务。\n\(url)"
        case .toolAuthorization(let tool, let level, let detail):
            let why = detail.map { "\n原因：\($0)" } ?? ""
            return "\(tool)（\(level.rawValue)）会改变状态或访问敏感数据。\(why)"
        case .reminder:
            return "确认时间后添加或更新提醒"
        case .clarification(let question, _, _):
            return question
        case .appAgentInspection(let scope, let isMutation):
            let operation = isMutation ? "读取或修改" : "读取"
            let target = scope == .all ? "宿主及 AppAgent" : "AppAgent"
            return "本轮将\(operation)\(target)的内部内容，可能包含聊天界面、设置或诊断数据。仅在你要求检查 SDK 本身时允许；读取授权不会授权修改。"
        case .permission(let permission, let tool, let detail):
            let why = detail.map { "\n原因：\($0)" } ?? ""
            return "\(permission.summary)\n本次操作：\(tool)\(why)\n「始终允许」对本设备的所有会话生效，可在对话页设置中撤销。"
        }
    }

    /// 卡片上的按钮。顺序即展示顺序。
    public var options: [DecisionOption] {
        switch self {
        case .privateNetworkAccess, .toolAuthorization:
            return [
                DecisionOption(id: "allow_once", label: "仅本次允许", style: .primary),
                DecisionOption(id: "allow_session", label: "本次会话都允许", style: .normal),
                DecisionOption(id: "deny", label: "拒绝", style: .destructive)
            ]
        case .reminder:
            return []
        case .clarification(_, let choices, let allowsCustomInput):
            var options = choices.enumerated().map { index, choice in
                DecisionOption(id: "choice_\(index)", label: choice, style: .normal)
            }
            if allowsCustomInput {
                options.append(DecisionOption(id: DecisionOption.customAnswerID, label: "自定义输入"))
            }
            return options
        case .appAgentInspection:
            return [
                DecisionOption(id: "allow_once", label: "仅本轮允许", style: .primary),
                DecisionOption(id: "deny", label: "拒绝", style: .destructive)
            ]
        case .permission:
            return [
                DecisionOption(id: "allow_once", label: "允许单次", style: .primary),
                DecisionOption(id: "allow_session", label: "在本会话中允许", style: .normal),
                DecisionOption(id: "allow_always", label: "始终允许", style: .normal),
                DecisionOption(id: "deny", label: "拒绝", style: .destructive)
            ]
        }
    }

    /// 是否允许用户跳过不答。授权类必须在有效选项里选一个，提问类可以跳过。
    public var isSkippable: Bool {
        switch self {
        case .clarification, .reminder:
            return true
        default:
            return false
        }
    }
}

/// 卡片上的一个可点选项。
public struct DecisionOption: Sendable, Equatable {
    public enum Style: Sendable, Equatable {
        case primary, normal, destructive
    }
    /// 「自定义输入」选项的 id。选中它时卡片展开输入框，结果是用户输入的文本。
    public static let customAnswerID = "custom"

    public let id: String
    public let label: String
    public let style: Style

    public init(id: String, label: String, style: Style = .normal) {
        self.id = id
        self.label = label
        self.style = style
    }
}

/// 用户（或策略）给出的结果。
public enum DecisionOutcome: Sendable, Equatable {
    case allowOnce
    case allowForSession
    /// 本设备上始终允许。只对 `.permission` 请求有意义；其它请求按本会话允许处理。
    case allowAlways
    case deny
    /// 澄清类问题的回答；`nil` = 用户跳过。
    case answer(String?)
    case confirmedReminder(AppReminderPlan)
}

/// 谁能把请求呈现给用户。AppAgent 的面板实现它；宿主一般不需要。
public protocol DecisionResponder: AnyObject, Sendable {
    /// 返回 `nil` 表示「我现在没法呈现」（比如面板没挂载），交给下一环。
    func respond(to request: DecisionRequest, session: AISession) async -> DecisionOutcome?
}

/// 进程级的 responder 注册表。
///
/// 为什么是全局而不是挂在 session 上：responder 是 UI（一个面板服务所有 session），
/// 而请求发起方是 per-session 的工具。让 UI 挂载时注册一次，比每建一个 session
/// 就去接线要少一半出错机会。
public final class DecisionResponderCentral: @unchecked Sendable {
    public static let `default` = DecisionResponderCentral()

    private let lock = ReadersWriterLock()
    private var _responders: [WeakResponder] = []

    private struct WeakResponder {
        weak var value: (any DecisionResponder)?
    }

    public init() {}

    /// 注册一个 responder（弱引用，UI 销毁后自动失效）。后注册的先被问到——
    /// 「更靠前的界面优先」符合直觉。
    public func register(_ responder: any DecisionResponder) {
        lock.writeSync {
            _responders.removeAll { $0.value === responder || $0.value == nil }
            _responders.insert(WeakResponder(value: responder), at: 0)
        }
    }

    public func unregister(_ responder: any DecisionResponder) {
        lock.writeSync {
            _responders.removeAll { $0.value === responder || $0.value == nil }
        }
    }

    /// 当前存活的 responder，按优先级。
    public var responders: [any DecisionResponder] {
        lock.read { _responders.compactMap { $0.value } }
    }
}
