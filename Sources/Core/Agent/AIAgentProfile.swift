//
//  AIAgentProfile.swift
//  AppAgent
//

import Foundation

/// Profile for an AIAgent instance.
///
/// `promptBuilders` is the core output — all other properties (identity, toolPrompts, etc.)
/// feed into the system prompt assembly pipeline.
///
/// Two init paths:
/// - **Primary**: pass `promptBuilders` directly for full control.
/// - **Convenience**: use the default assistant identity or override it; extras follow `promptBuilders[0]`.
public struct AIAgentProfile: Sendable {

    // MARK: - Core

    /// Fixed prompt configuration, evaluated in order during system prompt assembly.
    /// Runtime rule inputs should be installed in `AIAgent.context.promptBuilders`.
    /// PromptBuilder's closure capability remains available.
    public var promptBuilders: [PromptBuilder]

    // MARK: - Identity (convenience access)

    /// Resolved identity text from the convenience init (default or explicit override).
    /// Stored for logging/debugging; the actual prompt content lives in promptBuilders.
    public private(set) var identity: String

    // MARK: - Tool Prompts

    /// Decision rules keyed by the model-facing tool name, including any host namespace.
    /// Only offered tools contribute rules. An override replaces the built-in rule.
    /// Keep first-call inputs in the schema and follow-up details in the tool's usage guide.
    public var toolPrompts: [String: String]

    func toolInstructions(for offered: [any ToolProtocol]) -> SystemPrompt? {
        let rules = offered.compactMap { tool in
            toolPrompts[tool.name] ?? Self.defaultBuiltInToolPrompts[tool.name]
        }
        guard !offered.isEmpty else {
            return nil
        }
        let order = """
            Plan by dependencies and user-visible effects. Treat a list as flexible unless the order matters. \
            Batch independent reads in parallel. Wait for prerequisites, keep conflicting changes in order, \
            and honor explicit timing, visible stages and approval pauses. Prepare independent work early.
            """
        return SystemPrompt("# Using your tools\n\n" + ([order] + rules).joined(separator: "\n\n"), kind: .sharedRules)
    }

    // MARK: - Execution

    /// Execution and safety settings copied into each newly created session.
    public var executionPolicy: AIAgentExecutionPolicy

    /// Resolve from the active provider on every attempt, including model fallback.
    public var modelRequestTimeouts: @Sendable (_ baseURL: String) -> ModelRequestTimeouts = { _ in
        ModelRequestTimeouts()
    }

    /// Optional host execution boundary. Captured in the session's profile snapshot,
    /// inherited by delegated sessions, and never serialized into session storage.
    public var toolExecutionGate: (any ToolExecutionGate)?

    /// 宿主登记的权限类别与「哪次调用需要哪项权限」。nil 表示不使用权限卡，只按安全级别询问。
    public var toolPermissionPolicy: (any ToolPermissionPolicy)?

    /// 「始终允许」的设备级记录。测试可注入独立实例。
    public var permissionStore: AppAgentPermissionStore = .shared

    /// Publicly discoverable default loop budget.
    public static let defaultMaxIterations = AIAgentExecutionPolicy.defaultMaxIterations

    // 下面这些都是 `executionPolicy` 的单字段转发，为的是宿主可以只改一项而不必重建整份策略。
    // 策略字段是 `var`，所以每个 setter 只写自己那一格 —— 加字段时这里一行都不用动。
    // （早先它们各自重建整个 `AIAgentExecutionPolicy`，于是加一个字段要改五处。）

    /// Maximum LLMExecutor loop iterations per user turn. Default: 70.
    /// Includes model requests after tool execution, retries, and model fallbacks.
    public var maxIterations: Int {
        get {
            executionPolicy.maxIterations
        }
        set {
            executionPolicy.maxIterations = newValue
        }
    }

    /// Single tool execution timeout in seconds. Default: 60s.
    /// Tools waiting on the user (`ToolProtocol.waitsForUser`) are exempt.
    public var toolTimeout: TimeInterval {
        get {
            executionPolicy.toolTimeout
        }
        set {
            executionPolicy.toolTimeout = newValue
        }
    }

    /// 流式响应的空闲上界，秒。默认 25s，`<= 0` 关闭。见 `AIAgentExecutionPolicy.streamIdleTimeout`。
    public var streamIdleTimeout: TimeInterval {
        get {
            executionPolicy.streamIdleTimeout
        }
        set {
            executionPolicy.streamIdleTimeout = newValue
        }
    }

    /// Agent-wide cap on how many UTF-8 bytes one tool result may hand the model.
    /// Oversized results are truncated with a hint to narrow the query, so a single
    /// chatty call (a deep `ui_hierarchy`, an unfiltered `class_list`) cannot eat the
    /// context window. A tool raises its own ceiling via `ToolProtocol.outputMaxBytes`.
    /// Default: 8 KB.
    public var toolOutputMaxBytes: Int {
        get {
            executionPolicy.toolOutputMaxBytes
        }
        set {
            executionPolicy.toolOutputMaxBytes = newValue
        }
    }

    /// Whether the agent may change runtime state at all. `.readOnly` refuses every
    /// call whose per-call safety level is above `.safe` before it executes — the
    /// iOS stand-in for Codex's `sandbox_mode`. Ship read-only and open it up for
    /// debug builds or an explicit user opt-in. Default: `.allowed`.
    public var toolMutationPolicy: Tool.MutationPolicy {
        get {
            executionPolicy.toolMutationPolicy
        }
        set {
            executionPolicy.toolMutationPolicy = newValue
        }
    }

    // MARK: - Persistence

    /// Whether to auto-persist sessions after each completed agent run. Default: true.
    public var autoPersist: Bool {
        get {
            executionPolicy.autoPersist
        }
        set {
            executionPolicy.autoPersist = newValue
        }
    }

    // MARK: - Memory

    /// Memory system configuration.
    public var memoryConfig: MemoryConfig

    // MARK: - Built-in Tools

    /// Whether to register SDK built-in tools automatically (default: true).
    /// Set to false to fully customize the tool set.
    public var registerBuiltInTools: Bool

    /// Names of built-in tools to disable (e.g., ["clipboard", "haptic"]).
    public var disabledBuiltInTools: Set<String>

    /// Logical resources exposed through the unified `file` tool.
    public var fileResources: FileResourceRegistry

    // MARK: - Built-in Tool Prompt Defaults

    /// SDK default tool usage prompts for built-in tools.
    /// Host-app `toolPrompts` with the same key will override these.
    public static let defaultBuiltInToolPrompts: [String: String] = [
        "memory": """
            Remember durable corrections, preferences, environment facts and stable conventions proactively.
            Prioritize preferences over environment facts, then procedures. Never store task progress or temporary state.
            """,
        "todo": """
            Use a checklist when the user requests one or when tracking separate deliverables, decisions, or work to resume later.
            For one deliverable with a straightforward tool sequence, proceed directly. If using a checklist, combine status
            updates with related work when ordering allows. Keep at most one item in_progress.
            """,
        "clarify": """
            For group plans, account for each participant and their constraints, including the user when involved.
            Use the user's words first, then relevant current host context and read-only tools to fill gaps.
            Keep each person's preferences separate. State consequential assumptions when using a low-risk, reversible default.
            Ask one focused question if a missing detail materially affects the result and has no safe default.
            """,
        "file": """
            Read and search by default. Write or delete only when the resource allows it.
            Use reveal_path only when native integration needs a physical path.
            To deliver generated text, write it first, then export the verified file.
            """,
        "skill": """
            Use the local skill index to match the user's request. Load a matching name directly
            with op='load'. Use catalog/list to browse further. If the user selected a skill,
            its instructions are already supplied for this turn. Read linked files only as needed.
            Skills give task guidance within the current tool permissions.
            """,
        "delegate_task": """
            Delegate bounded analysis or research. Only the final text returns. The child has its own Workspace.
            Keep bulk writes and user-visible progress in the calling session. After a timeout, read back before retrying.
            Pass ALL relevant info via context — the sub-agent knows nothing about your conversation.
            """,
        "session": """
            Access AppAgent conversations only when needed. Do not preload other histories.
            Use lifecycle operations only when the user's request requires them.
            'delete' means archive; there is no permanent deletion via tools, and only the
            user can purge in the UI.
            """,
        "open_entry": """
            Open a product entry within the app. An entry may open one page or start a multi-page
            product flow. Call with no arguments to list available entries first.
            """,
        "app_ui": """
            When explaining how the app works, start with the user-visible behavior, then briefly explain
            what supplies the data and what controls the result in plain language. Do not ask for a job title.
            Match the depth to the current request and relevant follow-ups. Give requested fields or protocols
            directly. Include source code, class and method names only when requested or already in scope.
            """,
        "app_action": """
            List actions with no arguments if needed. Execute requested routine actions using the app's
            normal validation. Leave confirmation dialogs to the user.
            """,
        "workspace": """
            Honor the user's format and order. Keep simple answers in chat. Use Workspace for complex
            plans, multiple recommendations, comparisons and tasks that benefit from interactive choices.
            Use a host tool that presents the result in Workspace when it fits. For custom workflows,
            read real data and build H5 around what the user needs to compare, select or edit.
            New results start empty. To extend the selected result, set workspaceMode=continue on the first
            content-producing call and preserve relevant choices. Later writes share this turn’s result.

            For open-ended cleanup or organization, start with a read-only review. Make all groups and items
            browsable. Show editable suggestions and their effects. Leave deletions unchecked.
            Wait for approval of the specific changes before applying them. Fall back to chat for choices.

            For a ready result use trigger=now. For longer tasks use trigger=preview on a useful first
            view and wait for its receipt before slow work. Update in place. Respect a return to chat. Use fullscreen=true
            if controls would be covered. Keep the host visible after opening a requested app page.
            After delivery, give the conclusion and main reason in one or two
            sentences. Keep itemized details in Workspace unless requested. Mention the display button
            when needed. If delivery fails, provide the complete answer in chat.
            """,
        "screenshot": """
            Prefer reliable receipts or observed host state. Distinguish submission, page arrival and completion. \
            If the user requests a screenshot or material visual evidence is missing, ambiguous or conflicting, \
            inspect the relevant layer once. Use target workspace for its page and slot, app for host pages, \
            screen for the whole display. Do not infer a business outcome from appearance alone.
            """
    ]

    // MARK: - Primary Init

    /// Create a profile with explicit prompt builders. No default identity or environment is added.
    public init(
        promptBuilders: [PromptBuilder],
        toolPrompts: [String: String] = [:],
        maxIterations: Int = AIAgentExecutionPolicy.defaultMaxIterations,
        toolTimeout: TimeInterval = AIAgentExecutionPolicy.defaultToolTimeout,
        autoPersist: Bool = AIAgentExecutionPolicy.defaultAutoPersist,
        toolOutputMaxBytes: Int = AIAgentExecutionPolicy.defaultToolOutputMaxBytes,
        toolMutationPolicy: Tool.MutationPolicy = AIAgentExecutionPolicy.defaultToolMutationPolicy,
        toolExecutionGate: (any ToolExecutionGate)? = nil,
        toolPermissionPolicy: (any ToolPermissionPolicy)? = nil,
        memoryConfig: MemoryConfig = MemoryConfig(),
        registerBuiltInTools: Bool = true,
        disabledBuiltInTools: Set<String> = [],
        fileResources: FileResourceRegistry = FileResourceRegistry()
    ) {
        self.promptBuilders = promptBuilders
        self.identity = ""
        self.toolPrompts = toolPrompts
        self.toolExecutionGate = toolExecutionGate
        self.toolPermissionPolicy = toolPermissionPolicy
        self.executionPolicy = AIAgentExecutionPolicy(
            maxIterations: maxIterations,
            toolTimeout: toolTimeout,
            toolOutputMaxBytes: toolOutputMaxBytes,
            autoPersist: autoPersist,
            toolMutationPolicy: toolMutationPolicy
        )
        self.memoryConfig = memoryConfig
        self.registerBuiltInTools = registerBuiltInTools
        self.disabledBuiltInTools = disabledBuiltInTools
        self.fileResources = fileResources
    }

    // MARK: - Convenience Init

    /// Create a profile with a default assistant identity or a complete identity override.
    ///
    /// A nonempty `identity` is used verbatim and replaces the entire default identity.
    /// Otherwise, a short static identity is resolved
    /// once at initialization and wrapped as `promptBuilders[0]`, even when extras exist.
    /// This does not add per-message context or grant SDK runtime inspection access.
    ///
    /// - Parameters:
    ///   - assistantName: Default identity's name. Blank names fall back to "小蓝".
    ///   - additionalPromptBuilders: Appended after the resolved identity, in order.
    public init(
        identity: String = "",
        assistantName: String = "小蓝",
        additionalPromptBuilders: [PromptBuilder] = [],
        toolPrompts: [String: String] = [:],
        maxIterations: Int = AIAgentExecutionPolicy.defaultMaxIterations,
        toolTimeout: TimeInterval = AIAgentExecutionPolicy.defaultToolTimeout,
        autoPersist: Bool = AIAgentExecutionPolicy.defaultAutoPersist,
        toolOutputMaxBytes: Int = AIAgentExecutionPolicy.defaultToolOutputMaxBytes,
        toolMutationPolicy: Tool.MutationPolicy = AIAgentExecutionPolicy.defaultToolMutationPolicy,
        toolExecutionGate: (any ToolExecutionGate)? = nil,
        toolPermissionPolicy: (any ToolPermissionPolicy)? = nil,
        memoryConfig: MemoryConfig = MemoryConfig(),
        registerBuiltInTools: Bool = true,
        disabledBuiltInTools: Set<String> = [],
        fileResources: FileResourceRegistry = FileResourceRegistry()
    ) {
        let resolvedIdentity = identity.isEmpty
            ? Self.defaultIdentity(assistantName: assistantName)
            : identity
        var builders = [PromptBuilder("identity", prompt: resolvedIdentity)]
        builders.append(contentsOf: additionalPromptBuilders)

        self.init(
            promptBuilders: builders,
            toolPrompts: toolPrompts,
            maxIterations: maxIterations,
            toolTimeout: toolTimeout,
            autoPersist: autoPersist,
            toolOutputMaxBytes: toolOutputMaxBytes,
            toolMutationPolicy: toolMutationPolicy,
            toolExecutionGate: toolExecutionGate,
            toolPermissionPolicy: toolPermissionPolicy,
            memoryConfig: memoryConfig,
            registerBuiltInTools: registerBuiltInTools,
            disabledBuiltInTools: disabledBuiltInTools,
            fileResources: fileResources
        )
        self.identity = resolvedIdentity
    }

    // MARK: - Default Identity

    private static func defaultIdentity(assistantName: String) -> String {
        let name = nonBlankName(assistantName) ?? "小蓝"
        return """
            你是\(name)，由 AppAgent 提供的 AI 助手。
            通过当前实际可用的工具调用宿主提供的功能，不假定未提供的能力。
            AppAgent 可有多个对话会话；仅在相应会话工具可用时按需检索和管理，不预载其他会话历史。
            会话管理不扩大 SDK 运行时访问范围，仍须遵守工具范围与授权。
            """
    }

    private static func nonBlankName(_ value: String?) -> String? {
        guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !value.isEmpty else {
            return nil
        }
        return value
    }
}
