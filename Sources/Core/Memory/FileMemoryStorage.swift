//
//  FileMemoryStorage.swift
//  AppAgent
//

import Foundation

/// File-based memory storage using a single JSON file.
/// Thread-safe via actor isolation.
/// 读失败分两种：文件不存在返回空；文件损坏先把原文件隔离成 memory.corrupted.json
/// 再返回空——append 的读-改-写不会拿空数组覆盖掉还能抢救的历史记忆。
public actor FileMemoryStorage: MemoryStorage {
    private let fileURL: URL

    /// - Parameter directory: Directory for the memory.json file.
    ///   Defaults to Documents/AppAgent/memory/.
    public init(directory: URL? = nil) {
        let dir: URL
        if let directory {
            dir = directory
        } else {
            let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
            dir = docs.appendingPathComponent("AppAgent/memory", isDirectory: true)
        }
        self.fileURL = dir.appendingPathComponent("memory.json")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    public func loadAll() async throws -> [MemoryEntry] {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return [] }
        do {
            let data = try Data(contentsOf: fileURL)
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            return try decoder.decode([MemoryEntry].self, from: data)
        } catch {
            quarantineCorruptedFile()
            return []
        }
    }

    /// 损坏文件改名隔离（保留原文供人工抢救），下一次 save 会重写一份新的 memory.json。
    private func quarantineCorruptedFile() {
        let quarantine = fileURL.deletingLastPathComponent()
            .appendingPathComponent("memory.corrupted.json")
        try? FileManager.default.removeItem(at: quarantine)
        do {
            try FileManager.default.moveItem(at: fileURL, to: quarantine)
            Logger.error("FileMemoryStorage", "memory.json 解码失败，已隔离为 memory.corrupted.json；历史记忆保留在该文件中")
        } catch {
            Logger.error("FileMemoryStorage", "memory.json 解码失败且隔离失败（\(error.localizedDescription)），原文件保持不变")
        }
    }

    public func save(_ entries: [MemoryEntry]) async throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = .prettyPrinted
        let data = try encoder.encode(entries)
        try data.write(to: fileURL, options: .atomic)
    }

    public func append(_ entry: MemoryEntry) async throws {
        var entries = try await loadAll()
        entries.append(entry)
        try await save(entries)
    }

    public func remove(id: String) async throws -> Bool {
        var entries = try await loadAll()
        let before = entries.count
        entries.removeAll { $0.id == id }
        guard entries.count != before else { return false }
        try await save(entries)
        return true
    }
}
