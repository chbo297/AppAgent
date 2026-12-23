import Foundation

/// Negative capability cache for gateways without a reliable model catalog.
/// Never infer model capabilities from filenames, malformed image data or unrelated 400s.
enum ModelImageSupport {
    private struct Route: Hashable, Sendable {
        let signature: Data
        let api: APIProtocol
        let modelID: String

        init(_ model: ResolvedModel) {
            signature = model.probeSettings.probeSignature
            api = model.provider.apiProtocol
            modelID = model.modelId
        }
    }

    private static let rejected = Locked(wrappedValue: [Route: Date]())

    static func allowsImages(_ model: ResolvedModel) -> Bool {
        guard model.provider.modelSpec(for: model.modelId)?.allowsImageInput != false else {
            return false
        }
        return model.isSettingsModel || (rejected.wrappedValue[Route(model)] ?? .distantPast) <= Date()
    }

    /// 配置页和执行器使用同样的优先级。宿主禁止图片时，实测不能放宽限制。
    static func status(inputModalities: [String]?, catalog: Bool?, result: AppAgentModelAvailability?)
        -> AppAgentModelAvailability.ImageCheck {
        let configured = inputModalities?.contains("image")
        if configured == false {
            return .unsupported
        }
        if let result, result.currentImageCheck != .untested {
            return result.currentImageCheck
        }
        guard let declared = configured ?? catalog else {
            return .untested
        }
        return declared ? .verified : .unsupported
    }

    static func requiresImage(_ messages: [AIAgentMessage], turnID: Int) -> Bool {
        messages.contains { message in
            message.turnID == turnID && message.content.contains { part in
                switch part {
                case .attachment(let attachment): return attachment.image != nil
                case .toolResult(let result): return !result.images.isEmpty || result.sourceAttachmentID != nil || result.sourceScreenshotID != nil
                default: return false
                }
            }
        }
    }

    static func isImageRejection(_ error: ClassifiedError) -> Bool {
        guard error.reason == .formatError, error.statusCode == 400 else {
            return false
        }
        let detail = error.message.lowercased()
        let phrases = ["image_url is only supported by certain models", "model does not support image input",
                       "model does not support images", "image input is not supported by this model"]
        return phrases.contains(where: detail.contains)
    }

    @discardableResult
    static func recordRejection(_ error: ClassifiedError, model: ResolvedModel, messages: [AIAgentMessage]) -> Bool {
        guard isImageRejection(error), messages.contains(where: { message in
            message.content.contains { part in
                switch part {
                case .toolResult(let result): return !result.images.isEmpty
                case .attachment(let attachment): return attachment.image != nil
                default: return false
                }
            }
        }) else {
            return false
        }
        // Settings routes keep feedback in the owning Agent's probe cache.
        if model.isSettingsModel {
            return true
        }
        rejected.mutate { entries in
            entries = entries.filter {
                $0.value > Date()
            }
            entries[Route(model)] = Date().addingTimeInterval(3600)
        }
        return true
    }
}

extension ResolvedModel {
    var probeSettings: AppAgentEndpointSettings {
        AppAgentEndpointSettings(baseURL: provider.baseURL, apiKey: provider.apiKey,
                                 customHeaders: provider.customHeaders)
    }

    var probeCandidate: AppAgentModelCandidate {
        .init(modelId: modelId, apiProtocol: provider.apiProtocol)
    }

    var isSettingsModel: Bool {
        providerName == probeSettings.providerName(for: provider.apiProtocol)
    }
}
