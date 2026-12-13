//
//  ScreenshotTool.swift
//  AppAgent
//
//  取代原来的 `vision_analyze`。那个工具的名字和职责都不贴 AppAgent 的场景：
//  它要宿主注入一个 VisionAnalyzeProvider 才能用，语义是「分析一张外部图片」，
//  而跑在 app 里的 agent 真正需要的原语是「看一眼我自己现在长什么样」。
//
//  默认内联图片，按需落盘。scope 只选择目标，不隔离像素；scene 和存储边界仍然有效。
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
        target app (default) captures the visible windows in scope, or the single window/view specified by path; \
        target workspace composes this conversation's workspace as shown, including slot content drawn by a \
        map or GPU engine; target screen captures everything the user sees. scope, path and save_as_file \
        apply to target app only. Inline captures are JPEG, saved files are PNG. \
        All screenshot targets and scopes need no SDK approval. scope selects the target, not a pixel \
        boundary: captures may include mixed App/SDK views and backdrop effects.
        """
    public let parameters = Tool.Schema(
        properties: [
            "target": .string(description: "app (default): visible windows in scope, or a view selected by path. workspace: this conversation's "
                              + "workspace as shown. screen: the whole screen as the user sees it.",
                              enumValues: Target.allCases.map(\.rawValue), defaultValue: .string(Target.app.rawValue)),
            "scope": .string(description: "target app: select host (default), appagent or all targets. "
                             + "No screenshot approval is required; this does not isolate pixels.",
                             enumValues: HostInspectionScope.allCases.map(\.rawValue), defaultValue: .string("host")),
            "path": .string(description: "target app: view path to capture. Omit to composite the visible windows in scope. Use W<n>:root for one complete window. W<n> are stable window handles."),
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

    /// 截哪一层。所有截图免 SDK 授权；app 的 scope / path 仅用于选择目标。
    enum Target: String, CaseIterable {
        case app
        case workspace
        case screen
    }

    /// host 目标的截图目录，相对沙箱 Documents；SDK/all 目标仍写入诊断目录，不按像素归属分类。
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
        }
        #if canImport(UIKit)
        // Pin the presentation before the asynchronous host gate. Render only after the gate allows it.
        let workspace = target == .workspace ? await MainActor.run {
            Self.prepareWorkspaceCapture?(session)
        } : nil
        #endif
        let context: HostInspectionContext
        do {
            context = try await Self.captureContext(
                arguments: arguments, session: session, target: target
            )
        } catch {
            return .error(error.localizedDescription)
        }
        #if canImport(UIKit)
        if target != .app {
            let maxPixelWidth = CGFloat(arguments["maxWidth"]?.numberValue ?? 1024)
            return await Self.captureComposite(target, session: session, maxPixelWidth: maxPixelWidth,
                                               context: context, workspace: workspace)
        }
        let requestedPath = arguments["path"]?.stringValue
        let maxPixelWidth = CGFloat(arguments["maxWidth"]?.numberValue ?? 1024)
        let stem = arguments["name"]?.stringValue

        let capture: (image: UIImage, source: String)
        do {
            capture = try await MainActor.run {
                // Validate the scene before resolving any target, with a useful ambiguity error.
                try Task.checkCancellation()
                let scene = try HostInspectionUIKit.activeScene(context: context)
                let boundContext = HostInspectionContext(
                    scope: context.scope, sceneIdentifier: scene.session.persistentIdentifier
                )
                guard let path = requestedPath else {
                    let image = try Self.renderScreen(scene, maxPixelWidth: maxPixelWidth, scope: boundContext)
                    return (image, "visible windows")
                }
                guard let view = DefaultRuntimeInspectProvider.view(atPath: path, context: boundContext) else {
                    throw UIKitInspectionError.outsideScope
                }
                let source = DefaultRuntimeInspectProvider.addressablePath(of: view, context: boundContext) ?? path
                return (try Self.render(view, maxPixelWidth: maxPixelWidth, context: boundContext), source)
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
        try Task.checkCancellation()

        let scale = capture.image.scale
        let pixels = String(format: "%.0f×%.0f", capture.image.size.width * scale,
                            capture.image.size.height * scale)

        // 默认把图片附给模型看；显式要求才落盘（省 token 或留档时用）。
        guard savesFile else {
            guard data.count <= Self.maxAttachmentBytes else {
                return .error("Capture is \(data.count) bytes, over the \(Self.maxAttachmentBytes)-byte "
                              + "inline limit. Lower 'maxWidth' or pass save_as_file=true.")
            }
            // 单窗口/视图与工作区合成不是一回事；不承诺隔离嵌入式 SDK 像素。
            let workspaceShown = await MainActor.run {
                AppAgentWorkspaceTool.liveReporter?(session) != nil
            }
            let note = workspaceShown
                ? ". This captures the selected App content; use target workspace for this conversation's "
                    + "composed workspace"
                : ""
            try Task.checkCancellation()
            return .image(Tool.ImageOutput(
                data: data,
                mediaType: "image/jpeg",
                caption: "Screenshot of \(capture.source), scope=\(context.scope.rawValue), \(pixels) px\(note)"
            ))
        }

        do {
            try Task.checkCancellation()
            guard let chain = session.decisionPolicyChain() else {
                throw HostInspectionError.denied
            }
            try HostInspectionAccess.checkBoundaries(scope: .host, isMutation: true, chain: chain)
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
    /// 普通 UIKit 截图：drawHierarchy 保留毛玻璃等真实渲染，不以 scope 隔离像素。
    @MainActor
    static func render(
        _ view: UIView, maxPixelWidth: CGFloat, context: HostInspectionContext = .init()
    ) throws -> UIImage {
        try validateCaptureScene(view, context: context)
        let bounds = view.bounds
        guard bounds.origin.x.isFinite, bounds.origin.y.isFinite,
              bounds.width.isFinite, bounds.height.isFinite, bounds.width > 0, bounds.height > 0,
              maxPixelWidth.isFinite, maxPixelWidth > 0 else {
            throw NSError(domain: "ScreenshotTool", code: 3,
                          userInfo: [NSLocalizedDescriptionKey: "Screenshot target has invalid/zero size or maxWidth."])
        }
        let native = view.window?.screen.scale ?? UIScreen.main.scale

        let format = UIGraphicsImageRendererFormat()
        format.opaque = false
        format.scale = renderScale(width: bounds.width, native: native, maxPixelWidth: maxPixelWidth)
        var rendered = false
        let renderer = UIGraphicsImageRenderer(size: bounds.size, format: format)
        let wholeWindow = view is UIWindow
        var image = renderer.image { _ in
            rendered = view.drawHierarchy(in: CGRect(origin: .zero, size: bounds.size), afterScreenUpdates: wholeWindow)
        }
        if !rendered && !wholeWindow && view.window != nil {
            try validateCaptureScene(view, context: context)

            // A newly visible backdrop may need its first screen update before UIKit can draw it.
            image = renderer.image { _ in
                rendered = view.drawHierarchy(in: CGRect(origin: .zero, size: bounds.size), afterScreenUpdates: true)
            }
        }
        if wholeWindow && (!rendered || isBlank(image)) {
            image = renderer.image { context in
                context.cgContext.translateBy(x: -bounds.minX, y: -bounds.minY)
                view.layer.render(in: context.cgContext)
            }
            rendered = !isBlank(image)
        }
        try validateCaptureScene(view, context: context)
        guard rendered else {
            throw NSError(domain: "ScreenshotTool", code: 4,
                          userInfo: [NSLocalizedDescriptionKey: "UIKit could not render the screenshot target."])
        }
        return image
    }

    @MainActor
    private static func validateCaptureScene(_ view: UIView, context: HostInspectionContext) throws {
        try Task.checkCancellation()
        if let identifier = context.sceneIdentifier {
            _ = try HostInspectionUIKit.activeScene(context: context)
            guard HostInspectionUIKit.sceneIdentifier(for: view) == identifier else {
                throw UIKitInspectionError.sceneUnavailable
            }
        }
    }

    /// The UI owns the presentation identity. Core checks it again before encoding.
    struct WorkspaceCapture: Sendable {
        let isCurrent: @MainActor @Sendable () -> Bool
        let render: @MainActor @Sendable (CGFloat) async -> UIImage?
    }

    @MainActor static var prepareWorkspaceCapture: ((AISession) -> WorkspaceCapture?)?

    /// workspace / screen：用户眼前的画面，不走宿主检查边界，也不需要授权。
    @MainActor
    static func captureComposite(
        _ target: Target, session: AISession, maxPixelWidth: CGFloat, context: HostInspectionContext,
        workspace: WorkspaceCapture?
    ) async -> Tool.Output {
        guard !Task.isCancelled else {
            return .error("Screenshot cancelled.")
        }
        guard maxPixelWidth.isFinite, maxPixelWidth > 0 else {
            return .error("Screenshot has invalid maxWidth.")
        }
        let image: UIImage
        let source: String
        switch target {
        case .workspace:
            guard let workspace else {
                if AppAgentWorkspaceTool.liveReporter?(session) != nil {
                    return .error("The workspace is on screen but its composed image is unavailable. Retry after the current layout finishes.")
                }
                return .error("This conversation's workspace is not on screen. Use workspace(op: switch_view, target: workspace, trigger: now) and retry.")
            }
            guard workspace.isCurrent() else {
                return .error("The workspace changed before capture. Retry on the intended page.")
            }
            let captured = await workspace.render(maxPixelWidth)
            guard !Task.isCancelled else {
                return .error("Screenshot cancelled.")
            }
            guard workspace.isCurrent() else {
                return .error("The workspace changed during capture. Retry on the intended page.")
            }
            guard let captured else {
                return .error("The workspace image is unavailable. Retry after the current layout finishes.")
            }
            image = captured
            source = "this conversation's workspace"
        case .screen, .app:
            do {
                let scene = try HostInspectionUIKit.activeScene(context: context)
                image = try renderScreen(scene, maxPixelWidth: maxPixelWidth)
            } catch {
                return .error(error.localizedDescription)
            }
            source = "the whole screen"
        }
        guard !Task.isCancelled else {
            return .error("Screenshot cancelled.")
        }
        return inlineImage(image, caption: "Screenshot of \(source)")
    }

    /// 场景里所有可见窗口按层级从下到上画到一张图上。
    @MainActor
    private static func renderScreen(_ scene: UIWindowScene, maxPixelWidth: CGFloat,
                                     scope: HostInspectionContext? = nil) throws -> UIImage {
        try Task.checkCancellation()
        let bounds = scene.coordinateSpace.bounds
        guard bounds.width.isFinite, bounds.height.isFinite,
              bounds.width > 0, bounds.height > 0, maxPixelWidth.isFinite, maxPixelWidth > 0 else {
            throw NSError(domain: "ScreenshotTool", code: 3,
                          userInfo: [NSLocalizedDescriptionKey: "Screen has invalid size or maxWidth."])
        }
        let windows = scene.windows.filter { window in
            guard !window.isHidden, window.alpha > 0, !window.bounds.isEmpty else {
                return false
            }
            if let scope {
                return HostInspectionUIKit.includes(window, context: scope)
            }
            return true
        }.sorted { left, right in
            left.windowLevel.rawValue < right.windowLevel.rawValue
        }
        guard !windows.isEmpty else {
            throw UIKitInspectionError.sceneUnavailable
        }
        let format = UIGraphicsImageRendererFormat()
        format.opaque = false
        format.scale = renderScale(width: bounds.width, native: scene.screen.scale, maxPixelWidth: maxPixelWidth)
        let renderer = UIGraphicsImageRenderer(size: bounds.size, format: format)
        func composite(usingLayers: Bool) -> UIImage {
            renderer.image { context in
                for window in windows {
                    let destination = window.convert(window.bounds, to: scene.coordinateSpace)
                        .offsetBy(dx: -bounds.minX, dy: -bounds.minY)
                    guard destination.intersects(CGRect(origin: .zero, size: bounds.size)) else {
                        continue
                    }
                    if !usingLayers && window.drawHierarchy(in: destination, afterScreenUpdates: true) {
                        continue
                    }
                    let cg = context.cgContext
                    cg.saveGState()
                    cg.translateBy(x: destination.minX, y: destination.minY)
                    cg.scaleBy(x: destination.width / window.bounds.width, y: destination.height / window.bounds.height)
                    cg.translateBy(x: -window.bounds.minX, y: -window.bounds.minY)
                    window.layer.render(in: cg)
                    cg.restoreGState()
                }
            }
        }
        var image = composite(usingLayers: false)
        if isBlank(image) {
            image = composite(usingLayers: true)
            if isBlank(image) {
                throw NSError(domain: "ScreenshotTool", code: 4, userInfo: [
                    NSLocalizedDescriptionKey: "The selected windows rendered black or transparent with both capture methods. Their visible content could not be verified."
                ])
            }
        }
        try Task.checkCancellation()
        guard scene.activationState == .foregroundActive else {
            throw UIKitInspectionError.sceneUnavailable
        }
        return image
    }

    /// Retry an uninformative composite. Sample the complete image so a dark theme with visible controls survives.
    private static func isBlank(_ image: UIImage) -> Bool {
        guard let source = image.cgImage,
              let probe = CGContext(data: nil, width: 64, height: 64, bitsPerComponent: 8, bytesPerRow: 64,
                                    space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue),
              let bytes = probe.data else {
            return false
        }
        probe.setFillColor(gray: 0, alpha: 1)
        probe.fill(CGRect(x: 0, y: 0, width: 64, height: 64))
        probe.interpolationQuality = .high
        probe.draw(source, in: CGRect(x: 0, y: 0, width: 64, height: 64))
        return UnsafeBufferPointer(start: bytes.assumingMemoryBound(to: UInt8.self), count: 4096).allSatisfy { pixel in
            pixel <= 1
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

    /// 截图不申请内省授权，也不扩大其他工具权限。仅保留显式宿主 gate、取消和落盘 readOnly。
    static func captureContext(
        arguments: [String: JSONValue], session: AISession, target: Target = .app
    ) async throws -> HostInspectionContext {
        let scope: HostInspectionScope
        if target == .app, let raw = arguments["scope"] {
            guard let value = raw.stringValue, let parsed = HostInspectionScope(rawValue: value) else {
                throw HostInspectionError.invalidScope
            }
            scope = parsed
        } else {
            scope = .host
        }
        try Task.checkCancellation()
        guard let chain = session.decisionPolicyChain() else {
            throw HostInspectionError.denied
        }
        let inherited = HostInspectionAccess.authorization.flatMap {
            $0.accepts(session) ? $0 : nil
        }
        let sceneIdentifier = inherited?.sceneIdentifier ?? chain.compactMap(\.inspectionSceneIdentifier).first
        let savesFile = arguments["save_as_file"]?.boolValue == true
        try HostInspectionAccess.checkBoundaries(scope: .host, isMutation: savesFile, chain: chain)
        if session.agentMask?.profile.toolExecutionGate != nil {
            guard let tool = session.tool(named: "screenshot"), tool.enabled else {
                throw ToolExecutionAccess.Rejection(reason: "Tool 'screenshot' is unavailable.")
            }
            try await ToolExecutionAccess.requireAllowed(
                tool, arguments: LLMExecutor.executableArguments(arguments), session: session
            )
            guard tool.enabled, session.tool(named: "screenshot") != nil else {
                throw ToolExecutionAccess.Rejection(reason: "Tool 'screenshot' is unavailable.")
            }
        }
        try Task.checkCancellation()
        guard session.matchesDecisionPolicyChain(chain),
              (inherited?.isValid ?? true),
              sceneIdentifier == (inherited?.sceneIdentifier ?? chain.compactMap(\.inspectionSceneIdentifier).first) else {
            throw ToolExecutionAccess.Rejection(reason: "Screenshot context changed during capture preparation.")
        }
        try HostInspectionAccess.checkBoundaries(scope: .host, isMutation: savesFile, chain: chain)
        return HostInspectionContext(scope: scope, sceneIdentifier: sceneIdentifier)
    }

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
