#if canImport(UIKit) && canImport(WebKit)
import UIKit
import WebKit

extension DefaultWebInspectProvider {
    private struct Position: Decodable {
        let x: Double
        let y: Double
        let width: Double
        let height: Double
    }

    /// The first pass may scroll. Recheck the same page, native hit and DOM target before dispatch.
    @MainActor
    public func interact(_ action: WebElementAction, webviewId: String?, path: String, ref: String,
                         context: HostInspectionContext) async -> String {
        do {
            guard !Task.isCancelled, !path.isEmpty, !ref.isEmpty,
                  let view = try resolveTarget(webviewId, context: context) else {
                return WebInspectError.targetUnavailable.localizedDescription
            }
            let id = Self.identity(for: view)
            guard let root = environment.root(for: view, context: context) else {
                throw WebInspectError.targetUnavailable
            }
            let geometry = HostViewGeometry(view, in: root, scope: context.scope)
            guard geometry.inViewport || (webviewId != nil && !geometry.reveal.isEmpty) else {
                throw WebInspectError.targetUnavailable
            }
            let page = WebInspectTarget(view, id: id, context: context, environment: environment)
            guard !page.isLoading else {
                return WebInspectError.pageChanged.localizedDescription
            }
            let args = Self.jsString(path) + "," + Self.jsString(ref) + "," + Self.jsString(action.rawValue)
            // A screen-external WKWebView may defer its own layout. Match without scrolling,
            // reveal its native container, then recheck the same DOM node before any DOM action.
            if !geometry.inViewport {
                let probe = Self.highlightScript(Self.interactionJS + "return A.interact(\(args), 'probe');")
                guard case .value(let match) = await evaluate(probe, on: view, pageWorld: false) else {
                    throw WebInspectError.targetUnavailable
                }
                guard match == "matched" else {
                    return match
                }
                try scroll(view.bounds, in: view, page: page, root: root, context: context)
                try await waitForWebLayout(view, page: page, context: context)
            }
            let prepare = Self.highlightScript(Self.interactionJS + "return A.interact(\(args), null);")
            var result = await evaluate(prepare, on: view, pageWorld: false)
            if case .value("scrolled") = result {
                try await waitForWebLayout(view, page: page, context: context)
                let measure = Self.highlightScript(Self.interactionJS + "return A.interact(\(args), 'measure');")
                result = await evaluate(measure, on: view, pageWorld: false)
            }
            guard case .value(let box) = result else {
                return "JS error: could not locate the element."
            }
            if WebInspectError.providerFailure(box) != nil {
                return box
            }
            guard let position = try? JSONDecoder().decode(Position.self, from: Data(box.utf8)) else {
                return "JS error: invalid element position."
            }
            try reveal(position, in: view, page: page, root: root, context: context)
            let commit = Self.highlightScript(Self.interactionJS + "return A.interact(\(args), \(Self.jsString(box)));")
            guard !Task.isCancelled else {
                return "Inspection denied: cancelled."
            }
            let receipt = await evaluate(commit, on: view, pageWorld: false)
            guard case .value(let text) = receipt, environment.includes(view, context: context), !Task.isCancelled else {
                return "Failed to confirm web action. Outcome unknown."
            }
            return text
        } catch let error as WebInspectError {
            return WebInspectError.providerFailure(error.localizedDescription) == nil
                ? "Inspection denied: \(error.localizedDescription)" : error.localizedDescription
        } catch {
            return "Inspection denied: \(error.localizedDescription)"
        }
    }

    /// UIKit and WebKit commit scrolling separately. Only remeasure after a scroll, never replay a click.
    @MainActor
    private func waitForWebLayout(_ view: WKWebView, page: WebInspectTarget, context: HostInspectionContext) async throws {
        try await Task.sleep(nanoseconds: 40_000_000)
        let current = WebInspectTarget(view, id: page.id, context: context, environment: environment)
        guard current.isVisible, page.isSamePage(as: current) else {
            throw WebInspectError.pageChanged
        }
    }

    @MainActor
    private func reveal(_ position: Position, in view: WKWebView, page: WebInspectTarget,
                        root: UIView, context: HostInspectionContext) throws {
        let inset = view.scrollView.adjustedContentInset
        let width = view.bounds.width - inset.left - inset.right
        let box = CGRect(x: view.bounds.minX + inset.left + position.x * width,
                         y: view.bounds.minY + inset.top + position.y * width,
                         width: position.width * width, height: position.height * width)
        let point = CGPoint(x: box.midX, y: box.midY)
        try scroll(box, in: view, page: page, root: root, context: context)
        let hitPoint = view.convert(point, to: root)
        guard let visible = WebInspectVisibility.visibleRect(view, context: context, environment: environment),
              visible.contains(point), let hit = root.hitTest(hitPoint, with: nil),
              hit === view || hit.isDescendant(of: view.scrollView) else {
            throw WebInspectError.provider("A native view blocks the target.")
        }
    }

    @MainActor
    private func scroll(_ box: CGRect, in view: WKWebView, page: WebInspectTarget,
                        root: UIView, context: HostInspectionContext) throws {
        try Task.checkCancellation()
        guard environment.root(for: view, context: context) === root,
              page.isSamePage(as: WebInspectTarget(view, id: page.id, context: context, environment: environment)) else {
            throw WebInspectError.pageChanged
        }
        let center = CGRect(x: box.midX - 1, y: box.midY - 1, width: 2, height: 2)
        let geometry = HostViewGeometry(view, in: root, target: center, scope: context.scope)
        for step in geometry.reveal {
            let scroll = step.view
            guard !Task.isCancelled, view.isDescendant(of: scroll), !scroll.isDragging,
                  !scroll.isDecelerating, scroll.isScrollEnabled else {
                throw WebInspectError.pageChanged
            }
            let target = box.width > scroll.bounds.width || box.height > scroll.bounds.height ? center : box
            scroll.scrollRectToVisible(view.convert(target, to: scroll), animated: false)
            scroll.layoutIfNeeded()
        }
        guard geometry.reveal.isEmpty || page.isSamePage(
            as: WebInspectTarget(view, id: page.id, context: context, environment: environment)
        ) else {
            throw WebInspectError.pageChanged
        }
    }

    private static let interactionJS = #"""
A.interact = function (path, ref, action, expected) {
    const el = A.node(path);
    function validate() {
        if (!el || el.nodeType !== 1 || !el.isConnected || A.path(el) !== path ||
            globalThis.__agentNodeIds?.get(el) !== ref ||
            globalThis.__agentActionStates?.get(el) !== A.actionState(el)) {
            throw new Error('stale ref or changed control');
        }
        if (action === 'click') {
            if (typeof el.click !== 'function') throw new Error('not an HTML control');
            for (let p = el; p; p = A.parent(p)) {
                if (p.matches(':disabled,[inert],[aria-disabled="true"],[hidden]')) throw new Error('disabled or hidden');
            }
        }
    }
    validate();
    if (expected === null || expected === 'probe') {
        try {
            const box = A.geometry(el);
            return expected === 'probe' ? 'matched' : JSON.stringify(box);
        } catch (error) {
            if (!error.message.includes('outside the visible viewport')) throw error;
            if (expected === 'probe') return 'matched';
            el.scrollIntoView({block:'center', inline:'nearest', behavior:'instant'});
            return 'scrolled';
        }
    }
    const box = A.geometry(el);
    if (expected === 'measure') return JSON.stringify(box);
    if (JSON.stringify(box) !== expected) throw new Error('element moved before click');
    const vp = window.visualViewport;
    const width = vp ? vp.width : window.innerWidth;
    let x = (vp ? vp.offsetLeft : 0) + (box.x + box.width / 2) * width;
    let y = (vp ? vp.offsetTop : 0) + (box.y + box.height / 2) * width;
    let hit = document.elementFromPoint(x, y);
    while (hit && hit !== el && !el.contains(hit)) {
        if (hit.shadowRoot?.elementFromPoint) {
            const next = hit.shadowRoot.elementFromPoint(x, y);
            if (next === hit) break;
            hit = next;
        } else if (hit.contentDocument) {
            const r = hit.getBoundingClientRect(), cs = hit.ownerDocument.defaultView.getComputedStyle(hit);
            x = (x - r.left) * hit.offsetWidth / r.width - hit.clientLeft - parseFloat(cs.paddingLeft);
            y = (y - r.top) * hit.offsetHeight / r.height - hit.clientTop - parseFloat(cs.paddingTop);
            hit = hit.contentDocument.elementFromPoint(x, y);
        } else break;
    }
    if (!hit || !el.contains(hit)) throw new Error('target is covered or does not receive pointer events');
    if (action === 'scroll_into_view') return JSON.stringify({visible:true});
    // Consume before calling into page handlers, even if a handler navigates or throws.
    globalThis.__agentNodeIds.delete(el);
    globalThis.__agentActionStates.delete(el);
    el.click();
    return JSON.stringify({dispatched:true, outcome:'unverified'});
};
"""#
}
#endif
