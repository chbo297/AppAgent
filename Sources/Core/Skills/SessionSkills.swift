import Foundation

struct TurnSkillSelection: Sendable {
    @TaskLocal static var current: TurnSkillSelection?

    let session: ObjectIdentifier
    let turnID: Int
    let name: String
}

extension AISession {
    /// Skills available for a person to select in this session.
    public func userInvocableSkills() async -> [SkillMetadata] {
        let tools = await executor.availableTools(session: self)
        guard let tool = tools.first(where: { candidate in
            candidate is SkillTool
        }) as? SkillTool,
              let manager = tool.resolvedManager(in: self),
              await allowsSkillListing(tool) else {
            return []
        }
        return await manager.listSkills().filter(\.userInvocable)
    }

    func hasExplicitlySelectedSkill(_ name: String) -> Bool {
        guard let selection = TurnSkillSelection.current else {
            return false
        }
        return selection.session == ObjectIdentifier(self)
            && selection.turnID == currentTurnID && selection.name == name
    }

    /// Automatic discovery never opens a permission prompt. Protected listings remain
    /// available via the normal, authorized tool call.
    private func allowsSkillListing(_ tool: SkillTool) async -> Bool {
        let arguments: [String: JSONValue] = ["op": .string("list")]
        if let permission = requiredPermission(for: tool, arguments: arguments),
           permissionGrant(for: permission) == .ask {
            return false
        }
        do {
            try await ToolExecutionAccess.requireAllowed(tool, arguments: arguments, session: self)
            return true
        } catch {
            return false
        }
    }

    func skillRequestContext(tool: SkillTool?, selectedName: String?, turnID: Int) async throws -> AIAgentMessage? {
        guard let tool, let manager = tool.resolvedManager(in: self) else {
            if selectedName != nil {
                throw AIAgentError.toolNotFound("skill")
            }
            return nil
        }
        if let name = selectedName {
            let arguments: [String: JSONValue] = ["op": .string("load"), "name": .string(name)]
            try await ToolExecutionAccess.requireAllowed(tool, arguments: arguments, session: self)
            if let permission = requiredPermission(for: tool, arguments: arguments) {
                if let reason = await authorizePermission(permission, tool: tool.name, detail: name) {
                    throw ToolExecutionAccess.Rejection(reason: reason)
                }
                try await ToolExecutionAccess.requireAllowed(tool, arguments: arguments, session: self)
            }
            guard let body = await manager.userSelectedInstructions(named: name) else {
                throw SessionLifecycleError.invalid("所选技能「\(name)」不可用，请重新选择。")
            }
            return .agentNote("User-selected skill: \(name)\n\n\(body)", turnID: turnID)
        }
        guard await allowsSkillListing(tool),
              let summary = await manager.modelSkillIndex() else {
            return nil
        }
        return .agentNote(summary, turnID: turnID)
    }
}

extension SkillsManager {
    fileprivate func userSelectedInstructions(named name: String) -> String? {
        guard metadata(named: name)?.userInvocable == true else {
            return nil
        }
        return instructions(named: name)
    }

    /// Keep the initial index small even when the app installs many skill packages.
    func modelSkillIndex(maxBytes: Int = 4096) -> String? {
        var summary = "Local skill index (name — when to use it)"
        let overflow = "\nMore skills available via skill(op: list)."
        var hasEntries = false
        for skill in listSkills() where skill.modelInvocable && skill.listedInRequestIndex {
            let description = skill.description.prefix(180).split(whereSeparator: \.isWhitespace).joined(separator: " ")
            let line = "\n- \(skill.name) — \(description)"
            if summary.utf8.count + line.utf8.count + overflow.utf8.count > maxBytes {
                return summary + overflow
            }
            summary += line
            hasEntries = true
        }
        return hasEntries ? summary : nil
    }
}
