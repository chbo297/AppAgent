extension AISession {
    /// Make deferred tool groups available for the next model request. A host
    /// can await this before sending the first message in a diagnostic session.
    ///
    /// Returns the requested groups that are registered and currently contain
    /// at least one enabled tool allowed by this session's policy. Preloading
    /// adds definitions only and leaves execution permissions unchanged.
    /// The selection is in memory for this session instance. A restored session
    /// still rediscovers groups from its successful historical tool results.
    @discardableResult
    public func preloadToolGroups(_ names: Set<String>) async -> Set<String> {
        guard !names.isEmpty, !Task.isCancelled, let central = agentMask?.toolCentral else {
            return []
        }
        let tools = await executor.policyFilteredTools(session: self)
        let eligible = Set(tools.values.compactMap { tool in
            tool.enabled ? tool.deferredGroup : nil
        }).intersection(names)
        guard !eligible.isEmpty else {
            return []
        }

        let summaries = await central.deferredGroupSummaries(for: eligible)
        guard !Task.isCancelled else {
            return []
        }
        let accepted = Set(summaries.keys)
        markToolGroupsLoaded(accepted)
        return accepted
    }
}
