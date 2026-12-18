//
//  AppAgentWorkspaceTool.swift
//  AppAgent — 给模型用的工作区工具：本会话工作区的显隐和 H5 页面内容
//
//  只改执行它的那个会话的数据。后台会话也能改，切到它时界面才按数据刷新。
//  插槽里的内容（宿主视图，例如百度地图的子图区）由宿主自己的工具操作。
//  SDK 自动注册纯 H5 工具；AgentUI 配置宿主后按 agent 更新插槽描述（`AppAgentWorkspaceSlot`）。
//

import Foundation

/// 宿主声明的一个插槽：名字给模型和数据用（`SessionWorkspace.slots` 的 key），说明给模型看。
public struct AppAgentWorkspaceSlot: Sendable, Equatable {
    /// 1-32 个小写字母、数字或下划线，例如 `map`。
    public let name: String

    /// 这个插槽放的是什么、内容用哪个工具操作，一两句话。
    public let summary: String

    /// 这个插槽显示时，盖在上面的 H5 该怎么设计（布局、交互、与插槽视图的配合）。
    /// 随 workspace 使用手册一起交给模型；nil 表示没有额外要求。
    public let designGuide: String?

    /// Names and payload descriptions shared by generated pages and the host allowlist.
    public let commands: [String: String]
    public let events: [String: String]

    public init(name: String, summary: String, designGuide: String? = nil,
                commands: [String: String] = [:], events: [String: String] = [:]) {
        self.commands = commands
        self.events = events
        self.name = name
        self.summary = summary
        self.designGuide = designGuide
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
    public func workspaceMode(for arguments: [String: JSONValue]) -> WorkspaceMode? {
        switch arguments["op"]?.stringValue {
        case "write":
            return .new
        case "edit", "set_state", "delete_files":
            return .continue
        default:
            return nil
        }
    }

    public let name = "workspace"
    public let description: String
    public let usageGuide: String?
    public let parameters: Tool.Schema
    public let group = "app-workspace"
    public let outputMaxBytes: Int? = 32 * 1024
    public let safetyLevel: Tool.SafetyLevel = .moderate

    static let operations = ["read", "verify", "write", "edit", "delete_files", "set_state", "clear_h5", "show_layer", "hide_layer", "switch_view"]

    /// 原始不可变元数据；重配只换 slots，不从合成后的 usageGuide 反向解析宿主说明。
    let slots: [AppAgentWorkspaceSlot]
    let hostGuide: String?
    private let slotNames: [String]
    let guides: [String: String]

    /// - Parameters:
    ///   - slots: 宿主提供的插槽，通常就是 `AppAgentWorkspaceHost.workspaceSlots`；空表示只有 H5 层。
    ///   - hostGuide: 接在通用用法后面的宿主补充说明（`hostApp.invoke` 可调的动作、示例等）。
    public init(slots: [AppAgentWorkspaceSlot] = [], hostGuide: String? = nil) {
        let slots = Self.validatedSlots(slots)
        self.slots = slots
        self.hostGuide = hostGuide
        var description = """
            Present H5, native slots or both in this session. show_layer keeps chat in place unless trigger is set. clear_h5 resets H5 and title only.
            For custom pages read guide=h5 for layout, actions and checks, or guide=<slot> for its bindings.
            Reuse guidance. Batch related edits and checks. Pair reads with independent lookups.
            """
        if !slots.isEmpty {
            description += "\nNative slots:"
            for slot in slots {
                description += "\n- \(slot.name): \(slot.summary)"
            }
        }
        self.description = description
        let slotNames = slots.map(\.name)
        self.slotNames = slotNames
        var guides = ["h5": [Self.guide, hostGuide].compactMap {
            $0
        }.joined(separator: "\n\n")]
        guides["h5.sheet"] = Self.sheetGuide
        for slot in slots {
            var guide = slot.summary
            if !slot.commands.isEmpty && !slot.events.isEmpty {
                guide += "\nFor shared items, link selection both ways by stable ID. Keep independent controls separate."
            }
            if !slot.commands.isEmpty || !slot.events.isEmpty {
                guide += "\nUse appAgent.workspace.slot('\(slot.name)').invoke(name, args) returning {ok,result|error}, "
                    + "and .on(name, payload => ...) returning an unsubscribe function."
                for name in slot.commands.keys.sorted() {
                    guide += "\nCommand \(name): \(slot.commands[name] ?? "")"
                }
                for name in slot.events.keys.sorted() {
                    guide += "\nEvent \(name): \(slot.events[name] ?? "")"
                }
            }
            if let design = slot.designGuide, !design.isEmpty {
                guide += "\n\nH5 OVER SLOT \(slot.name) (follow when that slot is shown)\n" + design
            }
            guides[slot.name] = guide
        }
        self.guides = guides
        usageGuide = """
            Live visibility is reported by onScreen. Preserve user choices when updating in place.
            For custom H5, read guide=h5 or a slot guide before relying on unfamiliar APIs.
            Submit host data changes only on explicit request via hostApp.requestChanges and check receipts.
            """
        parameters = Tool.Schema(properties: [
            "op": .string(description: "verify checks H5 interactions. switch_view selects a result or chat.", enumValues: Self.operations),
            "guide": .string(description: "read instead of path.", enumValues: guides.keys.sorted()),
            "steps": .array(description: "Verify visible DOM. New H5: write with preview.",
                            items: .object(), maxItems: 8),
            "path": .string(description: "Read or edit. Edit defaults to index.html."),
            "offset": .integer(description: "Resume read at nextOffset.", minimum: 0),
            "edits": .array(description: "Atomic ordered edits. Each old must match once.",
                            items: .object(properties: ["path": .string(), "old": .string(), "new": .string()],
                                           required: ["old", "new"]), maxItems: 32),
            "files": .object(description: "Relative paths to text. Entry index.html."),
            "title": .string(description: "write: page title."),
            "replace_all": .boolean(description: "Write removes unlisted files."),
            "old": .string(description: "Unique match."),
            "new": .string(description: "Replacement."),
            "paths": .array(description: "delete_files: files to remove.", items: .string()),
            "state": .object(description: "write/set_state: string values, null deletes."),
            "target": .string(description: "write: slot. show_layer/hide_layer: h5, slot or omit for all. switch_view: workspace/chatPanel.",
                              enumValues: ["h5"] + slotNames + ["workspace", "chatPanel"].filter { target in
                                  !slotNames.contains(target)
                              }),
            "trigger": .string(description: "now displays, preview shows progress, button attaches.",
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
            configured = AppAgentWorkspaceTool(slots: override.slots, hostGuide: override.hostGuide ?? original.hostGuide)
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
            slot.name != "h5" && SessionWorkspaceLimits.isValidSlotName(slot.name)
                && seen.insert(slot.name).inserted
        }
    }

    public func safetyLevel(for arguments: [String: JSONValue]) -> Tool.SafetyLevel {
        switch arguments["op"]?.stringValue {
        case "read", "verify", "switch_view":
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
            switch trigger {
            case "button" where target == .workspace:
                guard session.workspace.hasContent else {
                    return .error(AppAgentViewSwitchError.noContent.rawValue)
                }
                guard session.offerWorkspaceForCurrentTurn() else {
                    return .error("no active reply")
                }
                return .text("This reply will have a button to select its Workspace content")
            case "now", "preview":
                guard target == .workspace || trigger == "now" else {
                    return .error("trigger preview requires target workspace")
                }
                if let error = try await switchForegroundView(target, binding: binding, arguments: arguments, fullscreen: fullscreen,
                                                          resultIsReady: trigger == "now") {
                    return .error(error)
                }
                if target == .workspace {
                    _ = session.offerWorkspaceForCurrentTurn()
                }
                return .text(target.rawValue)
            default:
                return .error("use trigger now, or preview or button with target workspace")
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
            do {
                let updated = try session.updateWorkspace { workspace in
                    try Task.checkCancellation()
                    try configured.apply(op, arguments: arguments, to: &workspace)
                }
                if (op == "show_layer" || op == "hide_layer") && arguments["target"] == nil {
                    session.setWorkspaceVisibilityPreference(op == "show_layer")
                }
                if ["show_layer", "write", "edit", "set_state"].contains(op), updated.hasContent {
                    offersWorkspace = session.offerWorkspaceForCurrentTurn()
                }
                if revealLayout {
                    // 写入成功与前台切换是两个结果；后台会话保留已提交的文件。
                    previewError = try await switchForegroundView(.workspace, binding: binding, arguments: arguments, fullscreen: fullscreen,
                                                               resultIsReady: trigger == "now")
                }
                // 文件和状态提交即完成。WebView 在通知后异步加载，此刻的诊断可能属于上一个文档。
                if op != "show_layer" && op != "hide_layer" {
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
        _ target: AppAgentViewTarget, binding: SessionUIOperationBinding?, arguments: [String: JSONValue], fullscreen: Bool, resultIsReady: Bool
    ) async throws -> String? {
        do {
            try Task.checkCancellation()
            guard let binding else { return AppAgentViewSwitchError.notForeground.rawValue }
            let switched = try await binding.commit(self, arguments: arguments) {
                guard let switchView = Self.switchView else { return false }
                try applyViewSwitch(target, session: binding.session, fullscreen: fullscreen, resultIsReady: resultIsReady, switchView: switchView)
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

    @MainActor
    private func applyViewSwitch(
        _ target: AppAgentViewTarget, session: AISession, fullscreen: Bool, resultIsReady: Bool,
        switchView: (AppAgentViewTarget, AISession, Bool) throws -> Void
    ) throws {
        let previous = target == .workspace ? session.setWorkspaceResultReady(resultIsReady) : nil
        do {
            try switchView(target, session, fullscreen)
        } catch {
            if let previous {
                session.setWorkspaceResultReady(previous)
            }
            throw error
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
        case let name? where slotNames.contains(name):
            if shown {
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
        switch op {
        case "write":
            guard case .object(let raw)? = arguments["files"] else {
                throw SessionWorkspaceError("write requires files")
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
        case "set_state":
            try applyState(arguments["state"], to: &workspace)
        case "clear_h5":
            guard arguments.count == 1 else {
                throw SessionWorkspaceError("clear_h5 resets all H5 files, state and title. Use delete_files with paths for individual files.")
            }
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

// MARK: - 按需读取的工作区手册

extension AppAgentWorkspaceTool {
    static let guide = """
        LIFECYCLE
        - The workspace has the H5 page (default shown) and, if the App provides them, native slot views under
          it (default hidden; one shown at a time). show_layer / hide_layer with target h5 or a slot name toggle that layer;
          without target they toggle the whole workspace and keep the layer settings.
        - write can select a slot via target and open it with trigger preview or now in one call. A background conversation may edit and
          show its own workspace; it appears when that conversation is on screen. onScreen in a result says
          the workspace is on screen at the time of that call. A page action can change this before your next call. focused means the conversation panel has yielded to the workspace. Content changes acknowledge the session update immediately. show_layer / hide_layer
          and read without a path also report live diagnostics when visible; file changes reload asynchronously.
        - Pass initial state with write to commit the page and its verified data together. When delivering
          incrementally, batch verified updates with edit or set_state and mark partial results or failures.
          now and preview also request the workspace immediately. A previewError preserves committed data.
          Update the existing view without switching again.
        - From front to back: input bar (or floating ball), conversation panel, workspace H5 over the native slot.
        - A successful reply that creates a display saves its H5 and slot data and selects it for the session's
          workspace. The button below the reply selects that answer's content and preserves workspace visibility.
          Use switch_view target workspace trigger button to attach existing content to the reply.
          now and preview collapse chat to its handle. fullscreen=true replaces the input with a ball.
          Tap it or switch to chatPanel with trigger now to restore chat.
        - Check key interactions on an isolated copy of visible H5. Pass steps to write/edit or verify.
          Each step: action (tap/input/type/scroll/dragUp/dragDown/assert), unique CSS target, optional observe selector,
          property (text/value/valid/checked/open/visible/height/aria-current/aria-selected/aria-expanded), and equals (final value,
          array for multiple observations) or change (increase/decrease/different). Check a real change for interaction.
          input commits a string value, type only types it. A check can follow as assert. Scroll offscreen targets first. requiresDevice means native
          effects are untested. Use action receipts for confirmation. Capture the workspace on request or when a material visual question remains unresolved.

        FILES
        - index.html is the entry (at most 1 MiB); other css, js, json or svg files by relative path (each at
          most 512 KiB, 4 MiB and 128 files in total). Fetching the network is blocked.
        - Prefer one write for related files or one edit with an edits array of old/new pairs and a shared path. Each old must
          match once in order. write merges files within the current result unless replace_all.
          Read by path only when needed.

        STATE
        - Page state is text by key: the page reads appAgent.workspace.state[key] and writes
          appAgent.workspace.setState(key, value) (value a string or null; JSON.stringify objects).
          At most 128 KiB in total. set_state changes it from here without a reload; the page receives an
          appagent:state event with the new state.

        APP ACTIONS (only actions the App allows, see the App's notes below)
        - window.hostApp.invoke(name, args) waits for the App and returns a Promise of {ok: true, result} or
          {ok: false, error}. Use it to read information or when the page must know the action really ran.
          One call runs at a time; no answer within 12 s resolves {ok: false}.
        - window.hostApp.send(name, args) fires the action without waiting and returns true once sent (false for
          bad arguments). Use it when the page does not need the outcome.
        - For registered data changes, call hostApp.requestChanges(name, args) only on explicit submit.
          It waits for native confirmation. Check ok and per-item receipts, then reload authoritative data.
          Keep drafts on cancellation or failure. Never use send or invoke to bypass confirmation.
        - For a button that opens an App page, use invoke and show its
          error inline on failure. When the App accepts the action the SDK reveals the App and collapses chat to its minimum height.

        DEMOS
        - Use sample data only when the user explicitly asks for a prototype or demo. Label each sample on its
          card with "示例" and keep fictional items out of real recommendations; actions on a sample stay on the page.
        - Keep general App actions and local interactions (tabs, filters, expand) working. Show "演示中暂未接入"
          inline for unfinished controls, without an alert or toast. Mention briefly in the reply that the page is a demo.

        LAYOUT AND DESIGN
        - For a page built or revised from a design reference or requirements document, load design-to-page.
        - Use HTML buttons and details. Standalone number inputs enforce declared min/max on change. Handle page-local
          interactions in the DOM. Call hostApp only for an action provided by the App.
        - Draggable bottom sheet with grip: <details data-appagent-sheet><summary>Header</summary><div>Body</div></details>.
          Use as is. Only for customization, read guide=h5.sheet.
        - Local SF Symbols: <aa-icon name="house" size="22"></aa-icon>, <aa-label icon="briefcase">Work</aa-label>.
          Add vertical to stack. Use src on aa-icon for artwork. <aa-selection> wraps custom content.
        - <aa-tabbar><aa-tab icon="location.fill" selected>Home</aa-tab>…</aa-tabbar> aligns and selects on click.
          Use manual for custom selection. Style with CSS (--aa-icon-size, --aa-active, --aa-selection) or slot="icon".
        - Optional feedback: appAgent.ui.toast(text), appAgent.workspace.runAction(button, asyncTask),
          <aa-loading>, <aa-empty title="…"> and <aa-skeleton rows="3">.
        - For frosted glass over a native slot, use data-appagent-glass on panels or buttons,
          data-appagent-glass="interactive" on a compact button group. Keep backgrounds transparent.
        - With no native slot shown, use a scrollable full-screen page. For a visible slot, follow its design guide.
        - CSS env(safe-area-inset-*) and appAgent.workspace.layout.insets describe the
          system edges. Use layout.overlays (kind and rect in viewport CSS pixels) for input bar, ball
          and chat panel clearance. appagent:layout publishes updates. The latest layout is null until
          the first native layout.
        - H5 buttons may await appAgent.workspace.switchView("workspace") or switchView("chatPanel").
          For fullscreen viewing pass a second options argument with fullscreen set to true when targeting workspace.
          The promise returns ok and, on failure, a code. Use layout events for geometry.
        - For upper-left clearance use <h1 data-appagent-avoid-toggle>Title</h1> on the inner row.
          The SDK insets overlapping content. Keep decoration and padding on its container.
        - The screen may be narrow or wide (landscape, iPad): use fluid layouts, cap reading width
          (max-width about 640px, centered) instead of fixed widths.
        - Give the primary content a clear type hierarchy and consistent alignment and spacing. Without a reference
          design, use a system font and one accent color.
        - In repeated rows, group related controls in one compact action area beside the content. Keep secondary
          actions visually quiet and avoid giving each one its own row or card. Let long text wrap and keep touch
          targets usable at narrow widths and larger text sizes.
        - Choose a layout for the task. For a result updated in stages, bind the page to supplied state and update
          the same interface as data arrives.
        - data-appagent-top automatically positions a floating label clear of the Workspace button.

        TOUCH (a slot shown)
        - Transparent areas pass touches to the slot. Painted or scrolling elements keep touches,
          except pointer-events: none. Scrolling and sheet drags temporarily capture touches.
        - For exact control call appAgent.workspace.setTouchRegions(regions) with the native view areas in CSS
          viewport px: each region is [x, y, w, h] or {points: [[x, y], ...]} (3-256 points), up to 64. The
          page then owns the regions until it calls setTouchRegions again ([] passes nothing); only a viewport
          resize clears them, followed by an appagent:layout event. useAutoTouchRegions() returns to the
          automatic mode.
        - Check live.touch.passesToSlot before telling the user the native view can be dragged.
        """

    private static let sheetGuide = """
        - Keep the built-in grip and gestures. Put header controls in summary and all scrolling content in one sibling div.
          Style with CSS (e.g. border-radius). Use data-appagent-sheet="attached" for flush edges.
        - data-appagent-sheet-layout="viewport" selects the main sheet (automatic without a slot or when preferred by the slot).
          It expands before scrolling and scrolls back to the top before collapsing, with inertia.
        - Viewport defaults: data-appagent-snaps="collapsed 50% 100%". Separate stops by spaces (collapsed, % or px).
          One stop fixes height. data-appagent-initial must match a stop (default second, or only stop).
          appAgent.workspace.setSheetSnap(sheet, snap) selects a stop. appagent:sheetchange reports detail.snap and detail.top.
        - For CSS-managed height instead, use data-appagent-sheet-layout="custom", open and --appagent-sheet-max-height.
        """
}
