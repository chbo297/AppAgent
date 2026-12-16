//
//  SceneDelegate.swift
//  AppAgentDemo
//

import UIKit

class SceneDelegate: UIResponder, UIWindowSceneDelegate {

    @MainActor private static var didConfigureAgent = false
    var hostWindow: UIWindow?
    var agentUI: AgentUI?
    var regionDebugOverlay: AppAgentRegionDebugOverlay?
    var agent: AIAgent?
    private var liveMetricDemo: DemoWorkspaceLiveMetric?

    func scene(
        _ scene: UIScene,
        willConnectTo session: UISceneSession,
        options connectionOptions: UIScene.ConnectionOptions
    ) {
        guard let windowScene = scene as? UIWindowScene else {
            return
        }

        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("-permission-ui-test") {
            let host = UIWindow(windowScene: windowScene)
            let controller = UIViewController()
            controller.view.backgroundColor = .systemBackground
            host.rootViewController = controller
            host.makeKeyAndVisible()
            hostWindow = host
            Task { @MainActor in
                do {
                    agentUI = try await DemoPermissionTestFixture.start(in: windowScene)
                } catch {
                    showAlert(on: controller, title: "Permission test setup failed", message: error.localizedDescription)
                }
            }
            return
        }
        #endif

        #if APPAGENT_LONG_CHAT_BENCHMARK
        if ProcessInfo.processInfo.arguments.contains("-long-chat-benchmark") {
            let host = UIWindow(windowScene: windowScene)
            let controller = UIViewController()
            controller.view.backgroundColor = .systemBackground
            host.rootViewController = controller
            host.makeKeyAndVisible()
            hostWindow = host
            Task { @MainActor in
                await DemoLongChatBenchmark.run(in: windowScene, retainUI: {
                    self.agentUI = $0
                })
            }
            return
        }
        #endif

        Logger.isEnabled = true
        Logger.minimumLevel = .debug

        // Headless capability self-check for simulator/CI: launch with
        // `-run-selfcheck` to run every tool once, write the report to
        // Documents/AppAgent/diagnostics/selfcheck-report.txt and emit it to the log. It runs *after*
        // the overlay is mounted (see the end of the setup task below) so the
        // view-hierarchy dump covers the SDK's own overlay window too, and the
        // "no API key" alert is suppressed so it does not pollute that dump.
        // Works without any provider config — tools execute without the model.
        let isSelfCheck = ProcessInfo.processInfo.arguments.contains("-run-selfcheck")
        // 样例对话同样是无模型跑法，别让「未配置 API Key」的弹窗盖住要看的面板。
        let showsSampleConversation =
            ProcessInfo.processInfo.arguments.contains("-show-sample-conversation")
            || ProcessInfo.processInfo.arguments.contains("-show-quick-actions")

        // 1) Host app's own window (any normal iOS app would do this).
        let host = UIWindow(windowScene: windowScene)
        if ProcessInfo.processInfo.arguments.contains("-show-workspace-live-metric")
            || ProcessInfo.processInfo.arguments.contains("-verify-workspace-live-metric") {
            let demo = DemoWorkspaceLiveMetric()
            liveMetricDemo = demo
            host.rootViewController = demo.controller
            host.makeKeyAndVisible()
            hostWindow = host
            Task { @MainActor in
                self.agentUI = await demo.start(in: windowScene)
            }
            return
        }
        if ProcessInfo.processInfo.arguments.contains("-show-result-reference-demo") {
            host.rootViewController = UINavigationController(rootViewController: DemoResultReferenceViewController())
            host.makeKeyAndVisible()
            hostWindow = host
            return
        }
        let tabs = HostTabBarController()
        host.rootViewController = tabs
        host.makeKeyAndVisible()
        self.hostWindow = host
        DemoAgentHolder.hostTabBarController = tabs

        // 2) SDK chat UI – mounted in its own independent overlay window.
        Task { @MainActor [tabs] in
            // 已保存的设置（包括显式清除）优先。Debug Demo 首次启动可用本地配置。
            let settings = AppAgentSettingsStore.loadOrDefault()
            let providerCentral: ModelProviderCentral
            let defaultModelPolicy: ModelPolicy?
            #if DEBUG
            let localDefaults = AppAgentSettingsStore.hasSavedConfiguration ? nil : DemoConfig.localModelDefaults
            defaultModelPolicy = localDefaults?.policy
            if let localDefaults, !Self.didConfigureAgent {
                let localRegistry = ModelProviderCentral()
                for entry in localDefaults.providers {
                    await localRegistry.register(name: entry.name, provider: entry.provider)
                }
                providerCentral = localRegistry
            } else {
                providerCentral = .default
            }
            #else
            providerCentral = .default
            defaultModelPolicy = nil
            #endif

            if !settings.isUsable, defaultModelPolicy == nil, !isSelfCheck, !showsSampleConversation,
               let presenter = host.rootViewController {
                showAlert(
                    on: presenter,
                    title: "尚未完成模型配置",
                    message: "请打开对话面板会话列表的「设置」，选择模型服务，输入 API Key，然后探测并勾选模型。"
                )
            }

            var agentProfile = AIAgentProfile(
                additionalPromptBuilders: [
                    PromptBuilder("Be concise and helpful."),
                    PromptBuilder("If unsure, say so honestly.")
                ]
            )
            agentProfile.executionPolicy.defersHistoricalScreenshots = ProcessInfo.processInfo.arguments.contains(
                "-historical-screenshot-pilot"
            )

            let agent = AIAgent.default

            // Core 负责恢复历史和默认选择；UI 启动后保持隐藏，由 App 决定何时展示。
            let ui: AgentUI
            do {
                if !Self.didConfigureAgent {
                    try agent.configure(profile: agentProfile, providerCentral: providerCentral, modelPolicy: defaultModelPolicy)
                    Self.didConfigureAgent = true
                }
                self.agent = agent
                ui = try await AgentUI.start(in: windowScene)
            } catch {
                showAlert(on: tabs, title: "会话恢复失败", message: error.localizedDescription)
                return
            }
            DemoAgentHolder.currentSessionId = ui.session?.id
            DemoAgentHolder.agent = agent
            self.agentUI = ui

            // App 注入自己的入口；图标闭包只有在菜单行展示时才调用，设置仍由 AppAgent 自己追加。
            ui.quickActions = [
                AppAgentQuickAction(
                    title: "首页",
                    imageProvider: {
                        UIImage(systemName: "house")
                    },
                    handler: { [weak tabs] _ in
                        tabs?.selectedIndex = 0
                    }
                ),
                AppAgentQuickAction(
                    title: "个人页面",
                    imageProvider: {
                        UIImage(systemName: "person.crop.circle")
                    },
                    handler: { [weak tabs] _ in
                        tabs?.selectedIndex = 2
                    }
                )
            ]
            ui.show()

            #if DEBUG
            // 比 AppAgent overlay 再高一层的调试窗口：👻 按钮里可以开关三类响应区域的边框。
            self.regionDebugOverlay = AppAgentRegionDebugOverlay.attach(
                in: windowScene,
                target: ui
            )

            // `-show-quick-actions`：不经长按直接弹出小球的快捷操作，截图验观感。
            // 默认收起态、选中锚点行；`-quick-actions-expanded` 看展开态，`-quick-actions-highlight N` 选中第 N 项。
            let arguments = ProcessInfo.processInfo.arguments
            if arguments.contains("-show-quick-actions") {
                ui.show()
                let highlightIndex = arguments.firstIndex(of: "-quick-actions-highlight")
                    .flatMap { index in
                        arguments.indices.contains(index + 1) ? Int(arguments[index + 1]) : nil
                    } ?? 0
                let collapsed = !arguments.contains("-quick-actions-expanded")
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                    ui.viewController.debugShowQuickActions(
                        collapsed: collapsed,
                        highlightedIndex: highlightIndex
                    )
                }
            }
            #endif

            if isSelfCheck {
                let session = await CapabilitySelfCheck.ephemeralSession()
                _ = await CapabilitySelfCheck.run(session: session)
            }

            #if DEBUG
            // `-show-sample-conversation`：灌一段样例对话并展开面板，用来肉眼验收
            // 对话列表的分层（一次提问一个气泡 + 过程折叠）与 markdown 渲染。
            if ProcessInfo.processInfo.arguments.contains("-show-sample-conversation"),
               let sessionId = DemoAgentHolder.currentSessionId,
               let session = agent.allSessions.first(where: { $0.id == sessionId }) {
                SampleConversation.install(into: session)
                ui.show()
                // show() 之后视图才加载完，列表内容要再灌一次才拿得到。
                DispatchQueue.main.async {
                    ui.viewController.reloadFromSession(forceScrollToBottom: true, reason: .browsing)
                }
                // 可叠加 -focus-sample-activity / -expand-sample-activity 检查过程区。
                // 只做程序化定位，不替代真实触摸的命中验证。
                let expandsActivity = ProcessInfo.processInfo.arguments.contains("-expand-sample-activity")
                if expandsActivity || ProcessInfo.processInfo.arguments.contains("-focus-sample-activity") {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                        SampleConversation.focusActivity(
                            in: ui.viewController, expanded: expandsActivity
                        )
                    }
                }
            }

            // `-show-decision-card`：展开面板并真的发一次私网授权请求，让 AppAgent
            // 自己的决策卡片走完整链路弹出来（截图人工验观感用）。2s 后自动点「拒绝」，
            // 免得留一个永远等着的 continuation。
            if ProcessInfo.processInfo.arguments.contains("-show-decision-card"),
               let sessionId = DemoAgentHolder.currentSessionId,
               let session = agent.allSessions.first(where: { $0.id == sessionId }) {
                ui.show()
                ui.viewController.debugShowDecisionCard(
                    .privateNetworkAccess(host: "10.0.0.5",
                                          url: "http://10.0.0.5/admin/api/users"),
                    on: session,
                    autoTapOptionId: "deny",
                    after: 30
                )
            }
            #endif
        }
    }

    func sceneDidEnterBackground(_ scene: UIScene) {
        // Persist all sessions when going to background.
        Task {
            try? await agent?.sessionManager.saveAll()
        }
    }

    private func showAlert(on viewController: UIViewController, title: String, message: String) {
        let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "OK", style: .default))
        viewController.present(alert, animated: true)
    }
}
