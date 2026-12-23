import Foundation
import CryptoKit

protocol ModelProbeStorage {
    func load(endpoint: String, signature: Data) -> ModelProbeSnapshot?
    func save(_ snapshot: ModelProbeSnapshot, endpoint: String, signature: Data)
}

extension AppAgentEndpointSettings {
    /// 路径、密钥、请求头共同限定作用域。不同选择顺序仍能复用同一份测速。
    var probeSignature: Data {
        let headers = customHeaders.sorted {
            $0.key < $1.key
        }.flatMap {
            [$0.key, $0.value]
        }
        let fields = [endpointID, apiKey] + headers
        return Data(SHA256.hash(data: Data(fields.joined(separator: "\0").utf8)))
    }
}

/// 只缓存目录和测速数据。已选顺序始终以 EndpointSettings 为准，响应错误原文不落盘。
struct AppAgentModelProbeCache: ModelProbeStorage {
    private struct Item: Codable {
        let id: String
        let api: APIProtocol
        var available: Bool?
        var latency: Double?
        var verified: Bool?
        var declaredImageInput: Bool?
        var imageCheck: String?
        var imageOnly: Bool?
        var checkedAt: Date?
    }

    private struct Record: Codable {
        let signature: Data
        let unfinished: Bool
        let items: [Item]
    }

    private static let key = "com.appagent.modelProbe.v1"
    private static let lock = UnfairLock()
    private let defaults: UserDefaults
    private let owner: String

    init(owner: String, defaults: UserDefaults = .standard) {
        self.owner = owner
        self.defaults = defaults
    }

    private static func records(in defaults: UserDefaults) -> [String: [String: Data]] {
        defaults.dictionary(forKey: key) as? [String: [String: Data]] ?? [:]
    }

    /// 在配置成功写入或撤销后调用。其他地址、其他 Agent 的有效记录不受影响。
    static func configurationChanged(endpoint: String, signature: Data?, defaults: UserDefaults = .standard) {
        lock.withLock {
            if endpoint.isEmpty {
                defaults.removeObject(forKey: key)
                return
            }
            var all = records(in: defaults)
            guard let existing = all[endpoint] else {
                return
            }
            let kept = existing.filter { _, data in
                guard let signature else {
                    return false
                }
                return (try? JSONDecoder().decode(Record.self, from: data))?.signature == signature
            }
            guard kept.count != existing.count else {
                return
            }
            all[endpoint] = kept.isEmpty ? nil : kept
            defaults.set(all, forKey: key)
        }
    }

    func load(endpoint: String, signature: Data) -> ModelProbeSnapshot? {
        guard let data = Self.lock.withLock({
            Self.records(in: defaults)[endpoint]?[owner]
        }),
              let record = try? JSONDecoder().decode(Record.self, from: data),
              record.signature == signature else {
            return nil
        }
        var snapshot = ModelProbeSnapshot()
        for item in record.items {
            var candidate = AppAgentModelCandidate(modelId: item.id, apiProtocol: item.api)
            candidate.declaredImageInput = item.declaredImageInput
            snapshot.catalog.append(candidate)
            guard let available = item.available else {
                continue
            }
            let check: AppAgentModelAvailability.ToolCheck
            switch item.verified {
            case true: check = .verified
            case false: check = .unconfirmed("上次未通过")
            case nil: check = .untested
            }
            snapshot.results[candidate] = .init(candidate: candidate, isAvailable: available,
                firstTokenLatency: item.latency, failureReason: available ? nil : "上次测速未通过", toolCheck: check,
                imageCheck: item.imageCheck.flatMap(AppAgentModelAvailability.ImageCheck.init(rawValue:)) ?? .untested)
            snapshot.results[candidate]?.checkedAt = item.checkedAt ?? .distantPast
            snapshot.results[candidate]?.imageOnly = item.imageOnly ?? false
        }
        snapshot.paused = record.unfinished && snapshot.results.count < snapshot.catalog.count
        return snapshot
    }

    func save(_ snapshot: ModelProbeSnapshot, endpoint: String, signature: Data) {
        let items = snapshot.catalog.map { candidate in
            let result = snapshot.results[candidate]
            var item = Item(id: candidate.modelId, api: candidate.apiProtocol, available: result?.isAvailable,
                            latency: result?.firstTokenLatency, declaredImageInput: candidate.declaredImageInput,
                            imageCheck: result?.imageCheck.rawValue, imageOnly: result?.imageOnly, checkedAt: result?.checkedAt)
            switch result?.toolCheck {
            case .verified: item.verified = true
            case .unconfirmed: item.verified = false
            default: break
            }
            return item
        }
        let record = Record(signature: signature, unfinished: snapshot.running || snapshot.paused, items: items)
        guard let data = try? JSONEncoder().encode(record) else {
            return
        }
        Self.lock.withLock {
            var all = Self.records(in: defaults)
            all[endpoint, default: [:]][owner] = data
            defaults.set(all, forKey: Self.key)
        }
    }
}
