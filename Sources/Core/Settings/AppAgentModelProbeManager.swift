import Foundation

struct ModelProbeSnapshot {
    var catalog: [AppAgentModelCandidate] = []
    var results: [AppAgentModelCandidate: AppAgentModelAvailability] = [:]
    var testing = Set<AppAgentModelCandidate>()
    var running = false
    var paused = false
}

/// 一个 Agent 可以保留多个接口的目录，但并发额度由同一轮测速独占。
/// 配置页弱订阅进度；关闭页面不取消。任务不持有 Agent、管理器或页面。
@MainActor
final class AppAgentModelProbeManager: NSObject {
    typealias Probe = @Sendable (AppAgentModelCandidate, AppAgentEndpointSettings) async -> AppAgentModelAvailability

    private nonisolated static let defaultProbe: Probe = { candidate, settings in
        await AppAgentModelDiscovery.probeAvailability(
            candidate: candidate, baseURL: settings.baseURL, apiKey: settings.apiKey,
            customHeaders: settings.customHeaders, contextWindow: settings.contextWindow,
            maxTokens: settings.maxTokens
        )
    }

    private struct Entry {
        let signature: Data
        var snapshot: ModelProbeSnapshot
        var persisted: Bool
        var priority: [AppAgentModelCandidate] = []
        var targets: Set<AppAgentModelCandidate>?
    }

    private let cache: (any ModelProbeStorage)?
    private var entries: [String: Entry] = [:]
    private(set) var activeEndpoint: String?
    private(set) var task: Task<Void, Never>?
    private var observers = [UUID: (String, ModelProbeSnapshot?) -> Void]()
    struct PendingSetup {
        let settings: AppAgentEndpointSettings
        let authorizationName: String?
    }
    private(set) var pendingSetup: PendingSetup?

    init(cache: (any ModelProbeStorage)? = nil) {
        self.cache = cache
        super.init()
        if cache != nil {
            NotificationCenter.default.addObserver(self, selector: #selector(settingsChanged),
                name: AppAgentSettingsStore.probeScopeChanged, object: nil)
        }
    }

    deinit {
        task?.cancel()
    }

    func observe(_ id: UUID, _ handler: @escaping (String, ModelProbeSnapshot?) -> Void) {
        observers[id] = handler
    }

    func detach(_ id: UUID) {
        observers[id] = nil
    }

    @objc private nonisolated func settingsChanged(_ note: Notification) {
        guard let id = note.object as? String else {
            return
        }
        let allowed = note.userInfo?["signature"] as? Data
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                invalidate(id, unless: allowed)
            }
        } else {
            Task { @MainActor [weak self] in
                self?.invalidate(id, unless: allowed)
            }
        }
    }

    private func invalidate(_ id: String, unless allowed: Data?) {
        if id.isEmpty {
            reset()
        } else if let entry = entries[id], entry.signature != allowed {
            discard(id)
        }
    }

    func reset() {
        for id in Array(entries.keys) {
            discard(id)
        }
        pendingSetup = nil
    }

    private func discard(_ id: String) {
        if activeEndpoint == id {
            cancelTask()
        }
        if pendingSetup?.settings.endpointID == id {
            pendingSetup = nil
        }
        entries[id] = nil
        for notify in observers.values {
            notify(id, nil)
        }
    }

    func restore(_ settings: AppAgentEndpointSettings) -> ModelProbeSnapshot? {
        let id = settings.endpointID
        let signature = settings.probeSignature
        if let entry = entries[id], entry.signature == signature {
            return entry.snapshot
        }
        guard let snapshot = cache?.load(endpoint: id, signature: signature) else {
            return nil
        }
        if entries[id] != nil {
            discard(id)
        }
        entries[id] = Entry(signature: signature, snapshot: snapshot, persisted: true)
        return snapshot
    }

    /// 目录刷新沿用仍在列表里的结果。由调用方确定本轮需要补测的候选。
    func updateCatalog(_ candidates: [AppAgentModelCandidate], settings: AppAgentEndpointSettings,
                       saved: Bool, authorizationName: String? = nil) {
        let id = settings.endpointID
        let signature = settings.probeSignature
        if let old = entries[id], old.signature != signature {
            discard(id)
        }
        var entry = entries[id] ?? Entry(signature: signature, snapshot: .init(), persisted: saved)
        var seen = Set<AppAgentModelCandidate>()
        entry.snapshot.catalog = candidates.filter {
            seen.insert($0).inserted
        }
        entry.snapshot.results = entry.snapshot.results.filter {
            seen.contains($0.key)
        }
        entry.persisted = saved || entry.persisted
        if !entry.persisted {
            pendingSetup = PendingSetup(settings: settings, authorizationName: authorizationName)
        }
        entries[id] = entry
        prioritize(settings, saved: saved)
        publish(id, save: false)
    }

    func prioritize(_ settings: AppAgentEndpointSettings, saved: Bool) {
        let id = settings.endpointID
        guard var entry = entries[id], entry.signature == settings.probeSignature else {
            return
        }
        if saved {
            entry.persisted = true
            if pendingSetup?.settings.endpointID == id {
                pendingSetup = nil
            }
        }
        let selected = settings.enabledModels.map { ref in
            let key = AppAgentModelCandidate(modelId: ref.modelId, apiProtocol: ref.apiProtocol)
            var candidate = entry.snapshot.catalog.first {
                $0 == key
            } ?? key
            if let declared = ref.inputModalities {
                candidate.declaredImageInput = declared.contains("image")
            }
            return candidate
        }
        let pinned = Set(selected)
        let versions = entry.snapshot.catalog.filter {
            !pinned.contains($0)
        }.map {
            ($0, $0.version)
        }
        entry.priority = selected + versions.sorted {
            $1.1.lexicographicallyPrecedes($0.1)
        }.map(\.0)
        for candidate in selected where !entry.snapshot.catalog.contains(candidate) {
            entry.snapshot.catalog.append(candidate)
        }
        entries[id] = entry
        if saved {
            persist(entry, id: id)
        }
    }

    /// Runtime feedback updates the same snapshot observed by the settings page.
    func record(_ result: AppAgentModelAvailability, settings: AppAgentEndpointSettings) {
        let id = settings.endpointID
        // 旧配置可能还没有目录。仅在内存复用本次检测，不能把单个候选当成完整目录。
        if entries[id] == nil {
            entries[id] = Entry(signature: settings.probeSignature, snapshot: .init(), persisted: false)
        }
        guard let entry = entries[id], entry.signature == settings.probeSignature,
              entry.snapshot.catalog.isEmpty || entry.snapshot.catalog.contains(result.candidate) else {
            return
        }
        entries[id]?.snapshot.results[result.candidate] = result
        if !entry.snapshot.running && !entry.snapshot.catalog.isEmpty {
            publish(id)
        }
    }

    private func persist(_ entry: Entry, id: String) {
        if entry.persisted {
            cache?.save(entry.snapshot, endpoint: id, signature: entry.signature)
        }
    }

    private func publish(_ id: String, save: Bool = true) {
        guard let entry = entries[id] else {
            return
        }
        if save {
            persist(entry, id: id)
        }
        for notify in observers.values {
            notify(id, entry.snapshot)
        }
    }

    private func cancelTask() {
        task?.cancel()
        task = nil
        activeEndpoint = nil
    }

    func stop(_ id: String) {
        guard activeEndpoint == id else {
            return
        }
        cancelTask()
        entries[id]?.snapshot.testing.removeAll()
        entries[id]?.snapshot.running = false
        entries[id]?.snapshot.paused = true
        publish(id)
    }

    @discardableResult
    func start(_ settings: AppAgentEndpointSettings, resume: Bool,
               limit: Int? = nil, only targets: Set<AppAgentModelCandidate>? = nil, probe: Probe? = nil) -> Task<Void, Never>? {
        let id = settings.endpointID
        let probe = probe ?? Self.defaultProbe
        let capacity = max(1, limit ?? 8)
        // 磁盘只保存测量结果。每次启动都按最新选择重建优先级。
        prioritize(settings, saved: false)
        guard var entry = entries[id], entry.signature == settings.probeSignature else {
            return nil
        }
        if activeEndpoint == id {
            if let targets {
                entries[id]?.targets?.formUnion(targets)
            }
            return task
        }
        if let previous = activeEndpoint {
            stop(previous)
        }
        entry.targets = targets
        if !resume {
            entry.snapshot.results = entry.snapshot.results.filter {
                !(targets?.contains($0.key) ?? true)
            }
        }
        entry.snapshot.paused = false
        entry.snapshot.running = true
        entries[id] = entry
        activeEndpoint = id
        let work = Task { @MainActor [weak self] in
            await withTaskGroup(of: AppAgentModelAvailability.self) { group in
                var active = 0
                while !Task.isCancelled, self?.activeEndpoint == id {
                    while active < capacity, let candidate = self?.next(id) {
                        guard group.addTaskUnlessCancelled(operation: {
                            await probe(candidate, settings)
                        }) else {
                            return
                        }
                        active += 1
                    }
                    if active == 0 {
                        self?.entries[id]?.snapshot.running = false
                        self?.activeEndpoint = nil
                        self?.task = nil
                        self?.publish(id)
                        return
                    }
                    self?.publish(id)
                    guard let result = await group.next(), !Task.isCancelled, self?.activeEndpoint == id else {
                        return
                    }
                    active -= 1
                    self?.entries[id]?.snapshot.testing.remove(result.candidate)
                    self?.record(result, settings: settings)
                }
            }
        }
        task = work
        publish(id, save: false)
        return work
    }

    private func next(_ id: String) -> AppAgentModelCandidate? {
        guard let entry = entries[id], let candidate = entry.priority.first(where: {
            (entry.targets?.contains($0) ?? true) && entry.snapshot.results[$0] == nil && !entry.snapshot.testing.contains($0)
        }) else {
            return nil
        }
        entries[id]?.snapshot.testing.insert(candidate)
        return candidate
    }
}

extension AppAgentModelCandidate {
    /// 版本按分段整数比较。权重规模（如 7.5B）不参与版本排序。
    var version: [Int] {
        modelId.split {
            !$0.isNumber && $0 != "." && !"bBkKmMtT".contains($0)
        }
            .compactMap { part -> [Int]? in
                let digits = part.drop {
                    !$0.isNumber
                }
                guard digits.contains("."), digits.last?.isNumber == true else {
                    return nil
                }
                let values = digits.split(separator: ".").compactMap {
                    Int($0)
                }
                return values.count >= 2 ? values : nil
            }.max {
                $0.lexicographicallyPrecedes($1)
            } ?? []
    }
}
