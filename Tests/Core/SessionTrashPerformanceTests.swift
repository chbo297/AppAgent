import XCTest
#if os(macOS)
import Darwin
#endif
@testable import AppAgent

final class SessionTrashPerformanceTests: XCTestCase {
    func testSingleArchiveOperations() async throws {
        guard let mode = ProcessInfo.processInfo.environment["APPAGENT_TRASH_BENCHMARK"],
              mode == "listing" || mode == "by-id" else {
            throw XCTSkip("Set APPAGENT_TRASH_BENCHMARK to listing or by-id for the local filesystem benchmark.")
        }

        let sizes = [50, 500, 2_000]
        let samples = 25
        let owner = "trash-benchmark"
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let messages = (0..<8).map { index in
            AIAgentMessage(
                id: "m-\(index)", role: .user, content: [.text(String(repeating: "synthetic archive text ", count: 64))],
                createdAt: date
            )
        }

        for count in sizes {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer {
                try? FileManager.default.removeItem(at: root)
            }
            let trash = root.appendingPathComponent("trash", isDirectory: true)
            try FileManager.default.createDirectory(at: trash, withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            func archiveData(_ index: Int) throws -> (id: String, data: Data) {
                let id = "archive-\(index)"
                return (id, try encoder.encode(SessionSnapshot(
                    id: id, title: "Archived synthetic chat", createdAt: date, updatedAt: date,
                    messages: messages, archivedAt: date, ownerAgentID: owner
                )))
            }
            for index in 0..<count {
                let archive = try archiveData(index)
                try archive.data.write(to: trash.appendingPathComponent("\(archive.id).json"))
            }
            let target = try archiveData(count - 1)
            let archivedFile = trash.appendingPathComponent("\(target.id).json")
            let activeFile = root.appendingPathComponent("\(target.id).json")
            let marker = archivedFile.appendingPathExtension("purged")
            let files = FileSessionStorage(directory: root, removeChatFiles: { _ in
            })
            let storage: any SessionStorage = mode == "listing" ? ListingArchiveStorage(files: files) : files
            var restoreTimes: [Double] = []
            var purgeTimes: [Double] = []

            for iteration in 0..<(samples + 3) {
                let agent = makeIsolatedAgent(
                    id: owner, profile: .init(autoPersist: false, registerBuiltInTools: false), sessionStorage: storage
                )
                await agent.ensureReady()
                let restoreStart = DispatchTime.now().uptimeNanoseconds
                let restored = try await agent.sessionManager.restoreArchivedSession(target.id)
                let restoreTime = milliseconds(since: restoreStart)
                XCTAssertEqual(restored.messages.count, messages.count)
                try FileManager.default.moveItem(at: activeFile, to: archivedFile)

                // A fresh manager has no active entry for the restored ID.
                let purgeAgent = makeIsolatedAgent(
                    id: owner, profile: .init(autoPersist: false, registerBuiltInTools: false), sessionStorage: storage
                )
                await purgeAgent.ensureReady()
                let purgeStart = DispatchTime.now().uptimeNanoseconds
                try await purgeAgent.sessionManager.purgeArchivedSession(target.id)
                let purgeTime = milliseconds(since: purgeStart)
                XCTAssertTrue(try Data(contentsOf: marker).isEmpty)
                try FileManager.default.removeItem(at: marker)
                try target.data.write(to: archivedFile)

                if iteration >= 3 {
                    restoreTimes.append(restoreTime)
                    purgeTimes.append(purgeTime)
                }
            }
            for (operation, observations) in [("restore", restoreTimes), ("purge", purgeTimes)] {
                let sorted = observations.sorted()
                let median = sorted[sorted.count / 2]
                let p95 = sorted[Int(ceil(0.95 * Double(sorted.count))) - 1]
                print("TRASH_BENCH mode=\(mode) archives=\(count) bytes_each=\(target.data.count) op=\(operation)"
                      + " samples=\(samples) p50_ms=\(String(format: "%.3f", median))"
                      + " p95_ms=\(String(format: "%.3f", p95))")
            }
        }
        #if os(macOS)
        var usage = rusage()
        if getrusage(RUSAGE_SELF, &usage) == 0 {
            print("TRASH_BENCH mode=\(mode) process_peak_rss_bytes=\(usage.ru_maxrss)")
        }
        #endif
    }

    private func milliseconds(since start: UInt64) -> Double {
        Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
    }
}

/// Exercise the compatibility path used before owner-scoped Trash operations.
/// All disk work still uses FileSessionStorage.
private struct ListingArchiveStorage: SessionStorage, DurableChatFilePurgeStorage {
    let files: FileSessionStorage

    func save(session: SessionSnapshot) async throws {
        try await files.save(session: session)
    }
    func load(id: String) async throws -> SessionSnapshot? {
        try await files.load(id: id)
    }
    func loadAll() async throws -> [SessionSnapshot] {
        try await files.loadAll()
    }
    func delete(id: String) async throws {
        try await files.delete(id: id)
    }
    func archive(session: SessionSnapshot) async throws {
        try await files.archive(session: session)
    }
    func loadArchived() async throws -> [SessionSnapshot] {
        try await files.loadArchived()
    }
    func restoreArchived(id: String) async throws -> SessionSnapshot {
        try await files.restoreArchived(id: id)
    }
    func purgeArchived(id: String) async throws {
        try await files.purgeArchived(id: id)
    }
}
