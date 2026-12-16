#if canImport(WebKit)
import Foundation
import WebKit

/// Replays page-local actions on a disposable copy. No message is forwarded to the session or host.
@MainActor
final class AppAgentWorkspaceVerifier: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
    private let handler: AppAgentWorkspaceSchemeHandler
    private let web: WKWebView
    private let arguments: [String: Any]
    private var completion: CheckedContinuation<JSONValue, Error>?
    private var deadline: Task<Void, Never>?
    private var started = false
    private var checkingActions = false
    private var skippedDuringLoad: Set<String> = []

    static func run(workspace: SessionWorkspace, layout: [String: Any], steps: [JSONValue]) async throws -> JSONValue {
        guard workspace.h5.isShown, !(workspace.h5.files["index.html"] ?? "").isEmpty else {
            throw AppAgentWorkspaceH5Error.invalid("verify needs a visible H5 page")
        }
        let verifier = try AppAgentWorkspaceVerifier(workspace: workspace, layout: layout, steps: steps)
        return try await verifier.replay()
    }

    private init(workspace: SessionWorkspace, layout: [String: Any], steps: [JSONValue]) throws {
        let content = try AppAgentWorkspaceH5Content(workspace: workspace, fallbackTitle: "")
        handler = AppAgentWorkspaceSchemeHandler(content: content)
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        configuration.setURLSchemeHandler(handler, forURLScheme: AppAgentWorkspaceSchemeHandler.scheme)
        configuration.userContentController.addUserScript(WKUserScript(
            source: try AppAgentWorkspaceBridgeScript.source(documentID: handler.documentID, state: workspace.h5.state),
            injectionTime: .atDocumentStart, forMainFrameOnly: true))
        guard let width = layout["width"] as? NSNumber, let height = layout["height"] as? NSNumber,
              width.doubleValue > 0, height.doubleValue > 0 else {
            throw AppAgentWorkspaceH5Error.invalid("Workspace viewport unavailable")
        }
        web = WKWebView(frame: CGRect(x: 0, y: 0, width: width.doubleValue, height: height.doubleValue),
                        configuration: configuration)
        arguments = ["steps": try JSONSerialization.jsonObject(with: JSONEncoder().encode(steps)), "layout": layout]
        super.init()
    }

    private func replay() async throws -> JSONValue {
        try Task.checkCancellation()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                completion = continuation
                web.configuration.userContentController.add(self, name: AppAgentWorkspaceBridgeScript.messageHandlerName)
                web.navigationDelegate = self
                deadline = Task {
                    try? await Task.sleep(nanoseconds: 12_000_000_000)
                    if !Task.isCancelled {
                        finish(.failure(AppAgentWorkspaceH5Error.invalid("Workspace verification timed out")))
                    }
                }
                web.load(URLRequest(url: handler.documentURL))
            }
        } onCancel: {
            Task { @MainActor in
                self.finish(.failure(CancellationError()))
            }
        }
    }

    private func finish(_ result: Result<JSONValue, Error>) {
        guard let completion else {
            return
        }
        self.completion = nil
        deadline?.cancel()
        deadline = nil
        web.navigationDelegate = nil
        web.configuration.userContentController.removeScriptMessageHandler(forName: AppAgentWorkspaceBridgeScript.messageHandlerName)
        web.stopLoading()
        handler.invalidate()
        completion.resume(with: result)
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
        if !started, navigationAction.request.url == handler.documentURL, navigationAction.targetFrame?.isMainFrame == true {
            started = true
            decisionHandler(.allow)
        } else {
            decisionHandler(.cancel)
            finish(.failure(AppAgentWorkspaceH5Error.invalid("Navigation requires a separate device check")))
        }
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let body = message.body as? [String: Any], let type = body["type"] as? String else {
            return
        }
        switch type {
        case "invoke", "send", "slotCommand", "switchView", "setDisplayState":
            if checkingActions {
                finish(.failure(AppAgentWorkspaceH5Error.invalid("Native action (\(type)) was not executed; verify on device")))
            } else {
                skippedDuringLoad.insert(type)
                if let callID = body["callID"] as? Int {
                    web.callAsyncJavaScript("window.__appAgentInvokeResult(id, {ok:false, error:'Verification copy'})",
                                            arguments: ["id": callID], in: nil, in: .page, completionHandler: nil)
                }
            }
        case "error":
            finish(.failure(AppAgentWorkspaceH5Error.invalid(body["message"] as? String ?? "Page script error")))
        default:
            break
        }
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        finish(.failure(error))
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        finish(.failure(error))
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        finish(.failure(AppAgentWorkspaceH5Error.invalid("Verification WebKit process terminated")))
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        checkingActions = true
        web.callAsyncJavaScript(Self.replayScript, arguments: arguments, in: nil, in: .page) { result in
            self.finish(Result {
                let raw = try result.get()
                let data = try JSONSerialization.data(withJSONObject: raw)
                var report = try JSONDecoder().decode([String: JSONValue].self, from: data)
                if !self.skippedDuringLoad.isEmpty {
                    report["skippedNativeDuringLoad"] = .array(self.skippedDuringLoad.sorted().map(JSONValue.string))
                }
                return .object(report)
            })
        }
    }

    private static let replayScript = """
        window.__appAgentWorkspaceLayout(layout);
        const pause = ms => new Promise(resolve => setTimeout(resolve, ms));
        const results = [];
        function select(selector) {
            if (typeof selector !== "string" || !selector.trim()) {
                throw Error("CSS selector required");
            }
            const matches = document.querySelectorAll(selector);
            if (matches.length > 1) {
                throw Error("Ambiguous selector: " + selector);
            }
            return matches[0];
        }
        function visiblePoint(node) {
            if (!node || !node.getClientRects().length) {
                return null;
            }
            const rect = node.getBoundingClientRect();
            let left = Math.max(0, rect.left), right = Math.min(innerWidth, rect.right);
            let top = Math.max(0, rect.top), bottom = Math.min(innerHeight, rect.bottom);
            if (getComputedStyle(node).visibility !== "visible") {
                return null;
            }
            for (let el = node; el; el = el.parentElement) {
                if (el !== node && el.matches("details:not([open])") && !el.querySelector(":scope > summary")?.contains(node)) {
                    return null;
                }
                const style = getComputedStyle(el);
                if (style.display === "none" || (el !== node && style.contentVisibility === "hidden") || Number(style.opacity) === 0) {
                    return null;
                }
                if (el === node) {
                    continue;
                }
                const clip = el.getBoundingClientRect();
                if (style.overflowY !== "visible") {
                    top = Math.max(top, clip.top);
                    bottom = Math.min(bottom, clip.bottom);
                }
                if (style.overflowX !== "visible") {
                    left = Math.max(left, clip.left);
                    right = Math.min(right, clip.right);
                }
            }
            if (right <= left || bottom <= top) {
                return null;
            }
            return {
                x: (left + right) / 2,
                y: (top + bottom) / 2
            };
        }
        function read(step) {
            const node = select(step.observe ?? step.target);
            if (step.property === "visible") {
                return visiblePoint(node) !== null;
            }
            if (!node) {
                return null;
            }
            switch (step.property) {
            case "text": return node.innerText?.trim().slice(0, 512) ?? null;
            case "height": return Math.round(node.getBoundingClientRect().height);
            case "value": case "checked": case "open": return node[step.property] ?? null;
            case "aria-selected": case "aria-expanded": return node.getAttribute(step.property);
            default: throw Error("Unsupported observed property");
            }
        }
        function act(step) {
            const node = select(step.target);
            const point = visiblePoint(node);
            if (!point) {
                throw Error("Target missing or outside viewport");
            }
            const x = point.x;
            const y = point.y;
            const hit = document.elementFromPoint(x, y);
            if (!hit || !node.contains(hit) || hit.closest(":disabled,[inert]")) {
                throw Error("Target blocked or disabled");
            }
            function pointer(type, pos) {
                if (typeof PointerEvent === "function") {
                    hit.dispatchEvent(new PointerEvent(type, {
                        pointerId: 1, pointerType: "touch", isPrimary: true, clientX: x, clientY: pos,
                        buttons: type === "pointerup" ? 0 : 1, bubbles: true, cancelable: true
                    }));
                }
            }
            switch (step.action) {
            case "tap":
                pointer("pointerdown", y);
                pointer("pointerup", y);
                hit.dispatchEvent(new MouseEvent("click", {bubbles: true, cancelable: true, clientX: x, clientY: y}));
                return;
            case "input":
                if (!node.matches("input,textarea") || node.readOnly || typeof step.value !== "string") {
                    throw Error("Editable input and value required");
                }
                node.value = step.value;
                node.dispatchEvent(new Event("input", {bubbles: true}));
                node.dispatchEvent(new Event("change", {bubbles: true}));
                return;
            case "dragUp": case "dragDown":
                const end = Math.max(1, Math.min(innerHeight - 1, y + (step.action === "dragUp" ? -80 : 80)));
                for (const [type, pos] of [["touchstart", y], ["touchmove", (y + end) / 2], ["touchmove", end], ["touchend", end]]) {
                    pointer(type === "touchstart" ? "pointerdown" : type === "touchend" ? "pointerup" : "pointermove", pos);
                    const event = new Event(type, {bubbles: true, cancelable: true});
                    const point = {identifier: 1, target: hit, clientX: x, clientY: pos, pageX: x + scrollX, pageY: pos + scrollY};
                    Object.assign(event, {touches: type === "touchend" ? [] : [point], changedTouches: [point]});
                    hit.dispatchEvent(event);
                }
                return;
            default: throw Error("Unsupported action");
            }
        }
        function matches(step, before, after) {
            if (after === null || before === after) {
                return false;
            }
            if ("equals" in step) {
                return after === step.equals;
            }
            if (step.change === "different") {
                return true;
            }
            if (typeof before !== "number" || typeof after !== "number") {
                return false;
            }
            return step.change === "increase" ? after > before : after < before;
        }
        for (const step of steps) {
            const result = {step: results.length + 1, passed: false};
            results.push(result);
            try {
                if (("equals" in step) === ("change" in step)
                    || ("change" in step && !["increase", "decrease", "different"].includes(step.change))) {
                    throw Error("Choose one expected value or change");
                }
                result.before = read(step);
                if (step.action === "assert") {
                    if (!("equals" in step)) {
                        throw Error("assert requires equals");
                    }
                    result.after = result.before;
                    result.passed = result.after !== null && result.after === step.equals;
                    if (!result.passed) {
                        throw Error("Expected state was not observed");
                    }
                    continue;
                }
                act(step);
                const until = Date.now() + 850;
                do {
                    await pause(40);
                    result.after = read(step);
                    result.passed = matches(step, result.before, result.after);
                } while (!result.passed && Date.now() < until);
                if (!result.passed) {
                    result.error = "Expected transition was not observed";
                }
            } catch (error) {
                result.error = String(error).slice(0, 256);
            }
            if (!result.passed) {
                break;
            }
        }
        return {scope: "isolated_workspace_dom", passed: results.every(step => step.passed), steps: results};
        """
}
#endif
