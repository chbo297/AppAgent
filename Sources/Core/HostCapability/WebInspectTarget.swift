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

    // Rank explicit markup and clock text, without guessing what the time means.
    static let salientTextJS = #"""
    function salientText(el, text) {
        if (!el || !text || text.length > 180) return false;
        if (/(?:^|[^0-9])(?:[01]?[0-9]|2[0-3])[:：][0-5][0-9](?![0-9])/.test(text)) return true;
        if (el.closest('h1,h2,h3,h4,address,time,[role="heading"],[itemprop~="name"],[itemprop~="address"],[itemprop~="streetAddress"],[itemprop~="openingHours"]')) return true;
        return /(?:^|[-_ ])(?:title|name|addr|address|hours|openingHours|shopTime)(?:$|[-_ ])/i.test(el.getAttribute('class') || '');
    }

"""#

    struct VisibleText: Decodable {
        let texts: [String]
        let outside: [String]
        let important: [Int]
        let outsideImportant: [Int]
        let truncated: Bool
    }

    /// One isolated, read-only pass per visible container. Ignore form values and
    /// hidden descendants. Restrict the CSS viewport to the native clipping rectangle.
    @MainActor
    func visibleText(in view: WKWebView, rect: CGRect, context: HostInspectionContext) async throws -> VisibleText {
        let id = Self.identity(for: view)
        let before = WebInspectTarget(view, id: id, context: context, environment: environment)
        let bounds = view.bounds
        guard before.isVisible, !before.isLoading, !bounds.isEmpty else {
            throw WebInspectError.targetUnavailable
        }
        let clip = [(rect.minX - bounds.minX) / bounds.width, (rect.minY - bounds.minY) / bounds.height,
                    (rect.maxX - bounds.minX) / bounds.width, (rect.maxY - bounds.minY) / bounds.height]
        let script = #"""
        (() => {
          const [x,y,r,b] = \#(clip);
          \#(Self.salientTextJS)
          const texts = [], outside = [], range = document.createRange();
          function collect(values) {
            const sorted = values.filter(v => v.priority).concat(values.filter(v => !v.priority))
                .slice(0,160).sort((a,b) => a.index - b.index);
            return [sorted.map(v => v.text), sorted.flatMap((v,i) => v.priority ? [i] : [])];
          }
          let budget = 4000, truncated = false;
          function add(text, visible, state, el) {
            const values = visible ? texts : outside;
            if (text.length > 768) { truncated = true; return; }
            text = text.trim().replace(/\s+/g,' ');
            if (!text) return;
            const priority = !!state || salientText(el,text);
            if (values.length >= 160) {
              truncated = true;
              if (!priority || values.length >= 320) return;
            }
            values.push({text:state + text,priority,index:values.length});
          }
          function walk(node, left, top, right, bottom, opacity, state) {
            if (--budget < 0) { truncated = true; return; }
            function intersects(box) {
              return box.width && box.height && left < right && top < bottom &&
                box.right > left && box.bottom > top && box.left < right && box.top < bottom;
            }
            if (node.nodeType === Node.TEXT_NODE) {
              if (!node.data.trim()) return;
              range.selectNodeContents(node);
              const boxes = range.getClientRects();
              if (boxes.length) add(node.data, Array.from(boxes).some(intersects), state, node.parentElement);
              return;
            }
            if (node.nodeType !== Node.ELEMENT_NODE || node.isContentEditable ||
                node.matches('input,textarea,script,style,noscript,template,iframe,[hidden],[aria-hidden="true"]')) return;
            const css = getComputedStyle(node);
            opacity *= +css.opacity;
            if (css.display === 'none' || css.visibility !== 'visible' || opacity <= .01 ||
                css.webkitTextSecurity && css.webkitTextSecurity !== 'none') return;
            if (node.tagName === 'IMG' && node.alt && node.getClientRects().length) {
              add(node.alt, intersects(node.getBoundingClientRect()), '[image] ', node);
            }
            if (node.tagName === 'SELECT') {
              const visible = intersects(node.getBoundingClientRect());
              for (const option of node.selectedOptions) add(option.label, visible, '[selected] ');
              return;
            }
            const selected = node.getAttribute('aria-selected') ?? node.getAttribute('aria-checked');
            if (selected === 'true') state = '[selected] ';
            if (selected === 'false') state = '[unselected] ';
            if (css.overflowX !== 'visible' || css.overflowY !== 'visible') {
              const box = node.getBoundingClientRect();
              if (css.overflowX !== 'visible') { left = Math.max(left,box.left); right = Math.min(right,box.right); }
              if (css.overflowY !== 'visible') { top = Math.max(top,box.top); bottom = Math.min(bottom,box.bottom); }
            }
            for (const child of node.childNodes) {
              walk(child, left, top, right, bottom, opacity, state);
              if (budget < 0 || (texts.length >= 320 && outside.length >= 320)) { truncated = true; break; }
            }
          }
          if (document.body) walk(document.body, x*innerWidth, y*innerHeight, r*innerWidth, b*innerHeight, 1, '');
          const [inside,important] = collect(texts);
          const [offscreen,outsideImportant] = collect(outside);
          return JSON.stringify({texts:inside,outside:offscreen,important,outsideImportant,truncated});
        })()
        """#
        let text = try await boundedDOMRead {
            try self.validatePage(before)
            switch await self.evaluate(script, on: view, pageWorld: false) {
            case .value(let text): return text
            case .failure: throw WebInspectError.targetUnavailable
            }
        }
        try validatePage(before)
        guard bounds == view.bounds else {
            throw WebInspectError.pageChanged
        }
        return try JSONDecoder().decode(VisibleText.self, from: Data(text.utf8))
    }
}
#endif
