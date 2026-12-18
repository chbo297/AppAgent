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
    private static let configurationLock = NSLock()

    /// Includes an explicitly cleared configuration, so hosts must not restore legacy defaults.
    public static var hasSavedConfiguration: Bool {
        configurationLock.lock()
        defer {
            configurationLock.unlock()
        }
        return defaults.data(forKey: storageKey) != nil
    }

    /// UserDefaults key：是否「回答后保留处理过程」。这是纯 UI 展示偏好，和端点/模型无关，
    /// 所以单独存一个键，不塞进 `AppAgentEndpointSettings` 的 save 校验里。
    public static let alwaysShowThinkingKey = "com.appagent.alwaysShowThinkingProcess"

    private static var defaults: UserDefaults { .standard }

    /// 是否在成功给出最终结果后仍保留「处理过程」入口（小三角 + 标题）。
    ///
    /// 默认 `false`：成功的回复只显示最终结果，界面更干净；报错 / 异常回合不受此开关影响，
    /// 仍保留过程入口并在结果下方给出错误摘要。缺省键（新装）即默认值。
    public static var alwaysShowThinkingProcess: Bool {
        get { defaults.object(forKey: alwaysShowThinkingKey) as? Bool ?? false }
        set { defaults.set(newValue, forKey: alwaysShowThinkingKey) }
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
        configurationLock.lock()
        let saved = storage.save(settings)
        configurationLock.unlock()
        guard saved else {
            return false
        }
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
        var endpoints = [current] + others
        var credentials: [String: Credentials] = [:]
        for index in endpoints.indices {
            let item = endpoints[index]
            credentials[item.endpointID] = Credentials(apiKey: item.apiKey, headers: item.customHeaders)
            endpoints[index].apiKey = ""
            endpoints[index].customHeaders = [:]
        }
        let encoder = JSONEncoder()
        guard let metadata = try? encoder.encode(endpoints),
              let secrets = try? encoder.encode(credentials) else {
            return false
        }
        let legacy = data.flatMap {
            try? JSONDecoder().decode(AppAgentEndpointSettings.self, from: $0)
        }
        let value = clearing ? nil : String(decoding: secrets, as: UTF8.self)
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
