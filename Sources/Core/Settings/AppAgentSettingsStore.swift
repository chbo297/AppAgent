//
//  AppAgentSettingsStore.swift
//  AppAgent
//
//  AppAgentEndpointSettings 的本地持久化：非敏感字段走 UserDefaults，
//  各服务的 API Key 和请求头仅写入 Keychain。
//

import Foundation

public enum AppAgentSettingsStore {
    /// UserDefaults key（存不含 apiKey 的设置 JSON）。
    public static let storageKey = "com.appagent.endpointSettings"

    /// 旧版单接口凭据。首次保存多接口配置时迁移。
    public static let apiKeyAccount = "com.appagent.endpoint.apiKey"
    static let credentialsAccount = "com.appagent.endpoint.credentials"

    private static var storage: EndpointStorage {
        EndpointStorage(defaults: defaults, read: AppAgentKeychain.get, write: AppAgentKeychain.set)
    }

    /// Configuration changed; credentials are never included in the notification.
    public static let didChangeNotification = Notification.Name("AppAgentEndpointSettingsDidChange")
    static let probeScopeChanged = Notification.Name("AppAgentEndpointSettingsProbeScopeChanged")
    private static let configurationLock = NSLock()

    /// Includes an explicitly cleared configuration, so hosts must not restore legacy defaults.
    public static var hasSavedConfiguration: Bool {
        configurationLock.lock()
        defer {
            configurationLock.unlock()
        }
        return defaults.data(forKey: storageKey) != nil
    }

    /// 单独保存宿主偏好，避免沿用旧版设置页里用户开关的值。
    public static let alwaysShowThinkingKey = "com.appagent.host.alwaysShowThinkingProcess"
    static let thinkingDisplayDidChange = Notification.Name("AppAgentThinkingDisplayDidChange")

    private static var defaults: UserDefaults {
        .standard
    }

    /// Diagnostic opt-in, independent of keeping the process entry after answering.
    public static var showsRawActivityDetails: Bool {
        get {
            defaults.bool(forKey: "com.appagent.debug.rawActivityDetails")
        }
        set {
            guard newValue != showsRawActivityDetails else {
                return
            }
            defaults.set(newValue, forKey: "com.appagent.debug.rawActivityDetails")
            NotificationCenter.default.post(name: thinkingDisplayDidChange, object: nil)
        }
    }

    /// 宿主可以保留成功回答的处理过程入口。默认隐藏，不影响执行进度、失败或中断信息。
    public static var alwaysShowThinkingProcess: Bool {
        get {
            defaults.bool(forKey: alwaysShowThinkingKey)
        }
        set {
            guard newValue != alwaysShowThinkingProcess else {
                return
            }
            defaults.set(newValue, forKey: alwaysShowThinkingKey)
            NotificationCenter.default.post(name: thinkingDisplayDidChange, object: nil)
        }
    }

    /// 读取指定地址保存的配置，不切换当前服务。
    public static func savedEndpoint(forBaseURL baseURL: String) -> AppAgentEndpointSettings? {
        let id = AppAgentModelDiscovery.normalizedBase(baseURL)
        guard !id.isEmpty else {
            return nil
        }
        return savedEndpoints().first {
            $0.endpointID == id
        }
    }

    /// 运行时只使用最近一次保存的接口。
    public static func load() -> AppAgentEndpointSettings? {
        savedEndpoints().first
    }

    /// 按最近使用顺序读取。
    static func savedEndpoints() -> [AppAgentEndpointSettings] {
        configurationLock.lock()
        defer {
            configurationLock.unlock()
        }
        return storage.load()
    }

    public static func loadOrDefault() -> AppAgentEndpointSettings {
        load() ?? AppAgentEndpointSettings()
    }

    /// 手动保存与宿主授权共用此入口。保存某个接口不覆盖其他地址的配置。
    @discardableResult
    public static func save(_ settings: AppAgentEndpointSettings) -> Bool {
        update(settings.normalized) {
            $0.save(settings)
        }
    }

    /// 仅移除用户确认的那份配置。移除当前接口后保持未配置，不自动把请求转到其他服务。
    public static func removeEndpoint(_ expected: AppAgentEndpointSettings) -> Bool {
        update(expected, removing: true) {
            $0.removeEndpoint(expected)
        }
    }

    private static func update(_ settings: AppAgentEndpointSettings, removing: Bool = false,
                               _ change: (EndpointStorage) -> Bool) -> Bool {
        configurationLock.lock()
        let saved = change(storage)
        configurationLock.unlock()
        guard saved else {
            return false
        }
        let id = settings.endpointID
        let signature = removing || id.isEmpty ? nil : settings.probeSignature
        AppAgentModelProbeCache.configurationChanged(endpoint: id, signature: signature)
        NotificationCenter.default.post(name: probeScopeChanged, object: id,
                                        userInfo: signature.map {
                                            ["signature": $0]
                                        })
        NotificationCenter.default.post(name: didChangeNotification, object: nil)
        return true
    }

    /// 用户确认清除全部配置后，保留空标记，避免宿主恢复默认配置。
    @discardableResult
    public static func clear() -> Bool {
        save(AppAgentEndpointSettings())
    }
}

/// 调用方持有配置锁。测试使用独立偏好域和内存凭据。
struct EndpointStorage {
    private struct Credentials: Codable {
        let apiKey: String
        let headers: [String: String]
    }

    let defaults: UserDefaults
    let read: (String) -> String?
    let write: (String?, String) -> Bool

    private var data: Data? {
        defaults.data(forKey: AppAgentSettingsStore.storageKey)
    }

    func load() -> [AppAgentEndpointSettings] {
        guard let data else {
            return []
        }
        let decoder = JSONDecoder()
        guard var endpoints = try? decoder.decode([AppAgentEndpointSettings].self, from: data) else {
            guard var previous = try? decoder.decode(AppAgentEndpointSettings.self, from: data) else {
                return []
            }
            if !previous.baseURL.isEmpty {
                previous.apiKey = read(AppAgentSettingsStore.apiKeyAccount) ?? ""
            }
            return [previous]
        }
        guard let encoded = read(AppAgentSettingsStore.credentialsAccount),
              let credentials = try? decoder.decode([String: Credentials].self, from: Data(encoded.utf8)) else {
            return endpoints
        }
        for index in endpoints.indices {
            let key = endpoints[index].endpointID
            endpoints[index].apiKey = credentials[key]?.apiKey ?? ""
            endpoints[index].customHeaders = credentials[key]?.headers ?? [:]
        }
        return endpoints
    }

    func save(_ settings: AppAgentEndpointSettings) -> Bool {
        let current = settings.normalized
        let clearing = current == AppAgentEndpointSettings()
        let previous = clearing ? [] : load()
        let others = previous.filter {
            !$0.baseURL.isEmpty && $0.endpointID != current.endpointID
        }

        // 钥匙串暂时不可读时，不能用空串覆盖其他服务的密钥。
        guard (clearing || data == nil || !previous.isEmpty),
              others.allSatisfy(\.hasUsableAPIKey) else {
            return false
        }
        return persist([current] + others)
    }

    func removeEndpoint(_ expected: AppAgentEndpointSettings) -> Bool {
        var endpoints = load()
        guard !expected.endpointID.isEmpty, expected.hasUsableAPIKey,
              let index = endpoints.firstIndex(of: expected) else {
            return false
        }
        endpoints.remove(at: index)
        guard endpoints.allSatisfy({ endpoint in
            endpoint == AppAgentEndpointSettings() || endpoint.hasUsableAPIKey
        }) else {
            return false
        }
        if index == 0 {
            endpoints.insert(AppAgentEndpointSettings(), at: 0)
        }
        return persist(endpoints)
    }

    private func persist(_ settings: [AppAgentEndpointSettings]) -> Bool {
        var endpoints = settings
        var credentials: [String: Credentials] = [:]
        for index in endpoints.indices {
            let item = endpoints[index]
            endpoints[index].apiKey = ""
            endpoints[index].customHeaders = [:]
            if item != AppAgentEndpointSettings() {
                credentials[item.endpointID] = Credentials(apiKey: item.apiKey, headers: item.customHeaders)
            }
        }
        let encoder = JSONEncoder()
        guard let metadata = try? encoder.encode(endpoints),
              let secrets = try? encoder.encode(credentials) else {
            return false
        }
        let legacy = data.flatMap {
            try? JSONDecoder().decode(AppAgentEndpointSettings.self, from: $0)
        }
        let value = credentials.isEmpty ? nil : String(decoding: secrets, as: UTF8.self)
        guard write(value, AppAgentSettingsStore.credentialsAccount) else {
            return false
        }
        if legacy != nil && !write(nil, AppAgentSettingsStore.apiKeyAccount) {
            _ = write(nil, AppAgentSettingsStore.credentialsAccount)
            return false
        }
        defaults.set(metadata, forKey: AppAgentSettingsStore.storageKey)
        return true
    }
}

extension AppAgentEndpointSettings {
    var endpointID: String {
        AppAgentModelDiscovery.normalizedBase(baseURL)
    }
}
