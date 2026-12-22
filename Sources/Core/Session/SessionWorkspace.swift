//
//  SessionWorkspace.swift
//  AppAgent
//
//  会话自己的界面数据：对话面板停在哪一档、工作区页面是什么样子。跟会话一起落盘、
//  一起进出废纸篓。这里只是数据，不碰 UIKit：后台会话也能改自己的这份，界面只在
//  它成为当前会话时按数据刷新（见 `AgentWorkspaceUI`）。
//

import Foundation

public struct SessionWorkspaceError: LocalizedError, Sendable {
    public let message: String

    public init(_ message: String) {
        self.message = message
    }

    public var errorDescription: String? {
        message
    }
}

/// 对话面板在输入框展开时停的档位。输入框收成小球时面板看不见，但档位保留，展开后恢复。
public enum SessionChatPanel: String, Codable, Sendable, CaseIterable {
    /// 只剩输入框和上面那条拖拽手柄。
    case collapsed
    case half
    case full
}

/// 从当前模板和 Item 状态得到的可编辑窗口。视图和工具都使用这一份投影。
public struct SessionWorkspace: Codable, Sendable, Equatable {

    /// 浮动开关停靠的物理边，以及沿该边从左或从上算起的比例。
    public struct TogglePosition: Codable, Sendable, Equatable {
        public enum Edge: String, Codable, Sendable {
            case left, right, top, bottom
        }

        public let edge: Edge
        public let fraction: Double

        public init(edge: Edge, fraction: Double) {
            self.edge = edge
            self.fraction = min(1, max(0, fraction))
        }
    }

    public var togglePosition: TogglePosition?

    /// H5 层：模型写的页面文件，和页面自己存的状态。
    public struct H5: Codable, Sendable, Equatable {
        public var isShown: Bool

        /// 路径 → 文本。入口是 `index.html`；其余 css / js / json / svg 按相对路径引用。
        public var files: [String: String]

        /// 页面状态。页面经 `appAgent.workspace.setState(key, value)` 写，模型经 `set_state` 写。
        public var state: [String: String]

        public init(isShown: Bool = true, files: [String: String] = [:], state: [String: String] = [:]) {
            self.isShown = isShown
            self.files = files
            self.state = state
        }
    }

    /// 一个插槽：宿主视图的业务展示内容与交互配置，SDK 不解释两者。
    public struct Slot: Codable, Sendable, Equatable {
        public var isShown: Bool

        /// Business display data; the SDK does not interpret its keys or values.
        public var content: [String: String]

        /// Interaction / view configuration; independently saved and validated.
        public var state: [String: String]

        public init(isShown: Bool = false, content: [String: String] = [:], state: [String: String] = [:]) {
            self.isShown = isShown
            self.content = content
            self.state = state
        }
    }

    /// 整体是否显示。关掉时各层的设置都保留，再打开恢复原样。
    public var isShown: Bool
    public var title: String
    public var h5: H5
    /// Business values are independent of the document and of page-owned interaction state.
    public var data: [String: String] = [:]

    /// 实例 ID → 原生插槽。默认同名注册，别名由 slotTypes 解析。
    public var slots: [String: Slot]

    // The materialized window is also used as a transaction draft. Only templates and
    // item state go into the versioned store.
    public var shared: [String: String] = [:]
    public var local: [String: [String: String]] = [:]
    public var stateSchema: [String: WorkspaceStateField] = [:]
    public var layout: [WorkspaceLayoutElement] = []
    public var slotTypes: [String: String] = [:]
    /// Data field → shared input names. A variant exists only for a complete key.
    public var cacheKeys: [String: [String]] = [:]
    public var bindingKeys: [String: [String]] = [:]
    public var documentKind: String?
    /// Removing a component also removes its layout and dependent controls.
    mutating func removeLayout(for removed: Set<String>) {
        guard !removed.isEmpty else { return }
        let anchors = removed.union(layout.compactMap { element in
            element.slot.map(removed.contains) == true ? element.identity : nil
        })
        layout.removeAll { element in
            element.slot.map(removed.contains) == true || element.anchor.map(anchors.contains) == true
        }
        bindingKeys = bindingKeys.filter { !removed.contains($0.key) }
    }

    public var visibleSlots: [String] {
        let names = Set(slots.keys.filter { slots[$0]?.isShown == true })
        let ordered = layout.compactMap(\.slot).filter { names.contains($0) }
        return ordered + names.subtracting(ordered).sorted()
    }

    fileprivate(set) var recoveredSlots = false

    private enum CodingKeys: String, CodingKey {
        case togglePosition, isShown, title, h5, slots, data, shared, local, layout, stateSchema, slotTypes, bindingKeys, cacheKeys, documentKind
    }

    private struct SlotName: CodingKey {
        let stringValue: String
        var intValue: Int? {
            nil
        }

        init(stringValue: String) {
            self.stringValue = stringValue
        }
        init?(intValue: Int) {
            return nil
        }
    }

    public init(isShown: Bool = false, title: String = "", h5: H5 = H5(), slots: [String: Slot] = [:]) {
        self.isShown = isShown
        self.title = title
        self.h5 = h5
        self.slots = slots
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        togglePosition = try container.decodeIfPresent(TogglePosition.self, forKey: .togglePosition)
        isShown = try container.decode(Bool.self, forKey: .isShown)
        title = try container.decode(String.self, forKey: .title)
        data = try container.decodeIfPresent([String: String].self, forKey: .data) ?? [:]
        h5 = try container.decode(H5.self, forKey: .h5)
        shared = try container.decodeIfPresent([String: String].self, forKey: .shared) ?? [:]
        local = try container.decodeIfPresent([String: [String: String]].self, forKey: .local) ?? [:]
        layout = try container.decodeIfPresent([WorkspaceLayoutElement].self, forKey: .layout) ?? []
        stateSchema = try container.decodeIfPresent([String: WorkspaceStateField].self, forKey: .stateSchema) ?? [:]
        slotTypes = try container.decodeIfPresent([String: String].self, forKey: .slotTypes) ?? [:]
        cacheKeys = try container.decodeIfPresent([String: [String]].self, forKey: .cacheKeys) ?? [:]
        bindingKeys = try container.decodeIfPresent([String: [String]].self, forKey: .bindingKeys) ?? [:]
        documentKind = try container.decodeIfPresent(String.self, forKey: .documentKind)
        slots = [:]
        guard let entries = try? container.nestedContainer(keyedBy: SlotName.self, forKey: .slots) else {
            recoveredSlots = true
            Logger.warning("SessionWorkspace", "Cannot read \(Self.storagePath(decoder)).slots")
            return
        }

        for key in entries.allKeys.sorted(by: {
            $0.stringValue < $1.stringValue
        }) {
            let name = key.stringValue
            guard let slot = try? entries.decode(Slot.self, forKey: key),
                  SessionWorkspaceLimits.slotViolation(name: name, slot: slot) == nil else {
                recoveredSlots = true
                Logger.warning("SessionWorkspace", "Skipped invalid slot \(String(reflecting: name)) at \(Self.storagePath(decoder))")
                continue
            }
            slots[name] = slot
        }
    }

    private static func storagePath(_ decoder: Decoder) -> String {
        decoder.codingPath.map(\.stringValue).joined(separator: ".")
    }

    /// Primary slot for host APIs that address a single backing surface.
    public var shownSlot: String? { visibleSlots.first }

    /// 有没有可显示的东西：H5 层显示且有入口文件，或有显示中的插槽。都没有时顶栏不出工作区开关，
    /// 页面也不挂出来（否则只剩一张空白底板盖住 App）。
    public var hasContent: Bool {
        (h5.isShown && !(h5.files["index.html"] ?? "").isEmpty) || shownSlot != nil
    }
}

// MARK: - 校验（工具、页面回写与落盘恢复共用）

public enum SessionWorkspaceLimits {
    public static let maximumFileBytes = 524_288
    public static let maximumIndexBytes = 1_048_576
    public static let maximumTotalFileBytes = 4_194_304
    public static let maximumFiles = 128
    public static let maximumStateBytes = 131_072

    /// 原生插槽状态由宿主编码，单独分配存储预算。
    public static let maximumSlotStateBytes = 2_097_152
    public static let maximumSlotContentBytes = 2_097_152
    public static let maximumTitleBytes = 500

    /// 保守的 ASCII 相对路径：拒绝百分号编码、URL 和所有点段；扩展名只允许 html / css / js / json / svg。
    public static func isValidPath(_ path: String) -> Bool {
        guard !path.isEmpty, path.utf8.count <= 240, !path.contains(".."),
              path.unicodeScalars.allSatisfy({ scalar in
                  allowedPathCharacters.contains(scalar)
              }) else {
            return false
        }
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.allSatisfy({ part in
            !part.isEmpty && part != "." && part != ".."
        }) else {
            return false
        }
        return ["html", "css", "js", "json", "svg"].contains((path as NSString).pathExtension.lowercased())
    }

    private static let allowedPathCharacters = CharacterSet(
        charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_./"
    )

    /// 整份工作区是否在上限内；不通过时返回给模型看的原因。
    public static func violation(in workspace: SessionWorkspace) -> String? {
        if workspace.title.utf8.count > maximumTitleBytes {
            return "title must be at most 500 bytes"
        }
        let files = workspace.h5.files
        if files.count > maximumFiles {
            return "at most 128 files"
        }
        var total = 0
        for (path, text) in files {
            guard isValidPath(path) else {
                return "invalid file path '\(path)': relative ASCII path ending in .html, .css, .js, .json or .svg"
            }
            let limit = path == "index.html" ? maximumIndexBytes : maximumFileBytes
            if text.utf8.count > limit {
                return "\(path) exceeds \(limit / 1024) KiB"
            }
            total += text.utf8.count
        }
        if total > maximumTotalFileBytes {
            return "files exceed 4 MiB in total"
        }
        if stateBytes(workspace.data) > maximumSlotContentBytes {
            return "workspace data exceeds 2 MiB"
        }
        if stateBytes(workspace.h5.state) > maximumStateBytes {
            return "page state exceeds 128 KiB"
        }
        for (name, slot) in workspace.slots {
            if let violation = slotViolation(name: name, slot: slot) {
                return violation
            }
        }
        if let issue = workspace.layoutViolation { return issue }
        return nil
    }

    static func slotViolation(name: String, slot: SessionWorkspace.Slot) -> String? {
        guard isValidSlotName(name) else {
            return "invalid slot name '\(name)'"
        }
        if stateBytes(slot.content) > maximumSlotContentBytes {
            return "slot \(name) content exceeds 2 MiB"
        }
        if stateBytes(slot.state) > maximumSlotStateBytes {
            return "slot \(name) state exceeds 2 MiB"
        }
        return nil
    }

    /// 插槽名：1-32 个小写字母、数字或下划线，由宿主声明。
    public static func isValidSlotName(_ name: String) -> Bool {
        (1...32).contains(name.utf8.count) && name.unicodeScalars.allSatisfy { scalar in
            slotNameCharacters.contains(scalar)
        }
    }

    private static let slotNameCharacters = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyz0123456789_")

    public static func stateBytes(_ state: [String: String]) -> Int {
        state.reduce(0) { total, entry in
            total + entry.key.utf8.count + entry.value.utf8.count
        }
    }
}


public struct WorkspaceReference: Hashable, Codable, Sendable {
    public let workspaceID: UUID
    public let revision: Int

    var key: String { "\(workspaceID.uuidString)/\(revision)" }
}


/// A declared field is projected onto each version without overwriting a stored preference.
public struct WorkspaceStateField: Codable, Sendable, Equatable {
    public let fallback: String?
    public let options: [String]?
    public init(fallback: String? = nil, options: [String]? = nil) {
        self.fallback = fallback
        self.options = options
    }
}

public struct WorkspaceLayoutElement: Codable, Sendable, Equatable {
    public enum Kind: String, Codable, Sendable { case fill, overlay, stack, anchor, sheet, floating }
    public struct Button: Codable, Sendable, Equatable {
        public let icon: String?
        public let text: String?
        public let action: String
        public let arguments: [String: JSONValue]?
    }

    public let type: Kind
    public let id: String?
    public let slot: String?
    public let anchor: String?
    public let position: String?
    public let layer: Int?
    public let follow: Bool?
    public let limits: [Double]?
    public let width: Double?
    public let height: Double?
    public let axis: String?
    public let detents: [Double]?
    public let initialDetent: Int?
    public let scrollMode: String?
    public let grabber: Bool?
    public let cornerRadius: Double?
    public let material: String?
    public let separator: Bool?
    public let spacing: Double?
    public let shape: String?
    public let buttons: [Button]?
    public let visibleWhen: String?

    public var identity: String { id ?? slot ?? "" }
}

extension SessionWorkspace {
    func boundData(for slot: String) -> [String: String] {
        guard let keys = bindingKeys[slot] else { return data }
        return data.filter { keys.contains($0.key) }
    }

    /// Check the input snapshot captured when the operation started, inside updateWorkspace.
    public mutating func setCachedData(_ value: String?, for name: String, matching inputs: [String: String]) throws {
        guard let fields = cacheKeys[name], fields.allSatisfy({ shared[$0] != nil && inputs[$0] == shared[$0] }) else {
            throw SessionWorkspaceError("Missing or changed cache inputs")
        }
        data[name] = value
    }

    // A JSON tuple keeps separators in business values unambiguous.
    func cacheAddress(_ name: String) -> String? {
        guard let fields = cacheKeys[name] else { return nil }
        var parts = [name]
        for field in fields.sorted() {
            guard let value = shared[field] else { return nil }
            parts.append(field)
            parts.append(value)
        }
        guard let bytes = try? JSONEncoder().encode(parts), bytes.count <= 4096 else { return nil }
        return String(decoding: bytes, as: UTF8.self)
    }

    // Project after resolving version defaults. Only explicitly keyed data follows inputs.
    mutating func resolveData(from store: WorkspaceDataStore?, previous: Self? = nil, written: Set<String> = [],
                              staged: [String: String?] = [:]) {
        for name in cacheKeys.keys where !written.contains(name) {
            let address = cacheAddress(name)
            if let previous {
                guard data[name] == previous.data[name] else { continue }
                if address != nil && address == previous.cacheAddress(name) { continue }
            }
            data[name] = address.flatMap { staged[$0] ?? store?.cached($0) }
        }
        if let previous {
            for name in previous.cacheKeys.keys where cacheKeys[name] == nil && !written.contains(name) && data[name] == previous.data[name] {
                data[name] = nil
            }
        }
    }

    var layoutViolation: String? {
        guard cacheKeys.count <= 64 else { return "Too many cache keys" }
        for (name, fields) in cacheKeys {
            guard !name.isEmpty, name.utf8.count <= 256, (1...16).contains(fields.count),
                  Set(fields).count == fields.count,
                  fields.allSatisfy({ !$0.isEmpty && $0.utf8.count <= 256 && (stateSchema.isEmpty || stateSchema[$0] != nil) }),
                  data[name] == nil || cacheAddress(name) != nil else { return "Invalid or incomplete cache key for \(name)" }
        }
        if slots["aa_h5"] != nil || slots["h5"] != nil || slots.count > 16 || layout.count > 48 { return "Invalid or reserved slot" }
        guard let bytes = try? JSONEncoder().encode(WorkspaceTemplate(self)), bytes.count <= 6 * 1024 * 1024,
              SessionWorkspaceLimits.stateBytes(shared) + local.values.reduce(0, { $0 + SessionWorkspaceLimits.stateBytes($1) }) <= SessionWorkspaceLimits.maximumStateBytes
        else { return "Invalid workspace definition or state size" }
        for field in stateSchema.values {
            if let options = field.options, options.isEmpty || field.fallback.map({ !options.contains($0) }) == true {
                return "Invalid state fallback"
            }
        }
        var used = Set<String>(), ids = Set<String>()
        for element in layout {
            guard ids.insert(element.identity).inserted, SessionWorkspaceLimits.isValidSlotName(element.identity),
                  (element.detents ?? []).allSatisfy({ $0 > 0 && $0 <= 1 }),
                  element.limits.map({ $0.count == 2 && $0[0] >= 0 && $0[0] <= $0[1] && $0[1] <= 1 }) ?? true,
                  [element.width, element.height, element.cornerRadius, element.spacing].compactMap({$0}).allSatisfy({ (0...10000).contains($0) })
            else { return "Invalid layout id, size or detents" }
            if element.type == .floating {
                guard let buttons = element.buttons, (1...12).contains(buttons.count),
                      buttons.allSatisfy({ ($0.icon != nil || $0.text != nil) && !$0.action.isEmpty }) else {
                    return "Floating controls require an icon or text and an action"
                }
            } else {
                guard let slot = element.slot, used.insert(slot).inserted,
                      slot == "aa_h5" ? !h5.files.isEmpty : slots[slot] != nil else { return "Missing or duplicate slot" }
            }
        }
        return nil
    }

    mutating func resolveFields() {
        guard !stateSchema.isEmpty else { return }
        shared = shared.filter { stateSchema[$0.key] != nil }
        for (key, field) in stateSchema {
            if let v = shared[key], field.options?.contains(v) != false { continue }
            shared[key] = field.fallback ?? field.options?.first
        }
    }
}

public struct WorkspaceTemplate: Codable, Sendable, Equatable {
    public struct SlotDefinition: Codable, Sendable, Equatable {
        public let type: String
        public fileprivate(set) var files: [String: String]
        public let bindings: [String]?
    }
    public fileprivate(set) var slots: [String: SlotDefinition]
    fileprivate var droppedSlot: Bool?
    public let layout: [WorkspaceLayoutElement]
    public let stateSchema: [String: WorkspaceStateField]
    public let cacheKeys: [String: [String]]
    public let documentKind: String?

    private enum CodingKeys: CodingKey { case slots, layout, stateSchema, cacheKeys, documentKind }
    private struct LooseSlot: Decodable {
        let value: SlotDefinition?
        init(from decoder: Decoder) throws {
            value = try? SlotDefinition(from: decoder)
        }
    }

    public init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        let raw = try fields.decode([String: LooseSlot].self, forKey: .slots)
        slots = raw.compactMapValues(\.value)
        droppedSlot = slots.count == raw.count ? nil : true
        let validIDs = Set(slots.keys)
        layout = try fields.decode([WorkspaceLayoutElement].self, forKey: .layout)
            .filter { $0.slot.map(validIDs.contains) ?? true }
        stateSchema = try fields.decode([String: WorkspaceStateField].self, forKey: .stateSchema)
        cacheKeys = try fields.decodeIfPresent([String: [String]].self, forKey: .cacheKeys) ?? [:]
        documentKind = try fields.decodeIfPresent(String.self, forKey: .documentKind)
    }

    init(_ value: SessionWorkspace) {
        slots = [:]
        for name in value.slots.keys {
            slots[name] = SlotDefinition(type: value.slotTypes[name] ?? name, files: [:], bindings: value.bindingKeys[name])
        }
        if !value.h5.files.isEmpty {
            slots["aa_h5"] = SlotDefinition(type: "aa_h5", files: value.h5.files, bindings: value.bindingKeys["aa_h5"])
        }
        layout = value.layout
        stateSchema = value.stateSchema
        cacheKeys = value.cacheKeys
        documentKind = value.documentKind
    }
}

public struct WorkspaceState: Codable, Sendable {
    public fileprivate(set) var shared: [String: String] = [:]
    public fileprivate(set) var local: [String: [String: String]] = [:]
    public fileprivate(set) var references: [String: [String: UUID]] = [:]
    fileprivate var visibility: [String: Bool] = [:]
    public fileprivate(set) var title = ""
    fileprivate var isShown = false
    fileprivate var toggle: SessionWorkspace.TogglePosition?
}

public struct WorkspaceDataStore: Codable, Sendable {
    public struct Entry: Codable, Sendable {
        public fileprivate(set) var value: String
        public let createdAt: Date
        public fileprivate(set) var lastAccessedAt: Date
    }
    public fileprivate(set) var entries: [UUID: Entry] = [:]

    static let capacity = 16 * 1024 * 1024
    private var index: [String: UUID]?

    func cached(_ address: String) -> String? {
        index?[address].flatMap { entries[$0]?.value }
    }

    mutating func bind(_ value: String?, at address: String, now: Date) -> UUID? {
        guard let value else {
            index?[address] = nil
            return nil
        }
        if let id = index?[address], entries[id]?.value == value {
            entries[id]?.lastAccessedAt = now
            return id
        }
        let id = store(value, now: now)
        if index == nil { index = [:] }
        index?[address] = id
        return id
    }

    mutating func store(_ value: String, now: Date) -> UUID {
        if let id = entries.first(where: { $0.value.value.utf8.elementsEqual(value.utf8) })?.key {
            entries[id]?.lastAccessedAt = now
            return id
        }
        let id = UUID()
        entries[id] = Entry(value: value, createdAt: now, lastAccessedAt: now)
        return id
    }

    mutating func trim(protected: Set<UUID>, limit: Int = Self.capacity) {
        var size = entries.values.reduce(0) { $0 + $1.value.utf8.count + 64 }
        let overhead = index?.reduce(into: [UUID: Int]()) { costs, pair in
            costs[pair.value, default: 0] += pair.key.utf8.count + 32
        } ?? [:]
        size += overhead.values.reduce(0, +)
        guard size > limit else { return }
        for (id, entry) in entries.sorted(by: { $0.value.lastAccessedAt < $1.value.lastAccessedAt }) where !protected.contains(id) {
            entries.removeValue(forKey: id)
            size -= entry.value.utf8.count + 64 + (overhead[id] ?? 0)
            if size <= limit { break }
        }
        index = index?.filter { entries[$0.value] != nil }
    }
}

public struct WorkspaceItem: Codable, Sendable {
    public fileprivate(set) var versions: [WorkspaceTemplate] = []
    public fileprivate(set) var state = WorkspaceState()
    public fileprivate(set) var data = WorkspaceDataStore()

    fileprivate mutating func apply(_ value: SessionWorkspace, baseline: SessionWorkspace?) {
        state.title = value.title
        state.isShown = value.isShown
        state.toggle = value.togglePosition
        var projection = value
        projection.shared = state.shared
        projection.resolveFields()
        let before = baseline == nil ? [:] : projection.shared
        for key in Set(before.keys).union(value.shared.keys) where before[key] != value.shared[key] {
            if value.stateSchema.isEmpty || value.stateSchema[key] != nil { state.shared[key] = value.shared[key] }
        }
        for (id, fields) in value.local { state.local[id] = fields }
        state.visibility["aa_h5"] = value.h5.isShown
        state.local["aa_h5"] = value.h5.state
        let now = Date()
        var groups = value.slots.mapValues(\.content)
        groups[""] = value.data.filter { value.cacheKeys[$0.key] == nil }
        var active = Set<UUID>()
        for name in value.cacheKeys.keys {
            guard let address = value.cacheAddress(name) else { continue }
            if let id = data.bind(value.data[name], at: address, now: now) { active.insert(id) }
        }
        for (name, slot) in value.slots {
            state.local[name] = slot.state
            state.visibility[name] = slot.isShown
        }
        for (name, fields) in groups {
            var refs = state.references[name] ?? [:]
            for key in refs.keys where fields[key] == nil { refs[key] = nil }
            for (key, text) in fields where refs[key].flatMap({ data.entries[$0]?.value }) != text {
                refs[key] = data.store(text, now: now)
            }
            state.references[name] = refs
        }
        data.trim(protected: active.union(state.references.values.flatMap(\.values)))
    }

    func window(_ index: Int) -> SessionWorkspace? {
        guard versions.indices.contains(index) else { return nil }
        let template = versions[index]
        var value = SessionWorkspace(isShown: state.isShown, title: state.title)
        value.togglePosition = state.toggle
        value.recoveredSlots = template.droppedSlot == true
        value.layout = template.layout
        value.documentKind = template.documentKind
        value.stateSchema = template.stateSchema
        value.shared = state.shared
        value.resolveFields()
        value.data = state.references[""]?.compactMapValues { data.entries[$0]?.value } ?? [:]
        value.cacheKeys = template.cacheKeys
        value.resolveData(from: data)
        value.local = state.local.filter { $0.key != "aa_h5" && state.visibility[$0.key] == nil }
        value.h5.isShown = state.visibility["aa_h5"] ?? true
        value.h5.state = state.local["aa_h5"] ?? [:]
        for (name, slot) in template.slots {
            value.bindingKeys[name] = slot.bindings
            if name == "aa_h5" {
                value.h5.files = slot.files
            } else {
                if slot.type != name { value.slotTypes[name] = slot.type }
                let content = state.references[name]?.compactMapValues { data.entries[$0]?.value } ?? [:]
                value.slots[name] = .init(isShown: state.visibility[name] ?? false, content: content, state: state.local[name] ?? [:])
            }
        }
        return value
    }
}

public struct WorkspaceStore: Sendable, Codable {
    public internal(set) var items: [UUID: WorkspaceItem] = [:]
    public internal(set) var selection: WorkspaceReference?
    public init() {}

    var references: [WorkspaceReference] {
        items.flatMap { id, item in item.versions.indices.map { WorkspaceReference(workspaceID: id, revision: $0) } }
    }
    func latest(_ id: UUID) -> Int { (items[id]?.versions.count ?? 0) - 1 }
    func content(_ ref: WorkspaceReference) -> SessionWorkspace? { items[ref.workspaceID]?.window(ref.revision) }

    mutating func remember(_ value: SessionWorkspace) {
        guard let selection, let previous = content(selection), previous != value else { return }
        items[selection.workspaceID]?.apply(value, baseline: previous)
    }

    mutating func publish(_ value: SessionWorkspace, target: UUID, base: WorkspaceReference?,
                          cache: [String: String?] = [:]) -> WorkspaceReference {
        var item = items[target] ?? WorkspaceItem()
        let template = WorkspaceTemplate(value)
        let previous = base.flatMap(content)
        let revision: Int
        if let base, let previous, WorkspaceTemplate(previous) == template {
            revision = base.revision
        } else {
            revision = item.versions.count
            item.versions.append(template)
        }
        let now = Date()
        for (address, text) in cache { _ = item.data.bind(text, at: address, now: now) }
        item.apply(value, baseline: previous)
        items[target] = item
        return WorkspaceReference(workspaceID: target, revision: revision)
    }

    private struct Archive: Codable {
        var selection: WorkspaceReference?
        var items: [UUID: WorkspaceItem]
        var strings: [String]
    }

    private func mapped(_ transform: (String) throws -> String) rethrows -> [UUID: WorkspaceItem] {
        try items.mapValues { item in
            var copy = item
            for index in copy.versions.indices {
                if let files = copy.versions[index].slots["aa_h5"]?.files {
                    copy.versions[index].slots["aa_h5"]?.files = try files.mapValues(transform)
                }
            }
            copy.data.entries = try copy.data.entries.mapValues {
                var entry = $0
                entry.value = try transform(entry.value)
                return entry
            }
            copy.state.local = try copy.state.local.mapValues { try $0.mapValues(transform) }
            return copy
        }
    }

    public func encode(to encoder: Encoder) throws {
        var strings: [String] = []
        var indices: [Data: Int] = [:]
        let saved = mapped { value in
            guard value.utf8.count >= 512 || value.hasPrefix("\0") else { return value }
            let key = Data(value.utf8)
            if let index = indices[key] { return "\0\(index)" }
            indices[key] = strings.count
            strings.append(value)
            return "\0\(strings.count - 1)"
        }
        try Archive(selection: selection, items: saved, strings: strings).encode(to: encoder)
    }

    public init(from decoder: Decoder) throws {
        let archive = try Archive(from: decoder)
        items = archive.items
        selection = archive.selection
        items = try mapped { value in
            guard value.hasPrefix("\0") else { return value }
            guard let index = Int(value.dropFirst()), archive.strings.indices.contains(index) else {
                throw SessionWorkspaceError("Invalid workspace resource")
            }
            return archive.strings[index]
        }
        guard selection.map({ content($0) != nil }) ?? true,
              items.values.allSatisfy({ item in
                  !item.versions.isEmpty && item.state.references.values.allSatisfy { refs in
                      refs.values.allSatisfy { item.data.entries[$0] != nil }
                  }
              }) else { throw SessionWorkspaceError("Invalid workspace reference") }
    }
}
