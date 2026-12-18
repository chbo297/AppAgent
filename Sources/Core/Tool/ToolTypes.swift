//
//  ToolTypes.swift
//  AppAgent
//

import Foundation

// MARK: - Tool Namespace

/// Namespace for tool-related types.
///
/// `Tool` is a caseless enum used purely as a namespace. The protocol for
/// tool conformance is `ToolProtocol`.
public enum Tool {
    public enum Completion: Sendable {
        case continueWithModel
        case confirmed(reply: String)
        case values([String])

        /// Only insert validated fields. Unsupported layouts need a normal model response.
        public func reply(format: JSONValue? = nil) -> String? {
            switch self {
            case .continueWithModel:
                return nil
            case .confirmed(let text):
                return format == nil ? text : nil
            case .values(let values):
                guard case .string(let pattern) = format, !values.isEmpty, pattern.utf8.count <= 64 else {
                    return nil
                }
                let literals = pattern.components(separatedBy: "#")
                guard literals.count == values.count + 1, literals.first == "",
                      literals.last == "" || literals.last == "°",
                      literals.dropFirst().dropLast().allSatisfy({ separator in
                          !separator.isEmpty && separator.allSatisfy(" ,，、/|;；:\n\t°".contains)
                      }) else {
                    return nil
                }
                return zip(values, literals.dropFirst()).map { value, suffix in
                    value + suffix
                }.joined()
            }
        }
    }

    /// Tools select trusted scalar fields in request order, after verifying the operation and receipt.
    /// Do not infer a selection from dictionary order or substitute a partial answer.
    public static func confirmValues(_ values: [JSONValue?]) -> Completion {
        guard !values.isEmpty else {
            return .continueWithModel
        }
        var parts: [String] = []
        for value in values {
            switch value {
            case .number(let number) where number.isFinite:
                if let integer = Int(exactly: number) {
                    parts.append(String(integer))
                } else {
                    parts.append(String(number))
                }
            case .string(let text) where !text.isEmpty && text.count <= 256
                && text == text.trimmingCharacters(in: .whitespacesAndNewlines)
                && text.rangeOfCharacter(from: .controlCharacters) == nil:
                parts.append(text)
            default:
                return .continueWithModel
            }
        }
        return .values(parts)
    }

    @TaskLocal static var directCompletionRequested = false

    /// True only for an eligible, explicitly marked single action. Tools can skip
    /// optional receipt collection otherwise. The receipt still has to pass directCompletion.
    public static var canCompleteDirectly: Bool {
        directCompletionRequested
    }

    /// Decide from the executed arguments and receipt alone. Never perform additional I/O.
    public typealias CompletionHandler = @Sendable ([String: JSONValue], Output) -> Completion

    /// Explicit opt-in for a sequence of read-only inspections followed by one action.
    public enum InspectionRole: Sendable {
        case none
        case setup
        case read
        case finalAction
    }

    /// A successful preparatory call from the same origin in this turn.
    public struct PreviousResult: Sendable {
        let origin: ToolOrigin
        public let localName: String
        public let arguments: [String: JSONValue]
        public let receipt: JSONValue
    }

    /// Confirm the entire request only if the final result matches the preparation.
    public typealias FollowUpHandler = @Sendable (PreviousResult, [String: JSONValue], Output) -> Completion

    static let workspaceModeKey = "workspaceMode"
    static let completionKey = "_completesTask"
    static let replyKey = "_reply"


    /// Describes the input parameters of a tool (maps to a JSON Schema object type).
    public struct Schema: Sendable {
        public let properties: [String: JSONSchema]
        public let required: [String]

        let valueReply: Bool

        public init(properties: [String: JSONSchema] = [:], required: [String] = [], valueReply: Bool = false) {
            self.valueReply = valueReply
            self.properties = properties
            self.required = required
        }
    }

    /// Determines whether user confirmation is required before executing a tool.
    public enum SafetyLevel: String, Sendable, Comparable {
        /// Read-only operations — no confirmation needed.
        case safe
        /// Side effects but reversible — no confirmation needed by default.
        case moderate
        /// Needs user confirmation before execution.
        case sensitive
        /// Needs explicit user authorization (e.g., payments, deletions).
        case dangerous

        /// Ordering so callers can say "anything above `safe` mutates state".
        public var rank: Int {
            switch self {
            case .safe: return 0
            case .moderate: return 1
            case .sensitive: return 2
            case .dangerous: return 3
            }
        }

        public static func < (lhs: SafetyLevel, rhs: SafetyLevel) -> Bool {
            lhs.rank < rhs.rank
        }
    }

    /// How much the agent is allowed to change at runtime.
    ///
    /// On iOS the app sandbox is decided by entitlements and cannot be tightened at
    /// runtime, so the equivalent of Codex's `sandbox_mode` has to be enforced by the
    /// tool layer itself. `readOnly` makes every call above `.safe` fail outright
    /// rather than prompting — crossing the boundary should be a hard failure, not a
    /// dialog the user clicks through.
    public enum MutationPolicy: String, Sendable, Codable {
        /// Inspection only. Anything that writes, deletes, or reflects into the
        /// runtime is refused before it executes.
        case readOnly
        /// Mutations run, still subject to the per-call safety gate.
        case allowed
    }

    /// The result of executing a tool.
    /// 工具返回的图片。走多模态 content block，不占文本上下文预算。
    public struct ImageOutput: Sendable, Equatable {
        /// 原始字节（PNG / JPEG…）。转 base64 在 mapper 里做，避免在核心层里存两份。
        public let data: Data
        /// IANA media type，如 "image/png"。
        public let mediaType: String
        /// 给纯文本通道的说明：尺寸、来源。模型即使看不到图也知道发生了什么。
        public let caption: String

        /// For a reread, the session already owns these bytes in the original message.
        var sourceAttachmentID: String?
        var sourceScreenshotID: String?

        /// Local evidence for completion handlers. Never parsed from model-visible text.
        public let receipt: JSONValue?

        public init(data: Data, mediaType: String = "image/png", caption: String, receipt: JSONValue? = nil) {
            self.receipt = receipt
            self.data = data
            self.mediaType = mediaType
            self.caption = caption
        }
    }

    public enum Output: Sendable {
        case text(String)
        case json(JSONValue)
        /// Explicit failure. The executor does not infer failure from empty text or JSON.
        case error(String)
        /// 图片 + 一句文字说明。文本部分照常进上下文，图片交给 provider 的多模态通道。
        case image(ImageOutput)
        case file(ChatFile)

        /// Convert to a string representation for sending back to the model.
        public var stringValue: String {
            switch self {
            case .text(let s): return s
            case .json(let v):
                let encoder = JSONEncoder()
                encoder.outputFormatting = .sortedKeys
                if let data = try? encoder.encode(v),
                   let str = String(data: data, encoding: .utf8) {
                    return str
                }
                return "\(v)"
            case .error(let s): return "Error: \(s)"
            case .file(let file):
                return "Attached to this reply: \(file.name) (\(file.byteCount) bytes)."
            case .image(let image):
                if image.sourceAttachmentID != nil || image.sourceScreenshotID != nil {
                    return image.caption
                }
                return "\(image.caption) [\(image.mediaType), \(image.data.count) bytes attached]"
            }
        }

        var chatFile: ChatFile? {
            if case .file(let file) = self {
                return file
            }
            return nil
        }

        /// 随这次结果一起送给模型的图片（目前最多一张）。
        public var images: [ImageOutput] {
            if case .image(let image) = self { return [image] }
            return []
        }
    }
}

/// The host opts a specific tool invocation into the chat transcript. A subtitle or
/// thumbnail selects the summary card, otherwise the UI presents a compact action.
public struct ChatActionContent: Codable, Sendable, Equatable {
    public let title: String
    public let subtitle: String?
    /// Optional thumbnail in the host application's asset catalog.
    public let imageAsset: String?

    // Older transcripts omit this field. Their actions retain normal priority.
    let isPrimary: Bool?

    /// A primary action takes precedence over later ordinary actions in the same turn.
    public init(title: String, subtitle: String? = nil, imageAsset: String? = nil, isPrimary: Bool = false) {
        self.isPrimary = isPrimary ? true : nil
        self.title = title
        self.subtitle = subtitle
        self.imageAsset = imageAsset
    }
}

/// Stored locally with the turn. Tool identity comes from the installed registry.
struct ChatAction: Codable, Sendable, Equatable {
    let toolName: String
    let arguments: [String: JSONValue]
    let content: ChatActionContent

    func currentContent(in session: AISession) -> ChatActionContent? {
        guard let tool = session.tool(named: toolName), tool.enabled else {
            return nil
        }
        return tool.chatAction(for: arguments)
    }

    func isAvailable(in session: AISession) -> Bool {
        currentContent(in: session) != nil
    }
}

// MARK: - ToolProtocol

/// Unified protocol for all tools — stateless and stateful share the same interface.
/// The distinction is in registration (shared instance vs factory), not in the protocol.
public protocol ToolProtocol: Sendable {
    /// Unique tool name (used for matching, sorting, and toolPrompts lookup).
    var name: String { get }
    /// What the tool does and, above all, **when to call it**. Sent with every request,
    /// so keep it short; move operation details, formats and examples to `usageGuide`.
    var description: String { get }
    /// JSON Schema describing the tool's input parameters.
    var parameters: Tool.Schema { get }
    /// 详细用法（各操作、参数格式、示例、注意事项）。不随每次请求发送：同一会话里第一次调用
    /// 这个工具时，执行器把它附在结果后面交给模型，之后不再重复；上下文压缩后再附一次。
    /// nil 表示 `description` 已经足够。
    var usageGuide: String? { get }

    /// Follow-up instructions keyed by an explicit op. Each section is sent once with its first result.
    /// Keep requirements for making the first call in the schema.
    var operationGuides: [String: String] {
        get
    }

    /// Whether this tool is currently enabled (default: true).
    /// Rechecked before preflight, after preflight, and immediately before execution.
    /// Mutable implementations must synchronize access; disabling does not stop work already started.
    var enabled: Bool { get }

    /// Execute the tool with the given arguments.
    /// Stateless tools may ignore the session parameter;
    /// stateful tools use it to access per-session state.
    /// Implementations must cooperate with cancellation, including resuming callback continuations.
    /// The executor's task-group timeout cannot finish until the execution task exits.
    ///
    /// Threading: the executor calls this from a nonisolated child task, so it runs on the Swift
    /// concurrency thread pool, never implicitly on the main thread, and `.safe` tools may run in
    /// parallel. A tool that touches main-thread-only host state (UIKit, map views, location
    /// managers) declares `execute` as `@MainActor` or hops with `MainActor.run`; the SDK does not
    /// switch threads for it. Keep heavy synchronous work off the main actor.
    func execute(arguments: [String: JSONValue], session: AISession) async throws -> Tool.Output

    /// Return button content only for calls a user can deliberately repeat. The
    /// executor saves the last successful action at the highest priority and checks this
    /// declaration again on tap. Implementations must be pure.
    func chatAction(for arguments: [String: JSONValue]) -> ChatActionContent?

    /// Choose the arguments for a manual replay from the actual tool output.
    /// Return nil when the result is intermediate, or pin a target selected during execution.
    func chatActionArguments(for arguments: [String: JSONValue], result: Tool.Output) -> [String: JSONValue]?

    /// Only tools with a reliable confirmation policy offer single-action completion.
    var directCompletion: Tool.CompletionHandler? {
        get
    }

    /// Only successful safe setup/reads may precede an opted-in final action.
    /// The final action must still verify its own receipt in directCompletion.
    func inspectionRole(for arguments: [String: JSONValue]) -> Tool.InspectionRole

    /// Independent opt-in for a final action following one verified JSON result.
    var completionAfterResult: Tool.FollowUpHandler? {
        get
    }

    /// Logical grouping for batch enable/disable and UI organization.
    /// SDK built-in groups: "core", "file", "skills", "media", "web", "system", "custom".
    /// Host apps can use any string (e.g., "commerce", "social").
    var group: String { get }

    /// 按需加载组。非 nil 时这个工具平时不发给模型：系统提示词只写一行组名和用途，
    /// 模型调用 `load_tools` 加载该组后，本会话之后的请求才带上它的完整定义。
    /// 组需先经 `ToolCentral.registerDeferredGroup` 登记。nil 表示一直暴露。
    var deferredGroup: String? { get }

    /// Safety level — determines whether user confirmation is required.
    var safetyLevel: Tool.SafetyLevel { get }

    /// Safety level for one specific call.
    ///
    /// Multi-op tools override this so a `list` is not gated like a `delete`:
    /// the static `safetyLevel` would otherwise have to be the most dangerous
    /// common denominator, which means either every read prompts the user or no
    /// write does. The mutation policy is evaluated against this value too.
    func safetyLevel(for arguments: [String: JSONValue]) -> Tool.SafetyLevel

    /// Cap on the UTF-8 byte size of this tool's result before it reaches the model.
    /// `nil` uses the agent-wide budget (`AIAgentProfile.toolOutputMaxBytes`).
    /// Override only for tools whose value genuinely lies in bulk output.
    var outputMaxBytes: Int? { get }

    /// 申请授权之前的纯静态校验；返回非 nil 即拒绝，授权与执行都不再发生。
    ///
    /// **注定失败的调用不该先弹卡片问人、点完再报错。** 真机上一次 `invoke_view_method` 因为选择器
    /// 不在受限作用域的白名单里必然被拒，却先占掉用户 4.9 秒去点「允许」——既白等，也在
    /// 训练用户盲签：卡片老问不可能成功的事，真危险的那次也会被顺手放过。
    ///
    /// 实现必须**无副作用**、不改运行时状态、不自己发起授权；只做「看参数和签名就能下结论」
    /// 的判断。需要提权作用域才能判定的情形留给原本的授权流程。
    func preflightRejection(for arguments: [String: JSONValue], session: AISession) async -> String?

    /// 执行本身就是在等用户作答（如 `clarify`、权限/选择卡片）。为 true 时执行器不套通用的
    /// `toolTimeout`：一直等到用户作答、跳过或会话被取消。
    var waitsForUser: Bool { get }
}

/// Declare which calls build a result. Reads and window controls return nil.
/// A tool editing an existing object can require continuation.
public protocol WorkspaceContentTool: ToolProtocol {
    func workspaceMode(for arguments: [String: JSONValue]) -> WorkspaceMode?
}

public enum WorkspaceMode: String, Sendable {
    case new
    case `continue`

    @TaskLocal static var current: WorkspaceMode?
}

extension ToolProtocol {
    var workspaceContentTool: (any WorkspaceContentTool)? {
        ((self as? HostTool)?.base ?? self) as? any WorkspaceContentTool
    }

    public var usageGuide: String? {
        nil
    }

    public var operationGuides: [String: String] {
        [:]
    }

    public var enabled: Bool { true }
    public var group: String { "custom" }
    public var deferredGroup: String? {
        nil
    }
    public var safetyLevel: Tool.SafetyLevel { .safe }
    public var outputMaxBytes: Int? { nil }
    public var waitsForUser: Bool {
        false
    }

    public var directCompletion: Tool.CompletionHandler? {
        nil
    }

    public func inspectionRole(for arguments: [String: JSONValue]) -> Tool.InspectionRole {
        .none
    }

    public var completionAfterResult: Tool.FollowUpHandler? {
        nil
    }

    /// Provider-facing schema. SDK metadata is never a business argument.
    public var modelParameters: Tool.Schema {
        let schema = parameters
        var fields = schema.properties
        if workspaceContentTool != nil {
            fields[Tool.workspaceModeKey] = .string(
                description: "First write: continue updates the selected result.",
                enumValues: ["new", "continue"])
        }
        if schema.valueReply && directCompletion != nil {
            fields[Tool.replyKey] = .string(description:
                "Values only: one # per value, preserve requested separators/units (# #, #/#, #°). Omit for prose.")
        }
        if directCompletion != nil && !schema.valueReply || completionAfterResult != nil {
            fields[Tool.completionKey] = .boolean(description:
                "True for a complete answer in one action. Omit for explanation or follow-up.")
        }
        return Tool.Schema(properties: fields, required: schema.required)
    }

    public func chatAction(for arguments: [String: JSONValue]) -> ChatActionContent? {
        nil
    }

    public func chatActionArguments(for arguments: [String: JSONValue], result: Tool.Output) -> [String: JSONValue]? {
        arguments
    }

    /// Single-purpose tools keep one level for every call.
    public func safetyLevel(for arguments: [String: JSONValue]) -> Tool.SafetyLevel {
        safetyLevel
    }

    /// 绝大多数工具没有「不执行就能判定必失败」的情形，默认不拦。
    public func preflightRejection(for arguments: [String: JSONValue], session: AISession) async -> String? {
        nil
    }
}
