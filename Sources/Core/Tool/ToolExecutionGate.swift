import Foundation

/// A host-supplied execution boundary, independent of tool safety and user approval.
/// Return a reason to reject, or nil to continue through the existing safety checks.
/// Implementations must not perform tool effects or request authorization here.
/// Use the session's currentTurnID and genuine user messages for turn-specific policy;
/// model-produced tool arguments are not evidence of user authorization.
/// Threading: called from the executor's nonisolated context, not the main thread; hop to the
/// main actor yourself before reading UI state.
public protocol ToolExecutionGate: Sendable {
    func rejection(
        for tool: any ToolProtocol,
        arguments: [String: JSONValue],
        session: AISession
    ) async -> String?

    /// Optional final check for host policies that depend on mutable main-actor state.
    /// This is evaluated immediately before a staged UI commit. Keep it synchronous
    /// and free of side effects. Return nil to allow the commit.
    @MainActor func uiCommitRejection(
        for tool: any ToolProtocol, arguments: [String: JSONValue], session: AISession
    ) -> String?

    /// Called before the child's first user message. Freeze the parent's permission
    /// ceiling here: the generated child goal must not grant additional authority.
    func prepareDelegation(from parent: AISession, to child: AISession) async
}

extension ToolExecutionGate {
    @MainActor public func uiCommitRejection(
        for tool: any ToolProtocol, arguments: [String: JSONValue], session: AISession
    ) -> String? { nil }

    public func prepareDelegation(from parent: AISession, to child: AISession) async {
    }
}

/// Opt in for each operation that may need the session’s UI. Prepare data in execute,
/// then await commitUI for the synchronous effect. The executor retains the original
/// scene, arguments, authorization and registered name across preparation.
public protocol SessionUIBoundTool: ToolProtocol {
    func usesSessionUI(arguments: [String: JSONValue]) -> Bool
}

extension SessionUIBoundTool {
    /// Call from execute, once preparation is complete. Return nil if the original
    /// binding was lost. Do not dispatch another asynchronous UI write from perform.
    public func commitUI<Result: Sendable>(
        for session: AISession, perform: @MainActor @Sendable (String?) throws -> Result
    ) async throws -> Result? {
        guard let invocation = ToolExecutionAccess.uiInvocation,
              invocation.matches(self, session: session), invocation.active.wrappedValue,
              let binding = invocation.binding else { return nil }
        return try await binding.commit(self, arguments: invocation.arguments) {
            try perform(binding.sceneIdentifier)
        }
    }
}

enum ToolExecutionAccess {
    struct UIInvocation: Sendable {
        let tool: any ToolProtocol
        let session: AISession
        let arguments: [String: JSONValue]
        let active = Locked(wrappedValue: true)
        let binding: SessionUIOperationBinding?
        let oneTimePermissionID: String?

        func matches(_ candidate: any ToolProtocol, session: AISession) -> Bool {
            let base = (tool as? HostTool)?.base ?? tool
            return self.session === session && base.name == candidate.name && type(of: base) == type(of: candidate)
        }
    }

    @TaskLocal static var uiInvocation: UIInvocation?

    static func authorizePreparation(
        _ tool: any ToolProtocol, arguments: [String: JSONValue], session: AISession
    ) async throws {
        try Task.checkCancellation()
        if let invocation = uiInvocation, invocation.matches(tool, session: session) {
            try checkMutationPolicy(invocation.tool, arguments: arguments, session: session)
            try checkPermission(invocation.tool, arguments: arguments, session: session)
        } else {
            try checkMutationPolicy(tool, arguments: arguments, session: session)
            try await requireAllowed(tool, arguments: arguments, session: session)
            try checkMutationPolicy(tool, arguments: arguments, session: session)
            try checkPermission(tool, arguments: arguments, session: session)
        }
    }

    @MainActor
    static func checkUICommit(
        _ tool: any ToolProtocol, arguments: [String: JSONValue], session: AISession
    ) throws {
        if let reason = session.agentMask?.profile.toolExecutionGate?.uiCommitRejection(
            for: tool, arguments: LLMExecutor.executableArguments(arguments), session: session
        ) {
            throw Rejection(reason: reason)
        }
        try checkMutationPolicy(tool, arguments: arguments, session: session)
        try checkPermission(tool, arguments: arguments, session: session)
    }

    private static func checkPermission(
        _ tool: any ToolProtocol, arguments: [String: JSONValue], session: AISession
    ) throws {
        let invocation = uiInvocation
        let oneTimePermission = invocation?.session === session && invocation?.tool.name == tool.name
            ? invocation?.oneTimePermissionID : nil
        if let permission = session.requiredPermission(for: tool, arguments: arguments),
           oneTimePermission != permission.id, session.permissionGrant(for: permission) == .ask {
            throw Rejection(reason: "Permission for '\(tool.name)' is required or has been revoked.")
        }
    }

    struct Rejection: LocalizedError {
        let reason: String

        var errorDescription: String? {
            reason
        }
    }

    static func checkMutationPolicy(
        _ tool: any ToolProtocol, arguments: [String: JSONValue], session: AISession
    ) throws {
        if tool.safetyLevel(for: arguments) != .safe, SessionToolAccess.isReadOnly(session) {
            throw Rejection(reason: "Tool '\(tool.name)' is unavailable under the read-only policy.")
        }
        guard tool.enabled else {
            throw Rejection(reason: "Tool '\(tool.name)' is disabled.")
        }
    }

    static func requireAllowed(
        _ tool: any ToolProtocol, arguments: [String: JSONValue], session: AISession
    ) async throws {
        try Task.checkCancellation()
        let turnID = session.currentTurnID
        let reason = await session.agentMask?.profile.toolExecutionGate?.rejection(
            for: tool, arguments: LLMExecutor.executableArguments(arguments), session: session
        )
        try Task.checkCancellation()
        if let reason { throw Rejection(reason: reason) }
        guard session.currentTurnID == turnID else {
            throw Rejection(reason: "Tool execution rejected because the user turn changed.")
        }
    }
}
