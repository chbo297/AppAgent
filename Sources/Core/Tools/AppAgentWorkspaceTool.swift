//
//  AppAgentWorkspaceTool.swift
//  AppAgent — 给模型用的工作区工具：本会话工作区的显隐和 H5 页面内容
//
//  只改执行它的那个会话的数据。后台会话也能改，切到它时界面才按数据刷新。
//  宿主工具负责操作原生插槽的业务内容。
//  SDK 自动注册纯 H5 工具；AgentUI 配置宿主后按 agent 更新插槽描述（`AppAgentWorkspaceSlot`）。
//

import Foundation

/// 宿主声明的一个插槽：名字给模型和数据用（`SessionWorkspace.slots` 的 key），说明给模型看。
public struct AppAgentWorkspaceSlot: Sendable, Equatable {
    /// 1-32 个小写字母、数字或下划线，例如 `map`。
    public let name: String

    /// 用一两句话说明适合展示的结果和负责展示的工具。布局与绑定细节放在 designGuide。
    public let summary: String

    /// 这个插槽显示时，盖在上面的 H5 该怎么设计（布局、交互、与插槽视图的配合）。
    /// 在模型读取此插槽的手册时提供。nil 表示没有额外要求。
    public let designGuide: String?

    /// Opt in to a single rectangular DOM anchor. Without an anchor the view fills the canvas.
    public let supportsDOMAnchor: Bool

    /// Names and payload descriptions shared by generated pages and the host allowlist.
    public let commands: [String: String]
    public let events: [String: String]

    /// Only the host can opt declared batch commands into a larger request budget.
    private let bulkCommands: Set<String>
    static let defaultArgumentKiB = 16
    static let bulkArgumentKiB = 2048

    public func argumentByteLimit(for command: String) -> Int {
        (bulkCommands.contains(command) ? Self.bulkArgumentKiB : Self.defaultArgumentKiB) * 1024
    }

    /// 详情按需读取，命令和事件仍属于同一插槽。分组不改变权限和绑定。
    public struct Topic: Sendable, Equatable {
        let title: String
        let detail: String
        let commands: [String: String]
        let events: [String: String]

        public init(_ title: String, detail: String, commands: [String: String] = [:], events: [String: String] = [:]) {
            self.title = title
            self.detail = detail
            self.commands = commands
            self.events = events
        }

        func guide(for slot: AppAgentWorkspaceSlot) -> String {
            var lines = [detail]
            for key in commands.keys.sorted() {
                let budget = slot.bulkCommands.contains(key) ? " (up to \(bulkArgumentKiB) KiB)" : ""
                lines.append("Command \(key)\(budget): " + (commands[key] ?? ""))
            }
            for key in events.keys.sorted() {
                lines.append("Event \(key): " + (events[key] ?? ""))
            }
            return lines.joined(separator: "\n")
        }
    }

    let overview: Topic
    let topics: [String: Topic]

    public init(name: String, summary: String, designGuide: String? = nil, supportsDOMAnchor: Bool = false,
                commands: [String: String] = [:], events: [String: String] = [:], topics: [String: Topic] = [:],
                bulkCommands: Set<String> = []) {
        overview = Topic(summary, detail: "", commands: commands, events: events)
        self.topics = topics.filter { key, _ in
            SessionWorkspaceLimits.isValidSlotName(key)
        }
        var allCommands = commands
        var allEvents = events
        for key in self.topics.keys.sorted() {
            guard let topic = self.topics[key] else {
                continue
            }
            allCommands.merge(topic.commands) { existing, _ in
                existing
            }
            allEvents.merge(topic.events) { existing, _ in
                existing
            }
        }
        self.bulkCommands = bulkCommands.intersection(allCommands.keys)
        self.commands = allCommands
        self.events = allEvents
        self.name = name
        self.summary = summary
        self.designGuide = designGuide
        self.supportsDOMAnchor = supportsDOMAnchor
    }
}

/// 当前会话中用户要查看的界面。切换时保留对话面板的档位。
public enum AppAgentViewTarget: String, Sendable {
    case workspace
    case chatPanel
}

public enum AppAgentViewSwitchError: String, Error, Sendable {
    case notForeground = "not_foreground"
    case noContent = "no_content"
    case unavailable
}

public struct AppAgentWorkspaceTool: WorkspaceContentTool, SessionUIBoundTool {
    public func writesWorkspace(for arguments: [String: JSONValue]) -> Bool {
        !["read", "list", "verify"].contains(arguments["op"]?.stringValue ?? "")
    }

    public let name = "workspace"
    public let description: String
    public let usageGuide: String?
    public let parameters: Tool.Schema
    public let group = "app-workspace"
    public let outputMaxBytes: Int? = 32 * 1024
    public let safetyLevel: Tool.SafetyLevel = .moderate

    static let operations = ["list", "open", "create", "duplicate", "set_data", "read", "verify", "write", "edit", "delete_files", "set_state", "clear_h5", "show_layer", "hide_layer", "switch_view"]

    /// 原始不可变元数据；重配只换 slots，不从合成后的 usageGuide 反向解析宿主说明。
    let slots: [AppAgentWorkspaceSlot]
    let hostGuide: String?
    let hostTopics: [String: String]
    private let slotNames: [String]
    let guides: [String: String]

    /// - Parameters:
    ///   - slots: 宿主提供的插槽，通常就是 `AppAgentWorkspaceHost.workspaceSlots`；空表示只有 H5 层。
    ///   - hostGuide: 接在通用用法后面的宿主补充说明（`hostApp.invoke` 可调的动作、示例等）。
    ///   - hostTopics: 按需读取的宿主页面手册，不注册插槽或开放页面权限。
    public init(slots: [AppAgentWorkspaceSlot] = [], hostGuide: String? = nil, hostTopics: [String: String] = [:]) {
        let slots = Self.validatedSlots(slots)
        self.slots = slots
        self.hostGuide = hostGuide
        self.hostTopics = hostTopics
        var description = """
            Edit selected content by default. Before writing, create for an unrelated task, open by turn to revisit, duplicate for an independent copy.
            Change existing inputs and selections via set_state (state for H5, shared for bound fields). Preserve existing controls. Edit files only to change authored content or capabilities.
            For H5 read guide=h5. Batch missing topics with guides and pair with independent lookups.
            """
        if !slots.isEmpty {
            description += "\nUse write(target=<slot>) for a native view alone or include files to add H5. Read guide=<slot> for layout and interaction."
            description += "\nNative slots:"
            for slot in slots {
                description += "\n- \(slot.name): \(slot.summary)"
            }
        }
        self.description = description
        let slotNames = slots.map(\.name)
        self.slotNames = slotNames
        var guides = Self.h5Guides
        if let hostGuide, !hostGuide.isEmpty {
            guides["h5"]?.append("\n\n" + hostGuide)
        }
        for key in hostTopics.keys.sorted() where SessionWorkspaceLimits.isValidSlotName(key) {
            let name = "h5.host." + key
            guides["h5"]?.append("\n[guide=\(name)]")
            guides[name] = hostTopics[key]
        }
        for slot in slots {
            var guide = slot.summary
            if slot.supportsDOMAnchor {
                guide += """

                Use write(target=\(slot.name), files=…) to show H5 over this full-page view. An optional anchor only sets its frame:
                <div data-appagent-slot="\(slot.name)" style="height:40vh"></div>
                Keep the anchor, its ancestors (including html and body) and the slot area transparent.
                Put backgrounds on panels only. Keep scrollable controls outside for native gestures.
                Touch pass-through does not prove visibility. Check a workspace screenshot if overlays may hide the slot.
                Only axis-aligned rectangles are supported. Hidden, empty, duplicate or mismatched anchors
                hide the view. Inspect live.touch.slotLayout for the frame and visible clip.
                """
            }
            if !slot.commands.isEmpty && !slot.events.isEmpty {
                guide += "\nFor shared items, link selection both ways by stable ID. Keep independent controls separate."
            }
            if !slot.commands.isEmpty || !slot.events.isEmpty {
                guide += "\nUse appAgent.workspace.slot('\(slot.name)').invoke(name, args) returning {ok,result|error}, "
                    + "and .on(name, payload => ...) returning an unsubscribe function."
                    + " Slot arguments default to \(AppAgentWorkspaceSlot.defaultArgumentKiB) KiB unless marked otherwise."
                    + " Coalesce repeated updates and serialize calls by default."
                guide += slot.overview.guide(for: slot)
            }
            if let design = slot.designGuide, !design.isEmpty {
                guide += "\n" + design
            }
            for key in slot.topics.keys.sorted() {
                guard let topic = slot.topics[key] else {
                    continue
                }
                let name = slot.name + "." + key
                guide += "\n" + topic.title + " [guide=\(name)]"
                guides[name] = topic.guide(for: slot)
            }
            guides[slot.name] = guide
        }
        self.guides = guides
        usageGuide = """
            onScreen reports current visibility. Preserve user choices on updates.
            Submit host data changes only on explicit request via hostApp.requestChanges and check receipts.
            """
        parameters = Tool.Schema(properties: [
            "op": .string(description: "verify checks H5 interactions. switch_view to chat expands chat only. hide_layer without target hides Workspace.", enumValues: Self.operations),
            "version": .string(description: "open or duplicate an exact version from list, instead of turn."),
            "turn": .integer(description: "open or duplicate a version by turn from list.", minimum: 1),
            "layout": .array(description: "write: ordered native layers {type:fill|stack|overlay|anchor|sheet,slot} or {type:floating,id,buttons:[{icon or text,action:slot.command}]}. aa_h5 is the built-in document. Sheet detents are fractions. sheet.follow=false keeps underlying views stationary on drag.", items: .object(), maxItems: 48),
            "slots": .object(description: "write: instance id to registered native slot type. Omit for H5 alone."),
            "stateSchema": .object(description: "write: shared key to {fallback,options}. Unsupported values stay stored but inactive."),
            "shared": .object(description: "write/set_state: small shared strings or null. workspace.shared and setShared(key,value)."),
            "cacheKeys": .object(description: "write: data name to shared input names, e.g. {result:['choice']}. Cache per Item. Changing inputs restores matching data or clears it. H5 can call workspace.setCachedData(name,stringOrNull,workspace.shared)."),
            "bindings": .object(description: "write: slot id to list of data keys it consumes."),
            "data": .object(description: "write/set_data: business strings, null removes. Read via workspace.data and appagent:data."),
            "guide": .string(description: "read instead of path.", enumValues: guides.keys.sorted()),
            "guides": .array(description: "read 1–8 guide names together.", items: .string()),
            "steps": .array(description: "DOM checks. Run live measure steps in a separate verify call with only action and target. See h5.verify.",
                            items: .object(), maxItems: 8),
            "path": .string(description: "Read or edit. Edit defaults to index.html."),
            "offset": .integer(description: "Resume read at nextOffset.", minimum: 0),
            "edits": .array(description: "Atomic ordered edits. Each old must match once.",
                            items: .object(properties: ["path": .string(), "old": .string(), "new": .string()],
                                           required: ["old", "new"]), maxItems: 32),
            "files": .object(description: "Relative paths to text. Entry index.html."),
            "title": .string(description: "create/write: page title."),
            "replace_all": .boolean(description: "Write removes unlisted files."),
            "old": .string(description: "Unique match."),
            "new": .string(description: "Replacement."),
            "paths": .array(description: "delete_files: files to remove.", items: .string()),
            "state": .object(description: "write/set_state: string values, null deletes."),
            "target": .string(description: "write: registered slot or instance ID. show_layer/hide_layer: h5, slot instance or workspace (default). switch_view: workspace/chatPanel."),
            "trigger": .string(description: "now displays, preview shows progress. switch_view defaults to button for workspace (attach only). chatPanel requires now.",
                               enumValues: ["button", "now", "preview"]),
            "fullscreen": .boolean(description: "Collapse input on immediate or preview display.")
        ], required: ["op"])
    }

    /// UI 层安装的实况上报：返回当前可见工作区的 touch / loadFailure / scriptErrors。
    /// 由 `AgentWorkspaceUI` 启动时安装（Core 不引用 UI，界面只回接这一个 hook）；
    /// 未安装（无 UI、后台或 macOS）时结果里没有 `live`。
    @MainActor public static var liveReporter: ((AISession) -> JSONValue?)?

    @MainActor static var verifyInteractions: (@MainActor @Sendable (AISession, [JSONValue]) async throws -> JSONValue)?

    @MainActor static var switchView: ((AppAgentViewTarget, AISession, Bool) throws -> Void)?

    /// 不可变的 agent 级工具覆盖，只包含描述，不持有 UI、宿主或 Session 数据。
    /// Core 在创建/恢复/重装工具，以及模型清单合并之后调用本方法。
    /// 不回写共享 registry，也不丢弃宿主已注册的手册；策略过滤和显式禁用不能被覆盖绕过。
    static func configuredTools(
        _ tools: [String: any ToolProtocol],
        for agent: AIAgent?,
        policies: [ToolCentral.ToolPolicy]
    ) -> [String: any ToolProtocol] {
        guard let original = tools["workspace"] as? AppAgentWorkspaceTool else {
            return tools
        }
        var result = tools
        let configured: AppAgentWorkspaceTool
        if let override = agent?.workspaceToolOverride {
            configured = AppAgentWorkspaceTool(slots: override.slots, hostGuide: override.hostGuide ?? original.hostGuide,
                                               hostTopics: override.hostTopics.isEmpty ? original.hostTopics : override.hostTopics)
        } else {
            configured = original
        }
        let surviving = ToolCentral.ToolPolicy.apply(
            policies, to: Set([configured.name]), groupOf: { _ in
                configured.group
            }
        )
        if !surviving.contains(configured.name) {
            result.removeValue(forKey: configured.name)
        } else {
            result[configured.name] = configured
        }
        return result
    }

    /// 同一份校验用于 UI 注册和工具 schema；拒绝保留关键字 h5、非法名与重名。
    static func validatedSlots(_ slots: [AppAgentWorkspaceSlot]) -> [AppAgentWorkspaceSlot] {
        var seen: Set<String> = []
        return slots.filter { slot in
            slot.name != "h5" && slot.name != "aa_h5" && SessionWorkspaceLimits.isValidSlotName(slot.name)
                && seen.insert(slot.name).inserted
        }
    }

    public func safetyLevel(for arguments: [String: JSONValue]) -> Tool.SafetyLevel {
        switch arguments["op"]?.stringValue {
        case "read", "list", "verify", "switch_view":
            return .safe
        default:
            return .moderate
        }
    }

    public func usesSessionUI(arguments: [String: JSONValue]) -> Bool {
        guard ["now", "preview"].contains(arguments["trigger"]?.stringValue ?? ""), let op = arguments["op"]?.stringValue else {
            return false
        }
        return ["switch_view", "write", "show_layer"].contains(op)
    }

    public func execute(arguments: [String: JSONValue], session: AISession) async throws -> Tool.Output {
        let op = arguments["op"]?.stringValue ?? ""
        guard Self.operations.contains(op) else {
            return .error("unknown workspace operation")
        }
        if op == "list" { return .json(session.workspaceCatalog()) }
        if ["create", "open", "duplicate"].contains(op) {
            let turn = arguments["turn"]?.numberValue.flatMap(Int.init(exactly:))
            let version = arguments["version"]?.stringValue
            guard arguments.keys.allSatisfy({ ["op", "turn", "version"].contains($0) || (op == "create" && $0 == "title") }),
                  arguments["title"] == nil || arguments["title"]?.stringValue != nil,
                  arguments["version"] == nil || (version != nil && turn == nil && op != "create"),
                  arguments["turn"] == nil || (turn != nil && op != "create") else {
                return .error("Choose the target in a separate call before writing")
            }
            do {
                try session.prepareWorkspace(op, turn: turn, version: version, title: arguments["title"]?.stringValue)
                return .text("Target ready. Subsequent edits apply to this workspace.")
            } catch { return .error(error.localizedDescription) }
        }
        if let batch = arguments["guides"] {
            guard op == "read", arguments.count == 2, let names = batch.arrayValue, (1...8).contains(names.count) else {
                return .error("Use read with 1–8 guides only.")
            }
            var seen = Set<String>()
            var sections: [String] = []
            var bytes = 0
            for name in names {
                guard let key = name.stringValue, let body = guides[key] else {
                    return .error("Use listed guide names only.")
                }
                if seen.insert(key).inserted {
                    let section = "[\(key)]\n\(body)"
                    bytes += section.utf8.count + (sections.isEmpty ? 0 : 2)
                    guard bytes <= 24 * 1024 else {
                        return .error("Guides exceed 24 KiB. Read fewer topics together.")
                    }
                    sections.append(section)
                }
            }
            return .text(sections.joined(separator: "\n\n"))
        }
        if let requested = arguments["guide"] {
            guard op == "read", arguments.count == 2, let name = requested.stringValue, let guide = guides[name] else {
                return .error("Use read with a listed guide only.")
            }
            return .text(guide)
        }
        let fullscreen = arguments["fullscreen"] == .bool(true)
        let trigger = arguments["trigger"]?.stringValue
        let switchesImmediately = trigger == "now" || trigger == "preview"
        let revealLayout = (op == "write" || op == "show_layer") && switchesImmediately
        let binding = revealLayout || (op == "switch_view" && switchesImmediately)
            ? await SessionUIOperationBinding.originating(for: self, session: session) : nil
        if fullscreen && !revealLayout {
            guard op == "switch_view", arguments["target"]?.stringValue == "workspace",
                  switchesImmediately else {
                return .error("fullscreen requires trigger now or preview on write, show_layer or switch_view to workspace")
            }
        }
        let checking = op == "verify" || arguments["steps"] != nil
        if checking {
            guard ["verify", "write", "edit"].contains(op), let steps = arguments["steps"]?.arrayValue, (1...8).contains(steps.count),
                  let data = try? JSONEncoder().encode(steps), data.count <= 8192 else {
                return .error("verify, write or edit accepts 1–8 steps (8 KiB total)")
            }
        }
        if let steps = arguments["steps"]?.arrayValue, steps.contains(where: {
            $0["action"]?.stringValue == "measure"
        }) {
            guard op == "verify", steps.allSatisfy({ step in
                step["action"]?.stringValue == "measure"
            }) else {
                return .error("Run live measure steps in a separate verify call from DOM checks.")
            }
            guard steps.allSatisfy({ step in
                step.objectValue?.count == 2 && step["target"]?.stringValue?.isEmpty == false
            }) else {
                return .error(#"Each measure step takes only action and target, e.g. {"action":"measure","target":".row"}."#)
            }
        }
        if op == "verify", let steps = arguments["steps"]?.arrayValue {
            guard let verify = await Self.verifyInteractions else {
                return .error("Workspace H5 preview unavailable")
            }
            do {
                return .json(try await verify(session, steps))
            } catch {
                return .error(error.localizedDescription)
            }
        }
        if op == "switch_view" {
            guard let target = AppAgentViewTarget(rawValue: arguments["target"]?.stringValue ?? "") else {
                return .error("switch_view requires target workspace or chatPanel")
            }
            // Missing intent to take focus only permits attaching content. Reject malformed triggers.
            switch trigger {
            case "button" where target == .workspace,
                 nil where target == .workspace && arguments["trigger"] == nil:
                guard session.workspace.hasContent else {
                    return .error(AppAgentViewSwitchError.noContent.rawValue)
                }
                guard session.offerWorkspaceForCurrentTurn(preserveHidden: trigger == nil) else {
                    return .error("no active reply")
                }
                return .text("This reply will have a button to select its Workspace content")
            case "now", "preview":
                guard target == .workspace || trigger == "now" else {
                    return .error("trigger preview requires target workspace")
                }
                if let error = try await switchForegroundView(target, binding: binding, arguments: arguments, fullscreen: fullscreen) {
                    return .error(error)
                }
                if target == .workspace {
                    _ = session.offerWorkspaceForCurrentTurn()
                }
                return .text(target.rawValue)
            default:
                return .error(target == .chatPanel ? "chatPanel requires trigger now" : "workspace accepts trigger now, preview or button")
            }
        }
        if op == "read", let path = arguments["path"]?.stringValue {
            guard let text = session.workspace.h5.files[path] else {
                return .error("no file at \(path)")
            }
            // 按 Unicode 标量分页，按实际 JSON 转义预留字节。长行也能无损续读。
            let scalars = text.unicodeScalars
            let offset = arguments["offset"] ?? .number(0)
            guard let start = offset.numberValue.flatMap(Int.init(exactly:)), start >= 0,
                  let first = scalars.index(scalars.startIndex, offsetBy: start, limitedBy: scalars.endIndex) else {
                return .error("Invalid file offset")
            }
            var end = first
            var next = start
            var bytes = 0
            while end < scalars.endIndex {
                let scalar = scalars[end]
                bytes += scalar.value < 32 ? 6 : (scalar == "\"" || scalar == "\\" || scalar == "/" ? 2 : scalar.utf8.count)
                if bytes > 24 * 1024 {
                    break
                }
                next += 1
                scalars.formIndex(after: &end)
            }
            var result: [String: JSONValue] = ["path": .string(path), "text": .string(String(scalars[first..<end]))]
            if end < scalars.endIndex {
                result["nextOffset"] = .number(Double(next))
            }
            return .json(.object(result))
        }
        var previewError: String?
        var offersWorkspace = false
        if op != "read" {
            // 重配与工具表刷新之间的短窗口也只读所属 agent 的元数据，不查询 UI。
            let configured = session.agentMask?.agent?.workspaceToolOverride ?? self
            let changesVisibility = op == "show_layer" || op == "hide_layer"
            var mutation = arguments
            // 整体显隐和 switch_view 共用 workspace 名称，已注册的同名插槽优先。
            if changesVisibility, arguments["target"] == .string("workspace"), !configured.slotNames.contains("workspace") {
                mutation.removeValue(forKey: "target")
            }
            do {
                let written = op == "write" || op == "set_data" ? Set(mutation["data"]?.objectValue?.keys.map { $0 } ?? []) : []
                let updated = try session.updateWorkspace(writing: written) { workspace in
                    try Task.checkCancellation()
                    if op == "set_data" || (op == "write" && mutation["data"] != nil) {
                        guard case .object(let values)? = mutation["data"] else {
                            throw SessionWorkspaceError("data must be an object")
                        }
                        for (key, value) in values {
                            guard value == .null || value.stringValue != nil else {
                                throw SessionWorkspaceError("data values must be strings or null")
                            }
                            workspace.data[key] = value.stringValue
                        }
                    }
                    if op != "set_data" {
                        try configured.apply(op, arguments: mutation, to: &workspace)
                    }
                }
                if changesVisibility && mutation["target"] == nil {
                    session.setWorkspaceVisibilityPreference(op == "show_layer")
                }
                if ["show_layer", "write", "edit", "set_state"].contains(op), updated.hasContent {
                    offersWorkspace = session.offerWorkspaceForCurrentTurn()
                }
                if revealLayout {
                    // 写入成功与前台切换是两个结果；后台会话保留已提交的文件。
                    previewError = try await switchForegroundView(.workspace, binding: binding, arguments: arguments, fullscreen: fullscreen)
                }
                // 文件和状态提交即完成。WebView 在通知后异步加载，此刻的诊断可能属于上一个文档。
                if !changesVisibility {
                    let binding = session.uiBinding
                    let onScreen = session.isEditingDisplayedWorkspace && binding?.isWorkspaceVisible == true
                    let receipt = Self.overview(revealLayout ? session.workspace : updated, onScreen: onScreen,
                                                chatExpanded: binding?.isChatPanelExpanded, offersWorkspace: offersWorkspace,
                                                previewError: previewError, compact: op == "edit" || op == "write")
                    guard var fields = receipt.objectValue else {
                        return .json(receipt)
                    }
                    guard let steps = arguments["steps"]?.arrayValue else {
                        if (op == "write" || op == "edit"), onScreen, updated.h5.isShown,
                           let verify = await Self.verifyInteractions, session.workspace.h5 == updated.h5,
                           let report = try? await verify(session, []) {
                            fields["layoutWarnings"] = report.objectValue?["layoutWarnings"]
                            if op == "write" {
                                fields["componentHints"] = report.objectValue?["componentHints"]
                            }
                            fields["unsupportedActions"] = report.objectValue?["unsupportedActions"]
                            return .json(.object(fields))
                        }
                        return .json(receipt)
                    }

                    // 写入已提交。验证不触发回滚，避免调用方重复写入或覆盖用户刚做的修改。
                    fields["saved"] = .bool(true)
                    do {
                        guard let verify = await Self.verifyInteractions, session.workspace.h5 == updated.h5 else {
                            throw SessionWorkspaceError("Page changed or verifier unavailable")
                        }
                        fields["verification"] = try await verify(session, steps)
                    } catch {
                        fields["verification"] = .object(["passed": .bool(false), "error": .string(error.localizedDescription)])
                    }
                    return .json(.object(fields))
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                return .error(error.localizedDescription)
            }
        }
        let live = await MainActor.run {
            session.isEditingDisplayedWorkspace ? Self.liveReporter?(session) : nil
        }
        return .json(Self.overview(session.workspace, onScreen: live != nil,
                                   chatExpanded: session.uiBinding?.isChatPanelExpanded, offersWorkspace: offersWorkspace,
                                   previewError: previewError, live: live))
    }

    private func switchForegroundView(
        _ target: AppAgentViewTarget, binding: SessionUIOperationBinding?, arguments: [String: JSONValue], fullscreen: Bool
    ) async throws -> String? {
        do {
            try Task.checkCancellation()
            guard let binding else { return AppAgentViewSwitchError.notForeground.rawValue }
            let switched = try await binding.commit(self, arguments: arguments) {
                guard let switchView = Self.switchView else { return false }
                if target == .workspace { binding.session.previewPreparedWorkspace() }
                guard binding.session.isEditingDisplayedWorkspace else { return false }
                try switchView(target, binding.session, fullscreen)
                return true
            }
            return switched == true ? nil : AppAgentViewSwitchError.notForeground.rawValue
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as AppAgentViewSwitchError {
            return error.rawValue
        } catch {
            return error.localizedDescription
        }
    }

    private func applyState(_ state: JSONValue?, to workspace: inout SessionWorkspace) throws {
        guard case .object(let values)? = state else {
            throw SessionWorkspaceError("state must be an object")
        }
        for (key, value) in values {
            if value == .null {
                workspace.h5.state.removeValue(forKey: key)
            } else if let text = value.stringValue {
                workspace.h5.state[key] = text
            } else {
                throw SessionWorkspaceError("state values must be strings or null; JSON.stringify objects first")
            }
        }
    }

    private func setLayer(_ target: String?, shown: Bool, in workspace: inout SessionWorkspace) throws {
        switch target {
        case nil:
            workspace.isShown = shown
        case "h5"?:
            workspace.h5.isShown = shown
        case let name? where slotNames.contains(workspace.slotTypes[name] ?? name):
            if shown && workspace.layout.isEmpty {
                for other in workspace.slots.keys where other != name {
                    workspace.slots[other]?.isShown = false
                }
            }
            var slot = workspace.slots[name] ?? SessionWorkspace.Slot()
            slot.isShown = shown
            workspace.slots[name] = slot
        case let name?:
            throw SessionWorkspaceError("unknown target \(name); use h5, a slot name, or omit target")
        }
    }

    private func apply(_ op: String, arguments: [String: JSONValue], to workspace: inout SessionWorkspace) throws {
        func decode<T: Decodable>(_ key: String, _ type: T.Type) throws -> T {
            do { return try JSONDecoder().decode(type, from: JSONEncoder().encode(arguments[key])) }
            catch { throw SessionWorkspaceError("Invalid \(key): \(error)") }
        }
        if op == "write" || op == "set_state", let fields = arguments["shared"]?.objectValue {
            for (key, value) in fields {
                guard value == .null || value.stringValue != nil else { throw SessionWorkspaceError("Expected a shared string") }
                workspace.shared[key] = value.stringValue
            }
        }
        switch op {
        case "write":
            if arguments["stateSchema"] != nil { workspace.stateSchema = try decode("stateSchema", [String: WorkspaceStateField].self) }
            if arguments["cacheKeys"] != nil { workspace.cacheKeys = try decode("cacheKeys", [String: [String]].self) }
            if arguments["bindings"] != nil { workspace.bindingKeys = try decode("bindings", [String: [String]].self) }
            if arguments["slots"] != nil {
                let types = try decode("slots", [String: String].self)
                guard types.values.allSatisfy(slotNames.contains), types.keys.allSatisfy({ id in
                    !["aa_h5", "h5", "workspace", "chatPanel"].contains(id) && (!slotNames.contains(id) || types[id] == id)
                }) else {
                    throw SessionWorkspaceError("Use only registered native slot types")
                }
                workspace.removeLayout(for: Set(workspace.slots.keys).subtracting(types.keys))
                workspace.slotTypes = types.filter { $0.key != $0.value }
                workspace.slots = workspace.slots.filter { types[$0.key] != nil }
                for id in types.keys { workspace.slots[id, default: .init()].isShown = true }
            }
            if arguments["layout"] != nil {
                workspace.layout = try decode("layout", [WorkspaceLayoutElement].self)
            }
            if arguments["files"] == nil, arguments["target"] == nil, workspace.hasContent,
               ["layout", "slots", "stateSchema", "cacheKeys", "bindings"].contains(where: { arguments[$0] != nil }) {
                if let state = arguments["state"] { try applyState(state, to: &workspace) }
                if let title = arguments["title"]?.stringValue { workspace.title = title }
                return
            }
            if arguments["files"] == nil, let name = arguments["target"]?.stringValue, slotNames.contains(workspace.slotTypes[name] ?? name) {
                guard arguments["state"] == nil, arguments["steps"] == nil, arguments["replace_all"] == nil else {
                    throw SessionWorkspaceError("H5 options require files")
                }
                try setLayer(name, shown: true, in: &workspace)
                workspace.h5.isShown = false
                workspace.title = arguments["title"]?.stringValue ?? workspace.title
                return
            }
            guard case .object(let raw)? = arguments["files"] else {
                throw SessionWorkspaceError("write requires files or a native slot target")
            }
            var files: [String: String] = arguments["replace_all"] == .bool(true) ? [:] : workspace.h5.files
            for (path, value) in raw {
                guard let text = value.stringValue else {
                    throw SessionWorkspaceError("files values must be text")
                }
                files[path] = text
            }
            workspace.h5.files = files
            if let target = arguments["target"] {
                guard let layer = target.stringValue else {
                    throw SessionWorkspaceError("write target must be h5 or a slot name")
                }
                workspace.h5.isShown = true
                try setLayer(layer, shown: true, in: &workspace)
            }
            if let state = arguments["state"] {
                try applyState(state, to: &workspace)
            }
            if let title = arguments["title"]?.stringValue {
                workspace.title = title
            }
        case "edit":
            let changes: [JSONValue]
            if let batch = arguments["edits"] {
                guard let values = batch.arrayValue, (1...32).contains(values.count),
                      arguments["old"] == nil, arguments["new"] == nil else {
                    throw SessionWorkspaceError("Use edits (1–32 replacements) or old/new, not both")
                }
                changes = values
            } else {
                changes = [.object(arguments)]
            }
            for (index, change) in changes.enumerated() {
                try Task.checkCancellation()
                guard let path = (change["path"] ?? arguments["path"] ?? .string("index.html")).stringValue,
                      let old = change["old"]?.stringValue, !old.isEmpty,
                      let new = change["new"]?.stringValue else {
                    throw SessionWorkspaceError("Edit \(index + 1) needs path, old and new")
                }
                guard let text = workspace.h5.files[path] else {
                    throw SessionWorkspaceError("no file at \(path)")
                }
                guard let range = text.range(of: old, options: .literal),
                      text.range(of: old, options: [.backwards, .literal]) == range else {
                    throw SessionWorkspaceError("Edit \(index + 1) in \(path) needs one exact match. Nothing saved.")
                }
                workspace.h5.files[path] = text.replacingCharacters(in: range, with: new)
            }
        case "delete_files":
            guard let paths = arguments["paths"]?.arrayValue, !paths.isEmpty,
                  paths.allSatisfy({ path in
                      path.stringValue?.isEmpty == false
                  }) else {
                throw SessionWorkspaceError("delete_files requires nonempty paths.")
            }
            for path in paths.compactMap(\.stringValue) {
                workspace.h5.files.removeValue(forKey: path)
            }
            if workspace.h5.files["index.html"] == nil { workspace.removeLayout(for: ["aa_h5"]) }
        case "set_state":
            if arguments["state"] == nil, arguments["shared"] != nil { return }
            try applyState(arguments["state"], to: &workspace)
        case "clear_h5":
            guard arguments.count == 1 else {
                throw SessionWorkspaceError("clear_h5 resets all H5 files, state and title. Use delete_files with paths for individual files.")
            }
            workspace.removeLayout(for: ["aa_h5"])
            workspace.h5 = SessionWorkspace.H5()
            workspace.title = ""
        case "show_layer", "hide_layer":
            let shown = op == "show_layer"
            try setLayer(arguments["target"]?.stringValue, shown: shown, in: &workspace)
            if shown, !workspace.hasContent {
                throw SessionWorkspaceError("nothing to show yet: write index.html and show h5, or show a slot")
            }
        default:
            break
        }
    }

    /// 给模型的概览：文件只列路径和大小，插槽状态只列 key（宿主的数据，由宿主工具读）。
    private static func overview(_ workspace: SessionWorkspace, onScreen: Bool, chatExpanded: Bool?,
                                 offersWorkspace: Bool,
                                 previewError: String? = nil, live: JSONValue? = nil, compact: Bool = false) -> JSONValue {
        let files = workspace.h5.files.keys.sorted().map { path in
            JSONValue.object([
                "path": .string(path),
                "bytes": .number(Double(workspace.h5.files[path]?.utf8.count ?? 0))
            ])
        }
        var result: [String: JSONValue] = [
            "shown": .bool(workspace.isShown),
            "onScreen": .bool(onScreen),
            "focused": .bool(onScreen && chatExpanded == false),
            "title": .string(workspace.title),
            "h5": .object(["shown": .bool(workspace.h5.isShown), "files": .array(files)])
        ]
        if compact, let slot = workspace.shownSlot {
            result["selectedSlot"] = .string(slot)
            if !workspace.isShown {
                result["display"] = .string("Selected but hidden. To present, use show_layer with trigger preview or now.")
            }
        }
        if !compact {
            result["h5"] = .object([
                "shown": .bool(workspace.h5.isShown), "files": .array(files),
                "state": .object(workspace.h5.state.mapValues(JSONValue.string))
            ])
            result["shared"] = .object(workspace.shared.mapValues(JSONValue.string))
            if !workspace.slotTypes.isEmpty { result["slotTypes"] = .object(workspace.slotTypes.mapValues(JSONValue.string)) }
            if !workspace.bindingKeys.isEmpty {
                result["bindings"] = .object(workspace.bindingKeys.mapValues { .array($0.map(JSONValue.string)) })
            }
            if !workspace.cacheKeys.isEmpty {
                result["cacheKeys"] = .object(workspace.cacheKeys.mapValues { .array($0.map(JSONValue.string)) })
            }
            if let bytes = try? JSONEncoder().encode(workspace.stateSchema), !workspace.stateSchema.isEmpty {
                result["stateSchema"] = try? JSONDecoder().decode(JSONValue.self, from: bytes)
            }
            if let bytes = try? JSONEncoder().encode(workspace.layout) {
                result["layout"] = try? JSONDecoder().decode(JSONValue.self, from: bytes)
            }
            result["data"] = .object(workspace.data.mapValues(JSONValue.string))
            result["slots"] = .object(workspace.slots.mapValues { slot in
                .object([
                    "shown": .bool(slot.isShown),
                    "contentKeys": .array(slot.content.keys.sorted().map(JSONValue.string)),
                    "stateKeys": .array(slot.state.keys.sorted().map(JSONValue.string))
                ])
            })
        }
        if let previewError {
            result["previewError"] = .string(previewError)
        }
        if offersWorkspace {
            result["reply"] = .string("Your completed answer will have a button to select its Workspace content. "
                + "When the result is ready, give the conclusion and its main reason in chat.")
        }
        if let live {
            result["live"] = live
        }
        return .object(result)
    }
}
