#if canImport(UIKit) || (canImport(AppKit) && canImport(WebKit))
import Foundation
import WebKit

/// Shared by live documents, verification copies and host-owned page containers.
public enum AppAgentWorkspacePolicy {
    public static func contentSecurityPolicy(origin: String, remoteImages: Bool) -> String {
        let remote = remoteImages ? " https: http:" : ""
        return "default-src 'none'; script-src \(origin) 'unsafe-inline'; "
            + "style-src \(origin) 'unsafe-inline'; img-src \(origin) data: \(AppAgentWorkspaceImageSchemeHandler.scheme):\(remote); "
            + "connect-src \(origin); font-src 'none'; media-src 'none'; "
            + "frame-src 'none'; child-src 'none'; worker-src 'none'; object-src 'none'; "
            + "base-uri 'none'; form-action 'none'"
    }
}

/// 每个 document 独享一个 handler 和 origin；从不访问文件系统或网络。
final class AppAgentWorkspaceSchemeHandler: NSObject, WKURLSchemeHandler {
    static let scheme = "app-workspace"
    let actionIdentity = NSObject()
    let documentID = UUID().uuidString.lowercased()
    let documentURL: URL
    private var resources: [String: Data]
    private let policy: String

    init(content: AppAgentWorkspaceH5Content, remoteImages: Bool = false) {
        documentURL = URL(string: "\(Self.scheme)://\(documentID)/index.html")!
        let origin = "\(Self.scheme)://\(documentID)"
        policy = AppAgentWorkspacePolicy.contentSecurityPolicy(origin: origin, remoteImages: remoteImages)
        let background = content.hasSlot ? "transparent" : "#ffffff"
        let prefix = """
        <!doctype html><html><head><meta charset="utf-8">
        <meta http-equiv="Content-Security-Policy" content="\(Self.escapedPolicy(policy))">
        <meta name="viewport" content="width=device-width, initial-scale=1, maximum-scale=1, user-scalable=no, viewport-fit=cover">
        <style>
        html, body {
            background: \(background); min-height: 100%;
        }
        \(AppAgentWorkspaceControls.styleSheet)
        \(AppAgentWorkspaceSheet.styleSheet(reservingTopControl: true, hasSlot: content.hasSlot))
        </style></head>
        """
        resources = content.resources.mapValues { text in
            Data(text.utf8)
        }
        resources["index.html"] = Data((prefix + content.html + "</html>").utf8)
        super.init()
    }

    func invalidate() {
        resources.removeAll()
    }

    func webView(_ webView: WKWebView, start urlSchemeTask: WKURLSchemeTask) {
        guard let url = urlSchemeTask.request.url,
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.scheme == Self.scheme, components.host == documentID,
              components.user == nil, components.password == nil, components.port == nil,
              components.query == nil, components.fragment == nil,
              urlSchemeTask.request.httpMethod == "GET",
              components.percentEncodedPath.hasPrefix("/") else {
            urlSchemeTask.didFailWithError(URLError(.noPermissionsToReadFile))
            return
        }
        let path = String(components.percentEncodedPath.dropFirst())
        guard SessionWorkspaceLimits.isValidPath(path),
              url.absoluteString == "\(Self.scheme)://\(documentID)/\(path)",
              let data = resources[path],
              let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                                             headerFields: [
                                                "Content-Type": "\(AppAgentWorkspaceH5Content.mimeType(path)); charset=utf-8",
                                                "Content-Security-Policy": policy,
                                                "X-Content-Type-Options": "nosniff",
                                                "Cache-Control": "no-store",
                                                "Referrer-Policy": "no-referrer"
                                             ]) else {
            urlSchemeTask.didFailWithError(URLError(.resourceUnavailable))
            return
        }
        urlSchemeTask.didReceive(response)
        urlSchemeTask.didReceive(data)
        urlSchemeTask.didFinish()
    }

    func webView(_ webView: WKWebView, stop urlSchemeTask: WKURLSchemeTask) {
        // start 同步完成，没有异步任务或文件句柄需要取消。
    }

    private static func escapedPolicy(_ policy: String) -> String {
        AppAgentWorkspaceH5Content.escape(policy)
    }
}

/// A page may display a host-provided image by name. No file path or remote URL is accepted.
@MainActor
public final class AppAgentWorkspaceImageSchemeHandler: NSObject, WKURLSchemeHandler {
    public nonisolated static let scheme = "app-host-image"
    // The symbol probe and its CSS mask request the same immutable PNG.
    private let symbols = NSCache<NSString, NSData>()
    private let resolve: @MainActor (String) async -> Data?
    private var pending: [ObjectIdentifier: Task<Void, Never>] = [:]

    public init(resolve: @escaping @MainActor (String) async -> Data?) {
        self.resolve = resolve
        symbols.countLimit = 64
        symbols.totalCostLimit = 2 * 1024 * 1024
    }

    private func symbolPNG(_ name: String) -> Data? {
        if let cached = symbols.object(forKey: name as NSString) {
            return cached as Data
        }
        guard let png = AppAgentWorkspaceControls.symbolPNG(name) else {
            return nil
        }
        symbols.setObject(png as NSData, forKey: name as NSString, cost: png.count)
        return png
    }

    public func webView(_ webView: WKWebView, start urlSchemeTask: WKURLSchemeTask) {
        guard let url = urlSchemeTask.request.url, urlSchemeTask.request.httpMethod == "GET" else {
            urlSchemeTask.didFailWithError(URLError(.badURL))
            return
        }
        let name = url.lastPathComponent
        let symbol = url.host == "symbol"
        let prefix = symbol ? "://symbol/" : "://asset/"
        guard !name.isEmpty, name.utf8.count <= 64, name.utf8.allSatisfy({ byte in
            (97...122).contains(byte) || (48...57).contains(byte) || byte == 45 || (symbol && byte == 46)
        }), url.absoluteString == Self.scheme + prefix + name else {
            urlSchemeTask.didFailWithError(URLError(.unsupportedURL))
            return
        }
        let key = ObjectIdentifier(urlSchemeTask)
        pending[key] = Task { [weak self] in
            let data = symbol ? self?.symbolPNG(name) : await self?.resolve(name)
            guard self?.pending.removeValue(forKey: key) != nil, !Task.isCancelled else {
                return
            }
            var headers = ["Content-Type": "image/png", "Cache-Control": "no-store"]
            if symbol {
                headers["Access-Control-Allow-Origin"] = "*"
            }
            guard let data, !data.isEmpty, data.count <= 512 * 1024,
                  let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                       headerFields: headers) else {
                urlSchemeTask.didFailWithError(URLError(.resourceUnavailable))
                return
            }
            urlSchemeTask.didReceive(response)
            urlSchemeTask.didReceive(data)
            urlSchemeTask.didFinish()
        }
    }

    public func webView(_ webView: WKWebView, stop urlSchemeTask: WKURLSchemeTask) {
        pending.removeValue(forKey: ObjectIdentifier(urlSchemeTask))?.cancel()
    }
}

#endif
