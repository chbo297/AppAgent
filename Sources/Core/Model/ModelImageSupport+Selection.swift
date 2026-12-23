import Foundation

extension ModelImageSupport {
    /// Never use a user's image as a throwaway availability probe. Prefer an established route
    /// over an unknown one, retaining the user's order within each group.
    static func choose(current: ResolvedModel, agent: AIAgent, excluding: Set<String>,
                       withTools: Bool) async -> ResolvedModel? {
        let settings = current.probeSettings
        let policy = agent.modelPolicy.map {
            [$0.primary] + $0.fallbacks
        } ?? [current.reference]
        let signature = settings.probeSignature
        let snapshot = await agent.modelProbes.restore(settings)
        var pending: [ResolvedModel] = []
        let order = policy.contains(current.reference) ? [current.reference] + policy.filter {
            $0 != current.reference
        } : policy
        for ref in order {
            guard !Task.isCancelled, !excluding.contains(ref) else {
                continue
            }
            guard let resolved = await agent.providerCentral.resolve(modelReference: ref),
                  resolved.isSettingsModel, resolved.probeSettings.probeSignature == signature,
                  let spec = resolved.provider.modelSpec(for: resolved.modelId), spec.allowsImageInput else {
                continue
            }
            let model = ref == current.reference ? current : ResolvedModel(
                providerName: resolved.providerName, modelId: resolved.modelId,
                provider: agent.endpointProviderForRun(resolved.provider)
            )
            let key = model.probeCandidate
            let result = snapshot?.results[key]
            guard result?.recentlyUnavailable != true else {
                continue
            }
            let catalog = snapshot?.catalog.first {
                $0 == key
            }
            switch status(inputModalities: spec.declaredInputModalities,
                          catalog: catalog?.declaredImageInput, result: result) {
            case .verified:
                if !withTools || result?.imageOnly != true {
                    return model
                }
            case .untested:
                if snapshot?.testing.contains(key) != true {
                    pending.append(model)
                }
            case .unsupported, .unconfirmed:
                continue
            }
        }

        // Bound extra work on legacy configurations without cached modality metadata.
        for model in pending.prefix(2) {
            guard !Task.isCancelled else {
                return nil
            }
            let result = await AppAgentModelDiscovery.measure(candidate: model.probeCandidate, provider: model.provider,
                                                               timeout: min(5, model.provider.requestTimeout))
            guard !Task.isCancelled else {
                return nil
            }
            await agent.modelProbes.record(result, settings: settings)
            if result.imageCheck == .verified && !(withTools && result.imageOnly) {
                return model
            }
        }
        return nil
    }
}

extension AppAgentModelProbeManager {
    func rejectImages(for model: ResolvedModel) {
        let settings = model.probeSettings
        var result = restore(settings)?.results[model.probeCandidate] ?? .init(candidate: model.probeCandidate, isAvailable: true)
        result.imageCheck = .unsupported
        result.checkedAt = Date()
        record(result, settings: settings)
    }
}
