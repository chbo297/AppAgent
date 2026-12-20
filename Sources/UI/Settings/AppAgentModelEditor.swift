#if canImport(UIKit)
import Foundation

/// 一次编辑期间的连接与选择。表单输入、已加载的目录和已经生效的配置可以分别处于不同阶段。
struct AppAgentModelEditor {
    // 同一个地址可以同时出现在只读授权入口和可编辑预设中。
    struct Key: Hashable {
        let service: AppAgentModelService
        let endpoint: String
    }

    private struct Draft {
        let settings: AppAgentEndpointSettings
        let models: AppAgentModelList
        let loaded: AppAgentEndpointSettings?
    }

    private var key: Key
    private var drafts: [Key: Draft] = [:]
    private var lastCustomID: String?
    private var authorization: (id: String, name: String)?
    private var credentialBaseURL: String
    private var saved: [AppAgentEndpointSettings]

    private(set) var draft: AppAgentEndpointSettings
    private(set) var loaded: AppAgentEndpointSettings?
    private(set) var applied: AppAgentEndpointSettings?
    var models: AppAgentModelList

    init(endpoints: [AppAgentEndpointSettings]) {
        saved = endpoints
        var initial = endpoints.first ?? AppAgentEndpointSettings()
        // 移除当前接口后仍能找回官方服务草稿，用户保存后才启用。
        if initial == AppAgentEndpointSettings() {
            initial = endpoints.first {
                !$0.baseURL.isEmpty && AppAgentModelService.initial(for: $0) == .openAI
            } ?? AppAgentEndpointSettings(baseURL: AppAgentModelService.openAI.baseURL)
        }
        draft = initial
        credentialBaseURL = initial.baseURL
        key = Key(service: .initial(for: initial), endpoint: initial.endpointID)
        models = AppAgentModelList(initial)
    }

    var service: AppAgentModelService {
        key.service
    }

    var authorizationName: String? {
        service == .custom && authorization?.id == key.endpoint ? authorization?.name : nil
    }

    var hasSavedCredentials: Bool {
        saved.contains(where: \.hasUsableAPIKey)
    }

    var customEndpoints: [AppAgentEndpointSettings] {
        saved.filter {
            service(for: $0) == .custom
        }
    }

    var canUseCatalog: Bool {
        guard let loaded else {
            return false
        }
        return loaded.endpointID == draft.endpointID && loaded.apiKey == draft.normalized.apiKey
            && loaded.customHeaders == draft.customHeaders
    }

    var settings: AppAgentEndpointSettings {
        var value = draft
        value.enabledModels = models.enabledModels
        return value.normalized
    }

    private func service(for endpoint: AppAgentEndpointSettings) -> AppAgentModelService {
        authorization?.id == endpoint.endpointID ? .custom : .initial(for: endpoint)
    }

    mutating func authorize(name: String, otherEndpoints: [AppAgentEndpointSettings]) {
        let id = draft.endpointID
        key = Key(service: .custom, endpoint: id)
        authorization = (id, name)
        saved.append(contentsOf: otherEndpoints.filter {
            !$0.endpointID.isEmpty && $0.endpointID != id
        })
    }

    /// 通用入口可接续后台任务。显式传入的凭据优先。
    mutating func openRecent(active: String?, pending: AppAgentModelProbeManager.PendingSetup?,
                             preferRecent: Bool, importing: Bool) {
        if let pending,
           (preferRecent && (active == pending.settings.endpointID || !draft.hasUsableAPIKey))
            || (!draft.hasUsableAPIKey && draft.endpointID == pending.settings.endpointID) {
            draft = pending.settings
            if let name = pending.authorizationName {
                authorization = (draft.endpointID, name)
            }
        } else if preferRecent, let active, let endpoint = saved.first(where: {
            $0.endpointID == active
        }) {
            draft = endpoint
        }
        credentialBaseURL = draft.baseURL
        key = Key(service: service(for: draft), endpoint: draft.endpointID)
        models = AppAgentModelList(draft)
        if !importing, authorizationName == nil, draft.isUsable {
            loaded = draft.normalized
            applied = loaded
        }
    }

    func destination(_ selected: AppAgentModelService, endpointID: String?) -> Key? {
        guard selected != service || endpointID != nil else {
            return nil
        }
        let requested = endpointID ?? (selected == .custom ? lastCustomID : nil)
        let first = saved.first {
            !$0.baseURL.isEmpty && service(for: $0) == selected
        }
        let target = Key(service: selected, endpoint: requested ?? first?.endpointID ?? selected.baseURL)
        return target == key ? nil : target
    }

    mutating func select(_ target: Key) {
        var previous = draft
        previous.enabledModels = models.enabledModels
        drafts[key] = Draft(settings: previous, models: models, loaded: loaded)
        if service == .custom {
            lastCustomID = key.endpoint
        }
        key = target
        if let cached = drafts.removeValue(forKey: target) {
            draft = cached.settings
            models = cached.models
            loaded = cached.loaded
        } else {
            draft = saved.first {
                !$0.baseURL.isEmpty && $0.endpointID == target.endpoint && service(for: $0) == target.service
            } ?? AppAgentEndpointSettings(baseURL: target.service.baseURL)
            models = AppAgentModelList(draft)
            loaded = draft.isUsable && authorizationName == nil ? draft.normalized : nil
        }
        credentialBaseURL = draft.baseURL
    }

    mutating func editBaseURL(_ value: String) {
        draft.baseURL = value
    }

    mutating func editAPIKey(_ value: String) {
        draft.apiKey = value
    }

    /// 编辑结束时再比较来源，避免输入路径的中间状态误清空凭据。
    mutating func commitAddress() -> Bool {
        defer {
            credentialBaseURL = draft.baseURL
        }
        guard let previous = URLComponents(string: credentialBaseURL), previous.host != nil else {
            return false
        }
        let next = URLComponents(string: draft.baseURL)
        guard previous.scheme?.lowercased() != next?.scheme?.lowercased()
            || previous.host?.lowercased() != next?.host?.lowercased() || previous.port != next?.port else {
            return false
        }
        draft.customHeaders = [:]
        draft.apiKey = ""
        return true
    }

    mutating func revertConnection() {
        guard let loaded else {
            return
        }
        draft = loaded
        credentialBaseURL = loaded.baseURL
    }

    mutating func loadCatalog(_ candidates: [AppAgentModelCandidate], for settings: AppAgentEndpointSettings) {
        if let loaded, loaded.endpointID != settings.endpointID {
            models = AppAgentModelList(.init())
        }
        models.refreshCatalog(candidates)
        loaded = settings
    }

    mutating func restoreCatalog(_ snapshot: ModelProbeSnapshot, for settings: AppAgentEndpointSettings) {
        loaded = settings
        models = AppAgentModelList(settings)
        models.merge(snapshot.catalog)
    }

    mutating func clear() {
        self = Self(endpoints: [])
        key = Key(service: .custom, endpoint: "")
        credentialBaseURL = ""
        draft = AppAgentEndpointSettings()
    }

    mutating func didSave(_ settings: AppAgentEndpointSettings) {
        applied = settings
        loaded = settings
        saved.removeAll {
            $0.endpointID == settings.endpointID
        }
        saved.insert(settings, at: 0)
    }
}
#endif
