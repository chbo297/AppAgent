import Darwin
import Foundation

struct FileExport {
    struct Source {
        let resolver: SandboxPathResolver
        let path: String
        let archivePath: String
        let allowsListing: Bool

        func resolve(_ relative: String) throws -> URL {
            guard let url = resolver.resolve(relative) else {
                throw Failure("File path is outside its resource or cannot be resolved.")
            }
            #if os(iOS)
            if let root = FileResourceRegistry.appDataContainer,
               SandboxPathResolver(sandboxRoot: root).validatedURL(url) == nil {
                throw Failure("File path is outside the app data container.")
            }
            #endif

            // A host-specific export policy can inspect the resolved item here in the future.
            return url
        }
    }

    struct Failure: LocalizedError {
        let message: String

        init(_ message: String) {
            self.message = message
        }

        var errorDescription: String? {
            message
        }
    }

    static func run(
        sources: [Source], name: String?, archive: Bool, sessionID: String
    ) throws -> ChatFile {
        guard let first = sources.first else {
            throw Failure("Select at least one file.")
        }
        let firstURL = try first.resolve(first.path)
        let originalName = first.path == "." ? firstURL.lastPathComponent : (first.path as NSString).lastPathComponent
        let isDirectory = try firstURL.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true
        let needsZip = archive || sources.count > 1 || isDirectory
        var outputName = name ?? (sources.count > 1 ? "Files.zip" : originalName)
        guard ChatFile.validName(outputName) else {
            throw Failure("Choose a single file name.")
        }
        if needsZip && (outputName as NSString).pathExtension.lowercased() != "zip" {
            outputName += ".zip"
        }
        if !needsZip {
            return try ChatFile.create(sessionID: sessionID, name: outputName) { destination in
                try copyRegularFile(firstURL, to: destination)
            }
        }

        let fm = FileManager.default
        let scratch = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let tree = scratch.appendingPathComponent("Files", isDirectory: true)
        try fm.createDirectory(at: tree, withIntermediateDirectories: true)
        defer {
            try? fm.removeItem(at: scratch)
        }
        for source in sources {
            let entry = sources.count == 1 ? originalName : source.archivePath
            try stage(source, path: source.path, to: tree.appendingPathComponent(entry),
                      scratch: scratch, ancestors: [])
        }
        return try ChatFile.create(sessionID: sessionID, name: outputName) { destination in
            try DirectoryArchive.write(tree, to: destination)
        }
    }

    private static func stage(
        _ source: Source, path: String, to destination: URL, scratch: URL,
        ancestors: Set<SandboxPathResolver.FileIdentity>
    ) throws {
        try Task.checkCancellation()
        let url = try source.resolve(path)
        let fm = FileManager.default
        if SandboxPathResolver.contains(url, in: scratch) {
            return
        }
        let values = try url.resourceValues(forKeys: [.isDirectoryKey])
        guard values.isDirectory == true else {
            try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            if !fm.fileExists(atPath: destination.path) {
                try copyRegularFile(url, to: destination)
            }
            return
        }
        guard source.allowsListing, let identity = SandboxPathResolver.identity(of: url),
              !ancestors.contains(identity) else {
            throw Failure("Cannot enumerate directory or cyclic link at '\(path)'.")
        }
        try fm.createDirectory(at: destination, withIntermediateDirectories: true)
        let parents = ancestors.union([identity])
        for name in try childNames(of: url) {
            guard !name.contains("\\") else {
                throw Failure("A directory entry cannot be represented as a resource URI.")
            }
            let child = path == "." ? name : path + "/" + name
            try stage(source, path: child, to: destination.appendingPathComponent(name),
                      scratch: scratch, ancestors: parents)
        }
    }

    private static func childNames(of directory: URL) throws -> [String] {
        let fd = open(directory.path, O_RDONLY | O_NOFOLLOW_ANY | O_DIRECTORY | O_CLOEXEC)
        guard fd >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        guard let stream = fdopendir(fd) else {
            let code = errno
            close(fd)
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
        defer {
            closedir(stream)
        }
        var names: [String] = []
        while true {
            try Task.checkCancellation()
            errno = 0
            guard let entry = readdir(stream) else {
                if errno != 0 {
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
                return names
            }
            let name = withUnsafeBytes(of: &entry.pointee.d_name) { bytes in
                String(decoding: bytes.prefix(Int(entry.pointee.d_namlen)), as: UTF8.self)
            }
            if name != ".", name != ".." {
                names.append(name)
            }
        }
    }

    /// Pin the canonical regular file before copying. A concurrent symlink replacement
    /// must not redirect the read after path validation.
    private static func copyRegularFile(_ url: URL, to destination: URL) throws {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        let input = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
            throw Failure("Only regular files can be exported.")
        }
        try Data().write(to: destination, options: .withoutOverwriting)
        let output = try FileHandle(forWritingTo: destination)
        defer {
            try? output.close()
        }
        while let chunk = try input.read(upToCount: 1024 * 1024), !chunk.isEmpty {
            try Task.checkCancellation()
            try output.write(contentsOf: chunk)
        }
        try output.synchronize()
    }
}

enum DirectoryArchive {
    static func write(_ directory: URL, to destination: URL) throws {
        var coordinationError: NSError?
        var copyError: Error?
        NSFileCoordinator().coordinate(
            readingItemAt: directory, options: .forUploading, error: &coordinationError
        ) { temporary in
            do {
                try FileManager.default.copyItem(at: temporary, to: destination)
            } catch {
                copyError = error
            }
        }
        if let error = coordinationError ?? copyError {
            throw error
        }
        guard FileManager.default.fileExists(atPath: destination.path) else {
            throw FileExport.Failure("ZIP file was not created.")
        }
    }
}
