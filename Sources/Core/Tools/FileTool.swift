//
//  FileTool.swift
//  AppAgent
//

import Foundation

public struct FileTool: ToolProtocol {
    public let name = "file"
    public let description = """
        Discover roots with catalog and unknown paths with list. Export attaches files to this reply. Use skill for skill files.
        """
    public let parameters = Tool.Schema(
        properties: [
            "op": .string(enumValues: ["catalog", "list", "read", "search", "write", "delete", "reveal_path", "export"],
                defaultValue: .string("catalog")
            ),
            "uri": .string(
                description: "Verified resource URI, including single-file export."
            ),
            "uris": .array(
                description: "Only for explicit multi-item export. Verified URIs, no uri.",
                items: .string()
            ),
            "name": .string(description: "Export name."),
            "archive": .boolean(description: "ZIP one file. Automatic for directories or multiple items."),
            "pattern": .string(
                description: "Literal text or filename glob for target=files."
            ),
            "target": .string(enumValues: ["content", "files"],
                defaultValue: .string("content")
            ),
            "content": .string(description: "UTF-8 content for write."),
            "order": .string(description: "List by filename.",
                             enumValues: ["name_asc", "name_desc"]),
            "offset": .integer(
                description: "List entry or read line.",
                minimum: 1,
                defaultValue: .number(1)
            ),
            "limit": .integer(
                description: "Page size. Defaults: list 20, read 500, search 50.",
                minimum: 1,
                maximum: 2000
            ),
            "scope": HostInspectionScope.parameter
        ],
        required: []
    )
    public let group = ToolGroups.file
    public let safetyLevel: Tool.SafetyLevel = .safe

    private let registry: FileResourceRegistry

    public init(registry: FileResourceRegistry = FileResourceRegistry()) {
        self.registry = registry
    }

    public func safetyLevel(for arguments: [String: JSONValue]) -> Tool.SafetyLevel {
        guard let rawOp = arguments["op"]?.stringValue else {
            return .sensitive
        }
        switch rawOp {
        case "catalog", "list", "read", "search", "reveal_path":
            return .safe
        case "write", "export":
            return .moderate
        case "delete":
            return .sensitive
        default:
            return .sensitive
        }
    }

    public func execute(
        arguments: [String: JSONValue],
        session: AISession
    ) async throws -> Tool.Output {
        try Task.checkCancellation()
        let op = arguments["op"]?.stringValue ?? "catalog"
        if op == "catalog" {
            return catalog()
        }
        if op == "export" {
            do {
                return try export(arguments, session: session)
            } catch {
                return .error(error.localizedDescription)
            }
        }
        guard let uri = arguments["uri"]?.stringValue, !uri.isEmpty else {
            return .error("'uri' is required for op='\(op)'. Use op='catalog' to discover resources.")
        }
        guard let resolved = registry.resolve(uri) else {
            return .error("Unknown file resource URI '\(uri)'. Use op='catalog' first.")
        }
        guard let operation = FileResourceOperation(rawValue: op) else {
            return .error("Unknown op '\(op)'.")
        }
        guard resolved.descriptor.operations.contains(operation) else {
            let allowed = resolved.descriptor.operations.map(\.rawValue).sorted().joined(separator: ", ")
            let readOnly = resolved.descriptor.operations.isDisjoint(with: [.write, .delete])
                ? " (read-only resource)"
                : ""
            return .error(
                "Operation '\(op)' is not allowed for '\(resolved.descriptor.uri)'\(readOnly). Allowed: \(allowed)."
            )
        }
        guard let paths = safePaths(
            resource: resolved.descriptor,
            relativePath: resolved.relativePath
        ) else {
            return .error("Invalid resource path.")
        }

        let isMutation = op == "write" || op == "delete"
        var hostGate: HostStorageGate?
        if resolved.descriptor.owner == .host {
            let context: HostInspectionContext
            do {
                context = try await HostInspectionAccess.context(
                    arguments: arguments,
                    session: session,
                    tool: name,
                    isMutation: isMutation
                )
            } catch {
                return .error(error.localizedDescription)
            }
            // Build the protected-alias snapshot once, after authorization, and reuse it
            // for the target and every listed or searched entry.
            let gate = HostStorageGate(resource: resolved.descriptor, scope: context.scope)
            if let denial = gate.denial(
                logical: paths.logical,
                resolved: paths.resolved,
                operation: Self.policyOperation(for: operation, target: paths.resolved)
            ) {
                return .error(denial)
            }
            hostGate = gate
        } else if isMutation, let denial = SessionRepositoryProtection.mutationDenial(
            logical: paths.logical,
            resolved: paths.resolved,
            sandboxRoot: resolved.descriptor.rootURL
        ) {
            return .error(denial)
        }

        switch op {
        case "list":
            return list(resource: resolved.descriptor, relativePath: resolved.relativePath, arguments: arguments, gate: hostGate)
        case "read":
            return read(
                resource: resolved.descriptor,
                relativePath: resolved.relativePath,
                arguments: arguments
            )
        case "search":
            return try search(
                resource: resolved.descriptor,
                relativePath: resolved.relativePath,
                arguments: arguments,
                gate: hostGate
            )
        case "write":
            return write(
                resource: resolved.descriptor,
                relativePath: resolved.relativePath,
                content: arguments["content"]?.stringValue
            )
        case "delete":
            return delete(resource: resolved.descriptor, relativePath: resolved.relativePath)
        case "reveal_path":
            return revealPath(resource: resolved.descriptor, relativePath: resolved.relativePath)
        case "catalog":
            return catalog()
        default:
            return .error("Unknown op '\(op)'.")
        }
    }

    private func export(_ arguments: [String: JSONValue], session: AISession) throws -> Tool.Output {
        // Responses-compatible providers may send placeholders for unused optional fields.
        let options = arguments.filter {
            !$0.value.isNull
        }
        let single = options["uri"]?.stringValue ?? ""
        let items = options["uris"]?.arrayValue ?? []
        guard (options["uri"] == nil || options["uri"]?.stringValue != nil),
              (options["uris"] == nil || options["uris"]?.arrayValue != nil) else {
            throw FileExport.Failure("Expected uri to be a string and uris to be an array of URI strings.")
        }
        var selection = try items.map { item in
            guard let uri = item.stringValue, !uri.isEmpty else {
                throw FileExport.Failure("Each item in uris must be a nonempty URI.")
            }
            return uri
        }
        if !single.isEmpty {
            guard selection.allSatisfy({ item in
                item == single
            }) else {
                throw FileExport.Failure("Conflicting selections. For one file send only uri. For a batch send only uris.")
            }
            selection = [single]
        }
        guard !selection.isEmpty else {
            throw FileExport.Failure("Select a file with uri or a batch with uris.")
        }
        guard options["archive"] == nil || options["archive"]?.boolValue != nil,
              options["name"] == nil || options["name"]?.stringValue != nil else {
            throw FileExport.Failure("Invalid export name or archive flag.")
        }
        let name = options["name"]?.stringValue ?? ""
        let sources = try selection.map { uri -> FileExport.Source in
            guard let resource = registry.resolve(uri),
                  resource.descriptor.operations.contains(.read) else {
                throw FileExport.Failure("Unknown or unreadable file resource. Use the exact URI returned by list or search.")
            }
            let descriptor = resource.descriptor
            let resolver = SandboxPathResolver(sandboxRoot: descriptor.rootURL)
            guard let paths = resolver.paths(for: resource.relativePath),
                  let relative = resolver.relativePath(of: paths.logical) else {
                throw FileExport.Failure("Invalid resource path.")
            }
            let prefix = descriptor.key.replacingOccurrences(of: "://", with: "/")
            return FileExport.Source(resolver: resolver, path: relative.isEmpty ? "." : relative,
                                     archivePath: relative.isEmpty ? prefix : prefix + "/" + relative,
                                     allowsListing: descriptor.operations.contains(.list))
        }
        let file = try FileExport.run(sources: sources, name: name.isEmpty ? nil : name,
                                      archive: options["archive"]?.boolValue ?? false, sessionID: session.id)
        return .file(file)
    }

    private func catalog() -> Tool.Output {
        let items = registry.resources.values.sorted { $0.uri < $1.uri }.map { resource in
            var operations = resource.operations.map(\.rawValue)
            if resource.operations.contains(.read) {
                operations.append("export")
            }
            return JSONValue.object([
                "uri": .string(resource.uri),
                "summary": .string(resource.summary),
                "owner": .string(resource.owner.rawValue),
                "operations": .array(operations.sorted().map {
                    .string($0)
                })
            ])
        }
        return .json(.object([
            "resources": .array(items),
            "count": .number(Double(items.count))
        ]))
    }

    private func safePaths(
        resource: FileResourceDescriptor,
        relativePath: String
    ) -> (logical: URL, resolved: URL)? {
        SandboxPathResolver(sandboxRoot: resource.rootURL).paths(for: relativePath)
    }

    /// Every file op maps onto one storage-policy check. Search and reveal_path read
    /// a file's content or path, or navigate a directory, so they reuse read/list.
    private static func policyOperation(
        for operation: FileResourceOperation,
        target: URL
    ) -> HostStoragePolicy.Operation {
        switch operation {
        case .list:
            return .list
        case .read:
            return .read
        case .write:
            return .write
        case .delete:
            return .delete
        case .search, .revealPath:
            var isDirectory: ObjCBool = false
            let exists = FileManager.default.fileExists(atPath: target.path, isDirectory: &isDirectory)
            return exists && isDirectory.boolValue ? .list : .read
        }
    }

    private func list(
        resource: FileResourceDescriptor,
        relativePath: String,
        arguments: [String: JSONValue],
        gate: HostStorageGate?
    ) -> Tool.Output {
        guard let paths = safePaths(resource: resource, relativePath: relativePath) else {
            return .error("Invalid resource path.")
        }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: paths.resolved.path, isDirectory: &isDirectory) else {
            return .error("Path does not exist. Check the catalog root '\(resource.uri)' and use only listed paths.")
        }
        guard isDirectory.boolValue else {
            return .error("Path is not a directory.")
        }
        let resolver = SandboxPathResolver(sandboxRoot: resource.rootURL)
        guard let offset = ToolArgumentValues.integer(arguments, "offset", default: 1),
              let limit = ToolArgumentValues.integer(arguments, "limit", default: 20, range: 1...2000) else {
            return .error("Invalid list offset or limit.")
        }
        let order = arguments["order"]?.stringValue ?? "name_asc"
        guard ["name_asc", "name_desc"].contains(order) else {
            return .error("List order must be name_asc or name_desc.")
        }
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: paths.resolved, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
        ) else {
            return .error("Directory could not be read.")
        }
        let ordered = entries.sorted {
            order == "name_desc" ? $0.lastPathComponent > $1.lastPathComponent : $0.lastPathComponent < $1.lastPathComponent
        }
        var result: [JSONValue] = []
        var count = 0
        for entry in ordered {
            let logical = paths.logical.appendingPathComponent(entry.lastPathComponent)
            guard let resolved = resolver.validatedURL(logical),
                  let relative = resolver.relativePath(of: logical) else {
                continue
            }
            // Hide protected entries by name, not just by content.
            if let gate, gate.denial(logical: logical, resolved: resolved, operation: .list) != nil {
                continue
            }
            count += 1
            guard count >= offset, result.count < limit else {
                continue
            }
            let values = try? resolved.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey])
            var item: [String: JSONValue] = [
                "uri": .string(resource.logicalURI(for: relative)),
                "name": .string(entry.lastPathComponent),
                "is_dir": .bool(values?.isDirectory ?? false)
            ]
            if let size = values?.fileSize, values?.isDirectory == false {
                item["size"] = .number(Double(size))
            }
            result.append(.object(item))
        }
        let displayURI = resource.logicalURI(for: relativePath)
        var page: [String: JSONValue] = [
            "uri": .string(displayURI),
            "entries": .array(result),
            "count": .number(Double(count))
        ]
        if offset <= count && result.count <= count - offset {
            page["next_offset"] = .number(Double(offset + result.count))
        }
        return .json(.object(page))
    }

    private func read(
        resource: FileResourceDescriptor,
        relativePath: String,
        arguments: [String: JSONValue]
    ) -> Tool.Output {
        guard let paths = safePaths(resource: resource, relativePath: relativePath) else {
            return .error("Invalid resource path.")
        }
        guard let offset = ToolArgumentValues.integer(arguments, "offset", default: 1),
              let limit = ToolArgumentValues.integer(arguments, "limit", default: 500, range: 1...2000) else {
            return .error("'offset' and 'limit' must be valid positive integers.")
        }
        if (try? paths.resolved.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
            return .error("URI is a directory. Use op=list with offset and limit.")
        }
        guard let data = FileManager.default.contents(atPath: paths.resolved.path) else {
            return .error("File does not exist or could not be read. Check listed paths under '\(resource.uri)'. Skill references use the skill tool.")
        }
        guard let content = String(data: data, encoding: .utf8) else {
            return .json(.object([
                "uri": .string(resource.logicalURI(for: relativePath)),
                "binary": .bool(true),
                "size": .number(Double(data.count))
            ]))
        }
        let lines = content.components(separatedBy: .newlines)
        let start = offset - 1
        guard start < lines.count else {
            return .json(.object([
                "uri": .string(resource.logicalURI(for: relativePath)),
                "content": .string(""),
                "total_lines": .number(Double(lines.count))
            ]))
        }
        let end = min(lines.count, start + limit)
        let numbered = lines[start..<end].enumerated().map { index, line in
            "\(start + index + 1)|\(line)"
        }
        return .json(.object([
            "uri": .string(resource.logicalURI(for: relativePath)),
            "content": .string(numbered.joined(separator: "\n")),
            "total_lines": .number(Double(lines.count)),
            "lines_returned": .number(Double(end - start))
        ]))
    }

    private func search(
        resource: FileResourceDescriptor,
        relativePath: String,
        arguments: [String: JSONValue],
        gate: HostStorageGate?
    ) throws -> Tool.Output {
        guard let pattern = arguments["pattern"]?.stringValue, !pattern.isEmpty else {
            return .error("'pattern' is required for search.")
        }
        guard let limit = ToolArgumentValues.integer(arguments, "limit", default: 50, range: 1...2000) else {
            return .error("'limit' must be an integer between 1 and 2000.")
        }
        guard let paths = safePaths(resource: resource, relativePath: relativePath) else {
            return .error("Invalid resource path.")
        }
        let target = arguments["target"]?.stringValue ?? "content"
        guard target == "content" || target == "files" else {
            return .error("'target' must be 'content' or 'files'.")
        }
        let enumerator: FileManager.DirectoryEnumerator?
        let candidates: AnySequence<URL>
        guard let type = try? paths.resolved.resourceValues(forKeys: [.isRegularFileKey, .isDirectoryKey]),
              type.isRegularFile == true || type.isDirectory == true else {
            return .error("The search URI does not exist. List its parent first and use a listed URI, with globs only in pattern.")
        }
        if type.isRegularFile == true {
            enumerator = nil
            candidates = AnySequence([paths.resolved])
        } else {
            guard let iterator = FileManager.default.enumerator(
                at: paths.resolved, includingPropertiesForKeys: [.isRegularFileKey, .isDirectoryKey],
                options: [.skipsHiddenFiles]
            ) else {
                return .error("Resource directory could not be enumerated.")
            }
            enumerator = iterator
            candidates = AnySequence(iterator.lazy.compactMap {
                $0 as? URL
            })
        }
        let resolver = SandboxPathResolver(sandboxRoot: resource.rootURL)
        var matches: [JSONValue] = []
        let loweredPattern = pattern.lowercased()
        // 大目录先返回已找到的结果，给调用方留出缩小范围重查的时间。
        let deadline = ProcessInfo.processInfo.systemUptime + 8
        var partial = false
        scan: for fileURL in candidates {
            try Task.checkCancellation()
            if ProcessInfo.processInfo.systemUptime >= deadline {
                partial = true
                break
            }
            guard matches.count < limit else {
                break
            }
            // 只跳过确定不匹配的普通文件。目录仍逐级校验，受保护的子树不能进入。
            if target == "files", enumerator != nil,
               (try? fileURL.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
               !matchGlob(fileURL.lastPathComponent.lowercased(), pattern: loweredPattern) {
                continue
            }
            let suffix = fileURL.pathComponents.dropFirst(paths.resolved.pathComponents.count)
            let logical = suffix.reduce(paths.logical) {
                $0.appendingPathComponent($1)
            }
            guard let safeURL = resolver.validatedURL(logical),
                  let relative = resolver.relativePath(of: logical) else {
                enumerator?.skipDescendants()
                continue
            }
            let values = try? safeURL.resourceValues(forKeys: [.isRegularFileKey, .isDirectoryKey])
            if let gate {
                if gate.denial(logical: logical, resolved: safeURL, operation: .list) != nil {
                    if values?.isDirectory == true {
                        enumerator?.skipDescendants()
                    }
                    continue
                }
                if target == "content", values?.isRegularFile == true,
                   gate.denial(logical: logical, resolved: safeURL, operation: .read) != nil {
                    continue
                }
            }
            if target == "files" {
                if matchGlob(logical.lastPathComponent.lowercased(), pattern: loweredPattern) {
                    matches.append(.string(resource.logicalURI(for: relative)))
                }
                continue
            }
            guard values?.isRegularFile == true,
                  let data = FileManager.default.contents(atPath: safeURL.path),
                  let content = String(data: data, encoding: .utf8) else {
                continue
            }
            for (lineNumber, line) in content.components(separatedBy: .newlines).enumerated() {
                guard matches.count < limit else {
                    break
                }
                if lineNumber.isMultiple(of: 256) {
                    try Task.checkCancellation()
                    if ProcessInfo.processInfo.systemUptime >= deadline {
                        partial = true
                        break scan
                    }
                }
                if let match = line.range(of: pattern, options: .caseInsensitive) {
                    matches.append(.object([
                        "uri": .string(resource.logicalURI(for: relative)),
                        "line": .number(Double(lineNumber + 1)),
                        "content": .string(searchPreview(line, match: match))
                    ]))
                }
            }
        }
        var result: [String: JSONValue] = [
            "matches": .array(matches),
            "count": .number(Double(matches.count))
        ]
        if partial {
            result["partial"] = .bool(true)
            result["hint"] = .string("Time budget reached. Results are incomplete. Narrow the directory before retrying.")
        }
        return .json(.object(result))
    }

    // 压缩脚本常只有一行。保留命中处的上下文，用省略号标出裁剪边界。
    private func searchPreview(_ line: String, match: Range<String.Index>) -> String {
        let limit = 500
        guard line.prefix(limit + 1).count > limit else {
            return line
        }
        let length = line[match].prefix(limit).count
        let before = max(0, (limit - 2 - length) / 2)
        let start = line.index(match.lowerBound, offsetBy: -before, limitedBy: line.startIndex) ?? line.startIndex
        let prefix = start == line.startIndex ? "" : "…"
        let remaining = limit - prefix.count
        let tail = line[start...]
        if tail.prefix(remaining + 1).count <= remaining {
            return prefix + tail
        }
        return prefix + tail.prefix(remaining - 1) + "…"
    }

    private func write(
        resource: FileResourceDescriptor,
        relativePath: String,
        content: String?
    ) -> Tool.Output {
        guard let content else {
            return .error("'content' is required for write.")
        }
        guard let paths = safePaths(resource: resource, relativePath: relativePath) else {
            return .error("Invalid resource path.")
        }
        do {
            try FileManager.default.createDirectory(
                at: paths.resolved.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            guard let current = safePaths(resource: resource, relativePath: relativePath),
                  SandboxPathResolver.samePath(current.resolved, paths.resolved) else {
                return .error("Write destination changed.")
            }
            if let denial = SessionRepositoryProtection.mutationDenial(
                logical: current.logical,
                resolved: current.resolved,
                sandboxRoot: resource.rootURL
            ) {
                return .error(denial)
            }
            try content.write(to: current.resolved, atomically: true, encoding: .utf8)
            return .json(.object([
                "success": .bool(true),
                "uri": .string(resource.logicalURI(for: relativePath)),
                "bytes_written": .number(Double(content.utf8.count))
            ]))
        } catch {
            return .error("Failed to write file: \(error.localizedDescription)")
        }
    }

    private func delete(
        resource: FileResourceDescriptor,
        relativePath: String
    ) -> Tool.Output {
        guard let paths = safePaths(resource: resource, relativePath: relativePath) else {
            return .error("Invalid resource path.")
        }
        // Compare paths, not the raw string: `./.` also standardizes to the root.
        guard !SandboxPathResolver.samePath(paths.logical, resource.rootURL) else {
            return .error("Deleting a resource root is not allowed.")
        }
        if let denial = SessionRepositoryProtection.mutationDenial(
            logical: paths.logical,
            resolved: paths.resolved,
            sandboxRoot: resource.rootURL
        ) {
            return .error(denial)
        }
        do {
            try FileManager.default.removeItem(at: paths.logical)
            return .json(.object([
                "success": .bool(true),
                "uri": .string(resource.logicalURI(for: relativePath))
            ]))
        } catch {
            return .error("Failed to delete file: \(error.localizedDescription)")
        }
    }

    private func revealPath(
        resource: FileResourceDescriptor,
        relativePath: String
    ) -> Tool.Output {
        guard let paths = safePaths(resource: resource, relativePath: relativePath) else {
            return .error("Invalid resource path.")
        }
        return .json(.object([
            "uri": .string(resource.logicalURI(for: relativePath)),
            "path": .string(paths.logical.path),
            "note": .string("Use this physical path only for the current local process; logical URIs remain the stable address.")
        ]))
    }

    private func matchGlob(_ value: String, pattern: String) -> Bool {
        guard pattern.contains("*") || pattern.contains("?") else {
            return value.contains(pattern)
        }
        let text = Array(value)
        let glob = Array(pattern)
        var textIndex = 0
        var patternIndex = 0
        var retryIndex = 0
        var lastStar: Int?
        while textIndex < text.count {
            if patternIndex < glob.count,
               glob[patternIndex] == "?" || glob[patternIndex] == text[textIndex] {
                textIndex += 1
                patternIndex += 1
            } else if patternIndex < glob.count, glob[patternIndex] == "*" {
                lastStar = patternIndex
                patternIndex += 1
                retryIndex = textIndex
            } else if let star = lastStar {
                retryIndex += 1
                textIndex = retryIndex
                patternIndex = star + 1
            } else {
                return false
            }
        }
        while patternIndex < glob.count, glob[patternIndex] == "*" {
            patternIndex += 1
        }
        return patternIndex == glob.count
    }
}

/// Host storage ownership for one `file` call. The policy snapshot is built once and
/// reused for the target and every listed or searched entry. Resources registered below
/// the host sandbox root are checked with sandbox-relative names, so `Documents/AppAgent`
/// stays protected even when the resource root is `Documents`.
private struct HostStorageGate {
    private let policy: HostStoragePolicy
    private let scope: HostInspectionScope
    private let resourceRoot: URL
    private let policyRoot: URL

    init(resource: FileResourceDescriptor, scope: HostInspectionScope) {
        let storageRoot = resource.hostSandboxRootURL ?? resource.rootURL
        let policyRoot = SandboxPathResolver.contains(resource.rootURL, in: storageRoot)
            ? storageRoot
            : resource.rootURL
        self.policy = HostStoragePolicy(root: policyRoot)
        self.scope = scope
        self.resourceRoot = resource.rootURL
        self.policyRoot = policyRoot
    }

    func denial(logical: URL, resolved: URL, operation: HostStoragePolicy.Operation) -> String? {
        let paths = policyPaths(logical: logical, resolved: resolved)
        return policy.denial(
            logical: paths.logical,
            resolved: paths.resolved,
            scope: scope,
            operation: operation
        )
    }

    private func policyPaths(logical: URL, resolved: URL) -> (logical: URL, resolved: URL) {
        if SandboxPathResolver.samePath(resourceRoot, policyRoot) {
            return (logical, resolved)
        }
        let relative = logical.pathComponents.dropFirst(resourceRoot.pathComponents.count)
        let policyLogical = relative.reduce(policyRoot) {
            $0.appendingPathComponent($1)
        }
        let policyResolved = SandboxPathResolver.canonicalURL(policyLogical) ?? policyLogical.standardizedFileURL
        return (policyLogical, policyResolved)
    }
}
