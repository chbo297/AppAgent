import Foundation

enum ModelImageSupport {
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
        messages.filter {
            $0.turnID == turnID
        }.flatMap(\.content).contains { part in
            switch part {
            case .attachment(let item):
                return item.image != nil
            case .toolResult(let result):
                return !result.images.isEmpty
            default:
                return false
            }
        }
    }

    static func isImageRejection(_ error: ClassifiedError) -> Bool {
        guard error.statusCode == 400 && error.reason == .formatError else {
            return false
        }
        return [
            "model does not support image input", "model does not support images",
            "image input is not supported by this model", "image_url is only supported by certain models"
        ].contains {
            error.message.localizedCaseInsensitiveContains($0)
        }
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
