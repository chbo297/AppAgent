//
//  SkillsManager.swift
//  AppAgent
//

import Darwin
import Foundation

/// Manages skill discovery, loading, and lifecycle.
///
/// Skills are stored as directories containing a SKILL.md file, either:
/// - Bundled in the app's Bundle (read-only, built-in)
/// - In App Documents/AppAgent/skills/ (user-created/managed)
///
/// The SKILL.md file uses YAML frontmatter for metadata:
/// ```
/// ---
/// name: my-skill
/// description: What this skill does
/// category: devops
/// ---
/// # Skill Content (markdown)
/// ...
/// ```
public actor SkillsManager {

    private let bundledSkillsURL: URL?
    private let userSkillsURL: URL

    private enum Source {
        case directory(URL)
        case builtIn(String)
    }

    private struct Entry {
        let metadata: SkillMetadata
        let source: Source
        let isUserSkill: Bool
    }

    private static let designToPage = Entry(
        metadata: SkillMetadata(
            name: "design-to-page",
            description: "Build or revise a page from an uploaded design, linked frame or requirements document (MRD/PRD).",
            category: "design",
            listedInRequestIndex: false
        ),
        source: .builtIn("""
            Use the attached design directly. For a previous upload outside context, use session read_image
            with its attachment_id. For a design link, use an available host reader to get the specified frame.
            A link title, file cover or sign-in screen cannot establish the frame layout. If the frame is unavailable,
            use any supplied screenshot or request the missing image once. Never request credentials in chat.
            Identify the requested change and acceptance criteria. For an existing page, inspect its current
            layout and interactions and preserve the parts outside the requested change.
            Keep specified brand assets, labels and flow steps. Bind example people, avatars, places, counts
            and other variable content to current app data. Use a neutral empty state when data is unavailable.
            For a visual reference, compare the major regions in viewport proportions: anchored or floating
            edges, panel height, spacing and scroll boundaries. Match materials, colors, type and corners.
            Only reproduce visible borders, dividers, gradients and shadows. A text-only brief guides behavior and hierarchy.
            Treat visible interaction cues as behavior. A grabber on a bottom sheet calls for drag-to-collapse
            and expand. Match its initial position; keep the useful summary or primary control visible when collapsed.
            Build real controls. Match icons even beside text with aa-icon, aa-label or artwork. Avoid glyph substitutes.
            Prefer aa-tabbar for tabs (workspace guide=h5). Never use a full screenshot as the UI.
            Show the initial layout, then fill its sections in place. Compare a rendered screenshot with the
            reference at the same viewport proportions. For key interactions, run workspace verify and assert the intended
            state or content change. For a sheet, drag its body and test the summary or control retained when collapsed.
            Fix and rerun failures. Identify native or host behavior that still needs a device check.
            For preview requests, leave the host unchanged. For lasting changes, use the host's save and activation
            tools if available. Verify the result on the target page and tell the user where to switch it off.
            A saved Workspace alone does not change the host's normal page.
            """),
        isUserSkill: false
    )

    private var cachedEntries: [String: Entry]?

    /// Initialize with optional custom paths.
    public init(bundledSkillsURL: URL? = nil, userSkillsURL: URL? = nil) {
        self.bundledSkillsURL = bundledSkillsURL ?? Bundle.main.url(forResource: "Skills", withExtension: nil)
        if let userURL = userSkillsURL {
            self.userSkillsURL = userURL
        } else {
            let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
            self.userSkillsURL = docs.appendingPathComponent("AppAgent/skills")
        }
    }

    /// List metadata only. Bodies and linked resources are never loaded here.
    public func listSkills(category: String? = nil) -> [SkillMetadata] {
        let all = entries().values.map(\.metadata)
        if let category {
            // `catalog` groups skills without a category under "uncategorized"; that name must list them.
            let includesUncategorized = category == "uncategorized"
            return StableSort.byName(all.filter {
                $0.category == category || (includesUncategorized && $0.category == nil)
            }, key: \.name)
        }
        return StableSort.byName(all, key: \.name)
    }

    public func metadata(named name: String) -> SkillMetadata? {
        entries()[name]?.metadata
    }

    /// Read just the markdown instructions of the discovered skill.
    public func instructions(named name: String) -> String? {
        guard let entry = entries()[name] else {
            return nil
        }
        let directory: URL
        switch entry.source {
        case .builtIn(let content):
            return content
        case .directory(let url):
            directory = url
        }
        guard let url = regularFile("SKILL.md", in: directory),
              let raw = try? String(contentsOf: url, encoding: .utf8) else {
            return nil
        }
        var start = raw.startIndex
        while start < raw.endIndex {
            let end = raw[start...].firstIndex { character in
                character == "\n" || character == "\r\n"
            } ?? raw.endIndex
            let delimiter = raw[start..<end].trimmingCharacters(in: .whitespacesAndNewlines) == "---"
            if start == raw.startIndex && !delimiter {
                break
            }
            if start != raw.startIndex && delimiter {
                return raw[end...].trimmingCharacters(in: .whitespacesAndNewlines)
            }
            start = end == raw.endIndex ? end : raw.index(after: end)
        }
        return raw
    }

    /// Read the instructions and all readable linked resources.
    public func skill(named name: String) -> Skill? {
        guard let entry = entries()[name], let body = instructions(named: name) else {
            return nil
        }
        let metadata = entry.metadata
        var linkedFiles: [String: String] = [:]
        if case .directory(let directory) = entry.source {
            for path in metadata.linkedFiles {
                linkedFiles[path] = readFile(path, in: directory)
            }
        }
        return Skill(
            name: metadata.name,
            description: metadata.description,
            category: metadata.category,
            content: body,
            linkedFiles: linkedFiles
        )
    }

    /// Get a linked file's content within a skill.
    public func linkedFile(skillName: String, filePath: String) -> String? {
        guard let entry = entries()[skillName], case .directory(let directory) = entry.source,
              entry.metadata.linkedFiles.contains(where: {
                  $0.utf8.elementsEqual(filePath.utf8)
              }) else {
            return nil
        }
        return readFile(filePath, in: directory)
    }

    /// Invalidate the metadata cache after a skill changes.
    public func invalidateCache() {
        cachedEntries = nil
    }

    // MARK: - Skill Management

    /// Create a new user skill.
    public func createSkill(name: String, content: String, category: String? = nil) throws {
        try validateComponent(name)
        if let category {
            try validateComponent(category)
        }
        let skillDir: URL
        if let category {
            skillDir = userSkillsURL.appendingPathComponent(category).appendingPathComponent(name)
        } else {
            skillDir = userSkillsURL.appendingPathComponent(name)
        }

        let skillFile = skillDir.appendingPathComponent("SKILL.md")
        _ = try validatedMutationTarget(skillFile)
        try FileManager.default.createDirectory(at: skillDir, withIntermediateDirectories: true)
        let destination = try validatedMutationTarget(skillFile)
        try content.write(to: destination, atomically: true, encoding: .utf8)
        invalidateCache()
    }

    /// Delete a user skill.
    public func deleteSkill(name: String) throws {
        try validateComponent(name)
        guard let entry = entries()[name], entry.isUserSkill, case .directory(let directory) = entry.source else {
            throw AIAgentError.toolExecutionFailed(toolName: "skill", underlying:
                NSError(domain: "SkillsManager", code: 404,
                        userInfo: [NSLocalizedDescriptionKey: "Skill '\(name)' not found in user skills"]))
        }
        let destination = try validatedMutationTarget(directory)
        guard destination.pathComponents == directory.pathComponents,
              regularFile("SKILL.md", in: directory) != nil else {
            throw mutationError("Target is not a user skill.")
        }
        try FileManager.default.removeItem(at: destination)
        invalidateCache()
    }

    // MARK: - Private

    private func validateComponent(_ value: String) throws {
        guard !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              value != ".", value != "..", !value.contains("/"),
              !value.contains("\\"), !value.contains("\0") else {
            throw mutationError("Skill names and categories must be single path components.")
        }
    }

    private func validatedMutationTarget(_ logical: URL) throws -> URL {
        let resolver = SandboxPathResolver(sandboxRoot: userSkillsURL)
        guard let resolved = resolver.validatedURL(logical),
              !SandboxPathResolver.samePath(resolved, userSkillsURL) else {
            throw mutationError("Skill path escapes the user skills directory.")
        }
        if let denial = SessionRepositoryProtection.mutationDenial(logical: logical, resolved: resolved) {
            throw mutationError(denial)
        }
        return resolved
    }

    private func mutationError(_ message: String) -> NSError {
        NSError(domain: "SkillsManager", code: 403, userInfo: [NSLocalizedDescriptionKey: message])
    }

    private func entries() -> [String: Entry] {
        if let cached = cachedEntries {
            return cached
        }

        // First match wins: user before bundled, then stable directory-component order.
        var skills: [String: Entry] = [:]
        discover(in: userSkillsURL, isUserSkill: true, into: &skills)
        if let bundled = bundledSkillsURL {
            discover(in: bundled, isUserSkill: false, into: &skills)
        }
        let design = Self.designToPage
        if skills[design.metadata.name] == nil {
            skills[design.metadata.name] = design
        }
        cachedEntries = skills
        return skills
    }

    private func discover(in root: URL, isUserSkill: Bool, into skills: inout [String: Entry]) {
        guard let directory = SandboxPathResolver.canonicalURL(root) else {
            return
        }
        for item in subdirectories(of: directory) {
            if FileManager.default.fileExists(atPath: item.appendingPathComponent("SKILL.md").path) {
                discoverSkill(in: item, category: nil, isUserSkill: isUserSkill, into: &skills)
            } else {
                for child in subdirectories(of: item) {
                    discoverSkill(in: child, category: item.lastPathComponent, isUserSkill: isUserSkill, into: &skills)
                }
            }
        }
    }

    private func subdirectories(of directory: URL) -> [URL] {
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey]
        let children = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(keys))
        let directories = (children ?? []).filter { child in
            let values = try? child.resourceValues(forKeys: keys)
            return values?.isDirectory == true && values?.isSymbolicLink == false
        }
        return StableSort.byName(directories, key: \.lastPathComponent)
    }

    private func discoverSkill(
        in directory: URL,
        category: String?,
        isUserSkill: Bool,
        into skills: inout [String: Entry]
    ) {
        guard let url = regularFile("SKILL.md", in: directory), let lines = frontmatter(at: url) else {
            return
        }
        var name = directory.lastPathComponent
        var description = ""
        var skillCategory = category
        var userInvocable = true
        var modelInvocable = true
        for line in lines {
            guard let colon = line.firstIndex(of: ":") else {
                continue
            }
            let value = Self.metadataValue(line[line.index(after: colon)...])
            switch line[..<colon] {
            case "name":
                name = value
            case "description":
                description = value
            case "category":
                skillCategory = value
            case "user-invocable":
                userInvocable = value.lowercased() != "false"
            case "disable-model-invocation":
                modelInvocable = value.lowercased() != "true"
            default:
                continue
            }
        }
        guard skills[name] == nil else {
            return
        }
        let metadata = SkillMetadata(
            name: name,
            description: description,
            category: skillCategory,
            linkedFiles: linkedFilePaths(in: directory),
            userInvocable: userInvocable,
            modelInvocable: modelInvocable
        )
        skills[name] = Entry(metadata: metadata, source: .directory(directory), isUserSkill: isUserSkill)
    }

    /// Stop at the closing delimiter so discovery never decodes the instructions.
    private func frontmatter(at url: URL) -> [String]? {
        guard let stream = fopen(url.path, "r") else {
            return nil
        }
        var buffer: UnsafeMutablePointer<CChar>?
        var capacity = 0
        defer {
            free(buffer)
            fclose(stream)
        }
        var inHeader = false
        var lines: [String] = []
        while true {
            let count = getline(&buffer, &capacity, stream)
            guard count >= 0, let bytes = buffer else {
                return ferror(stream) == 0 ? [] : nil
            }
            guard let line = String(bytes: UnsafeRawBufferPointer(start: bytes, count: count), encoding: .utf8) else {
                return nil
            }
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed == "---" {
                if inHeader {
                    return lines
                }
                inHeader = true
            } else if inHeader {
                lines.append(trimmed)
            } else {
                return []
            }
        }
    }

    /// `directory` was discovered under a canonical root. Check against that same
    /// pathname even if a directory or resource has since been replaced by a link.
    private func regularFile(_ path: String, in directory: URL) -> URL? {
        let candidate = directory.appendingPathComponent(path)
        guard let resolved = SandboxPathResolver.canonicalURL(candidate),
              resolved.pathComponents.starts(with: directory.pathComponents),
              (try? resolved.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else {
            return nil
        }
        return resolved
    }

    private func readFile(_ path: String, in directory: URL) -> String? {
        guard let url = regularFile(path, in: directory) else {
            return nil
        }
        return try? String(contentsOf: url, encoding: .utf8)
    }

    private func linkedFilePaths(in skillDirectory: URL) -> [String] {
        let fileManager = FileManager.default
        var result: [String] = []
        for directory in ["references", "templates", "scripts", "assets"] {
            let root = skillDirectory.appendingPathComponent(directory)
            guard (try? root.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == false,
                  let files = fileManager.enumerator(
                at: root,
                includingPropertiesForKeys: [.isRegularFileKey],
                options: [.skipsHiddenFiles]
            ) else {
                continue
            }
            for case let file as URL in files {
                guard (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
                      let relative = relativePath(of: file, from: skillDirectory),
                      regularFile(relative, in: skillDirectory) != nil else {
                    continue
                }
                result.append(relative)
            }
        }
        return result.sorted()
    }

    private func relativePath(of file: URL, from root: URL) -> String? {
        guard SandboxPathResolver.contains(file, in: root) else {
            return nil
        }
        return file.pathComponents
            .dropFirst(root.pathComponents.count)
            .joined(separator: "/")
    }

    private static func metadataValue(_ raw: Substring) -> String {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard value.count >= 2 else {
            return value
        }
        if value.first == "\"", value.last == "\"" {
            return (try? JSONDecoder().decode(String.self, from: Data(value.utf8)))
                ?? String(value.dropFirst().dropLast())
        }
        if value.first == "'", value.last == "'" {
            return value.dropFirst().dropLast().replacingOccurrences(of: "''", with: "'")
        }
        return value
    }
}
