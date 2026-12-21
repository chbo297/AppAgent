import Foundation
import XCTest
@testable import AppAgent

final class AssistantIdentityTests: XCTestCase {
    func testDefaultsProvideOneStaticXiaoLanIdentity() {
        let profile = AIAgentProfile()

        XCTAssertEqual(profile.promptBuilders.count, 1)
        XCTAssertEqual(profile.promptBuilders.first?.name, "identity")
        XCTAssertEqual(textSegments(profile), [profile.identity])
        XCTAssertTrue(profile.identity.hasPrefix("你是小蓝，由 AppAgent 提供的 AI 助手。"))
        XCTAssertTrue(profile.identity.contains("宿主提供的功能"))
        XCTAssertTrue(profile.identity.contains("多个对话会话"))
        XCTAssertTrue(AIAgentContext().messageContextProviders.isEmpty)
    }

    func testAssistantAndHostDefinitionsRemainSeparate() async {
        let profile = AIAgentProfile(assistantName: "小青")
        let host = HostAppProfile(name: "测试应用")
        let agent = AIAgent(id: "identity-scopes", profile: profile, hostProfile: host,
                            sessionStorage: InMemorySessionStorage())
        let session = await agent.createSession()
        let parts = await session.executor.assembleSystemPrompt(session: session, offer: .init(tools: []))
        let prompt = SystemPrompt.joinedText(parts)

        XCTAssertTrue(profile.identity.hasPrefix(
            "你是小青，由 AppAgent 提供的 AI 助手。"
        ))
        XCTAssertFalse(profile.identity.contains("测试应用"))
        XCTAssertEqual(prompt.components(separatedBy: "测试应用").count - 1, 1)
        XCTAssertFalse(profile.identity.contains("小蓝"))
        XCTAssertEqual(textSegments(profile), [profile.identity])
    }

    func testBlankAssistantNameFallsBackToXiaoLan() {
        for name in ["", " \n\t"] {
            let profile = AIAgentProfile(assistantName: name)
            XCTAssertTrue(profile.identity.hasPrefix("你是小蓝，"))
        }
    }

    func testExplicitIdentityCompletelyOverridesDefaultAndEnvironment() {
        let identity = "  你是自定义助理，只遵循宿主指定的角色。\n"
        let profile = AIAgentProfile(
            identity: identity,
            assistantName: "不应出现的名字"
        )

        XCTAssertEqual(profile.identity, identity)
        XCTAssertEqual(textSegments(profile), [identity])
        XCTAssertEqual(profile.promptBuilders.map(\.name), ["identity"])
        XCTAssertFalse(profile.identity.contains("小蓝"))
        XCTAssertFalse(profile.identity.contains("AppAgent"))
        XCTAssertFalse(profile.identity.contains("不应出现"))
    }

    func testAdditionalBuildersAloneKeepDefaultIdentityFirst() {
        let rules = ["Be concise and helpful.", "If unsure, say so honestly."]
        let profile = AIAgentProfile(
            additionalPromptBuilders: rules.map { PromptBuilder($0) }
        )

        XCTAssertTrue(profile.identity.hasPrefix("你是小蓝，"))
        XCTAssertEqual(textSegments(profile), [profile.identity] + rules)
        XCTAssertEqual(profile.promptBuilders.filter { $0.name == "identity" }.count, 1)
        let combined = textSegments(profile).joined(separator: "\n")
        XCTAssertEqual(combined.components(separatedBy: "你是小蓝").count - 1, 1)
        XCTAssertTrue(AIAgentContext().messageContextProviders.isEmpty)
    }

    func testEmptyIdentityWithExtrasStillUsesDefault() {
        let profile = AIAgentProfile(
            identity: "",
            additionalPromptBuilders: [PromptBuilder("保留这条规则。")]
        )

        XCTAssertTrue(profile.identity.hasPrefix("你是小蓝，"))
        XCTAssertEqual(textSegments(profile), [profile.identity, "保留这条规则。"])
    }

    func testExplicitIdentityWithExtrasDoesNotDuplicateIdentity() {
        let identity = "你是专门的阅读助理。"
        let profile = AIAgentProfile(
            identity: identity,
            additionalPromptBuilders: [PromptBuilder("保持简洁。")]
        )

        XCTAssertEqual(profile.identity, identity)
        XCTAssertEqual(textSegments(profile), [identity, "保持简洁。"])
        XCTAssertEqual(profile.promptBuilders.filter { $0.name == "identity" }.count, 1)
        XCTAssertFalse(textSegments(profile).joined().contains("小蓝"))
    }

    func testPrimaryInitializerRemainsFullyExplicit() {
        let profile = AIAgentProfile(
            promptBuilders: [PromptBuilder("host", prompt: "仅使用宿主规则。")]
        )
        XCTAssertEqual(profile.identity, "")
        XCTAssertEqual(profile.promptBuilders.map(\.name), ["host"])
        XCTAssertEqual(textSegments(profile), ["仅使用宿主规则。"])

        let empty = AIAgentProfile(promptBuilders: [])
        XCTAssertEqual(empty.identity, "")
        XCTAssertTrue(empty.promptBuilders.isEmpty)
    }

    func testMixedProfileBuildersKeepTheirOrderAcrossCacheBoundary() async throws {
        let profile = AIAgentProfile(promptBuilders: [
            PromptBuilder("fixed"),
            PromptBuilder("dynamic", resolver: { _ in
                "dynamic body"
            }),
            PromptBuilder("closing rule")
        ], registerBuiltInTools: false)
        let agent = AIAgent(id: "mixed-builders", profile: profile, hostProfile: HostAppProfile(),
                            toolCentral: ToolCentral(), memoryStorage: InMemoryMemoryStorage(),
                            sessionStorage: InMemorySessionStorage())
        let session = await agent.createSession()
        let parts = await session.executor.assembleSystemPrompt(session: session, offer: .init(tools: []))
        let prompts = parts.compactMap { part -> SystemPrompt? in
            if case .content(let prompt) = part {
                return prompt
            }
            return nil
        }
        XCTAssertEqual(prompts.map(\.text), ["fixed", "dynamic body", "closing rule"])
        XCTAssertEqual(prompts.map(\.kind), [.sharedRules, .turnRules, .turnRules])
        XCTAssertEqual(parts.count, 4)
        if case .cacheControl = parts[1] {
        } else {
            XCTFail("The first dynamic builder starts the uncached tail")
        }
    }

    func testHostNameResolutionPrefersDisplayNameThenBundleName() {
        XCTAssertEqual(HostAppProfile.resolveName(
            bundleDisplayName: "显示名称", bundleName: "BundleName"
        ), "显示名称")
        XCTAssertEqual(HostAppProfile.resolveName(
            bundleDisplayName: nil, bundleName: "BundleName"
        ), "BundleName")
        XCTAssertEqual(HostAppProfile.resolveName(
            bundleDisplayName: nil, bundleName: nil
        ), "宿主应用")
        XCTAssertEqual(HostAppProfile(name: "指定宿主").name, "指定宿主")
    }

    func testHostNameResolutionTrimsNamesAndSkipsBlankCandidates() {
        XCTAssertEqual(HostAppProfile.resolveName(
            bundleDisplayName: " 显示名称 ", bundleName: "BundleName"
        ), "显示名称")
        XCTAssertEqual(HostAppProfile.resolveName(
            bundleDisplayName: "\t", bundleName: " BundleName\n"
        ), "BundleName")
        XCTAssertEqual(HostAppProfile.resolveName(
            bundleDisplayName: "", bundleName: " \t"
        ), "宿主应用")
    }

    func testDefaultHostUsesMainBundleMetadata() {
        let expectedHost = ["CFBundleDisplayName", "CFBundleName"]
            .compactMap { Bundle.main.object(forInfoDictionaryKey: $0) as? String }
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty } ?? "宿主应用"

        XCTAssertEqual(HostAppProfile.fromBundle().name, expectedHost)
        let agent = makeIsolatedAgent()
        XCTAssertEqual(agent.hostProfile.name, expectedHost)
        let empty = AIAgent(id: "empty-host", hostProfile: HostAppProfile(),
                            toolCentral: ToolCentral(), providerCentral: ModelProviderCentral(),
                            memoryStorage: InMemoryMemoryStorage(), sessionStorage: InMemorySessionStorage())
        XCTAssertNil(empty.hostProfile.systemPrompt)
    }

    func testIdentityIsStableAndDoesNotAdvertiseUnavailableToolsOrExpandScope() {
        let profile = AIAgentProfile(
            registerBuiltInTools: false,
            disabledBuiltInTools: ["session"]
        )
        let other = AIAgentProfile()

        XCTAssertEqual(textSegments(profile), textSegments(other))
        XCTAssertTrue(profile.identity.contains("当前实际可用的工具"))
        XCTAssertTrue(profile.identity.contains("仅在相应会话工具可用时"))
        XCTAssertTrue(profile.identity.contains("不预载其他会话历史"))
        XCTAssertTrue(profile.identity.contains("不扩大 SDK 运行时访问范围"))
        XCTAssertTrue(profile.identity.contains("工具范围与授权"))
        XCTAssertFalse(profile.identity.contains("session"))
        XCTAssertTrue(AIAgentContext().messageContextProviders.isEmpty)
    }

    func testRulesUseOnlyOfferedNamesAndRespectOverrides() async throws {
        let tools = ToolCentral()
        await tools.register(TodoTool())
        await tools.register(ClarifyTool())
        let profile = AIAgentProfile(
            identity: "Host assistant",
            toolPrompts: ["todo": "host checklist rule", "absent": "unavailable rule"],
            registerBuiltInTools: false
        )
        let agent = makeIsolatedAgent(profile: profile, toolCentral: tools)
        let session = await agent.createSession()
        let parts = await session.executor.assembleSystemPrompt(session: session)
        let fields = OpenAIResponsesMapper.promptFields(system: parts, messages: [], explicitCaching: false)
        let input = try XCTUnwrap(fields["input"] as? [[String: Any]])
        let prompt = try XCTUnwrap(input.first?["content"] as? String)
        XCTAssertNil(fields["instructions"])
        XCTAssertEqual(prompt.components(separatedBy: "host checklist rule").count, 2)
        XCTAssertFalse(prompt.contains("unavailable rule"))
        XCTAssertFalse(prompt.contains(try XCTUnwrap(AIAgentProfile.defaultBuiltInToolPrompts["todo"])))
        XCTAssertTrue(prompt.contains(try XCTUnwrap(AIAgentProfile.defaultBuiltInToolPrompts["clarify"])))

        session.toolPolicy = .init(excludedNames: ["todo", "clarify"])
        let filtered = await session.executor.assembleSystemPrompt(session: session)
        XCTAssertFalse(SystemPrompt.joinedText(filtered).contains("# Using your tools"))
    }

    func testDecisionRulesAndDisplayGuidanceFollowSessionToolAvailability() async throws {
        let tools = ToolCentral()
        await tools.register(ClarifyTool())
        await tools.register(AppAgentWorkspaceTool())
        let agent = makeIsolatedAgent(
            profile: AIAgentProfile(identity: "Host assistant", registerBuiltInTools: false),
            toolCentral: tools
        )
        let session = await agent.createSession()
        let clarification = try XCTUnwrap(AIAgentProfile.defaultBuiltInToolPrompts["clarify"])
        let workspaceGuide = try XCTUnwrap(AIAgentProfile.defaultBuiltInToolPrompts["workspace"])
        XCTAssertTrue(clarification.contains("Use clarify"))
        XCTAssertTrue(clarification.contains("concrete choices"))
        XCTAssertTrue(workspaceGuide.contains("Even for a single fact"))
        XCTAssertTrue(workspaceGuide.contains("multiple recommendations"))
        XCTAssertTrue(workspaceGuide.contains("no suitable view adds value"))
        XCTAssertFalse(workspaceGuide.contains("Keep simple replies in chat"))
        XCTAssertTrue(workspaceGuide.contains("host tool that presents the result in Workspace"))
        XCTAssertTrue(workspaceGuide.contains("H5 alone or with a relevant native slot"))
        XCTAssertTrue(workspaceGuide.contains("Use real data"))
        XCTAssertTrue(workspaceGuide.contains("preserve relevant choices"))
        XCTAssertTrue(workspaceGuide.contains("workspaceMode=continue"))
        XCTAssertFalse(workspaceGuide.contains("Remove stale files"))
        XCTAssertTrue(workspaceGuide.contains("read-only review"))
        XCTAssertTrue(workspaceGuide.contains("Make all groups and items"))
        XCTAssertTrue(workspaceGuide.contains("Leave deletions unchecked"))
        XCTAssertTrue(workspaceGuide.contains("approval of the specific changes"))

        let enabled = await session.executor.assembleSystemPrompt(session: session)
        let instructions = SystemPrompt.joinedText(enabled)
        XCTAssertEqual(instructions.components(separatedBy: clarification).count, 2)
        XCTAssertTrue(instructions.contains(workspaceGuide))

        session.toolPolicy = .init(excludedNames: ["workspace"])
        let chatOnly = await session.executor.assembleSystemPrompt(session: session)
        XCTAssertTrue(SystemPrompt.joinedText(chatOnly).contains(clarification))
        XCTAssertFalse(SystemPrompt.joinedText(chatOnly).contains(workspaceGuide))

        session.toolPolicy = .init(excludedNames: ["clarify"])
        let withoutCard = SystemPrompt.joinedText(await session.executor.assembleSystemPrompt(session: session))
        XCTAssertFalse(withoutCard.contains(clarification))
        for text in [instructions, withoutCard] {
            XCTAssertTrue(text.contains("without asking for reconfirmation"))
            XCTAssertTrue(text.contains("without making or retrying changes"))
            XCTAssertTrue(text.contains("required approvals"))
            XCTAssertTrue(text.contains("each participant"))
            XCTAssertTrue(text.contains("current host context"))
            XCTAssertTrue(text.contains("no safe default"))
        }
    }

    func testWorkspaceReadCanAccompanyIndependentLookups() {
        let tool = AppAgentWorkspaceTool()
        XCTAssertTrue(tool.description.contains("independent lookups"))
        XCTAssertEqual(tool.safetyLevel(for: ["op": .string("read")]), .safe)
        XCTAssertEqual(tool.safetyLevel(for: ["op": .string("write")]), .moderate)
    }

    func testSessionToolPromptsDescribeOnDemandHistoryAndArchiveOnlyDeletion() throws {
        let prompts = AIAgentProfile.defaultBuiltInToolPrompts
        let session = try XCTUnwrap(prompts["session"])
        XCTAssertTrue(session.contains("only when needed"))
        XCTAssertTrue(session.contains("Do not preload"))
        XCTAssertTrue(session.contains("AppAgent conversations"))
        XCTAssertTrue(session.contains("Archive is recoverable"))
        XCTAssertTrue(session.contains("user can purge in the UI"))
    }

    private func textSegments(
        _ profile: AIAgentProfile,
        file: StaticString = #filePath,
        line: UInt = #line
    ) -> [String] {
        profile.promptBuilders.map { builder in
            guard case .text(let text) = builder.content else {
                XCTFail("Identity tests expect static builders, not per-session resolvers.", file: file, line: line)
                return ""
            }
            return text
        }
    }
}
