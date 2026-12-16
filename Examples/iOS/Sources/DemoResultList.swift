import Foundation

/// The Demo host owns list versions, names, visibility and its marking operation.
@MainActor
final class DemoResultList {
    struct Snapshot: Codable, Sendable {
        let version: UUID
        let number: Int
        let orderedKeys: [String]
        let expiresAt: Date

        init(number: Int, orderedKeys: [String], expiresAt: Date) {
            version = UUID()
            self.number = number
            self.orderedKeys = orderedKeys
            self.expiresAt = expiresAt
        }
    }

    enum SelectionError: LocalizedError {
        case chooseVersion, invalidOrdinal, expired, unavailable, hidden

        var errorDescription: String? {
            switch self {
            case .chooseVersion: return "请先选择要回复的列表版本。"
            case .invalidOrdinal: return "该版本没有这个序号。"
            case .expired: return "该版本已过期，请刷新列表再选。"
            case .unavailable: return "原结果已失效，请刷新列表再选。"
            case .hidden: return "这项被筛掉了，请显示全部再选择。"
            }
        }
    }

    static let listID = "demo.places"
    private(set) var snapshots: [Snapshot] = []
    private(set) var markedKey: String?
    private var places = ["station@1": "北站", "east@1": "公园（东门）", "west@1": "公园（西门）"]
    private var eastKey = "east@1"
    private var reversed = false
    private var showsEast = true
    private var visibleKeys: Set<String> = []
    private var nextNumber = 1

    init() {
        publish()
    }

    var current: Snapshot {
        snapshots[snapshots.count - 1]
    }
    var filterTitle: String {
        showsEast ? "筛掉东门" : "显示全部"
    }

    func name(of key: String) -> String {
        places[key] ?? "已失效"
    }

    func reorder() {
        reversed.toggle()
        publish()
    }

    func toggleFilter() {
        showsEast.toggle()
        publish()
    }

    func replaceEast() {
        places.removeValue(forKey: eastKey)
        eastKey = "east@" + UUID().uuidString
        places[eastKey] = "公园（东门）"
        publish()
    }

    func publish(now: Date = Date()) {
        let parks = reversed ? ["west@1", eastKey] : [eastKey, "west@1"]
        let keys = ["station@1"] + parks.filter {
            showsEast || $0 != eastKey
        }
        let snapshot = Snapshot(number: nextNumber, orderedKeys: keys, expiresAt: now.addingTimeInterval(300))
        nextNumber += 1
        visibleKeys = Set(keys)
        snapshots.removeAll {
            $0.expiresAt <= now
        }
        snapshots.append(snapshot)
        if snapshots.count > 8 {
            snapshots.removeFirst(snapshots.count - 8)
        }
    }

    func resolve(
        version: UUID?, ordinal: Int, clickedKey: String? = nil, sessionID: String, now: Date = Date()
    ) throws -> AIAgentResultReference {
        guard let version else {
            throw SelectionError.chooseVersion
        }
        let snapshot = try lookup(version, now: now)
        guard ordinal > 0, ordinal <= snapshot.orderedKeys.count else {
            throw SelectionError.invalidOrdinal
        }
        let key = snapshot.orderedKeys[ordinal - 1]
        guard clickedKey == nil || clickedKey == key else {
            throw SelectionError.unavailable
        }
        try checkAvailability(key)
        return AIAgentResultReference(
            sessionID: sessionID, listID: Self.listID, version: version, itemKey: key,
            expiresAt: snapshot.expiresAt, ordinal: ordinal
        )
    }

    func mark(_ reference: AIAgentResultReference, sessionID: String, now: Date = Date()) throws -> String {
        guard reference.sessionID == sessionID, reference.listID == Self.listID else {
            throw SelectionError.unavailable
        }
        let snapshot = try lookup(reference.version, now: now)
        guard now < reference.expiresAt else {
            throw SelectionError.expired
        }
        let key = reference.itemKey
        guard let ordinal = reference.ordinal, ordinal > 0, ordinal <= snapshot.orderedKeys.count,
              snapshot.orderedKeys[ordinal - 1] == key else {
            throw SelectionError.unavailable
        }
        try checkAvailability(key)
        markedKey = key
        return "已标记" + name(of: key)
    }

    private func lookup(_ version: UUID, now: Date) throws -> Snapshot {
        guard let snapshot = snapshots.first(where: {
            $0.version == version
        }), now < snapshot.expiresAt else {
            throw SelectionError.expired
        }
        return snapshot
    }

    private func checkAvailability(_ key: String) throws {
        guard places[key] != nil else {
            throw SelectionError.unavailable
        }
        guard visibleKeys.contains(key) else {
            throw SelectionError.hidden
        }
    }
}
