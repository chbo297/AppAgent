//
//  CapabilitySelfCheck.swift
//  AppAgentDemo
//
//  In-simulator smoke test for every tool the agent ships with. Runs each tool
//  DIRECTLY (no LLM round-trip) against a live session, tallies pass/fail per
//  check, and returns a human-readable report. Launch with `-run-selfcheck`
//  and the report is written to Documents/AppAgent/diagnostics/selfcheck-report.txt
//  plus emitted to the log in chunks (os_log truncates a single long message), so a script
//  driving the simulator can assert on it.
//
//  Every check runs behind a timeout so one hanging tool can never wedge the
//  whole run — a stuck check is reported as a failure and the run continues.
//

import UIKit

enum CapabilitySelfCheck {

    /// What a check must return to count as a pass.
    enum Expectation {
        /// Must return a non-error output.
        case ok
        /// Must return an error containing this substring (a documented degradation,
        /// e.g. a host provider that was deliberately not injected).
        case errorContains(String)
        /// Either outcome is acceptable; the check only asserts it terminates
        /// within the budget (used where success depends on a live model).
        case completes
    }

    static let beginMarker = "APPAGENT_SELFCHECK_BEGIN"
    static let endMarker = "APPAGENT_SELFCHECK_END"
    static let summaryMarker = "APPAGENT_SELFCHECK_SUMMARY"
    static let reportFileName = "AppAgent/diagnostics/selfcheck-report.txt"

    /// Per-check wall clock budget. Anything slower is a bug worth surfacing.
    private static let checkTimeout: TimeInterval = 8

    // MARK: - Recorder

    /// Accumulates report lines and the pass/fail tally.
    private final class Recorder {
        private(set) var lines: [String] = []
        private(set) var failures: [String] = []
        private(set) var passed = 0

        func section(_ title: String) { lines.append("\n=== \(title) ===") }
        func note(_ text: String) { lines.append(text) }

        func record(_ label: String, ok: Bool, detail: String) {
            if ok { passed += 1 } else { failures.append(label) }
            lines.append("\(ok ? "✓" : "✗") \(label) → \(detail)")
        }

        var total: Int { passed + failures.count }
    }
    // MARK: - Primitives

    /// Race `work` against a budget. Returns nil on timeout.
    private static func withBudget<T: Sendable>(
        seconds: TimeInterval? = nil,
        _ work: @escaping @Sendable () async throws -> T
    ) async -> T? {
        let budget = seconds ?? checkTimeout
        return await withTaskGroup(of: T?.self) { group in
            group.addTask { try? await work() }
            group.addTask {
                try? await Task.sleep(nanoseconds: UInt64(budget * 1_000_000_000))
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
    }

    private static func trimmed(_ s: String, _ max: Int = 400) -> String {
        let flat = s.replacingOccurrences(of: "\n", with: " ⏎ ")
        return flat.count <= max ? flat : String(flat.prefix(max)) + "…(truncated)"
    }

    /// Drop a supporting file in Documents alongside the report.
    private static func writeArtifact(_ name: String, _ contents: String) {
        guard let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
        else { return }
        let target = docs.appendingPathComponent(name)
        try? FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? contents.write(to: target, atomically: true, encoding: .utf8)
    }

    /// 运行时自检按 op 交给 app_ui 或 app_runtime_inspect 执行，其余同下。
    private static func check(
        _ rec: Recorder,
        _ label: String,
        _ runtime: SelfCheckRuntimeTools,
        _ args: [String: JSONValue],
        expect: Expectation = .ok,
        session: AISession,
        preview: Int = 400,
        timeout: TimeInterval? = nil
    ) async {
        await check(rec, label, runtime.tool(for: args), args,
                    expect: expect, session: session, preview: preview, timeout: timeout)
    }

    /// Execute one tool call, judge it against `expect`, and record the outcome.
    private static func check(
        _ rec: Recorder,
        _ label: String,
        _ tool: any ToolProtocol,
        _ args: [String: JSONValue],
        expect: Expectation = .ok,
        session: AISession,
        preview: Int = 400,
        timeout: TimeInterval? = nil
    ) async {
        let outcome = await withBudget(seconds: timeout) { () async throws -> (Bool, String) in
            do {
                let out = try await tool.execute(arguments: args, session: session)
                switch out {
                case .error(let message):
                    return (false, message)
                case .text(let text):
                    return (true, text)
                case .json, .image, .file:
                    return (true, out.stringValue)
                }
            } catch {
                return (false, "throw: \(error.localizedDescription)")
            }
        }

        guard let (isSuccess, body) = outcome else {
            rec.record(label, ok: false, detail: "TIMEOUT after \(Int(timeout ?? checkTimeout))s")
            return
        }

        switch expect {
        case .ok:
            rec.record(label, ok: isSuccess, detail: trimmed(body, preview))
        case .errorContains(let needle):
            let matched = !isSuccess && body.localizedCaseInsensitiveContains(needle)
            rec.record(label, ok: matched,
                       detail: (matched ? "expected error: " : "unexpected: ") + trimmed(body, preview))
        case .completes:
            rec.record(label, ok: true,
                       detail: (isSuccess ? "ok: " : "degraded: ") + trimmed(body, preview))
        }
    }
    // MARK: - Runner

    /// Run every tool once and format the results as a report.
    static func run(session: AISession) async -> String {
        let rec = Recorder()
        let startedAt = Date()

        // 自检期间把「等用户拍板」的呈现权换成自动应答的假 responder。
        // 真机上这个位置是 AppAgent 面板的决策卡片，它会一直等真人点按钮——
        // 无人值守时整轮自检会挂死，所以必须先换掉（跑完在 checkWebFetch 末尾复位）。
        let autoResponder = SelfCheckDecisionResponder()
        let autoRegistry = DecisionResponderCentral()
        autoRegistry.register(autoResponder)
        session.decisionResponders = autoRegistry
        await MainActor.run { SelfCheckDecisionResponder.outcome = .deny }

        // 真机上 AgentUI 一定会把当前 scene 绑到 session 上。自检以前
        // 不绑，于是 includes() 在 `context.sceneIdentifier == nil` 处就短路返回，**整条场景过滤
        // 路径都是盲区** —— tab 漏报（3 个报成 1 个）正是藏在这里，从 9/24 活到 9/28 没被发现。
        // 绑上之后，下面所有检查才跑在与真机一致的配置下。
        session.inspectionSceneIdentifier = await MainActor.run {
            UIApplication.shared.connectedScenes
                .compactMap { $0 as? UIWindowScene }
                .first { $0.activationState == .foregroundActive }?
                .session.persistentIdentifier
        }

        await checkRuntimeInspection(rec, session: session)
        await checkHostStorage(rec, session: session)
        await checkSandboxFileTools(rec, session: session)
        await checkCoreTools(rec, session: session)
        await checkSkills(rec, session: session)
        await checkSessionTools(rec, session: session)
        await checkHostProviderTools(rec, session: session)
        await checkWebFetch(rec, session: session)
        checkSafetyModel(rec)
        await checkDebugAndRendering(rec)

        let elapsed = Date().timeIntervalSince(startedAt)
        var out = rec.lines
        out.append("\n=== SUMMARY ===")
        out.append(String(format: "total=%d ok=%d fail=%d elapsed=%.1fs",
                          rec.total, rec.passed, rec.total - rec.passed, elapsed))
        if !rec.failures.isEmpty {
            out.append("failed: " + rec.failures.joined(separator: ", "))
        }
        let report = out.joined(separator: "\n")
        persist(report)
        return report
    }

    /// Write the report in protected diagnostics so it survives the run, and
    /// emit it to the log in os_log-sized chunks plus a one-line summary.
    private static func persist(_ report: String) {
        if let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first {
            let url = docs.appendingPathComponent(reportFileName)
            try? FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try? report.write(to: url, atomically: true, encoding: .utf8)
            NSLog("APPAGENT_SELFCHECK_FILE %@", url.path)
        }

        // os_log truncates long messages, so chunk on line boundaries.
        NSLog("%@", beginMarker)
        var buffer = ""
        for line in report.components(separatedBy: "\n") {
            if buffer.count + line.count > 700 {
                NSLog("SELFCHECK| %@", buffer)
                buffer = ""
            }
            buffer += (buffer.isEmpty ? "" : "\n") + line
        }
        if !buffer.isEmpty { NSLog("SELFCHECK| %@", buffer) }
        NSLog("%@", endMarker)

        if let summary = report.components(separatedBy: "\n").last(where: { $0.hasPrefix("total=") })
            ?? report.components(separatedBy: "\n").first(where: { $0.hasPrefix("total=") }) {
            NSLog("%@ %@", summaryMarker, summary)
        }
    }
    // MARK: - host-runtime: 视图层级 / 运行时内省 / 热修复 / 桥接抓包

    private static func checkRuntimeInspection(_ rec: Recorder, session: AISession) async {
        let runtime = SelfCheckRuntimeTools(provider: DefaultRuntimeInspectProvider())
        rec.section("app_runtime_inspect")
        // Default and full detail must both stay host-only even while overlay is mounted.
        await check(rec, "ui_hierarchy(summary)", runtime, ["op": .string("ui_hierarchy")],
                    session: session, preview: 700)
        let summary = await withBudget { () async throws -> String in
            try await runtime.execute(arguments: ["op": .string("ui_hierarchy")],
                                      session: session).stringValue
        } ?? ""
        let full = await withBudget { () async throws -> String in
            try await runtime.execute(arguments: ["op": .string("ui_hierarchy"),
                                                  "detail": .string("full")],
                                      session: session).stringValue
        } ?? ""
        // 摘要必须真的省下来，否则「先看结构再钻取」这条路等于没做。
        let summaryBytes = summary.utf8.count
        let fullBytes = full.utf8.count
        let shrunk = summaryBytes > 0 && fullBytes > summaryBytes
        rec.record("宿主摘要小于宿主全量", ok: shrunk,
                   detail: "summary=\(summaryBytes)B full=\(fullBytes)B"
                        + (fullBytes > 0 ? String(format: " (%.0f%%)", Double(summaryBytes) / Double(fullBytes) * 100) : ""))
        let all = await withBudget { () async throws -> String in
            try await runtime.execute(arguments: [
                "op": .string("ui_hierarchy"), "scope": .string("all")
            ], session: session).stringValue
        } ?? ""
        let sdk = await withBudget { () async throws -> String in
            try await runtime.execute(arguments: [
                "op": .string("ui_hierarchy"), "scope": .string("appagent")
            ], session: session).stringValue
        } ?? ""
        rec.record("默认摘要与 full 排除 SDK 窗口",
                   ok: !summary.contains("AppAgentWindow") && !full.contains("AppAgentWindow")
                    && !summary.contains("AppAgentRegionDebug") && !full.contains("AppAgentRegionDebug")
                    && summary.contains("HostTabBar"),
                   detail: "host summary=\(summaryBytes)B full=\(fullBytes)B")
        rec.record("显式授权 all 可检查 SDK", ok: all.contains("AppAgentWindow"),
                   detail: "all=\(all.utf8.count)B")
        rec.record("appagent 范围不含宿主页面",
                   ok: sdk.contains("AppAgentWindow") && !sdk.contains("HostTabBarController"),
                   detail: "sdk=\(sdk.utf8.count)B")
        // 回放真机踩过的坑：绑定 scene 之后，view 还没加载的子 VC 曾被判成「不在本场景」，
        // 整排 tab 只报出当前那一个（3 个报成 1 个）。模型据此认定这排按钮是假皮肤，
        // 转去反射 _UITabButton，一次「切到 profile」烧掉 231 秒。
        let tabTruth: (count: Int, titles: [String], selected: Int)? = await MainActor.run {
            // 嵌套函数不会自动继承外层闭包的 actor 隔离，这里读的是 UIViewController
            // 的主 actor 状态，所以显式标 @MainActor（外层 MainActor.run 已经在主线程，
            // 同步调用不需要 hop）。
            @MainActor func firstTab(_ controller: UIViewController?) -> UITabBarController? {
                guard let controller else { return nil }
                if let tab = controller as? UITabBarController { return tab }
                for child in controller.children {
                    if let found = firstTab(child) { return found }
                }
                return firstTab(controller.presentedViewController)
            }
            let roots = UIApplication.shared.connectedScenes
                .compactMap { $0 as? UIWindowScene }
                .flatMap(\.windows)
                .compactMap(\.rootViewController)
            guard let tab = roots.lazy.compactMap({ firstTab($0) }).first else { return nil }
            let children = tab.viewControllers ?? []
            return (children.count,
                    children.map { $0.tabBarItem?.title ?? $0.title ?? "" },
                    tab.selectedIndex)
        }
        if let tabTruth, tabTruth.count > 0 {
            let reportedCount = summary.range(of: #"\d+ 个 tab"#, options: .regularExpression)
                .flatMap { Int(summary[$0].prefix(while: \.isNumber)) }
            let missing = tabTruth.titles.filter { !$0.isEmpty && !summary.contains("\"\($0)\"") }
            rec.record("摘要列出全部 tab（含 view 未加载的）",
                       ok: reportedCount == tabTruth.count && missing.isEmpty,
                       detail: "真实 \(tabTruth.count) 个 [\(tabTruth.titles.joined(separator: "/"))]，"
                           + "摘要报 \(reportedCount.map(String.init) ?? "nil")"
                           + (missing.isEmpty ? "" : "，缺标题 [\(missing.joined(separator: "/"))]"))
        } else {
            rec.record("摘要列出全部 tab（含 view 未加载的）", ok: false,
                       detail: "宿主没有 UITabBarController，这条无法验证")
        }
        // page_navigate 的端到端回归：一次调用换页，且结果里就能看出页面真的动了
        // （不用再补一轮 ui_hierarchy 去确认）。切走再切回，不留下副作用。
        if let tabTruth, tabTruth.count > 1, canCheckForegroundActions(session) {
            let other = (tabTruth.selected + 1) % tabTruth.count
            let switched = await withBudget { () async throws -> String in
                try await runtime.execute(arguments: [
                    "op": .string("page_navigate"), "target": .string("tab:\(other)")
                ], session: session).stringValue
            } ?? "TIMEOUT"
            rec.record("page_navigate 按索引切 tab 并自报页面变化",
                       ok: switched.hasPrefix("OK.") && switched.contains("页面导航状态已变化"),
                       detail: trimmed(switched, 200))
            // 按标题切回：用户说的是「profile」，模型不该被迫自己算索引。
            let backTitle = tabTruth.titles[tabTruth.selected]
            let back = await withBudget { () async throws -> String in
                try await runtime.execute(arguments: [
                    "op": .string("page_navigate"),
                    "target": .string(backTitle.isEmpty ? "tab:\(tabTruth.selected)" : "tab:\(backTitle)")
                ], session: session).stringValue
            } ?? "TIMEOUT"
            rec.record("page_navigate 按标题切回原 tab",
                       ok: back.hasPrefix("OK.") && back.contains("页面导航状态已变化"),
                       detail: trimmed(back, 200))
            await check(rec, "page_navigate 拒绝不存在的 tab", runtime,
                        ["op": .string("page_navigate"), "target": .string("tab:不存在的页面")],
                        expect: .errorContains("no tab matches"), session: session)
        } else if !canCheckForegroundActions(session) {
            await check(rec, "后台 page_navigate 不切页", runtime,
                        ["op": .string("page_navigate"), "target": .string("tab:0")],
                        expect: .errorContains("not_foreground"), session: session)
        }
        // Use a handle obtained through approved SDK inspection, then try it in host scope.
        // Guessing a valid path must not bypass ownership at read/write/screenshot entry points.
        if let match = sdk.range(of: #"W[0-9]+:"# , options: .regularExpression) {
            let sdkRoot = String(sdk[match]) + "root"
            await check(rec, "宿主 view_info 拒绝 SDK 句柄", runtime,
                        ["op": .string("view_info"), "path": .string(sdkRoot)],
                        expect: .errorContains("no view at path"), session: session)
            await check(rec, "宿主 screenshot 拒绝 SDK 句柄", ScreenshotTool(),
                        ["path": .string(sdkRoot)], expect: .errorContains("outside"), session: session)
            await check(rec, "授权 SDK view_info 可用", runtime,
                        ["op": .string("view_info"), "path": .string(sdkRoot), "scope": .string("appagent")],
                        session: session)
        } else {
            rec.record("SDK 摘要有可检验句柄", ok: false, detail: "SDK scope missing W<n>: path")
        }
        // 摘要必须给出可直接二次调用的钻取句柄
        rec.record("摘要含可寻址 path", ok: summary.contains("[W") && summary.contains(":"),
                   detail: "使用稳定 window 句柄")

        // The report only keeps previews, so park the untruncated hierarchy +
        // addressable view tree next to it — that is what you actually read when
        // debugging layout or styling from outside the app.
        let deepTree = await withBudget { () async throws -> String in
            try await runtime.execute(arguments: ["op": .string("view_tree"), "maxDepth": .number(30)],
                                      session: session).stringValue
        } ?? "(unavailable)"
        writeArtifact("selfcheck-ui-hierarchy.txt",
                      "# ui_hierarchy(detail:summary) — \(summaryBytes) bytes\n\n\(summary)\n\n"
                      + "# ui_hierarchy(detail:full) — \(fullBytes) bytes\n\n\(full)\n\n"
                      + "# view_tree(maxDepth 30)\n\n\(deepTree)\n")
        writeArtifact("AppAgent/diagnostics/selfcheck-sdk-hierarchy.txt", "# authorized all\n\(all)\n\n# SDK only\n\(sdk)")
        await check(rec, "class_list(HostTabBar)", runtime,
                    ["op": .string("class_list"), "filter": .string("HostTabBar")], session: session)
        // 这条不是参数校验的例行公事：不带 filter 就会把进程里几万个类倒给模型，
        // 是实打实的输出预算事故。其余「坏参数报错」（未知 detail / 未知类 / 坏 path）
        // 都是同一套 guard，看代码就够，不占自检 —— 坏 path 的错误串另有归属判定在用。
        await check(rec, "class_list(no filter) rejected", runtime,
                    ["op": .string("class_list")],
                    expect: .errorContains("'filter' is required"), session: session)
        await check(rec, "method_list(HostTabBarController)", runtime,
                    ["op": .string("method_list"), "class": .string("HostTabBarController")], session: session)
        await check(rec, "property_list(UILabel)", runtime,
                    ["op": .string("property_list"), "class": .string("UILabel")], session: session)
        await check(rec, "get_object_property(view.tag)", runtime,
                    ["op": .string("get_object_property"), "keyPath": .string("view.tag")], session: session)
        await checkKVCOps(rec, session: session, runtime: runtime)
        await check(rec, "view_tree(maxDepth 3)", runtime,
                    ["op": .string("view_tree"), "maxDepth": .number(3)], session: session, preview: 700)

        // 变更类操作（set_view_property / invoke_view_method / JS uiSet）打在自检自己插入的
        // 一次性视图上，而不是真实 UIKit 内部视图 —— 否则自检跑完会把界面改坏，
        // 下次有人打开 app 会以为 UI 有 bug。跑完在本函数末尾移除。
        let hostWindowPrefix = summary.range(of: #"W[0-9]+:"# , options: .regularExpression)
            .map { String(summary[$0]) } ?? ""
        let scratch = await withBudget { () async throws -> String in
            await MainActor.run { installScratchView(windowPrefix: hostWindowPrefix) ?? "" }
        }.flatMap { $0.isEmpty ? nil : $0 }
        rec.record("临时视图已挂载（变更操作不碰真实视图）", ok: scratch != nil,
                   detail: scratch.map { "path=\($0)" } ?? "no window available")

        if let scratch {
            let path = scratch
            await check(rec, "view_info(scratch)", runtime,
                        ["op": .string("view_info"), "path": .string(path)], session: session)
            // 跨 window 寻址（W<n>: 前缀）——摘要给出的 path 就是这种形状
            await check(rec, "view_tree(path: scratch)", runtime,
                        ["op": .string("view_tree"), "path": .string(path), "maxDepth": .number(3)],
                        session: session)
            await checkViewActivate(rec, session: session, runtime: runtime,
                                    windowPrefix: hostWindowPrefix, hiddenPath: path)
            await check(rec, "set_view_property(frame)", runtime, [
                "op": .string("set_view_property"), "path": .string(path),
                "key": .string("frame"), "value": .string("0,0,120,80")
            ], session: session)
            // 改动必须带回原值，否则模型改坏了没有撤销路径
            let setResult = await withBudget { () async throws -> String in
                try await runtime.execute(arguments: [
                    "op": .string("set_view_property"), "path": .string(path),
                    "key": .string("alpha"), "value": .string("0.5")
                ], session: session).stringValue
            } ?? ""
            rec.record("set_view_property 返回改前原值", ok: setResult.contains("previous:"),
                       detail: trimmed(setResult, 160))
            // 把原值写回去 = 回滚
            if let previous = setResult.components(separatedBy: "previous: ").last?
                .components(separatedBy: " ").first {
                await check(rec, "把原值写回即回滚", runtime, [
                    "op": .string("set_view_property"), "path": .string(path),
                    "key": .string("alpha"), "value": .string(previous)
                ], session: session)
                let restored = await withBudget { () async throws -> String in
                    await MainActor.run { scratchView.map { String(format: "%.2f", $0.alpha) } ?? "?" }
                } ?? "?"
                rec.record("alpha 已还原", ok: restored == "1.00" || restored == previous,
                           detail: "alpha=\(restored) (previous=\(previous))")
            }
            await check(rec, "set_view_property(backgroundColor)", runtime, [
                "op": .string("set_view_property"), "path": .string(path),
                "key": .string("backgroundColor"), "value": .string("#3366FF")
            ], session: session)
            await check(rec, "set_view_property(alpha)", runtime, [
                "op": .string("set_view_property"), "path": .string(path),
                "key": .string("alpha"), "value": .string("0.75")
            ], session: session)
            await check(rec, "invoke_view_method(setNeedsLayout)", runtime, [
                "op": .string("invoke_view_method"), "path": .string(path), "selector": .string("setNeedsLayout")
            ], session: session)
            // 变更真的落到了那个视图上（自己的视图才敢精确比对）
            let applied = await withBudget { () async throws -> String in
                await MainActor.run {
                    guard let v = scratchView else { return "(no scratch view)" }
                    return String(format: "frame=%.0fx%.0f alpha=%.2f bg=%@",
                                  v.frame.width, v.frame.height, v.alpha,
                                  v.backgroundColor == nil ? "nil" : "set")
                }
            } ?? "TIMEOUT"
            rec.record("变更已生效在临时视图上", ok: applied == "frame=120x80 alpha=0.75 bg=set",
                       detail: applied)
            await checkReflectionGuards(rec, session: session, runtime: runtime, path: path)
        }

        rec.section("app_hotfix (JS 改运行时)")
        let hotfix = HotfixTool(provider: DefaultHotfixProvider())
        await check(rec, "apply(instant JS)", hotfix, [
            "op": .string("apply"),
            "name": .string("selfcheck-js"),
            "javascript": .string(
                "appagent.log('js patch running');"
                + "var applied = appagent.uiSet('\(scratch ?? "missing-scratch")', 'cornerRadius', '12');"
                + "'js → ' + applied + ' | treeLen=' + appagent.uiTree(2).length;"
            ),
            "applyMode": .string("instant"),
            "summary": .string("selfcheck: JS 改运行时 UI")
        ], session: session)
        await check(rec, "list", hotfix, ["op": .string("list")], session: session)
        // JS 桥和 invoke_view_method 共用反射路径，同一道类型闸门也要拦住 JS 侧。
        let jsGuard = await withBudget { () async throws -> String in
            try await hotfix.execute(arguments: [
                "op": .string("apply"), "name": .string("selfcheck-js-guard"),
                "javascript": .string("appagent.uiInvoke('\(scratch ?? "missing-scratch")', 'setTag:', '[7]')"),
                "applyMode": .string("instant")
            ], session: session).stringValue
        } ?? "TIMEOUT"
        rec.record("JS uiInvoke 也拦原始类型参数", ok: jsGuard.contains("not an object"),
                   detail: trimmed(jsGuard, 220))
        await check(rec, "remove(js-guard 槽位)", hotfix,
                    ["op": .string("remove"), "name": .string("selfcheck-js-guard")], session: session)
        // 坏 JS 必须以错误收场，而不是包成 success:false 的「成功」调用。
        await check(rec, "apply(坏 JS) 报失败", hotfix, [
            "op": .string("apply"), "name": .string("selfcheck-bad-js"),
            "javascript": .string("this is not ( valid javascript"),
            "applyMode": .string("instant")
        ], expect: .errorContains("hotfix apply failed"), session: session)
        await check(rec, "remove(坏 JS 槽位)", hotfix,
                    ["op": .string("remove"), "name": .string("selfcheck-bad-js")], session: session)
        await check(rec, "toggle(on)", hotfix, [
            "op": .string("set_enabled"), "name": .string("selfcheck-js"), "enabled": .bool(true)
        ], session: session)
        await check(rec, "toggle(off)", hotfix, [
            "op": .string("set_enabled"), "name": .string("selfcheck-js"), "enabled": .bool(false)
        ], session: session)
        await check(rec, "toggle(未知补丁) rejected", hotfix, [
            "op": .string("set_enabled"), "name": .string("no-such-patch"), "enabled": .bool(false)
        ], expect: .errorContains("no patch named"), session: session)
        await check(rec, "remove", hotfix, [
            "op": .string("remove"), "name": .string("selfcheck-js")
        ], session: session)
        await check(rec, "remove(未知补丁) rejected", hotfix, [
            "op": .string("remove"), "name": .string("no-such-patch")
        ], expect: .errorContains("no patch named"), session: session)
        let patchesLeft = await withBudget { () async throws -> String in
            try await hotfix.execute(arguments: ["op": .string("list")], session: session).stringValue
        } ?? "TIMEOUT"
        rec.record("补丁槽位已清空（无残留）", ok: patchesLeft == "[]",
                   detail: trimmed(patchesLeft, 200))

        // Reclassify only our disposable view to exercise embedded SDK ownership.
        // Even if the negative check fails, no real SDK or host UI is mutated.
        if let scratch {
            _ = await withBudget { () async throws -> Bool in
                await MainActor.run {
                    guard let view = scratchView else { return false }
                    view.tag = 0
                    HostInspectionUIKit.markAppAgentOwned(view)
                    return true
                }
            }
            await check(rec, "宿主 set_view_property 拒绝嵌入 SDK 临时视图", runtime,
                        ["op": .string("set_view_property"), "path": .string(scratch),
                         "key": .string("tag"), "value": .string("271828")],
                        expect: .errorContains("no view at path"), session: session)
            await check(rec, "宿主 screenshot 拒绝嵌入 SDK 临时视图", ScreenshotTool(),
                        ["path": .string(scratch)], expect: .errorContains("outside"), session: session)
            await check(rec, "授权 SDK view_info 可访问嵌入临时视图", runtime,
                        ["op": .string("view_info"), "path": .string(scratch), "scope": .string("appagent")],
                        session: session)
            let jsDenied = await withBudget { () async throws -> String in
                try await hotfix.execute(arguments: [
                    "op": .string("apply"), "name": .string("selfcheck-sdk-guard"),
                    "javascript": .string("appagent.uiSet('\(scratch)', 'tag', '42')"),
                    "applyMode": .string("instant")
                ], session: session).stringValue
            } ?? "TIMEOUT"
            let unchanged = await withBudget { () async throws -> Bool in
                await MainActor.run { scratchView?.tag == 0 }
            }
            rec.record("宿主 JS 桥拒绝 SDK 且未修改视图",
                       ok: jsDenied.contains("no view at path") && unchanged == true,
                       detail: trimmed(jsDenied, 160))
            await check(rec, "remove(SDK 负向测试槽位)", hotfix,
                        ["op": .string("remove"), "name": .string("selfcheck-sdk-guard")], session: session)
        }


        // 宿主后台服务相关工具由宿主自行注册到 ToolCentral，
        // AppAgent 不再内置，故本自检不再覆盖；宿主侧自检请在宿主工程里做。

        rec.section("device_info")
        let device = DeviceInfoTool()
        // 七个 section 走的是同一个 dispatch，逐条回显只是抄一遍实现。真正的策略是
        // 「问一件事别把整份设备信息吞下去」，所以只验收窄有没有效 + 未知 section 被拒。
        let deviceAll = await withBudget { () async throws -> String in
            try await device.execute(arguments: [:], session: session).stringValue
        } ?? ""
        let devicePower = await withBudget { () async throws -> String in
            try await device.execute(arguments: ["section": .string("power")],
                                     session: session).stringValue
        } ?? ""
        rec.record("section 能把整份设备信息收窄",
                   ok: !deviceAll.isEmpty && devicePower.contains("power")
                    && devicePower.utf8.count < deviceAll.utf8.count,
                   detail: "all=\(deviceAll.utf8.count)B power=\(devicePower.utf8.count)B")
        await check(rec, "section(bogus) rejected", device, ["section": .string("bogus")],
                    expect: .errorContains("Unknown section"), session: session)

        // 把一次性视图摘掉，运行时 UI 回到自检开始前的样子。
        if scratch != nil {
            let removed = await withBudget { () async throws -> Bool in
                await MainActor.run {
                    scratchView?.removeFromSuperview()
                    let detached = scratchView?.superview == nil
                    scratchView = nil
                    return detached
                }
            }
            rec.record("临时视图已移除（UI 无残留）", ok: removed == true,
                       detail: removed == nil ? "TIMEOUT" : (removed! ? "removed" : "still attached"))
        }
    }

    /// 自检期间持有的一次性视图。所有变更类内省操作都打在它身上。
    @MainActor private static var scratchView: UIView?

    // MARK: - KVC 读写 + 类反射（get_object_property / set_object_property / invoke）

    /// 这一组的重点是**失败必须被报成失败**：provider 用 sentinel 字符串表达错误，
    /// 工具层判错一旦漏掉，模型会把 "Failed to read …" 当成读到的值继续推理。
    private static func checkKVCOps(_ rec: Recorder, session: AISession, runtime: SelfCheckRuntimeTools) async {
        await check(rec, "get_object_property(未定义 keyPath) rejected", runtime,
                    ["op": .string("get_object_property"), "keyPath": .string("selfcheckNoSuchKey")],
                    expect: .errorContains("not a declared property/ivar"), session: session)
        await check(rec, "get_object_property(未知类) rejected", runtime,
                    ["op": .string("get_object_property"), "keyPath": .string("view.tag"),
                     "class": .string("NoSuchClassHere")],
                    expect: .errorContains("no target object for KVC"), session: session)

        // KVC 写一遍来回：读原值 → 写 4242 → 读回 → 写回原值 → 确认复位。
        let readTag = { () async -> String in
            await withBudget { () async throws -> String in
                try await runtime.execute(arguments: ["op": .string("get_object_property"),
                                                      "keyPath": .string("view.tag")],
                                          session: session).stringValue
            } ?? "TIMEOUT"
        }
        let originalTag = await readTag()
        await check(rec, "set_object_property(view.tag=4242)", runtime,
                    ["op": .string("set_object_property"), "keyPath": .string("view.tag"),
                     "value": .string("4242")], session: session)
        let afterWrite = await readTag()
        rec.record("set_object_property 写入可读回", ok: afterWrite == "4242",
                   detail: "before=\(originalTag) after=\(afterWrite)")
        if originalTag != "TIMEOUT" {
            await check(rec, "set_object_property 写回原值", runtime,
                        ["op": .string("set_object_property"), "keyPath": .string("view.tag"),
                         "value": .string(originalTag)], session: session)
            let restored = await readTag()
            rec.record("view.tag 已复位（KVC 无残留）", ok: restored == originalTag,
                       detail: "tag=\(restored) (original=\(originalTag))")
        }
        await check(rec, "set_object_property(未定义 keyPath) rejected", runtime,
                    ["op": .string("set_object_property"), "keyPath": .string("selfcheckNoSuchKey"),
                     "value": .string("1")],
                    expect: .errorContains("not a declared property/ivar"), session: session)

        // The top page is the selected tab's content, not HostTabBarController.
        // Host scope must not fall back to its class object; approved all may.
        await check(rec, "invoke(HostTabBarController.description) host 拒绝类对象回退", runtime,
                    ["op": .string("invoke_method"), "class": .string("HostTabBarController"),
                     "selector": .string("description")],
                    expect: .errorContains("selector description not found on HostTabBarController instance/class"),
                    session: session, preview: 200)
        // Go through execute → HostInspectionAccess → SelfCheckDecisionResponder,
        // not a provider call with a fabricated all-scope context.
        await check(rec, "invoke(HostTabBarController.description) 授权 all 放行类方法", runtime,
                    ["op": .string("invoke_method"), "class": .string("HostTabBarController"),
                     "selector": .string("description"), "scope": .string("all")],
                    expect: .ok, session: session, preview: 200)
        await check(rec, "invoke(未知类) rejected", runtime,
                    ["op": .string("invoke_method"), "class": .string("NoSuchClassHere"),
                     "selector": .string("description")],
                    expect: .errorContains("class not found"), session: session)
        await check(rec, "invoke(未知 selector) rejected", runtime,
                    ["op": .string("invoke_method"), "class": .string("HostTabBarController"),
                     "selector": .string("selfcheckNoSuchSelector")],
                    expect: .errorContains("not found"), session: session)
        await check(rec, "invoke(缺 selector) rejected", runtime,
                    ["op": .string("invoke_method"), "class": .string("HostTabBarController")],
                    expect: .errorContains("required"), session: session)
    }

    // MARK: - 反射闸门：原始类型的参数/返回值必须在调用前被拒

    /// `perform(_:with:)` 只按对象指针传参收值。`setTag:` 收 NSInteger、`isHidden` 返回 BOOL，
    /// 硬调过去会把 NSNumber 的指针当整数写进去、或把 1 当对象解引用崩掉。所以这里既验
    /// 「被拒」，也验「拒完 tag 没被写脏」。
    private static func checkReflectionGuards(
        _ rec: Recorder, session: AISession, runtime: SelfCheckRuntimeTools, path: String
    ) async {
        // Object-compatible ABI is necessary, not sufficient: description is an
        // arbitrary selector, so host must reject it and only approved all may run it.
        await check(rec, "invoke_view_method(description) host 拒绝任意 selector", runtime,
                    ["op": .string("invoke_view_method"), "path": .string(path),
                     "selector": .string("description")],
                    expect: .errorContains("selector description requires all scope"), session: session)
        // 授权前置校验：注定失败的调用必须在「问用户」之前就能判出来。真机上这一步缺失，
        // 用户为一个不可能成功的 invoke_view_method(delegate) 点掉了 4.9 秒的「允许」。
        // 这里直接问工具的预检入口 —— 它必须不执行就给出与执行阶段一致的拒绝理由。
        // 用 description 而不是真机那次的 delegate：临时视图是个纯 UIView，不响应 delegate，
        // 会先被「selector 不存在」挡掉，测不到作用域白名单这条规则。
        let preflightScope = await runtime.preflightRejection(
            for: ["op": .string("invoke_view_method"), "path": .string(path), "selector": .string("description")],
            session: session
        )
        rec.record("预检在授权前拦下受限 selector",
                   ok: preflightScope?.contains("requires all scope") == true,
                   detail: preflightScope ?? "nil（没拦住）")
        let preflightPrimitive = await runtime.preflightRejection(
            for: ["op": .string("invoke_view_method"), "path": .string(path),
                  "selector": .string("setTag:"), "argumentsJSON": .string("[1]")],
            session: session
        )
        rec.record("预检在授权前拦下原始类型参数",
                   ok: preflightPrimitive?.contains("not an object") == true,
                   detail: preflightPrimitive ?? "nil（没拦住）")
        // 能正常执行的调用不许被预检误伤，否则等于把功能拦死了。
        let preflightAllowed = await runtime.preflightRejection(
            for: ["op": .string("invoke_view_method"), "path": .string(path),
                  "selector": .string("setNeedsLayout")],
            session: session
        )
        rec.record("预检放行白名单内的 selector", ok: preflightAllowed == nil,
                   detail: preflightAllowed ?? "nil（放行）")
        await check(rec, "invoke_view_method(description) 授权 all 放行对象返回值", runtime,
                    ["op": .string("invoke_view_method"), "path": .string(path),
                     "selector": .string("description"), "scope": .string("all")],
                    expect: .ok, session: session, preview: 200)
        // Scope approval must never bypass the primitive ABI guard.
        for scope in ["host", "all"] {
            await check(rec, "invoke_view_method(setTag:, scope:\(scope)) 拒绝原始类型参数", runtime,
                        ["op": .string("invoke_view_method"), "path": .string(path), "scope": .string(scope),
                         "selector": .string("setTag:"), "argumentsJSON": .string("[7]")],
                        expect: .errorContains("not an object"), session: session)
            await check(rec, "invoke_view_method(isHidden, scope:\(scope)) 拒绝原始类型返回值", runtime,
                        ["op": .string("invoke_view_method"), "path": .string(path), "scope": .string(scope),
                         "selector": .string("isHidden")],
                        expect: .errorContains("not an object"), session: session)
        }
        await check(rec, "invoke_view_method(未知 selector) rejected", runtime,
                    ["op": .string("invoke_view_method"), "path": .string(path),
                     "selector": .string("selfcheckNoSuchSelector")],
                    expect: .errorContains("not found"), session: session)
        let tag = await withBudget { () async throws -> Int in
            await MainActor.run { scratchView?.tag ?? -1 }
        } ?? -1
        rec.record("被拒的 setTag: 没写脏 tag", ok: tag == 0, detail: "tag=\(tag)")

        // 写类操作的失败文案五花八门，必须条条都报成失败。
        // set_view_property reads the rollback value first; an unknown key fails that read
        // before any setter is attempted, and mutationOutput must still report an error.
        await check(rec, "set_view_property(未知 key) rejected", runtime,
                    ["op": .string("set_view_property"), "path": .string(path),
                     "key": .string("selfcheckNoSuchKey"), "value": .string("1")],
                    expect: .errorContains("not a declared property/ivar"), session: session)
        await check(rec, "set_view_property(坏 rect) rejected", runtime,
                    ["op": .string("set_view_property"), "path": .string(path),
                     "key": .string("frame"), "value": .string("garbage")],
                    expect: .errorContains("Invalid rect"), session: session)
        await check(rec, "set_view_property(坏 alpha) rejected", runtime,
                    ["op": .string("set_view_property"), "path": .string(path),
                     "key": .string("alpha"), "value": .string("abc")],
                    expect: .errorContains("Invalid alpha"), session: session)
        await check(rec, "set_view_property(纯 UIView 没有 text) rejected", runtime,
                    ["op": .string("set_view_property"), "path": .string(path),
                     "key": .string("text"), "value": .string("x")],
                    expect: .errorContains("no text/title"), session: session)
        // KVC 兜底分支也要能被判成成功（成功文案统一 "OK." 起头）。
        await check(rec, "set_view_property(KVC 兜底 accessibilityLabel)", runtime,
                    ["op": .string("set_view_property"), "path": .string(path),
                     "key": .string("accessibilityLabel"), "value": .string("selfcheck")],
                    session: session)
        await check(rec, "view_tree(坏 path) rejected", runtime,
                    ["op": .string("view_tree"), "path": .string("99/99")],
                    expect: .errorContains("no view at path"), session: session)
        await check(rec, "view_info(不存在的 window) rejected", runtime,
                    ["op": .string("view_info"), "path": .string("W9:0")],
                    expect: .errorContains("no view at path"), session: session)
    }

    // MARK: - 运行时内省用的一次性视图 / 按钮

    /// 往宿主 window 挂一个不可见、不响应交互的一次性视图。
    /// 自检结束后移除，运行时 UI 不留痕迹。
    @MainActor
    private static func installScratchView(windowPrefix: String) -> String? {
        guard let window = DemoAgentHolder.hostTabBarController?.viewIfLoaded?.window else { return nil }
        let scratch = UIView(frame: CGRect(x: 0, y: 0, width: 10, height: 10))
        scratch.isUserInteractionEnabled = false
        scratch.isHidden = true
        window.addSubview(scratch)
        scratchView = scratch
        return "\(windowPrefix)\(window.subviews.count - 1)"
    }

    /// 「模拟点击」只看返回的 `OK.` 是不信的 —— 必须证明 action 真的被打出去了。
    /// 所以挂一个一次性按钮，它自己数被触发了几次；不去点 Demo 首页的真按钮：
    /// Haptic 没有可观测副作用，「能力自检」会递归调起自己。
    @MainActor
    private static func installProbeButton(windowPrefix: String) -> (button: String, inert: String)? {
        guard let window = DemoAgentHolder.hostTabBarController?.viewIfLoaded?.window else { return nil }
        let button = SelfCheckProbeButton(frame: CGRect(x: 0, y: 0, width: 10, height: 10))
        button.addTarget(button, action: #selector(SelfCheckProbeButton.probeFired), for: .touchUpInside)
        window.addSubview(button)
        let buttonPath = "\(windowPrefix)\(window.subviews.count - 1)"
        probeButton = button
        // Activation requires a visible, interactive target, separate from the hidden mutation scratch.
        let inert = UIView(frame: CGRect(x: 12, y: 0, width: 10, height: 10))
        window.addSubview(inert)
        probeInertView = inert
        return (buttonPath, "\(windowPrefix)\(window.subviews.count - 1)")
    }

    @MainActor private static var probeButton: SelfCheckProbeButton?
    @MainActor private static var probeInertView: UIView?

    /// `view_activate` 的端到端回归：按钮要真被触发、event 参数要真生效、不可激活的目标
    /// 必须报错而不是返回一个让模型误以为点过了的 `OK.`。
    private static func checkViewActivate(
        _ rec: Recorder, session: AISession, runtime: SelfCheckRuntimeTools,
        windowPrefix: String, hiddenPath: String
    ) async {
        guard canCheckForegroundActions(session) else {
            await check(rec, "后台 view_activate 不点按", runtime,
                        ["op": .string("view_activate"), "path": .string(hiddenPath)],
                        expect: .errorContains("not_foreground"), session: session)
            return
        }
        guard let paths = await MainActor.run(body: { installProbeButton(windowPrefix: windowPrefix) }) else {
            rec.record("探针按钮已挂载", ok: false, detail: "no window available")
            return
        }
        let buttonPath = paths.button
        let activated = await withBudget { () async throws -> String in
            try await runtime.execute(arguments: [
                "op": .string("view_activate"), "path": .string(buttonPath)
            ], session: session).stringValue
        } ?? "TIMEOUT"
        let firedAfterTap = await MainActor.run { probeButton?.firedCount ?? -1 }
        rec.record("view_activate 打出 touchUpInside 且 action 真的跑了",
                   ok: activated.hasPrefix("OK.") && activated.contains("sendActions(touchUpInside)")
                       && firedAfterTap == 1,
                   detail: "fired=\(firedAfterTap) · \(trimmed(activated, 160))")
        // 指定别的 event 不能顺手把 touchUpInside 也打一遍，否则 event 参数等于摆设。
        let touchDown = await withBudget { () async throws -> String in
            try await runtime.execute(arguments: [
                "op": .string("view_activate"), "path": .string(buttonPath),
                "event": .string("touchDown")
            ], session: session).stringValue
        } ?? "TIMEOUT"
        let firedAfterDown = await MainActor.run { probeButton?.firedCount ?? -1 }
        rec.record("view_activate 的 event 参数真的生效",
                   ok: touchDown.contains("sendActions(touchDown)") && firedAfterDown == firedAfterTap,
                   detail: "fired=\(firedAfterDown)（应仍为 \(firedAfterTap)） · \(trimmed(touchDown, 120))")
        // 不可激活的目标必须报错。返回假 OK 比报错更糟：模型会以为点过了，继续往下推理。
        await check(rec, "view_activate 拒绝不可激活的目标", runtime,
                    ["op": .string("view_activate"), "path": .string(paths.inert)],
                    expect: .errorContains("no activatable target"), session: session)
        await check(rec, "view_activate 拒绝隐藏的临时目标", runtime,
                    ["op": .string("view_activate"), "path": .string(hiddenPath)],
                    expect: .errorContains("hidden or transparent"), session: session)
        let removed = await MainActor.run { () -> Bool in
            probeButton?.removeFromSuperview()
            probeInertView?.removeFromSuperview()
            let detached = probeButton?.superview == nil && probeInertView?.superview == nil
            probeButton = nil
            probeInertView = nil
            return detached
        }
        rec.record("探针按钮已移除（UI 无残留）", ok: removed, detail: removed ? "removed" : "still attached")
    }
    // MARK: - host-storage: 沙箱文件 / UserDefaults

    private static func checkHostStorage(_ rec: Recorder, session: AISession) async {
        rec.section("file: host://sandbox")
        let sandbox = FileTool(registry: FileResourceRegistry(
            hostResources: [
                .host(
                    name: "sandbox",
                    summary: "Demo host sandbox",
                    rootURL: URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true),
                    operations: Set(FileResourceOperation.allCases)
                )
            ]
        ))
        await check(rec, "write", sandbox, [
            "op": .string("write"),
            "uri": .string("host://sandbox/Documents/selfcheck.txt"),
            "content": .string("hello-selfcheck")
        ], session: session)
        await check(rec, "read", sandbox,
                    ["op": .string("read"), "uri": .string("host://sandbox/Documents/selfcheck.txt")], session: session)
        await check(rec, "list(Documents)", sandbox,
                    ["op": .string("list"), "uri": .string("host://sandbox/Documents")], session: session)
        await check(rec, "delete", sandbox,
                    ["op": .string("delete"), "uri": .string("host://sandbox/Documents/selfcheck.txt")], session: session)
        await check(rec, "traversal rejected", sandbox,
                    ["op": .string("read"), "uri": .string("host://sandbox/../../../etc/passwd")],
                    expect: .errorContains("path"), session: session)

        rec.section("app_user_defaults")
        let defaults = AppUserDefaultsTool()
        await check(rec, "write", defaults, [
            "op": .string("write"), "key": .string("selfcheck_flag"), "value": .string("42")
        ], session: session)
        await check(rec, "read", defaults,
                    ["op": .string("read"), "key": .string("selfcheck_flag")], session: session)
        await check(rec, "list(prefix selfcheck)", defaults,
                    ["op": .string("list"), "prefix": .string("selfcheck")], session: session)
        await check(rec, "remove", defaults,
                    ["op": .string("remove"), "key": .string("selfcheck_flag")], session: session)
    }

    // MARK: - file group: 沙箱内文本文件读写检索

    private static func checkSandboxFileTools(_ rec: Recorder, session: AISession) async {
        rec.section("file")
        let file = FileTool()
        await check(rec, "file write", file, [
            "op": .string("write"),
            "uri": .string("agent://workspace/selfcheck/notes.txt"),
            "content": .string("alpha\nbeta-marker\ngamma")
        ], session: session)
        await check(rec, "file read", file,
                    ["op": .string("read"), "uri": .string("agent://workspace/selfcheck/notes.txt")], session: session)
        await check(rec, "file read(offset+limit)", file, [
            "op": .string("read"),
            "uri": .string("agent://workspace/selfcheck/notes.txt"),
            "offset": .number(2), "limit": .number(1)
        ], session: session)
        await check(rec, "file search(content)", file, [
            "op": .string("search"),
            "uri": .string("agent://workspace/selfcheck"),
            "pattern": .string("beta-marker"),
            "target": .string("content")
        ], session: session)
        await check(rec, "file search(files)", file, [
            "op": .string("search"),
            "uri": .string("agent://workspace/selfcheck"),
            "pattern": .string("*.txt"),
            "target": .string("files")
        ], session: session)
        await check(rec, "file read(missing) rejected", file,
                    [
                        "op": .string("read"),
                        "uri": .string("agent://workspace/selfcheck/does-not-exist.txt")
                    ],
                    expect: .errorContains("not found"), session: session)
    }
    // MARK: - core: memory / todo / clarify / clipboard / haptic / tts / delegate

    private static func checkCoreTools(_ rec: Recorder, session: AISession) async {
        rec.section("memory")
        let memory = MemoryTool()
        let added = await withBudget { () async throws -> String in
            try await memory.execute(arguments: [
                "op": .string("add"),
                "content": .string("selfcheck 用户偏好：报告用中文"),
                "tags": .array([.string("selfcheck")])
            ], session: session).stringValue
        }
        var addedId: String?
        if let added,
           let json = (try? JSONSerialization.jsonObject(with: Data(added.utf8))) as? [String: Any],
           let id = json["id"] as? String {
            addedId = id
            rec.record("add", ok: true, detail: trimmed(added))
        } else {
            rec.record("add", ok: false, detail: trimmed(added ?? "TIMEOUT"))
        }
        await check(rec, "search", memory,
                    ["op": .string("search"), "query": .string("selfcheck")], session: session)
        await check(rec, "remove(bogus id) rejected", memory,
                    ["op": .string("remove"), "id": .string("no-such-entry")],
                    expect: .errorContains("No memory entry"), session: session)
        if let id = addedId {
            await check(rec, "remove(real id)", memory,
                        ["op": .string("remove"), "id": .string(id)], session: session)
        }

        rec.section("todo")
        let todo = TodoTool()
        await check(rec, "replace", todo, [
            "op": .string("replace"),
            "todos": .array([
                .object(["id": .string("t1"), "content": .string("跑自检"), "status": .string("in_progress")]),
                .object(["id": .string("t2"), "content": .string("看报告"), "status": .string("pending")])
            ])
        ], session: session)
        await check(rec, "list", todo, ["op": .string("list")], session: session)
        await check(rec, "upsert", todo, [
            "op": .string("upsert"),
            "todos": .array([
                .object(["id": .string("t1"), "content": .string("跑自检"), "status": .string("completed")])
            ])
        ], session: session)

        rec.section("clarify")
        // The demo installs a delegate that auto-answers, so the round trip is exercised.
        await check(rec, "question with choices", ClarifyTool(), [
            "question": .string("自检要不要继续？"),
            "choices": .array([.string("继续"), .string("停止")])
        ], session: session)

        rec.section("clipboard / haptic / text_to_speech")
        let clipboard = ClipboardTool()
        await check(rec, "clipboard write", clipboard,
                    ["op": .string("write"), "content": .string("selfcheck-clip")], session: session)
        await check(rec, "clipboard read", clipboard,
                    ["op": .string("read")], session: session)
        // 只清掉自己写进去的内容，不去「先读旧值再还原」——读一段别的来源写入的
        // 剪贴板会触发系统粘贴授权，无人点确认时会一直卡住（实测卡死过一次）。
        let cleared = await withBudget { () async throws -> Bool in
            await MainActor.run {
                UIPasteboard.general.items = []
                return UIPasteboard.general.hasStrings == false
            }
        }
        rec.record("剪贴板已清理", ok: cleared == true, detail: cleared == nil ? "TIMEOUT" : "cleared")
        await check(rec, "haptic(medium)", HapticTool(), ["style": .string("medium")], session: session)
        await check(rec, "haptic(selection)", HapticTool(), ["style": .string("selection")], session: session)
        await check(rec, "text_to_speech", TextToSpeechTool(), [
            "text": .string("self check"), "language": .string("en-US"), "rate": .number(0.5)
        ], session: session)
        await check(rec, "text_to_speech(empty) rejected", TextToSpeechTool(),
                    ["text": .string("")],
                    expect: .errorContains("Missing required parameter"), session: session)

        rec.section("delegate_task")
        // No model is configured in the ephemeral self-check agent, so this must
        // fail fast with a model-side error rather than hanging.
        await check(rec, "delegate without model degrades", DelegateTaskTool(), [
            "goal": .string("回一句 ok")
        ], expect: .completes, session: session)
    }
    // MARK: - skills: 发现 / 查看 / 创建 / 删除

    private static func checkSkills(_ rec: Recorder, session: AISession) async {
        rec.section("skill")
        guard let manager = session.agentMask?.agent?.skillsManager else {
            rec.record("skillsManager available", ok: false, detail: "session has no agent")
            return
        }
        let skill = SkillTool(manager: manager)

        await check(rec, "catalog(before)", skill, [:], session: session)
        await check(rec, "create", skill, [
            "op": .string("create"),
            "name": .string("selfcheck-skill"),
            "content": .string("""
                ---
                name: selfcheck-skill
                description: 自检临时技能
                ---

                # selfcheck
                这是一个由能力自检创建的临时技能。
                """)
        ], session: session)
        await check(rec, "load", skill, [
            "op": .string("load"),
            "name": .string("selfcheck-skill")
        ], session: session)
        await check(rec, "catalog(after)", skill, [:], session: session)
        await check(rec, "delete", skill, [
            "op": .string("delete"),
            "name": .string("selfcheck-skill")
        ], session: session)
        await check(rec, "load(missing) rejected", skill,
                    ["op": .string("load"), "name": .string("selfcheck-skill")],
                    expect: .errorContains("not found"), session: session)
    }

    // MARK: - session: 自我感知 / 搜索 / 管理

    private static func checkSessionTools(_ rec: Recorder, session: AISession) async {
        rec.section("session")
        let sessions = SessionTool()
        await check(rec, "search", sessions, [
            "op": .string("search"),
            "query": .string("selfcheck"),
            "limit": .number(5)
        ], session: session)
        await check(rec, "list", sessions, ["op": .string("list")], session: session, preview: 500)
        await check(rec, "set_model(bad ref) rejected", sessions,
                    ["op": .string("set_model"), "model": .string("nope/none")],
                    expect: .errorContains("nope"), session: session)
        // 只留两条不可逆边界：clear 一律禁用、delete 不许删掉自己正在跑的会话。
        // rename / switch / archive / archived / restore / read / models 是逐条 CRUD 回显，
        // 看代码就能判断，而且旧写法跑完会在会话列表里留一条 selfcheck 垃圾会话。
        await check(rec, "clear rejected", sessions,
                    ["op": .string("clear"), "session_id": .string(session.id)],
                    expect: .errorContains("irreversibly"), session: session)
        await check(rec, "delete(current) rejected", sessions,
                    ["op": .string("archive"), "session_id": .string(session.id)],
                    expect: .errorContains("current"), session: session)
        // 建一个一次性会话，只为验证「删别人是允许的」，跑完立刻删掉，不留残留。
        let throwaway = await withBudget { () async throws -> String? in
            let out = try await sessions.execute(
                arguments: ["op": .string("create"), "title": .string("selfcheck-throwaway")],
                session: session
            )
            let json = (try? JSONSerialization.jsonObject(with: Data(out.stringValue.utf8)))
                as? [String: Any]
            return json?["session_id"] as? String
        } ?? nil
        if let throwaway {
            await check(rec, "delete(非当前会话) 允许", sessions,
                        ["op": .string("archive"), "session_id": .string(throwaway)], session: session)
        } else {
            rec.record("delete(非当前会话) 允许", ok: false, detail: "create 没返回 session_id")
        }

        // session.chat_panel：只改会话数据（随会话落盘），不碰 UIKit。
        await check(rec, "chat_panel(full)", sessions,
                    ["op": .string("chat_panel"), "state": .string("full")],
                    session: session)
        await check(rec, "chat_panel(bad state) rejected", sessions,
                    ["op": .string("chat_panel"), "state": .string("nope")],
                    expect: .errorContains("state"), session: session)
        await check(rec, "chat_panel(half)", sessions,
                    ["op": .string("chat_panel"), "state": .string("half")],
                    session: session)
    }
    // MARK: - 需宿主注入 Provider 的工具

    private static func canCheckForegroundActions(_ session: AISession) -> Bool {
        let binding = session.uiBinding
        return binding?.isUIVisible == true && binding?.isApplicationActive == true
    }

    private static func checkHostProviderTools(_ rec: Recorder, session: AISession) async {
        rec.section("app_state / open_entry / app_action (demo providers)")
        // open_entry 会真的切 tab，记下原位置，这一节结束后还原。
        let previousTab = await withBudget { () async throws -> Int? in
            await MainActor.run { DemoAgentHolder.hostTabBarController?.selectedIndex }
        } ?? nil
        // app_state 读的是会话装上的宿主状态：临时装一个，查完卸掉。
        _ = try? await session.installHostStateProvider(await DemoHostState.make())
        await check(rec, "app_state", AppStateTool(), [:], session: session)
        await session.removeHostStateProvider()

        let openEntry = AppOpenEntryTool(provider: DemoEntryProvider())
        await check(rec, "open_entry list entries", openEntry, [:], session: session)
        let shouldNavigate = canCheckForegroundActions(session)
        let opening = await withBudget {
            try await openEntry.execute(arguments: ["entryKey": .string("profile")], session: session)
        }
        let profileTab: Bool = await MainActor.run { DemoAgentHolder.hostTabBarController?.selectedIndex == 2 }
        let tabUnchanged: Bool = await MainActor.run { DemoAgentHolder.hostTabBarController?.selectedIndex == previousTab }
        if case .json(let receipt)? = opening {
            let ok = shouldNavigate
                ? receipt["submitted"] == .bool(true) && profileTab
                : receipt["code"] == .string("not_foreground") && tabUnchanged
            rec.record("open_entry(profile)", ok: ok, detail: opening?.stringValue ?? "")
        } else {
            rec.record("open_entry(profile)", ok: false, detail: opening?.stringValue ?? "no result")
        }
        await check(rec, "open_entry(unknown) rejected", openEntry,
                    ["entryKey": .string("nowhere")],
                    expect: .errorContains("nowhere"), session: session)

        let action = AppActionTool(provider: DemoActionProvider())
        await check(rec, "app_action list actions", action, [:], session: session)
        await check(rec, "app_action(toggle_dark_mode)", action, [
            "action": .string("toggle_dark_mode"),
            "parameters": .object(["enabled": .bool(true)])
        ], expect: shouldNavigate ? .ok : .errorContains("not_foreground"), session: session)
        await check(rec, "app_action(unknown) rejected", action,
                    ["action": .string("nope")],
                    expect: .errorContains("nope"), session: session)
        guard shouldNavigate else { return }
        // 深浅色是全局观感，测完复位成跟随系统。
        let styleReset = await withBudget { () async throws -> Bool in
            await MainActor.run {
                DemoAgentHolder.hostTabBarController?.overrideUserInterfaceStyle = .unspecified
                return DemoAgentHolder.hostTabBarController?.overrideUserInterfaceStyle == .unspecified
            }
        }
        rec.record("深浅色已复位", ok: styleReset == true,
                   detail: styleReset == nil ? "TIMEOUT" : (styleReset! ? "unspecified" : "host tab bar missing"))
        if let previousTab {
            let tabReset = await withBudget { () async throws -> Bool in
                await MainActor.run {
                    DemoAgentHolder.hostTabBarController?.selectedIndex = previousTab
                    return DemoAgentHolder.hostTabBarController?.selectedIndex == previousTab
                }
            }
            rec.record("tab 已复位", ok: tabReset == true,
                       detail: tabReset == nil ? "TIMEOUT" : "selectedIndex=\(previousTab)")
        }

        rec.section("web_search / screenshot")
        await check(rec, "web_search(with provider)",
                    WebSearchTool(provider: DemoWebSearchProvider()),
                    ["query": .string("appagent"), "limit": .number(2)], session: session)
        await check(rec, "web_search(no provider) rejected", WebSearchTool(),
                    ["query": .string("appagent")],
                    expect: .errorContains("provider"), session: session)
        // screenshot 取代了原来的 vision_analyze：agent 真正需要的是「看自己现在长什么样」，
        // 而不是「分析一张宿主注入的外部图片」。
        let shot = ScreenshotTool()
        for (target, passed, detail) in await checkPresentedScreenshot(session: session) {
            rec.record("screenshot \(target) includes presented secondary window", ok: passed, detail: detail)
        }
        // 默认内联给模型看：走 Tool.Output.image，两种协议的 mapper 各自转成多模态 block
        let inlineShot = await withBudget { () async throws -> Tool.Output in
            try await shot.execute(arguments: ["maxWidth": .number(512)], session: session)
        }
        if let inlineShot {
            let images = inlineShot.images
            rec.record("screenshot 默认内联为图片", ok: images.count == 1,
                       detail: images.first.map { "\($0.mediaType), \($0.data.count) bytes" } ?? "无图片")
            rec.record("图片带文字说明（纯文本通道也自解释）",
                       ok: inlineShot.stringValue.contains("Screenshot of"),
                       detail: trimmed(inlineShot.stringValue, 120))
            if let image = images.first {
                let attachment = AIAgentMessage.ImageAttachment(data: image.data, mediaType: image.mediaType)
                let message = AIAgentMessage(role: .user, content: [.toolResult(
                    AIAgentMessage.ToolCallResult(toolCallId: "shot", content: image.caption,
                                                  images: [attachment]))])
                // Anthropic：图片进 tool_result.content 数组
                let anthropic = (try? JSONEncoder().encode(AnthropicMapper.toAnthropicMessages([message])))
                    .flatMap { String(data: $0, encoding: .utf8) } ?? ""
                rec.record("Anthropic wire 带 image block",
                           ok: anthropic.contains("\"type\":\"image\"") && anthropic.contains("media_type"),
                           detail: anthropic.isEmpty ? "编码失败" : "tool_result.content 数组内含 image")
                // OpenAI chat：role:"tool" 只吃字符串，图片跟一条 user 消息
                let chat = OpenAIChatCompletionsMapper.toMessages([message], system: [])
                let hasImageURL = chat.contains { msg in
                    guard let parts = msg["content"] as? [[String: Any]] else { return false }
                    return parts.contains { $0["type"] as? String == "image_url" }
                }
                rec.record("OpenAI chat wire 带 image_url", ok: hasImageURL,
                           detail: "\(chat.count) 条消息（tool + 追加的 user）")
                // OpenAI Responses：input_image
                let responses = OpenAIResponsesMapper.toInput([message])
                let hasInputImage = responses.contains { item in
                    guard let parts = item["content"] as? [[String: Any]] else { return false }
                    return parts.contains { $0["type"] as? String == "input_image" }
                }
                rec.record("OpenAI responses wire 带 input_image", ok: hasInputImage,
                           detail: "\(responses.count) 个 input item")
            }
        } else {
            rec.record("screenshot 默认内联为图片", ok: false, detail: "TIMEOUT")
        }
        await check(rec, "screenshot(save_as_file) 落盘", shot,
                    ["name": .string("selfcheck-window"), "maxWidth": .number(512),
                     "save_as_file": .bool(true)],
                    session: session)
        await check(rec, "screenshot(bad path) rejected", shot,
                    ["path": .string("99/99")],
                    expect: .errorContains("outside"), session: session)
        rec.record("screenshot 是纯读（safe）", ok: shot.safetyLevel(for: [:]) == .safe,
                   detail: shot.safetyLevel(for: [:]).rawValue)
    }

    // MARK: - 安全模型：op 级分级 + 只读边界

    /// 纯判定，不执行任何工具 —— 锁住「同一个工具里读和写不同级」这条约定。
    @MainActor
    private static func checkPresentedScreenshot(session: AISession) async -> [(String, Bool, String)] {
        let scenes = UIApplication.shared.connectedScenes.compactMap { scene in
            scene as? UIWindowScene
        }
        guard let scene = scenes.first(where: { scene in
            scene.activationState == .foregroundActive
        }) else {
            return [("app/screen", false, "no active scene")]
        }
        let window = UIWindow(windowScene: scene)
        let root = UIViewController()
        root.view.backgroundColor = .red
        window.rootViewController = root
        window.windowLevel = UIWindow.Level(rawValue: UIWindow.Level.alert.rawValue + 10)
        window.isHidden = false
        defer {
            window.isHidden = true
        }
        let modal = UIViewController()
        modal.view.backgroundColor = .green
        modal.modalPresentationStyle = .fullScreen
        await withCheckedContinuation { done in
            root.present(modal, animated: false) {
                done.resume()
            }
        }
        var results: [(String, Bool, String)] = []
        let path = DefaultRuntimeInspectProvider.addressablePath(of: window, context: .init())
        for target in ["app", "screen", "window"] {
            var arguments: [String: JSONValue] = [
                "target": .string(target == "window" ? "app" : target), "maxWidth": .number(128)
            ]
            if target == "window" {
                guard let path else {
                    results.append((target, false, "no window handle"))
                    continue
                }
                arguments["path"] = .string(path)
            }
            let output = try? await ScreenshotTool().execute(arguments: arguments, session: session)
            var pixel = [UInt8](repeating: 0, count: 4)
            if let data = output?.images.first?.data, let image = UIImage(data: data)?.cgImage,
               let crop = image.cropping(to: CGRect(x: image.width / 2, y: image.height / 2, width: 1, height: 1)) {
                pixel.withUnsafeMutableBytes { bytes in
                    let cg = CGContext(data: bytes.baseAddress, width: 1, height: 1, bitsPerComponent: 8,
                                       bytesPerRow: 4, space: CGColorSpaceCreateDeviceRGB(),
                                       bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
                    cg?.draw(crop, in: CGRect(x: 0, y: 0, width: 1, height: 1))
                }
            }
            results.append((target, pixel[1] > 180 && pixel[0] < 80 && pixel[2] < 80, "\(pixel)"))
        }
        return results
    }

    private static func checkSafetyModel(_ rec: Recorder) {
        rec.section("op 级安全分级")

        func expect(_ label: String, _ actual: Tool.SafetyLevel, _ wanted: Tool.SafetyLevel) {
            rec.record(label, ok: actual == wanted, detail: "\(actual.rawValue) (期望 \(wanted.rawValue))")
        }

        let runtime = SelfCheckRuntimeTools(provider: DefaultRuntimeInspectProvider())
        expect("app_ui ui_hierarchy = safe",
               runtime.safetyLevel(for: ["op": .string("ui_hierarchy")]), .safe)
        expect("app_runtime_inspect set_view_property = moderate",
               runtime.safetyLevel(for: ["op": .string("set_view_property")]), .moderate)
        expect("app_runtime_inspect invoke_method = sensitive",
               runtime.safetyLevel(for: ["op": .string("invoke_method")]), .sensitive)

        let file = FileTool()
        expect("file list = safe", file.safetyLevel(for: ["op": .string("list")]), .safe)
        expect("file delete = sensitive", file.safetyLevel(for: ["op": .string("delete")]), .sensitive)

        let hotfix = HotfixTool(provider: DefaultHotfixProvider())
        expect("app_hotfix list = safe", hotfix.safetyLevel(for: ["op": .string("list")]), .safe)
        expect("app_hotfix apply = dangerous", hotfix.safetyLevel(for: ["op": .string("apply")]), .dangerous)

        // 缺 op 不能降级成 safe，否则模型省掉参数就绕过闸门
        let missingOpSafe = [
            runtime.safetyLevel(for: [:]), file.safetyLevel(for: [:]),
            hotfix.safetyLevel(for: [:]), AppUserDefaultsTool().safetyLevel(for: [:])
        ].allSatisfy { $0 > .safe }
        rec.record("缺 op 时不降级为 safe", ok: missingOpSafe,
                   detail: missingOpSafe ? "全部 > safe" : "有工具在缺参数时降到了 safe")

        rec.section("只读边界（Codex sandbox_mode 的 iOS 对应物）")
        let readOnlyBlocks = [Tool.SafetyLevel.moderate, .sensitive, .dangerous]
            .allSatisfy { LLMExecutor.isBlockedByMutationPolicy(.readOnly, level: $0) }
        rec.record("readOnly 拦下所有变更", ok: readOnlyBlocks,
                   detail: readOnlyBlocks ? "moderate/sensitive/dangerous 均被拒" : "有级别漏过")
        rec.record("readOnly 不拦纯读",
                   ok: !LLMExecutor.isBlockedByMutationPolicy(.readOnly, level: .safe),
                   detail: "safe 放行")
        let allowedPasses = [Tool.SafetyLevel.safe, .moderate, .sensitive, .dangerous]
            .allSatisfy { !LLMExecutor.isBlockedByMutationPolicy(.allowed, level: $0) }
        rec.record("allowed 交给逐次授权", ok: allowedPasses, detail: "不在边界层拦截")
    }

    // MARK: - 调试记录器 + 过程区渲染

    // MARK: - web_fetch：读公网内容

    private static func checkWebFetch(_ rec: Recorder, session: AISession) async {
        rec.section("web_fetch（离线可判定的边界）")
        let web = WebFetchTool()
        // 这几条不发请求，纯 URL 判定，所以是硬断言
        await check(rec, "拒绝 file:// scheme", web,
                    ["url": .string("file:///etc/passwd")],
                    expect: .errorContains("http"), session: session)
        await check(rec, "非法 mode 被拒", web,
                    ["url": .string("https://example.com"), "mode": .string("nope")],
                    expect: .errorContains("Unknown mode"), session: session)
        rec.record("save_as 抬升为 sensitive",
                   ok: web.safetyLevel(for: ["url": .string("https://example.com"),
                                             "save_as": .string("x.txt")]) == .sensitive,
                   detail: "无 save_as = \(web.safetyLevel(for: [:]).rawValue)")
        rec.record("抓回内容带不可信栅栏",
                   ok: WebFetchTool.fence("x", source: "u").contains("UNTRUSTED WEB CONTENT"),
                   detail: "防提示注入声明就位")

        rec.section("web_fetch（私网 = 问用户，不是硬拒）")
        // resolve 阶段只做判定，不再直接拒绝
        for host in ["localhost:8080", "169.254.169.254", "10.0.0.5"] {
            let raw = "http://\(host)/x"
            guard case .privateNetwork(_, let parsed) = WebFetchTool.resolve(raw) else {
                rec.record("\(host) → 需授权", ok: false, detail: "resolve 没返回 .privateNetwork")
                continue
            }
            rec.record("\(host) → 需授权", ok: true, detail: "host=\(parsed)")
        }
        rec.record("公网地址无需授权",
                   ok: { if case .success = WebFetchTool.resolve("https://example.com") { return true }
                         return false }(),
                   detail: "resolve = .success")

        // 没有任何 responder（headless）→ 兜底拒绝，不是「无人应答就放行」
        let emptyRegistry = DecisionResponderCentral()
        session.decisionResponders = emptyRegistry
        await check(rec, "无 responder → 兜底拒绝", web,
                    ["url": .string("http://10.9.9.9/")],
                    expect: .errorContains("denied"), session: session)

        // 接回自动应答的 responder，别把空注册表留给后面的检查项
        let responder = SelfCheckDecisionResponder()
        let registry = DecisionResponderCentral()
        registry.register(responder)
        session.decisionResponders = registry

        await MainActor.run {
            SelfCheckDecisionResponder.outcome = .deny
            SelfCheckDecisionResponder.askedHosts = []
            SelfCheckDecisionResponder.sawPendingDecision = false
        }
        await check(rec, "用户拒绝 → 不出站", web,
                    ["url": .string("http://10.0.0.5/admin/api/users")],
                    expect: .errorContains("denied"), session: session)
        let (asked, sawPending) = await MainActor.run {
            (SelfCheckDecisionResponder.askedHosts, SelfCheckDecisionResponder.sawPendingDecision)
        }
        rec.record("询问期间会话处于 pendingDecision 态",
                   ok: sawPending && asked == ["10.0.0.5"], detail: "asked=\(asked)")
        rec.record("决定后阻塞态已清除",
                   ok: session.uiState.pendingDecision == nil, detail: "pendingDecision = nil")

        // 用户允许（本 session）：第一次问过之后同一 host 不再问
        await MainActor.run {
            SelfCheckDecisionResponder.outcome = .allowForSession
            SelfCheckDecisionResponder.askedHosts = []
        }
        // 127.0.0.1:9 是 discard 端口，必然连不上——这里只验「放行后真的去连了」
        let allowed = await withBudget(seconds: 25) { () async throws -> String in
            try await web.execute(arguments: ["url": .string("http://127.0.0.1:9/")],
                                  session: session).stringValue
        } ?? "(timeout)"
        rec.record("用户允许 → 放行到出站",
                   ok: !allowed.contains("denied"), detail: trimmed(allowed, 160))
        let approved: [String] = session.uiState.get("approvedPrivateHosts") ?? []
        rec.record("allowForSession 记住了 host",
                   ok: approved.contains("127.0.0.1"), detail: "approved=\(approved)")
        await MainActor.run { SelfCheckDecisionResponder.askedHosts = [] }
        let secondTry = await withBudget(seconds: 25) { () async throws -> String in
            try await web.execute(arguments: ["url": .string("http://127.0.0.1:9/")],
                                  session: session).stringValue
        } ?? "(timeout)"
        let askedAgain = await MainActor.run { !SelfCheckDecisionResponder.askedHosts.isEmpty }
        rec.record("已授权的 host 不再询问",
                   ok: !askedAgain && !secondTry.contains("denied"),
                   detail: askedAgain ? "又问了一次" : "直接放行")

        // 决策卡片本身：点哪个按钮 = 什么语义（纯函数，不依赖真实点击）
        let authRequest = DecisionRequest.privateNetworkAccess(host: "10.0.0.5",
                                                              url: "http://10.0.0.5/x")
        rec.record("授权卡片给三个选项",
                   ok: authRequest.options.map(\.id) == ["allow_once", "allow_session", "deny"],
                   detail: authRequest.options.map(\.label).joined(separator: " / "))
        rec.record("卡片选项映射到正确语义",
                   ok: AppAgentDecisionCardView.outcome(for: authRequest, optionIndex: 0) == .allowOnce
                       && AppAgentDecisionCardView.outcome(for: authRequest, optionIndex: 1) == .allowForSession
                       && AppAgentDecisionCardView.outcome(for: authRequest, optionIndex: 2) == .deny,
                   detail: "仅本次 / 本会话 / 拒绝")
        let clarify = DecisionRequest.clarification(question: "选哪个？", choices: ["A", "B"], allowsCustomInput: true)
        rec.record("澄清卡片复用同一控件",
                   ok: AppAgentDecisionCardView.outcome(for: clarify, optionIndex: 1) == .answer("B"),
                   detail: "choices → answer")
        rec.record("澄清卡片最后一项是自己输入",
                   ok: clarify.options.last?.id == DecisionOption.customAnswerID
                       && AppAgentDecisionCardView.outcome(for: clarify, optionIndex: 2, customText: " C ") == .answer("C"),
                   detail: clarify.options.map(\.label).joined(separator: " / "))

        // 收尾：别把授权残留给后面的检查项（responder 保持自动应答，见 run()）
        session.uiState.remove("approvedPrivateHosts")
        await MainActor.run { SelfCheckDecisionResponder.outcome = .deny }
    }

    private static func checkDebugAndRendering(_ rec: Recorder) async {
        rec.section("debug log")
        AppAgentDebugLog.shared.record(.info, message: "selfcheck marker")
        let events = AppAgentDebugLog.shared.snapshot().count
        rec.record("snapshot non-empty", ok: events > 0, detail: "events=\(events)")
        let export = AppAgentDebugLog.shared.exportText()
        rec.record("export contains marker", ok: export.contains("selfcheck marker"),
                   detail: trimmed(String(export.suffix(200))))
    }
    /// Build a self-check session without creating a second Agent.
    ///
    /// `AISession.agentMask` holds only a *weak* back-reference to its agent, so
    /// the default agent must be retained for the lifetime of the check —
    /// otherwise the `session` tool sees a detached session. We park it in a static
    /// strong holder, along with the stub delegate that answers `clarify`.
    ///
    /// 自检只可能从主线程启动（Home tab 的按钮 / `-run-selfcheck` 在
    /// `SceneDelegate` 的 `Task { @MainActor }` 里），所以这个持有槽直接挂主 actor，
    /// 不需要加锁。
    @MainActor private static var retainedEphemeralAgent: AIAgent?
    private static let autoAnswerDelegate = SelfCheckDelegate()

    @MainActor
    static func ephemeralSession() async -> AISession {
        let agent = AIAgent.default
        agent.delegate = autoAnswerDelegate
        retainedEphemeralAgent = agent
        return await agent.createSession(title: "自检")
    }
}

// MARK: - Stub delegate + demo host providers
//
// These exist so the self-check can exercise the tools that normally depend on
// the host app: `clarify` needs a delegate to answer, and app_state /
// open_entry / app_action / web_search need injected providers.

/// Answers every clarification immediately so `clarify` can be exercised headlessly.
final class SelfCheckDelegate: AIAgentDelegate {
    /// 自检不在这里做决定：呈现由 AppAgent 自己的面板负责（`DecisionResponder`），
    /// 宿主策略保持「无意见」，正好验证默认集成下宿主什么都不用写。
}

/// 冒充用户点按钮：自检里没人真的去点卡片，用它替代 AppAgent 面板作为 responder。
final class SelfCheckDecisionResponder: DecisionResponder, @unchecked Sendable {
    @MainActor static var outcome: DecisionOutcome? = .deny
    @MainActor static var askedHosts: [String] = []
    @MainActor static var sawPendingDecision = false

    func respond(to request: DecisionRequest, session: AISession) async -> DecisionOutcome? {
        switch request {
        case .privateNetworkAccess(let host, _):
            let pending = session.uiState.pendingDecision != nil
            await MainActor.run {
                Self.askedHosts.append(host)
                if pending { Self.sawPendingDecision = true }
            }
            return await MainActor.run { Self.outcome }
        case .reminder:
            return .deny
        case .clarification(_, let choices, let allowsCustomInput):
            // 冒充用户点了第一个选项；开放式提问就给一句固定回答。
            return .answer(choices.first ?? (allowsCustomInput ? "自检自动回答" : nil))
        case .toolAuthorization:
            // 自检直连 execute，不经过 LLMExecutor，这条一般走不到；放行以免误挂。
            return .allowOnce
        case .appAgentInspection:
            // Direct execute still requests appagent/all approval through the
            // normal decision path. Explicitly approve each self-check call.
            return .allowOnce
        case .permission:
            // 自检直连 execute，不经过权限卡；保险起见只放行单次，不留下授权记录。
            return .allowOnce
        }
    }
}

enum DemoHostState {
    /// 宿主在状态变化时写进 store；自检里一次写齐。
    static func make() async -> HostStateStore {
        let store = HostStateStore()
        let (tab, style) = await MainActor.run { () -> (String, String) in
            let tab = (DemoAgentHolder.hostTabBarController?.selectedIndex).map(String.init) ?? "unknown"
            let style = UIScreen.main.traitCollection.userInterfaceStyle == .dark ? "dark" : "light"
            return (tab, style)
        }
        store.setFields([
            "page.id": "demo",
            "page.selectedTab": tab,
            "user.loggedIn": "false",
            "interfaceStyle": style
        ])
        return store
    }
}

struct DemoEntryProvider: AppEntryOpeningProvider {
    private static let tabs = ["home": 0, "browse": 1, "profile": 2]

    func availableEntries() async -> [AppEntry] {
        [
            AppEntry(key: "home", name: "首页", description: "宿主 app 首页"),
            AppEntry(key: "browse", name: "浏览", description: "宿主 app 浏览页"),
            AppEntry(key: "profile", name: "个人页", description: "宿主 app 个人页")
        ]
    }

    func prepareEntry(
        entryKey: String, parameters: [String: JSONValue], session: AISession
    ) async throws -> AppEntryNavigation {
        guard let index = Self.tabs[entryKey] else {
            throw NSError(domain: "DemoEntry", code: 404,
                          userInfo: [NSLocalizedDescriptionKey: "Unknown entry '\(entryKey)'"])
        }
        return {
            guard let tabs = DemoAgentHolder.hostTabBarController else {
                throw NSError(domain: "DemoEntry", code: 503,
                              userInfo: [NSLocalizedDescriptionKey: "Host tab bar unavailable"])
            }
            tabs.selectedIndex = index
        }
    }
}

struct DemoActionProvider: AppActionProvider {
    func availableActions() async -> [AppAction] {
        [
            AppAction(name: "toggle_dark_mode", description: "切换宿主 app 的深浅色",
                      parameters: ["enabled": .boolean(description: "true 走深色")]),
            AppAction(name: "bump_tab", description: "切到下一个 tab")
        ]
    }

    func prepareAction(
        action: String, parameters: [String: JSONValue], session: AISession
    ) async throws -> AppActionExecution {
        switch action {
        case "toggle_dark_mode":
            let enabled = parameters["enabled"]?.boolValue ?? true
            return .updateUI {
                DemoAgentHolder.hostTabBarController?.overrideUserInterfaceStyle = enabled ? .dark : .light
                return .json(.object(["success": .bool(true), "dark": .bool(enabled)]))
            }
        case "bump_tab":
            return .updateUI {
                guard let tabs = DemoAgentHolder.hostTabBarController else {
                    return .error("Host tab bar unavailable")
                }
                let next = (tabs.selectedIndex + 1) % max(1, tabs.viewControllers?.count ?? 1)
                tabs.selectedIndex = next
                return .json(.object(["success": .bool(true), "tab": .number(Double(next))]))
            }
        default:
            return .completed(.error("Unknown action '\(action)'"))
        }
    }
}

struct DemoWebSearchProvider: WebSearchProvider {
    func search(query: String, limit: Int) async throws -> [WebSearchResult] {
        (0..<min(limit, 3)).map { i in
            WebSearchResult(
                title: "\(query) 结果 \(i + 1)",
                url: "https://example.com/\(query)/\(i + 1)",
                snippet: "这是自检用的本地假结果，不发起真实网络请求。"
            )
        }
    }
}

/// 只为自检存在的一次性按钮：自己数 action 被打了几次。
/// 「模拟点击返回了 OK」和「按钮真的被点了」是两件事，这个计数就是用来区分它们的。
private final class SelfCheckProbeButton: UIButton {
    private(set) var firedCount = 0

    @objc func probeFired() { firedCount += 1 }
}

/// Weak shared handle to the demo's agent + active session so the host UI (a/// button on the Home tab) can run the self-check without threading references
/// through the whole view hierarchy.
///
/// 整个 holder 都在主 actor 上：写入点只有 `SceneDelegate` 场景装配的
/// `Task { @MainActor }`，读取点是 UI 回调和自检里的 `MainActor.run`，
/// 所以不需要锁，标 `@MainActor` 就是最诚实的表达。
@MainActor
enum DemoAgentHolder {
    static weak var agent: AIAgent?
    static var currentSessionId: String?
    static weak var hostTabBarController: UITabBarController?

    static func currentSession() -> AISession? {
        guard let agent else { return nil }
        if let id = currentSessionId, let s = agent.session(id: id) { return s }
        return agent.allSessions.first
    }
}

/// 自检按 op 自动选 app_ui（看界面、模拟用户操作）或 app_runtime_inspect（对象读写、反射），
/// 两个工具共用同一个 provider，路径句柄互通。
struct SelfCheckRuntimeTools {
    let ui: RuntimeInspectTool
    let objects: RuntimeInspectTool

    init(provider: RuntimeInspectProvider) {
        ui = RuntimeInspectTool.ui(provider: provider)
        objects = RuntimeInspectTool(provider: provider)
    }

    func tool(for arguments: [String: JSONValue]) -> RuntimeInspectTool {
        RuntimeInspectTool.uiOperations.contains(arguments["op"]?.stringValue ?? "") ? ui : objects
    }

    func execute(arguments: [String: JSONValue], session: AISession) async throws -> Tool.Output {
        try await tool(for: arguments).execute(arguments: arguments, session: session)
    }

    func preflightRejection(for arguments: [String: JSONValue], session: AISession) async -> String? {
        await tool(for: arguments).preflightRejection(for: arguments, session: session)
    }

    func safetyLevel(for arguments: [String: JSONValue]) -> Tool.SafetyLevel {
        tool(for: arguments).safetyLevel(for: arguments)
    }
}
