//
//  ScreenshotTool.swift
//  AppAgent
//
//  取代原来的 `vision_analyze`。那个工具的名字和职责都不贴 AppAgent 的场景：
//  它要宿主注入一个 VisionAnalyzeProvider 才能用，语义是「分析一张外部图片」，
//  而跑在 app 里的 agent 真正需要的原语是「看一眼我自己现在长什么样」。
//
//  默认内联图片，按需落盘。目标解析、像素采集均受不可变的 inspection context 约束。
//

import Foundation
#if canImport(UIKit)
import UIKit
#endif

public struct ScreenshotTool: ToolProtocol {
    public let name = "screenshot"
    public let description = """
        Capture what is on screen. Layers from bottom to top: the App's own windows; this conversation's \
        workspace (H5 page over an optional native slot such as a map); the chat panel and input bar. \
        target app (default) captures one App window or view and never includes the workspace or chat UI; \
        target workspace composes this conversation's workspace as shown, including slot content drawn by a \
        map or GPU engine; target screen captures everything the user sees. scope, path and save_as_file \
        apply to target app only. Inline captures are JPEG, saved files are PNG. \
        appagent/all scopes require approval. Limited scopes reject mixed ownership and backdrop effects.
        """
    public let parameters = Tool.Schema(
        properties: [
            "target": .string(description: "app (default): an App window or view. workspace: this conversation's "
                              + "workspace as shown. screen: the whole screen as the user sees it.",
                              enumValues: Target.allCases.map(\.rawValue), defaultValue: .string(Target.app.rawValue)),
            "scope": HostInspectionScope.parameter,
            "path": .string(description: "target app: view path to capture. Omit for the scoped default window. W<n> are stable window handles."),
            "maxWidth": .integer(description: "Downscale so the image is at most this many PIXELS wide (default 1024). Keeps files small on 3x screens.",
                                 minimum: 64, maximum: 4096, defaultValue: .number(1024)),
            "save_as_file": .boolean(description: "target app: save the PNG and return its path instead of attaching it.",
                                     defaultValue: .bool(false)),
            "name": .string(description: "Optional file stem: letters, digits, '-' or '_'. Defaults to a timestamp.")
        ],
        required: []
    )
    public let group = "host-runtime"
    public let safetyLevel: Tool.SafetyLevel = .safe

    /// 截哪一层。app 走宿主检查边界（scope / path）；workspace 和 screen 是用户眼前的画面，不需要授权。
    enum Target: String, CaseIterable {
        case app
        case workspace
        case screen
    }

    /// Host-only 截图目录，相对沙箱 Documents；SDK/all 产物不得写入这里。
    public static let directoryName = "AppAgentScreenshots"

    public init() {}

    public func safetyLevel(for arguments: [String: JSONValue]) -> Tool.SafetyLevel {
        arguments["save_as_file"]?.boolValue == true ? .moderate : .safe
    }

    public func execute(arguments: [String: JSONValue], session: AISession) async throws -> Tool.Output {
        let savesFile = arguments["save_as_file"]?.boolValue == true
        var target = Target.app
        if let raw = arguments["target"] {
            guard let value = raw.stringValue, let parsed = Target(rawValue: value) else {
                return .error("target must be app, workspace or screen.")
            }
            target = parsed
        }
        if target != .app {
            guard !savesFile else {
                return .error("save_as_file only works with target app.")
            }
            #if canImport(UIKit)
            let maxPixelWidth = CGFloat(arguments["maxWidth"]?.numberValue ?? 1024)
            return await Self.captureComposite(target, session: session, maxPixelWidth: maxPixelWidth)
            #else
            return .error("screenshot is only available on UIKit platforms.")
            #endif
        }
        let context: HostInspectionContext
        do {
            // Enforce readOnly here too: callers can invoke tools without LLMExecutor.
            context = try await HostInspectionAccess.context(
                arguments: arguments, session: session, tool: name, isMutation: savesFile
            )
        } catch {
            return .error(error.localizedDescription)
        }
        #if canImport(UIKit)
        let requestedPath = arguments["path"]?.stringValue
        let maxPixelWidth = CGFloat(arguments["maxWidth"]?.numberValue ?? 1024)
        let stem = arguments["name"]?.stringValue

        let capture: (image: UIImage, source: String)
        do {
            capture = try await MainActor.run {
                // Validate the scene before resolving any target, with a useful ambiguity error.
                _ = try HostInspectionUIKit.activeScene(context: context)
                let path = requestedPath ?? "root"
                guard let view = DefaultRuntimeInspectProvider.view(atPath: path, context: context) else {
                    throw UIKitInspectionError.outsideScope
                }
                let source = DefaultRuntimeInspectProvider.addressablePath(of: view, context: context) ?? path
                return (try Self.render(view, maxPixelWidth: maxPixelWidth, context: context), source)
            }
        } catch {
            return .error(error.localizedDescription)
        }

        // 内联给模型的用 JPEG：真机一张 1024×2225 的 PNG 是 1MB，模型看图不需要无损。落盘留档仍用 PNG。
        let encoded = savesFile
            ? capture.image.pngData()
            : capture.image.jpegData(compressionQuality: Self.inlineJPEGQuality)
        guard let data = encoded else {
            return .error("Failed to encode the capture.")
        }

        let scale = capture.image.scale
        let pixels = String(format: "%.0f×%.0f", capture.image.size.width * scale,
                            capture.image.size.height * scale)

        // 默认把图片附给模型看；显式要求才落盘（省 token 或留档时用）。
        guard savesFile else {
            guard data.count <= Self.maxAttachmentBytes else {
                return .error("Capture is \(data.count) bytes, over the \(Self.maxAttachmentBytes)-byte "
                              + "inline limit. Lower 'maxWidth' or pass save_as_file=true.")
            }
            // 工作区盖在 App 窗口上面时，这张图看不到它；直接告诉模型换 target，不让它反复截同一层。
            let workspaceShown = await MainActor.run {
                AppAgentWorkspaceTool.liveReporter?(session) != nil
            }
            let note = workspaceShown
                ? ". This conversation's workspace is on screen above the App and is NOT in this image; "
                    + "use target workspace to see it"
                : ""
            return .image(Tool.ImageOutput(
                data: data,
                mediaType: "image/jpeg",
                caption: "Screenshot of \(capture.source), scope=\(context.scope.rawValue), \(pixels) px\(note)"
            ))
        }

        do {
            guard let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else {
                throw StorageError.noDocuments
            }
            let url = try Self.save(data, stem: stem, scope: context.scope, documents: documents)
            return .json(.object([
                "path": .string("Documents/\(Self.storageDirectory(for: context.scope))/\(url.lastPathComponent)"),
                "absolute_path": .string(url.path),
                "source": .string(capture.source),
                "pixels": .string(pixels),
                "points": .string(String(format: "%.0f×%.0f@%.0fx",
                                         capture.image.size.width, capture.image.size.height, scale)),
                "bytes": .number(Double(data.count))
            ]))
        } catch {
            return .error("Failed to save the capture: \(error.localizedDescription)")
        }
        #else
        return .error("screenshot is only available on UIKit platforms.")
        #endif
    }

    /// 内联给模型的上限。再大就该落盘或降 maxWidth —— base64 之后还要涨 4/3。
    static let maxAttachmentBytes = 3 * 1024 * 1024

    static let inlineJPEGQuality: CGFloat = 0.8

    #if canImport(UIKit)
    /// Limited scope uses only the target's layer subtree and rejects mixed ownership before
    /// rendering. drawHierarchy can sample backdrop/other UI; reserve it for authorized all scope.
    @MainActor
    static func render(
        _ view: UIView, maxPixelWidth: CGFloat, context: HostInspectionContext = .init()
    ) throws -> UIImage {
        if let rejection = HostInspectionUIKit.screenshotRejection(for: view, context: context) {
            throw NSError(domain: "ScreenshotTool", code: 2, userInfo: [NSLocalizedDescriptionKey: rejection])
        }
        let bounds = view.bounds
        guard bounds.width.isFinite, bounds.height.isFinite, bounds.width > 0, bounds.height > 0,
              maxPixelWidth.isFinite, maxPixelWidth > 0 else {
            throw NSError(domain: "ScreenshotTool", code: 3,
                          userInfo: [NSLocalizedDescriptionKey: "Screenshot target has invalid/zero size or maxWidth."])
        }
        let native = view.window?.screen.scale ?? UIScreen.main.scale
        let nativePixels = bounds.width * native
        let ratio = maxPixelWidth > 0 && nativePixels > maxPixelWidth ? maxPixelWidth / nativePixels : 1

        let format = UIGraphicsImageRendererFormat()
        format.opaque = false
        format.scale = native * ratio
        let image = UIGraphicsImageRenderer(size: bounds.size, format: format).image { renderer in
            if context.scope == .all {
                view.drawHierarchy(in: CGRect(origin: .zero, size: bounds.size), afterScreenUpdates: false)
            } else {
                renderer.cgContext.translateBy(x: -bounds.origin.x, y: -bounds.origin.y)
                view.layer.render(in: renderer.cgContext)
            }
        }
        // Discard the entire image if synchronous rendering callbacks changed ownership.
        if let rejection = HostInspectionUIKit.screenshotRejection(for: view, context: context) {
            throw NSError(domain: "ScreenshotTool", code: 2, userInfo: [NSLocalizedDescriptionKey: rejection])
        }
        return image
    }

    /// 工作区截图由 UI 层装上（`AgentWorkspaceUI`）：该会话的工作区正在前台时返回合成好的画面，否则 nil。
    /// Core 不引用 UI，和 `AppAgentWorkspaceTool.liveReporter` 一样只经这一个 hook 回接。
    @MainActor static var workspaceCapturer: ((AISession, CGFloat) async -> UIImage?)?

    /// workspace / screen：用户眼前的画面，不走宿主检查边界，也不需要授权。
    @MainActor
    static func captureComposite(_ target: Target, session: AISession, maxPixelWidth: CGFloat) async -> Tool.Output {
        let image: UIImage
        let source: String
        switch target {
        case .workspace:
            guard let capturer = workspaceCapturer, let captured = await capturer(session, maxPixelWidth) else {
                return .error("This conversation's workspace is not on screen. Show it with workspace op show, "
                              + "or use target screen for what the user sees now.")
            }
            image = captured
            source = "this conversation's workspace"
        case .screen, .app:
            do {
                let scene = try HostInspectionUIKit.activeScene(
                    context: HostInspectionContext(sceneIdentifier: session.inspectionSceneIdentifier)
                )
                image = try renderScreen(scene, maxPixelWidth: maxPixelWidth)
            } catch {
                return .error(error.localizedDescription)
            }
            source = "the whole screen"
        }
        return inlineImage(image, caption: "Screenshot of \(source)")
    }

    /// 场景里所有可见窗口按层级从下到上画到一张图上。
    @MainActor
    private static func renderScreen(_ scene: UIWindowScene, maxPixelWidth: CGFloat) throws -> UIImage {
        let bounds = scene.coordinateSpace.bounds
        guard bounds.width > 0, bounds.height > 0, maxPixelWidth.isFinite, maxPixelWidth > 0 else {
            throw NSError(domain: "ScreenshotTool", code: 3,
                          userInfo: [NSLocalizedDescriptionKey: "Screen has invalid size or maxWidth."])
        }
        let windows = scene.windows.filter { window in
            !window.isHidden && window.alpha > 0
        }.sorted { left, right in
            left.windowLevel.rawValue < right.windowLevel.rawValue
        }
        let format = UIGraphicsImageRendererFormat()
        format.opaque = true
        format.scale = renderScale(width: bounds.width, native: scene.screen.scale, maxPixelWidth: maxPixelWidth)
        return UIGraphicsImageRenderer(size: bounds.size, format: format).image { _ in
            UIColor.black.setFill()
            UIRectFill(CGRect(origin: .zero, size: bounds.size))
            for window in windows {
                window.drawHierarchy(in: window.frame, afterScreenUpdates: false)
            }
        }
    }

    /// 按 maxPixelWidth 缩小后的绘制倍率；不放大。
    static func renderScale(width: CGFloat, native: CGFloat, maxPixelWidth: CGFloat) -> CGFloat {
        let nativePixels = width * native
        return nativePixels > maxPixelWidth ? native * maxPixelWidth / nativePixels : native
    }

    @MainActor
    private static func inlineImage(_ image: UIImage, caption: String) -> Tool.Output {
        guard let data = image.jpegData(compressionQuality: inlineJPEGQuality) else {
            return .error("Failed to encode the capture.")
        }
        guard data.count <= maxAttachmentBytes else {
            return .error("Capture is \(data.count) bytes, over the \(maxAttachmentBytes)-byte inline limit. Lower 'maxWidth'.")
        }
        let pixels = String(format: "%.0f×%.0f", image.size.width * image.scale, image.size.height * image.scale)
        return .image(Tool.ImageOutput(data: data, mediaType: "image/jpeg", caption: "\(caption), \(pixels) px"))
    }
    #endif

    // Foundation-only helpers: native Core tests inject an isolated Documents directory.
    static func storageDirectory(for scope: HostInspectionScope) -> String {
        switch scope {
        case .host: return directoryName
        case .appagent, .all: return "AppAgent/diagnostics/screenshots"
        }
    }

    static func destination(stem: String?, scope: HostInspectionScope, documents: URL) throws -> URL {
        try prepareDestination(stem: stem, scope: scope, canonicalDocuments: canonicalDocuments(documents))
    }

    static func save(_ data: Data, stem: String?, scope: HostInspectionScope, documents: URL) throws -> URL {
        // Pin the trusted root once. Re-resolving it after mkdir/write could bless a new redirect.
        let root = try canonicalDocuments(documents)
        let url = try prepareDestination(stem: stem, scope: scope, canonicalDocuments: root)
        try validateDestination(url, below: root, directoriesMustExist: true)
        try data.write(to: url, options: .atomic)
        try validateDestination(url, below: root, directoriesMustExist: true, fileMustExist: true)
        return url
    }

    private static func canonicalDocuments(_ documents: URL) throws -> URL {
        guard documents.isFileURL else { throw StorageError.noDocuments }
        // Permit the system-provided Documents prefix's aliases (e.g. /var -> /private/var),
        // but never canonicalize the relative screenshot directory into a different location.
        let root = documents.resolvingSymlinksInPath().standardizedFileURL
        try validateNode(root, type: .typeDirectory, mayBeMissing: false)
        return root
    }

    private static func prepareDestination(
        stem: String?, scope: HostInspectionScope, canonicalDocuments root: URL
    ) throws -> URL {
        let base: String
        if let stem, !stem.isEmpty {
            let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
            // Reject path syntax rather than silently rewriting "..", separators or encoded paths.
            guard stem.unicodeScalars.allSatisfy({ allowed.contains($0) }) else {
                throw StorageError.invalidName
            }
            base = stem
        } else {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.dateFormat = "yyyyMMdd-HHmmss-SSS"
            base = "shot-\(formatter.string(from: Date()))"
        }
        let directory = root.appendingPathComponent(storageDirectory(for: scope), isDirectory: true)
        let url = directory.appendingPathComponent("\(base).png", isDirectory: false)
        // Check all components, including an existing/dangling file link, BEFORE any mkdir.
        try validateDestination(url, below: root, directoriesMustExist: false)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try validateDestination(url, below: root, directoriesMustExist: true)
        return url
    }

    private static func validateDestination(
        _ url: URL, below root: URL, directoriesMustExist: Bool, fileMustExist: Bool = false
    ) throws {
        if let denial = SessionRepositoryProtection.mutationDenial(logical: url, resolved: url) {
            throw NSError(domain: "ScreenshotStorage", code: 403,
                          userInfo: [NSLocalizedDescriptionKey: denial])
        }
        let components = url.pathComponents
        let prefix = root.pathComponents
        guard components.starts(with: prefix), components.count > prefix.count else {
            throw StorageError.unsafeDestination
        }
        try validateNode(root, type: .typeDirectory, mayBeMissing: false)
        var directory = root
        for component in components.dropFirst(prefix.count).dropLast() {
            directory.appendPathComponent(component, isDirectory: true)
            try validateNode(directory, type: .typeDirectory, mayBeMissing: !directoriesMustExist)
        }
        try validateNode(url, type: .typeRegular, mayBeMissing: !fileMustExist)
    }

    private static func validateNode(_ url: URL, type: FileAttributeType, mayBeMissing: Bool) throws {
        guard url.resolvingSymlinksInPath().standardizedFileURL.path == url.path else {
            throw StorageError.unsafeDestination
        }
        do {
            // attributesOfItem inspects the link itself, also catching dangling/self-referential
            // links for which fileExists or resolvingSymlinksInPath alone is insufficient.
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            guard attributes[.type] as? FileAttributeType == type else {
                throw StorageError.unsafeDestination
            }
        } catch let error as NSError where mayBeMissing && error.domain == NSCocoaErrorDomain
            && (error.code == NSFileNoSuchFileError || error.code == NSFileReadNoSuchFileError) {
            return
        }
    }

    // These pre/post checks reject existing redirections; Foundation path APIs do not provide
    // a filesystem transaction against hostile concurrent rename/symlink swaps by host code.
    private enum StorageError: Error, LocalizedError {
        case noDocuments, invalidName, unsafeDestination

        var errorDescription: String? {
            switch self {
            case .noDocuments: return "No Documents directory."
            case .invalidName: return "Invalid screenshot name. Use only letters, digits, '-' or '_'."
            case .unsafeDestination: return "Inspection denied: screenshot destination is redirected or is not a regular file/directory."
            }
        }
    }
}
