import CryptoKit
import Foundation
import UniformTypeIdentifiers
import ImageIO

/// An immutable, local file delivered in an assistant reply. Only its receipt reaches the model.
public struct ChatFile: Codable, Sendable, Equatable, Identifiable {
    public let id: UUID
    public let name: String
    public let mediaType: String
    public let byteCount: Int64
    private let owner: String

    static func sessionDirectory(_ sessionID: String) -> URL {
        let digest = SHA256.hash(data: Data(sessionID.utf8)).map {
            String(format: "%02x", $0)
        }.joined()
        return root.appendingPathComponent(digest, isDirectory: true)
    }

    private static var root: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("AppAgent/ChatFiles", isDirectory: true)
    }

    static func validName(_ value: String) -> Bool {
        !value.isEmpty && value != "." && value != ".."
            && !value.contains("/") && !value.contains("\\") && !value.contains("\0")
    }

    /// Re-resolve after restoring history because iOS can move the container.
    public func localURL() throws -> URL {
        guard Self.validName(name), owner.count == 64, owner.allSatisfy(\.isHexDigit),
              let url = SandboxPathResolver(sandboxRoot: Self.root)
                .resolve("\(owner)/\(id.uuidString)/\(name)"),
              FileManager.default.isReadableFile(atPath: url.path) else {
            throw CocoaError(.fileReadNoSuchFile)
        }
        return url
    }

    static func create(sessionID: String, name: String, write: (URL) throws -> Void) throws -> Self {
        guard validName(name) else {
            throw CocoaError(.fileWriteInvalidFileName)
        }
        let id = UUID()
        let sessionDirectory = sessionDirectory(sessionID)
        let directory = sessionDirectory.appendingPathComponent(id.uuidString, isDirectory: true)
        let url = directory.appendingPathComponent(name)
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        do {
            try write(url)
            try Task.checkCancellation()
            let values = try url.resourceValues(forKeys: [.fileSizeKey])
            let imageType = CGImageSourceCreateWithURL(url as CFURL, nil).flatMap {
                CGImageSourceGetType($0)
            }.flatMap {
                UTType($0 as String)
            }
            let type = imageType ?? UTType(filenameExtension: url.pathExtension)
            return Self(id: id, name: name, mediaType: type?.preferredMIMEType ?? "application/octet-stream",
                        byteCount: Int64(values.fileSize ?? 0), owner: sessionDirectory.lastPathComponent)
        } catch {
            try? fm.removeItem(at: directory)
            throw error
        }
    }

    func copy(to sessionID: String) throws -> Self {
        try Self.create(sessionID: sessionID, name: name) { destination in
            try FileManager.default.copyItem(at: localURL(), to: destination)
        }
    }

    static func removeFiles(for sessionID: String) throws {
        let directory = sessionDirectory(sessionID)
        if FileManager.default.fileExists(atPath: directory.path) {
            try FileManager.default.removeItem(at: directory)
        }
    }
}

public extension AISession {

    /// Snapshot a host-produced file (including temporary files) before returning to the caller.
    func exportFile(at url: URL, named name: String? = nil) throws -> Tool.Output {
        guard url.isFileURL else {
            throw CocoaError(.fileReadUnsupportedScheme)
        }
        let source = FileExport.Source(
            resolver: SandboxPathResolver(sandboxRoot: url.deletingLastPathComponent()),
            path: url.lastPathComponent, archivePath: url.lastPathComponent, allowsListing: true
        )
        return .file(try FileExport.run(sources: [source], name: name, archive: false, sessionID: id))
    }

    /// Call from a host tool after serializing its own runtime data.
    func exportFile(data: Data, named name: String) throws -> Tool.Output {
        let file = try ChatFile.create(sessionID: id, name: name) { destination in
            try data.write(to: destination, options: .atomic)
        }
        return .file(file)
    }
}
