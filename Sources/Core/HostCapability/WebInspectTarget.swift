#if canImport(UIKit) && canImport(WebKit)
import UIKit
import WebKit

/// A point-in-time description, not a reusable grant. Raw URLs stay in host code.
@MainActor
public struct WebInspectTarget {
    public let id: String
    public let title: String?
    public let url: URL?
    public let containerType: String
    public let isVisible: Bool
    public let isLoading: Bool
    public let estimatedProgress: Double
    fileprivate let context: HostInspectionContext
    private weak var view: WKWebView?
    private let item: WKBackForwardListItem?

    init(_ view: WKWebView, id: String, context: HostInspectionContext, environment: WebInspectEnvironment) {
        self.view = view
        self.id = id
        self.context = context
        item = view.backForwardList.currentItem
        title = view.title
        url = view.url
        containerType = String(describing: type(of: view))
        isVisible = WebInspectVisibility.isVisible(view, context: context, environment: environment)
        isLoading = view.isLoading
        estimatedProgress = view.estimatedProgress
    }

    /// A host with a stronger document identifier should check it as well.
    public func isSamePage(as other: WebInspectTarget) -> Bool {
        view != nil && view === other.view && id == other.id && context == other.context
            && url == other.url && item === other.item && !isLoading && !other.isLoading
    }
}

extension DefaultWebInspectProvider {
    /// Only the specified, currently visible target. Never substitute a default page.
    /// Read host metadata synchronously. Do not store the view across suspension points.
    @MainActor
    public func withVisibleTarget<T>(
        webviewId: String, context: HostInspectionContext,
        _ read: (WebInspectTarget, WKWebView) throws -> T
    ) throws -> T {
        try Task.checkCancellation()
        guard let view = try resolveTarget(webviewId, context: context) else {
            throw WebInspectError.targetUnavailable
        }
        let target = WebInspectTarget(view, id: webviewId, context: context, environment: environment)
        guard target.isVisible else {
            throw WebInspectError.targetUnavailable
        }
        return try read(target, view)
    }

    /// The host-facing read uses the same isolated DOM script as app_web_inspect.
    @MainActor
    public func domSummary(for target: WebInspectTarget, maxNodes: Int = 120) async throws -> String {
        let text = try await boundedDOMRead {
            try self.validatePage(target)
            return try await self.checkedSummary(target, maxNodes: maxNodes)
        }
        try validatePage(target)
        return text
    }

    @MainActor
    private func validatePage(_ target: WebInspectTarget) throws {
        try withVisibleTarget(webviewId: target.id, context: target.context) { current, _ in
            guard target.isSamePage(as: current) else {
                throw WebInspectError.pageChanged
            }
        }
    }

    @MainActor
    private func checkedSummary(_ target: WebInspectTarget, maxNodes: Int) async throws -> String {
        let text = await domSummary(webviewId: target.id, path: nil,
                                    maxNodes: max(10, min(maxNodes, 1000)), context: target.context)
        if let failure = WebInspectError.providerFailure(text) {
            throw failure
        }
        return text
    }

    /// WebKit may finish after cancellation. Keep the slot until its callback drains,
    /// but never make the caller wait for a late callback or deliver its stale result.
    @MainActor
    func boundedDOMRead(timeoutNanoseconds: UInt64 = 3_000_000_000,
                        _ read: @escaping @MainActor () async throws -> String) async throws -> String {
        try Task.checkCancellation()
        guard !domReadInFlight else {
            throw WebInspectError.busy
        }
        domReadInFlight = true
        let (stream, continuation) = AsyncThrowingStream<String, Error>.makeStream()
        let worker = Task { @MainActor in
            defer {
                domReadInFlight = false
            }
            do {
                try Task.checkCancellation()
                continuation.yield(try await read())
                continuation.finish()
            } catch {
                continuation.finish(throwing: error)
            }
        }
        let timer = Task {
            try await Task.sleep(nanoseconds: timeoutNanoseconds)
            continuation.finish(throwing: WebInspectError.timeout)
        }
        defer {
            timer.cancel()
            worker.cancel()
        }
        var iterator = stream.makeAsyncIterator()
        guard let text = try await iterator.next() else {
            throw CancellationError()
        }
        try Task.checkCancellation()
        return text
    }
}
#endif
