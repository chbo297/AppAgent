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

public struct AppAgentWorkspaceTool: ToolProtocol, SessionUIBoundTool {
    public let name = "workspace"
    public let description: String
    public let usageGuide: String?
    public let parameters: Tool.Schema
    public let group = "app-workspace"
    public let safetyLevel: Tool.SafetyLevel = .moderate

    static let operations = ["read", "verify", "write", "edit", "delete", "set_state", "clear", "show", "hide", "switch_view"]

    /// 原始不可变元数据；重配只换 slots，不从合成后的 usageGuide 反向解析宿主说明。
    let slots: [AppAgentWorkspaceSlot]
    let hostGuide: String?
    private let slotNames: [String]

    /// - Parameters:
    ///   - slots: 宿主提供的插槽，通常就是 `AppAgentWorkspaceHost.workspaceSlots`；空表示只有 H5 层。
    ///   - hostGuide: 接在通用用法后面的宿主补充说明（`hostApp.invoke` 可调的动作、示例等）。
    public init(slots: [AppAgentWorkspaceSlot] = [], hostGuide: String? = nil) {
        let slots = Self.validatedSlots(slots)
        self.slots = slots
        self.hostGuide = hostGuide
        var description = """
            This session's display window presents visual or interactive answers using available native slots, H5, or both. \
            When Workspace is the answer, reveal a first frame with verified content before optional lookups. Use write/show with trigger now, \
            or switch_view target workspace trigger now for an existing frame. Plain show keeps the chat in front if expanded. \
            The chat and workspace overlay the host App. A host page-opening tool may hand the screen back to the App, \
            hiding the workspace and collapsing chat to its ball. Keep the host visible after a handoff. \
            Each conversation has its own workspace; background conversations may edit theirs, and it shows when \
            that conversation is on screen. With no native slot shown, render H5 as a full-screen page. \
            Backgrounds may reach screen edges. Keep text and controls within system safe \
            areas and clear of the floating workspace button (initially top-left). Optional data-appagent-top positions a top label safely. \
            The first call returns the full usage guide.
            """
        if !slots.isEmpty {
            description += "\nOptional native slots (apply each slot’s layout guidance only to a page that uses that slot):"
            for slot in slots {
                description += "\n- \(slot.name): \(slot.summary)"
            }
        }
        self.description = description
        let slotNames = slots.map(\.name)
        self.slotNames = slotNames
        var guide = Self.guide
        for slot in slots {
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
        }
        if let hostGuide {
            guide += "\n\n" + hostGuide
        }
        usageGuide = guide
        parameters = Tool.Schema(properties: [
            "op": .string(description: "read / write / edit / delete / set_state / clear change the H5 page; "
                          + "verify checks H5 interactions; show / hide select layers; switch_view offers a View display button or switches the foreground UI.", enumValues: Self.operations),
            "steps": .array(description: "verify: ordered page-local actions and expected observable changes (see guide).",
                            items: .object(), maxItems: 8),
            "path": .string(description: "read: return this file's full text. edit: file to edit."),
            "files": .object(description: "write: {path: text}. Entry is index.html; css, js, json, svg by relative path."),
            "title": .string(description: "write: page title."),
            "replace_all": .boolean(description: "write: true removes files not listed in files."),
            "old": .string(description: "edit: exact text to replace; must occur exactly once."),
            "new": .string(description: "edit: replacement text."),
            "paths": .array(description: "delete: files to remove.", items: .string()),
            "state": .object(description: "write or set_state: {key: string or null}. Null removes the key. "
                             + "The page reads appAgent.workspace.state and gets an appagent:state event."),
            "target": .string(description: "show / hide: omit for the whole workspace; h5 for the H5 layer; "
                              + "a slot name for that slot. switch_view: workspace or chatPanel.",
                              enumValues: ["h5"] + slotNames + ["workspace", "chatPanel"].filter { target in
                                  !slotNames.contains(target)
                              }),
            "trigger": .string(description: "write/show: now reveals the first usable layout and folds chat. switch_view: button attaches the display; now switches immediately.",
                               enumValues: ["button", "now"])
        ], required: ["op"])
    }

    /// UI 层安装的实况上报：返回当前可见工作区的 touch / loadFailure / scriptErrors。
    /// 由 `AgentWorkspaceUI` 启动时安装（Core 不引用 UI，界面只回接这一个 hook）；
    /// 未安装（无 UI、后台或 macOS）时结果里没有 `live`。
    @MainActor public static var liveReporter: ((AISession) -> JSONValue?)?

    @MainActor static var verifyInteractions: (@MainActor @Sendable (AISession, [JSONValue]) async throws -> JSONValue)?

    @MainActor static var switchView: ((AppAgentViewTarget, AISession) throws -> Void)?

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
        guard arguments["trigger"]?.stringValue == "now", let op = arguments["op"]?.stringValue else { return false }
        return ["switch_view", "write", "show"].contains(op)
    }

    public func execute(arguments: [String: JSONValue], session: AISession) async throws -> Tool.Output {
        let op = arguments["op"]?.stringValue ?? ""
        guard Self.operations.contains(op) else {
            return .error("unknown workspace operation")
        }
        let revealLayout = (op == "write" || op == "show") && arguments["trigger"]?.stringValue == "now"
        let binding = usesSessionUI(arguments: arguments)
            ? await SessionUIOperationBinding.originating(for: self, session: session) : nil
        if op == "verify" {
            guard let steps = arguments["steps"]?.arrayValue, (1...8).contains(steps.count),
                  let data = try? JSONEncoder().encode(steps), data.count <= 8192 else {
                return .error("verify needs 1–8 steps (8 KiB total)")
            }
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
            switch arguments["trigger"]?.stringValue {
            case "button" where target == .workspace:
                guard session.workspace.hasContent else {
                    return .error(AppAgentViewSwitchError.noContent.rawValue)
                }
                guard session.offerWorkspaceForCurrentTurn() else {
                    return .error("no active reply")
                }
                return .text("View display button attached to this reply")
            case "now":
                if let error = try await switchForegroundView(target, binding: binding, arguments: arguments) {
                    return .error(error)
                }
                if target == .workspace {
                    _ = session.offerWorkspaceForCurrentTurn()
                }
                return .text(target.rawValue)
            default:
                return .error("use trigger now, or button with target workspace")
            }
        }
        if op == "read", let path = arguments["path"]?.stringValue {
            guard let text = session.workspace.h5.files[path] else {
                return .error("no file at \(path)")
            }
            return .json(.object(["path": .string(path), "text": .string(text)]))
        }
        var previewError: String?
        var deliversPresentation = false
        if op != "read" {
            // 重配与工具表刷新之间的短窗口也只读所属 agent 的元数据，不查询 UI。
            let configured = session.agentMask?.agent?.workspaceToolOverride ?? self
            do {
                let updated = try session.updateWorkspace { workspace in
                    try Task.checkCancellation()
                    try configured.apply(op, arguments: arguments, to: &workspace)
                }
                if (op == "show" || op == "hide") && arguments["target"] == nil {
                    session.setWorkspaceVisibilityPreference(op == "show")
                }
                if ["show", "write", "edit", "set_state"].contains(op), updated.hasContent {
                    deliversPresentation = session.offerWorkspaceForCurrentTurn()
                }
                if revealLayout {
                    // 写入成功与前台切换是两个结果；后台会话保留已提交的文件。
                    previewError = try await switchForegroundView(.workspace, binding: binding, arguments: arguments)
                }
                // 文件和状态提交即完成。WebView 在通知后异步加载，此刻的诊断可能属于上一个文档。
                if op != "show" && op != "hide" {
                    let binding = session.uiBinding
                    let onScreen = session.isEditingDisplayedWorkspace && binding?.isWorkspaceVisible == true
                    return .json(Self.overview(revealLayout ? session.workspace : updated, onScreen: onScreen,
                                               chatExpanded: binding?.isChatPanelExpanded, deliversPresentation: deliversPresentation, previewError: previewError))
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
                                   chatExpanded: session.uiBinding?.isChatPanelExpanded, deliversPresentation: deliversPresentation,
                                   previewError: previewError, live: live))
    }

    private func switchForegroundView(
        _ target: AppAgentViewTarget, binding: SessionUIOperationBinding?, arguments: [String: JSONValue]
    ) async throws -> String? {
        do {
            try Task.checkCancellation()
            guard let binding else { return AppAgentViewSwitchError.notForeground.rawValue }
            let switched = try await binding.commit(self, arguments: arguments) {
                guard let switchView = Self.switchView else { return false }
                try switchView(target, binding.session)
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
            if let state = arguments["state"] {
                try applyState(state, to: &workspace)
            }
            if let title = arguments["title"]?.stringValue {
                workspace.title = title
            }
        case "edit":
            guard let path = arguments["path"]?.stringValue,
                  let old = arguments["old"]?.stringValue, !old.isEmpty,
                  let new = arguments["new"]?.stringValue else {
                throw SessionWorkspaceError("edit requires path, old and new")
            }
            guard let text = workspace.h5.files[path] else {
                throw SessionWorkspaceError("no file at \(path)")
            }
            let count = text.components(separatedBy: old).count - 1
            guard count == 1 else {
                throw SessionWorkspaceError("old text occurs \(count) times in \(path); it must occur exactly once")
            }
            workspace.h5.files[path] = text.replacingOccurrences(of: old, with: new)
        case "delete":
            guard case .array(let raw)? = arguments["paths"] else {
                throw SessionWorkspaceError("delete requires paths")
            }
            for value in raw {
                if let path = value.stringValue {
                    workspace.h5.files.removeValue(forKey: path)
                }
            }
        case "set_state":
            try applyState(arguments["state"], to: &workspace)
        case "clear":
            workspace.h5 = SessionWorkspace.H5()
            workspace.title = ""
        case "show", "hide":
            let shown = op == "show"
            switch arguments["target"]?.stringValue {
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
            if shown, !workspace.hasContent {
                throw SessionWorkspaceError("nothing to show yet: write index.html and show h5, or show a slot")
            }
        default:
            break
        }
    }

    /// 给模型的概览：文件只列路径和大小，插槽状态只列 key（宿主的数据，由宿主工具读）。
    private static func overview(_ workspace: SessionWorkspace, onScreen: Bool, chatExpanded: Bool?,
                                 deliversPresentation: Bool,
                                 previewError: String? = nil, live: JSONValue? = nil) -> JSONValue {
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
            "h5": .object([
                "shown": .bool(workspace.h5.isShown),
                "files": .array(files),
                "state": .object(workspace.h5.state.mapValues(JSONValue.string))
            ]),
            "slots": .object(workspace.slots.mapValues { slot in
                .object([
                    "shown": .bool(slot.isShown),
                    "contentKeys": .array(slot.content.keys.sorted().map(JSONValue.string)),
                    "stateKeys": .array(slot.state.keys.sorted().map(JSONValue.string))
                ])
            })
        ]
        if let previewError {
            result["previewError"] = .string(previewError)
        }
        if deliversPresentation {
            result["reply"] = .string("A View display button will be attached to your completed answer. "
                + "Keep filling the workspace until it is ready, then give the conclusion and its main reason in chat.")
        }
        if let live {
            result["live"] = live
        }
        return .object(result)
    }
}

// MARK: - 使用手册（第一次调用时随结果交给模型，见 ToolProtocol.usageGuide）

extension AppAgentWorkspaceTool {
    static let guide = """
        LIFECYCLE
        - The workspace has the H5 page (default shown) and, if the App provides them, native slot views under
          it (default hidden; one shown at a time). show / hide with target h5 or a slot name toggle that layer;
          without target they toggle the whole workspace and keep the layer settings.
        - write saves files; show without a target presents the layout. A background conversation may edit and
          show its own workspace; it appears when that conversation is on screen. onScreen in a result says
          the workspace is on screen at the time of that call. A page action can change this before your next call. focused means the conversation panel has yielded to the workspace. Content changes acknowledge the session update immediately. show / hide
          and read without a path also report live diagnostics when visible; file changes reload asynchronously.
        - Pass initial state with write to commit the page and its verified data together. Update from this
          session with set_state after each batch, including partial results and failures.
          Set trigger now on the first write with a usable layout, or the first show of a ready slot.
          This commits the content and requests switch_view target workspace immediately. A previewError
          leaves the committed data available. Continue in place without repeating the switch on later edits.
        - From front to back: input bar (or floating ball), conversation panel, workspace H5 over the native slot.
        - A successful reply that creates a display automatically saves its H5 and slot data, shows it and gets a
          View display button. Use switch_view target workspace trigger button to attach existing content you
          want to present again. To switch the foreground UI immediately, use trigger now. This shows the whole workspace
          and temporarily hides the conversation panel. Target chatPanel with trigger now restores the previous chat detent.
        - The workspace sits above the App's windows and below the chat panel. To check it, call screenshot with
          target workspace once after show (it includes the slot view); target app never shows the workspace.
          For key local behavior, verify in an isolated WebKit copy of the visible H5 page with its current files,
          state and layout. Each step needs action (tap/input/dragUp/dragDown), target (unique CSS selector),
          optional observe selector, property (text/value/checked/open/visible/height/aria-selected/aria-expanded),
          and equals (expected value) or change (increase/decrease/different). input also needs value.
          Example: {"action":"dragUp","target":".summary","observe":"#sheet","property":"height","change":"increase"}.
          An action must produce the expected transition. Follow with action assert and equals to check retained
          content, e.g. a search field stays visible after collapse. Native gestures and host actions need device checks.

        FILES
        - index.html is the entry (at most 1 MiB); other css, js, json or svg files by relative path (each at
          most 512 KiB, 4 MiB and 128 files in total). Fetching the network is blocked.
        - write merges files by path (replace_all true drops the others); edit replaces one exact snippet; read
          with path returns a file; the page reloads by itself when its files change. For longer pages, write
          HTML, CSS and JS in small calls; edits update the visible page.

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
        - Either may be called at any time, not only from a tap. For a button that opens an App page, use invoke and show its
          error inline on failure. When the App accepts the action the SDK reveals the App and folds chat into the ball.

        DEMOS
        - Use sample data only when the user explicitly asks for a prototype or demo. Label each sample on its
          card with "示例" and keep fictional items out of real recommendations; actions on a sample stay on the page.
        - Keep general App actions and local interactions (tabs, filters, expand) working. Show "演示中暂未接入"
          inline for unfinished controls, without an alert or toast. Mention briefly in the reply that the page is a demo.

        LAYOUT AND DESIGN
        - For a page built or revised from a design reference or requirements document, load design-to-page.
        - Use HTML buttons and details for ordinary controls, and CSS grid or flex for columns. Handle page-local
          interactions in the DOM. Call hostApp only for an action provided by the App.
        - For a bottom grabber use <details data-appagent-sheet="attached" open><summary>Places</summary>
          <div>Scrollable content</div></details>. The template draws the grip. Keep the collapsed content in summary (e.g. title and excerpt,
          search field or primary action). Its height fits the content. Drag anywhere outside a scrolling region
          or editing control; an overflowing inner region scrolls independently. Omit open to start collapsed.
          Wrap expanded content in one body. A valueless sheet floats.
        - Set --appagent-sheet-max-height for the expanded size. For a middle starting position add
          data-appagent-sheet-size="medium" and --appagent-sheet-mid-height. Use [open] and
          [data-appagent-sheet-size="large"] to vary content by position. Leave the outer height to the sheet.
        - CSS backdrop filters sample web content. Over a native slot, use a translucent tint to reveal
          the underlying view and check the composite with a workspace screenshot.
        - With no native slot shown, use a scrollable full-screen page. For a visible slot, follow its design guide.
        - CSS env(safe-area-inset-*) and appAgent.workspace.layout.insets describe the
          system edges. Input bar, ball and chat panel are movable overlays, not bottom padding. Choose which
          controls need clearance using layout.overlays (kind, rect in viewport CSS pixels); appagent:layout
          publishes changes. The latest layout is null until the first native layout.
        - H5 buttons may await appAgent.workspace.switchView("workspace") or switchView("chatPanel").
          The promise returns ok and, on failure, a code. Use layout events for geometry.
        - A native collapse button (36 pt circle) starts 10 pt inside the top-left safe corner and can dock on any edge. Initially keep the 56x56 CSS
          px below env(safe-area-inset-top) and right of env(safe-area-inset-left) free, for example
          padding-left: 56px on the first header.
        - The screen may be narrow or wide (landscape, iPad): use fluid layouts, cap reading width
          (max-width about 640px, centered) instead of fixed widths.
        - Keep text legible and spacing consistent. Without a reference design, use a system font, a clear
          type hierarchy and one accent color.
        - Put an optional top label in an element with data-appagent-top. The SDK positions it below the safe
          area with space for the default toggle position. Apply backgrounds edge to edge only where the underlying view permits.

        TOUCH (a slot shown)
        - By default transparent areas pass touches to the native view, and anything that paints (background,
          border, shadow, text, image, form control) or scrolls keeps its touches. pointer-events: none never blocks.
        - For exact control call appAgent.workspace.setTouchRegions(regions) with the native view areas in CSS
          viewport px: each region is [x, y, w, h] or {points: [[x, y], ...]} (3-256 points), up to 64. The
          page then owns the regions until it calls setTouchRegions again ([] passes nothing); only a viewport
          resize clears them, followed by an appagent:layout event. useAutoTouchRegions() returns to the
          automatic mode.
        - Check live.touch.passesToSlot before telling the user the native view can be dragged.
        """
}
