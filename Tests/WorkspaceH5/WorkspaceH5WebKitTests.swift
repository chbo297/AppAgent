import Foundation
import AppKit
import WebKit

// This harness exercises the four portable production helpers, not the UIKit controller's
// receiveBridgeMessage/store authorization gates. Do not duplicate those gates in a test fake.

/// Only captures the transport callbacks. All URL validation and response creation are production code.
final class H5SchemeTask: NSObject, WKURLSchemeTask {
    let request: URLRequest
    var events: [String] = []
    var response: HTTPURLResponse?
    var data = Data()
    var error: Error?

    init(_ url: URL, method: String = "GET") {
        var request = URLRequest(url: url)
        request.httpMethod = method
        self.request = request
    }

    func didReceive(_ response: URLResponse) {
        events.append("response")
        self.response = response as? HTTPURLResponse
    }

    func didReceive(_ data: Data) {
        events.append("data")
        self.data.append(data)
    }

    func didFinish() {
        events.append("finish")
    }

    func didFailWithError(_ error: Error) {
        events.append("error")
        self.error = error
    }
}

@MainActor
final class H5Browser: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
    let handler: AppAgentWorkspaceSchemeHandler
    let webView: WKWebView
    let window: NSWindow
    var messages: [[String: Any]] = []
    var navigationFinished = false
    var navigationError: Error?

    init(content: AppAgentWorkspaceH5Content, state: [String: String] = [:],
         images: AppAgentWorkspaceImageSchemeHandler? = nil) throws {
        handler = AppAgentWorkspaceSchemeHandler(content: content)
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.setURLSchemeHandler(handler, forURLScheme: AppAgentWorkspaceSchemeHandler.scheme)
        if let images {
            configuration.setURLSchemeHandler(images, forURLScheme: AppAgentWorkspaceImageSchemeHandler.scheme)
        }
        configuration.userContentController.addUserScript(WKUserScript(
            source: try AppAgentWorkspaceBridgeScript.source(documentID: handler.documentID, state: state),
            injectionTime: .atDocumentStart, forMainFrameOnly: true
        ))
        webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 400, height: 800), configuration: configuration)
        window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 400, height: 800),
            styleMask: .borderless,
            backing: .buffered,
            defer: false
        )
        window.contentView = webView
        super.init()
        configuration.userContentController.add(self, name: AppAgentWorkspaceBridgeScript.messageHandlerName)
        webView.navigationDelegate = self

        // A real window and AppKit event pumping are needed for requestAnimationFrame.
        window.orderFrontRegardless()
    }

    func close() {
        webView.stopLoading()
        webView.navigationDelegate = nil
        webView.configuration.userContentController.removeScriptMessageHandler(forName: AppAgentWorkspaceBridgeScript.messageHandlerName)
        handler.invalidate()
        window.orderOut(nil)
    }

    func load() throws {
        webView.load(URLRequest(url: handler.documentURL))
        try wait("WKWebView navigation", timeout: 15) {
            self.navigationFinished || self.navigationError != nil
        }
        if let navigationError {
            throw navigationError
        }
        try wait("bridge ready") {
            self.messages.contains {
                $0["type"] as? String == "ready"
            }
        }
    }

    func wait(_ description: String, timeout: TimeInterval = 5, until condition: () -> Bool) throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() && Date() < deadline {
            while let event = NSApplication.shared.nextEvent(
                matching: .any, until: Date(), inMode: .default, dequeue: true
            ) {
                NSApplication.shared.sendEvent(event)
            }
            NSApplication.shared.updateWindows()
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        try require(condition(), "timeout waiting for \(description)")
    }

    func evaluate(_ source: String) throws -> Any? {
        var done = false
        var result: Any?
        var failure: Error?
        webView.evaluateJavaScript(source) { value, error in
            result = value
            failure = error
            done = true
        }
        try wait("evaluateJavaScript") {
            done
        }
        if let failure {
            throw failure
        }
        return result
    }

    func assertJS(_ expression: String) throws {
        let result = try evaluate(expression)
        try require(result as? Bool == true, "JS returned \(String(describing: result)): \(expression)")
    }

    func waitForJS(_ expression: String) throws {
        try wait("JavaScript condition: \(expression)") {
            (try? self.evaluate(expression)) as? Bool == true
        }
    }

    func layout(epoch: Int = 7, active: Bool = true, hasSlot: Bool = true) throws {
        let data = try JSONSerialization.data(withJSONObject: [
            "epoch": epoch, "active": active, "hasSlot": hasSlot, "width": 400, "height": 800
        ])
        let json = String(decoding: data, as: UTF8.self)
        _ = try evaluate("window.__appAgentWorkspaceLayout(\(json)); null")
    }

    var glassMaterials: [String] {
        let items = messages(ofType: "glass").last?["items"] as? [[String: Any]]
        return items?.compactMap { $0["material"] as? String } ?? []
    }

    func messages(ofType type: String) -> [[String: Any]] {
        messages.filter {
            $0["type"] as? String == type
        }
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        if let body = message.body as? [String: Any] {
            messages.append(body)
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        navigationFinished = true
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        navigationError = error
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        navigationError = error
    }
}

@MainActor
extension H5Tests {
    /// 页面文件 + 插槽层开关拼成内容。html 是 index.html，resources 是其余文件。
    static func page(_ html: String = "<p>ok</p>", resources: [String: String] = [:], slot: Bool = false) throws
        -> AppAgentWorkspaceH5Content {
        var files = resources
        files["index.html"] = html
        return try content(files: files, slot: slot)
    }

    static func verify(_ html: String, steps: [[String: Any]], slot: Bool = false, viewport: Bool = false,
                       cacheKeys: [String: [String]] = [:], supportsAction: ((String) -> Bool)? = nil) throws -> JSONValue {
        let values = try JSONDecoder().decode([JSONValue].self, from: JSONSerialization.data(withJSONObject: steps))
        var result: Result<JSONValue, Error>?
        Task { @MainActor in
            do {
                var workspace = SessionWorkspace(h5: .init(files: ["index.html": html]))
                workspace.cacheKeys = cacheKeys
                if slot {
                    workspace.slots["canvas"] = .init(isShown: true)
                }
                let layout: [String: Any] = ["width": 400, "height": 800, "epoch": 1, "active": true, "hasSlot": slot,
                                            "prefersViewportSheet": viewport, "insets": ["top": 40, "bottom": 20]]
                result = .success(try await AppAgentWorkspaceVerifier.run(workspace: workspace, layout: layout, steps: values,
                                                                           supportsAction: supportsAction))
            } catch {
                result = .failure(error)
            }
        }
        let end = Date().addingTimeInterval(15)
        while result == nil && Date() < end {
            RunLoop.current.run(until: Date().addingTimeInterval(0.02))
        }
        guard let result else {
            throw AppAgentWorkspaceH5Error.invalid("Verification test timed out")
        }
        return try result.get()
    }

    static func webKitTests() {
        run("slot/anchor tracks CSS, clipping, removal and invalid declarations") {
            let browser = try H5Browser(content: page("""
                <section style="position:fixed;top:40px;left:20px;width:160px;height:90px;overflow:hidden">
                    <div id="box" data-appagent-slot="canvas" style="width:200px;height:120px"></div>
                </section>
                """, slot: true))
            defer {
                browser.close()
            }
            try browser.load()
            _ = try browser.evaluate("""
                window.__appAgentWorkspaceLayout({active:true, hasSlot:true, epoch:2, slot:"canvas",
                    binding:"current", supportsDOMAnchor:true, width:400, height:800}); null
                """)
            @MainActor func last() -> [String: Any] {
                browser.messages(ofType: "slotLayout").last ?? [:]
            }
            try browser.wait("initial clipped anchor") {
                last()["clip"] as? [Int] == [20, 40, 160, 90]
            }
            try require(last()["frame"] as? [Int] == [20, 40, 200, 120])
            try require(last()["binding"] as? String == "current")
            _ = try browser.evaluate("box.style.width='80px'; null")
            try browser.wait("resize") {
                last()["clip"] as? [Int] == [20, 40, 80, 90]
            }
            _ = try browser.evaluate("""
                window.__appAgentWorkspaceLayout({active:true, hasSlot:true, epoch:3, slot:"canvas",
                    binding:"rebound", supportsDOMAnchor:true, width:400, height:800}); null
                """)
            try browser.wait("same rectangle reported for the new binding") {
                last()["binding"] as? String == "rebound" && last()["epoch"] as? Int == 3
            }
            for (action, mode) in [("box.after(box.cloneNode())", "invalid"),
                                   ("document.querySelectorAll('[data-appagent-slot]')[1].remove()", "anchor"),
                                   ("box.hidden=true", "hidden"), ("box.dataset.appagentSlot='other'", "invalid"),
                                   ("box.remove()", "full")] {
                _ = try browser.evaluate(action + "; null")
                try browser.wait(mode) {
                    last()["mode"] as? String == mode
                }
            }
        }
        run("controls/system symbols, host isolation and optional tab behavior") {
            var requested: [String] = []
            let images = AppAgentWorkspaceImageSchemeHandler { name in
                requested.append(name)
                return AppAgentWorkspaceControls.symbolPNG("star")
            }
            let browser = try H5Browser(content: page("""
                <aa-icon id="logo" name="host:logo"></aa-icon>
                <aa-icon id="home" name="house.fill" size="26"></aa-icon>
                <aa-selection id="pill"><aa-label id="work" icon="briefcase">Work</aa-label></aa-selection>
                <aa-tabbar id="bar" style="border:1px solid">
                  <aa-tab id="first" icon="house" selected>Home</aa-tab>
                  <aa-tab id="second" icon="map">Explore</aa-tab>
                  <aa-tab id="third" disabled>More</aa-tab>
                  <aa-tab id="last"><span slot="icon">A</span>Custom</aa-tab>
                </aa-tabbar>
                """), images: images)
            defer {
                browser.close()
            }
            try browser.load()
            try browser.waitForJS("""
                [home,work.shadowRoot.querySelector('aa-icon'),first.shadowRoot.querySelector('aa-icon')]
                    .every(icon => icon?.shadowRoot.querySelector('i')?.style.webkitMaskImage)
                    && logo.shadowRoot.querySelector('img')?.naturalWidth > 0
                """)
            try require(requested == ["logo"])
            try browser.assertJS("""
                (() => {
                    const rect = el => el.getBoundingClientRect();
                    if (rect(home).width !== 26 || rect(pill).width <= rect(home).width) {
                        return false;
                    }
                    for (const w of [320,375,390,430]) {
                        bar.style.width = w+'px';
                        const a = rect(bar), b = rect(first);
                        if (b.top-a.top !== 4 || a.bottom-b.bottom !== 4 || b.left-a.left !== 4
                            || Math.abs(rect(last).width-b.width) > 0.1) {
                            return false;
                        }
                    }
                    bar.style.setProperty('--aa-icon-size','27px');
                    if (rect(first.shadowRoot.querySelector('aa-icon')).width !== 27) {
                        return false;
                    }
                    let changes = 0;
                    bar.onchange = () => changes++;
                    second.click();
                    third.click();
                    bar.setAttribute('manual','');
                    first.click();
                    bar.removeAttribute('manual');
                    first.onclick = event => event.preventDefault();
                    first.click();
                    return changes === 1 && second.getAttribute('aria-selected') === 'true'
                        && !first.hasAttribute('selected') && bar.querySelectorAll('[selected]').length === 1;
                })()
                """)
        }
        run("verify/selection geometry and glyph hints do not override successful assertions") {
            let report = try verify("""
                <nav style="display:flex;height:58px"><button style="height:52px;margin-top:1px" aria-current="page">▲</button>
                  <button>More</button></nav>
                <button>⌂ Home</button><button>▣ Work</button>
                <aa-icon name="not.a.real.symbol"></aa-icon>
                """, steps: [
                    ["action": "assert", "target": "[aria-current]", "property": "aria-current", "equals": "page"]
                ])
            let warnings = report.objectValue?["layoutWarnings"]?.arrayValue?.compactMap(\.stringValue) ?? []
            try require(report.objectValue?["passed"] == .bool(true), "\(report)")
            try require(warnings.contains {
                $0.contains("1/5px")
            } && warnings.filter {
                $0.contains("placeholder") && $0.contains("aa-icon") && !$0.contains("briefcase")
            }.count == 3 && warnings.contains {
                $0.contains("missing symbol")
            }, "\(report)")
        }
        run("verify/compact conflict dimensions use the checked state without duplicate warnings") {
            let report = try verify("""
                <style>
                  button { appearance:none; padding:0; border:0; box-sizing:border-box; width:80px; height:40px }
                  nav { display:flex } #other { margin-left:-12px }
                  #crop { display:block; overflow:hidden } #crop span { display:block; width:100px; height:60px }
                </style>
                <nav><button id="first" aria-current="page">One</button><button id="other">Two</button></nav>
                <button id="crop" onclick="this.style.width='90px';this.firstElementChild.textContent='Less'"><span>More</span></button>
                """, steps: [
                    ["action":"tap", "target":"#crop", "property":"text", "equals":"Less"]
                ])
            let hints = report.objectValue?["layoutWarnings"]?.arrayValue?.compactMap(\.stringValue) ?? []
            try require(report.objectValue?["passed"] == .bool(true) && hints.count == 3 &&
                        hints.contains {
                            $0.contains("overlaps another tab") && $0.contains("12×40px")
                        } &&
                        hints.contains {
                            $0.contains("clipped horizontally") && $0.contains("100 > 90px")
                        } &&
                        hints.contains {
                            $0.contains("clipped vertically") && $0.contains("60 > 40px")
                        }, "\(report)")
        }
        run("verify/failed observation identifies the selector and property without echoing input") {
            let report = try verify("<button id='open'>Open</button><div id='panel' hidden></div>", steps: [
                ["action": "assert", "target": "#open", "observe": "#panel", "property": "visible", "equals": true]
            ])
            let failure = report.objectValue?["steps"]?.arrayValue?.first?.objectValue
            try require(failure?["passed"] == .bool(false) && failure?["action"] == .string("assert") &&
                        failure?["selector"] == .string("#panel") && failure?["property"] == .string("visible") &&
                        failure?["after"] == .bool(false) && failure?["expected"] == .bool(true), "\(report)")
            let text = try verify("<b>Actual</b>", steps: [
                ["action": "assert", "target": "b", "property": "text", "equals": "private expected text"]
            ])
            try require(text.objectValue?["steps"]?.arrayValue?.first?.objectValue?["expected"] == nil)
        }
        run("verify/list mismatch reports position and counts without expected text") {
            let page = "<h2>One</h2><h2>Two</h2><h2>Three</h2>"
            for (values, hint) in [(["One", "Private", "Three"], "index 1"), (["One", "Two"], "expected 2, observed 3")] {
                let report = try verify(page, steps: [
                    ["action": "assert", "target": "h2", "property": "text", "equals": values]
                ])
                let failure = report.objectValue?["steps"]?.arrayValue?.first?.objectValue
                try require(failure?["passed"] == .bool(false) &&
                            failure?["error"]?.stringValue?.contains(hint) == true &&
                            !String(describing: report).contains("Private"), "\(report)")
            }
        }
        run("verify/peer icons align independently of optional text") {
            @MainActor func check(_ css: String, warning: Bool, explicit: Bool = true) throws {
                let report = try verify("""
                    <style>
                      section {display:flex}
                      button {appearance:none;width:90px;border:0;padding:0;font:14px/20px sans-serif}
                      span {display:grid;width:48px;height:48px;place-items:center;margin:auto}
                      small {display:block;line-height:20px}
                      \(css)
                    </style>
                    <section>
                      <button id="one"><span><aa-icon name="house"></aa-icon></span>One<small>More</small></button>
                      <button><span><aa-icon name="star" size="24"></aa-icon></span>Two</button>
                    </section>
                    """, steps: explicit ? [
                        ["action": "assert", "target": "#one", "property": "visible", "equals": true]
                    ] : [])
                let hints = report.objectValue?["layoutWarnings"]?.arrayValue?.compactMap(\.stringValue) ?? []
                try require(report.objectValue?["passed"] == .bool(true), "\(report)")
                let expected = warning ? ["Icon tops differ by 10px between #one and button Two."] : []
                try require(hints == expected, "\(css): \(report)")
            }

            try check("", warning: true, explicit: false)
            try check("section {display:grid;grid-template-columns:90px 90px}", warning: true)
            try check("button {display:flex;flex-direction:column;align-items:center}", warning: false)
            try check("button:last-child {padding-top:6px}", warning: false)
            try check("button:last-child span {transform:translateY(4px)}", warning: false)
            try check("button:last-child {visibility:hidden}", warning: false)
            try check("section {flex-wrap:wrap;width:100px} button {height:100px}", warning: false)
            try check("small {line-height:6px}", warning: false)
        }
        run("verify/peer artwork may use a text symbol alongside a native icon") {
            for (content, expected) in [("+", true), ("↗", true), ("42", false), ("Go", false)] {
                let report = try verify("""
                    <style>
                      section {display:flex}
                      button {appearance:none;width:90px;border:0;padding:0;font:14px/20px sans-serif}
                      span {display:flex;width:48px;height:48px;align-items:center;justify-content:center;margin:auto}
                      small {display:block;line-height:20px}
                    </style>
                    <section>
                      <button id="first"><span><aa-icon name="house"></aa-icon></span>One<small>More</small></button>
                      <button id="other"><span>\(content)</span>Two</button>
                    </section>
                    """, steps: [])
                let hints = report.objectValue?["layoutWarnings"]?.arrayValue?.compactMap(\.stringValue) ?? []
                try require(hints.contains("Icon tops differ by 10px between #first and #other.") == expected, "\(content): \(report)")
            }
        }
        run("verify/unsupported host calls are distinguished from device-only actions") {
            let report = try verify("""
                <script>hostApp.send('unregistered')</script>
                <button onclick="hostApp.send('native');this.textContent='Open'">Go</button>
                """, steps: [
                    ["action": "tap", "target": "button", "property": "text", "equals": "Open"]
                ]) { name in
                    name == "native"
                }
            try require(report.objectValue?["unsupportedActions"] == .array([.string("unregistered")])
                && report.objectValue?["requiresDevice"] == .array([.string("send")]), "\(report)")
        }
        run("verify/tab changes selection and keeps even insets") {
            let report = try verify("""
                <aa-tabbar><aa-tab selected>A</aa-tab><aa-tab id="next">B</aa-tab></aa-tabbar>
                """, steps: [
                    ["action": "tap", "target": "#next", "property": "aria-selected", "equals": "true"]
                ])
            try require(report.objectValue?["passed"] == .bool(true) && report.objectValue?["layoutWarnings"] == nil, "\(report)")
        }
        run("button/press keeps transparent padding and respects custom and disabled states") {
            let browser = try H5Browser(content: page("""
                <style>
                  #tile {
                      width:96px; border:none; background:transparent;
                  }
                  #tile span {
                      display:block; width:32px; height:32px; border-radius:50%; background:blue;
                  }
                  #custom:active {
                      opacity:.65;
                  }
                </style>
                <button id="tile"><span></span>Home</button>
                <button data-aa-button data-aa-material="plain" id="plain">Save</button>
                <aa-tab id="tab" selected>Map</aa-tab>
                <button id="custom">Custom</button>
                <button id="locked" data-aa-button disabled>Off</button>
                <button id="busy" aria-busy="true">Loading</button>
                <button id="native" data-aa-native-button>Glass</button>
                <div data-aa-floating data-aa-native-surface><button id="glassItem">Layer</button></div>
                <div data-aa-press="none"><button id="quiet">Quiet</button></div>
                """))
            defer {
                browser.close()
            }
            try browser.load()

            // Hold :active deterministically in this test document without dispatching a click.
            try browser.assertJS("""
                (() => {
                    const css = node => getComputedStyle(node);
                    const before = css(tab).backgroundColor;
                    const rules = Array.from(document.querySelectorAll('style'));
                    if (!rules.some(s => s.textContent.includes('-webkit-tap-highlight-color:transparent'))) {
                        return false;
                    }
                    for (const style of rules) {
                        style.textContent = style.textContent.replaceAll(':active', '[data-down]');
                    }
                    const controls = [tile,plain,tab,custom,locked,busy,native,glassItem,quiet];
                    controls.forEach(node => node.toggleAttribute('data-down', true));
                    const ok = [tile,plain,tab].every(node => css(node).opacity === '0.84') &&
                        css(tile).backgroundColor === 'rgba(0, 0, 0, 0)' && tile.offsetWidth === 96 &&
                        css(tab).backgroundColor === before && css(custom).opacity === '0.65' &&
                        css(locked).opacity === '0.45' && [busy,native,glassItem,quiet].every(node => css(node).opacity === '1');
                    controls.forEach(node => node.removeAttribute('data-down'));
                    return ok && css(tile).opacity === '1' && tab.hasAttribute('selected');
                })()
                """)
        }
        run("button/short icon syntax, custom content and adaptive sizing") {
            let browser = try H5Browser(content: page("""
                <button id="simple" data-aa-button icon="house">Home</button>
                <button id="solo" data-aa-button icon="star"></button>
                <button id="manual" data-aa-button icon="star"><aa-icon name="plus" size="25"></aa-icon>New</button>
                <button id="old" icon="house">Old</button>
                <button id="bound" data-aa-button data-aa-default-icon="house" style="font-size:13px">Home</button>
                <button id="stacked" data-aa-default-icon="star"><span style="font-size:38px"><aa-icon name="star"></aa-icon></span>Saved</button>
                <button id="surface" style="display:flex;font-size:12px" data-aa-default-icon="house"><aa-icon name="house"></aa-icon>Home</button>
                <button id="small" style="font-size:12px" data-aa-default-icon="star"><aa-icon name="plus" size="14"></aa-icon>Add</button>
                """))
            defer { browser.close() }
            try browser.load()
            try browser.waitForJS("simple.querySelector('aa-icon') && !!bound.querySelector('aa-icon')")
            try browser.assertJS("""
                simple.firstElementChild.getAttribute('name') === 'house' && simple.innerText === 'Home' &&
                solo.offsetWidth === 44 && solo.firstElementChild.offsetWidth === 22 &&
                manual.childElementCount === 1 && manual.firstElementChild.offsetWidth === 25 &&
                stacked.querySelector('aa-icon').offsetWidth === 38 &&
                surface.childElementCount === 1 && surface.firstElementChild.offsetWidth === 16 &&
                small.childElementCount === 1 && small.firstElementChild.offsetWidth === 14 &&
                old.childElementCount === 0 && bound.firstElementChild.offsetWidth === 16
                """)
            _ = try browser.evaluate("simple.setAttribute('icon','bookmark'); bound.setAttribute('icon',''); solo.textContent='Add'; null")
            try browser.waitForJS("simple.firstElementChild.getAttribute('name') === 'bookmark' && !bound.firstElementChild && solo.firstElementChild.offsetWidth === 17")
            _ = try browser.evaluate("simple.style.fontSize='22px';bound.removeAttribute('icon');solo.removeAttribute('icon'); null")
            try browser.waitForJS("bound.firstElementChild && !solo.firstElementChild && simple.firstElementChild.offsetWidth === 20")
            _ = try browser.evaluate("simple.style.setProperty('--aa-icon-size','28px'); bound.removeAttribute('data-aa-button'); null")
            try browser.waitForJS("simple.firstElementChild.offsetWidth === 28 && bound.firstElementChild.offsetWidth === 16 && !bound.hasAttribute('data-aa-button')")
            _ = try browser.evaluate("bound.textContent = '★ Saved'; null")
            try browser.waitForJS("!bound.firstElementChild && bound.textContent === '★ Saved'")
            _ = try browser.evaluate("bound.textContent = '收藏'; null")
            try browser.waitForJS("bound.childElementCount === 1 && bound.firstElementChild.getAttribute('name') === 'house'")
            _ = try browser.evaluate("bound.removeAttribute('data-aa-default-icon'); null")
            try browser.waitForJS("!bound.firstElementChild && bound.textContent === '收藏'")
        }
        run("button/host avatar, image overrides and live text changes") {
            let images = AppAgentWorkspaceImageSchemeHandler { _ in
                Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jRZkAAAAASUVORK5CYII=")
            }
            let browser = try H5Browser(content: page("""
                <button data-aa-button data-aa-floating id="profile"><aa-icon id="photo" name="host:member"></aa-icon></button>
                <button data-aa-button id="action"><aa-icon id="art" name="host:art"></aa-icon>Action</button>
                <button id="legacy"><aa-icon id="small" name="host:member"></aa-icon></button>
                """, slot: true), images: images)
            defer { browser.close() }
            try browser.load()
            try browser.layout()
            _ = try browser.evaluate("""
                customElements.get('aa-icon').registerAvatar('host:member');
                window.imageStyle = n => getComputedStyle(n.shadowRoot.querySelector('img')); null
                """)
            try browser.waitForJS("photo.offsetWidth === 38 && imageStyle(photo).objectFit === 'cover'")
            try browser.assertJS("""
                profile.offsetWidth === 44 && profile.offsetHeight === 44 && photo.offsetHeight === 38 &&
                imageStyle(photo).borderRadius === '50%' && imageStyle(small).objectFit === 'contain' &&
                art.offsetWidth === 17 && action.offsetWidth > 44 && !action.hasAttribute('data-aa-icon-only')
                """)
            _ = try browser.evaluate("action.lastChild.data = ''; art.setAttribute('fit','cover'); null")
            try browser.waitForJS("art.offsetWidth === 38 && action.offsetWidth === 44")
            _ = try browser.evaluate("""
                profile.style.setProperty('--aa-button-size','56px');
                profile.style.setProperty('--aa-image-inset','0px');
                photo.setAttribute('shape','square'); photo.setAttribute('size','88');
                action.lastChild.data = 'Save'; null
                """)
            try browser.waitForJS("photo.offsetWidth === 56 && imageStyle(photo).borderRadius === '0px' && art.offsetWidth === 17")
            _ = try browser.evaluate("photo.setAttribute('fit','contain'); photo.setAttribute('size','30'); null")
            try browser.assertJS("photo.offsetWidth === 30 && imageStyle(photo).objectFit === 'contain'")
        }
        run("groups/density, explicit overrides and live layout measurement") {
            let browser = try H5Browser(content: page("""
                <section data-aa-density="compact" id="density">
                    <div data-aa-actions><button data-aa-button>One</button><button data-aa-button>Two</button></div>
                    <div data-aa-grid style="--aa-columns:2"><button data-aa-button icon="star">Star</button>
                        <button data-aa-button data-aa-material="solid" style="--aa-fill:#123456">Two</button></div>
                </section>
                <div id="cover" style="position:fixed;inset:0;z-index:10"></div>
                """, slot: true))
            defer {
                browser.close()
            }
            try browser.load()
            try browser.layout()
            try browser.waitForJS("document.querySelector('[data-aa-grid] aa-icon')?.offsetWidth===36")
            _ = try browser.evaluate("""
                window.readRow=()=>__appAgentMeasure(['[data-aa-actions] button'],{},7).rows[0]; null
                """)
            try browser.assertJS("""
                readRow().count===2 && readRow().rect[3]===44 && readRow().last[0]>readRow().rect[0] &&
                readRow().faceHeight===32 && readRow().centerCovered && !density.querySelector('[data-aa-native-button]') &&
                getComputedStyle(density.querySelector('[data-aa-material]')).backgroundColor==='rgb(18, 52, 86)' &&
                __appAgentMeasure(['body'],{},6)===null && __appAgentMeasure(['[','aside'],{},7).rows[1].count===0
                """)
            _ = try browser.evaluate("cover.remove(); density.dataset.aaDensity='roomy'; null")
            try browser.assertJS("!readRow().centerCovered && readRow().faceHeight===44")
            _ = try browser.evaluate("density.style.setProperty('--aa-face-height','30px'); null")
            try browser.assertJS("readRow().faceHeight===30 && readRow().rect[3]===44")
        }
        run("groups/custom artwork and normal click handlers work without layout overrides") {
            let browser = try H5Browser(content: page("""
                <div data-aa-grid style="--aa-columns:2">
                  <button data-aa-button id="art" onclick="this.dataset.clicked='yes'">
                    <span style="display:grid;place-items:center;background:teal;border-radius:50%;width:40px;height:40px">
                      <aa-icon name="star" size="22"></aa-icon>
                    </span>Saved
                  </button>
                  <button data-aa-button id="other" icon="book">Read</button>
                </div>
                <div data-aa-actions data-aa-density="compact">
                  <button data-aa-button id="share" icon="square.and.arrow.up">Share</button>
                  <button data-aa-button>Copy</button>
                </div>
                """, slot: true))
            defer {
                browser.close()
            }
            try browser.load()
            try browser.layout()
            try browser.waitForJS("!!share.querySelector('aa-icon') && !!other.querySelector('aa-icon')")
            try browser.assertJS("""
                getComputedStyle(art).flexDirection==='column' && art.offsetWidth===other.offsetWidth &&
                art.firstElementChild.offsetWidth===40 && art.querySelector('aa-icon').offsetWidth===22 &&
                art.firstElementChild.offsetTop===other.firstElementChild.offsetTop &&
                share.offsetHeight===44 && getComputedStyle(share,'::before').top==='6px'
                """)
            _ = try browser.evaluate("art.querySelector('aa-icon').click(); null")
            try browser.assertJS("art.dataset.clicked==='yes'")
        }
        run("button/automatic material, groups, custom styling and native surface limit") {
            let browser = try H5Browser(content: page("""
                <button data-aa-button data-aa-material="solid" style="--aa-fill:#123456;--aa-shadow:none" id="solid">A</button>
                <button data-aa-button data-aa-material="plain" id="custom">B</button>
                <div style="background:white"><button data-aa-button id="opaque">C</button></div>
                <div data-aa-floating><button data-aa-button id="grouped">D</button></div>
                <div id="buttons"></div>
                <details data-appagent-sheet="floating"><summary><button data-aa-button id="inset">E</button></summary><div>Body</div></details>
                <script>buttons.innerHTML='<button data-aa-button>F</button>'.repeat(9)</script>
                """, slot: true))
            defer { browser.close() }
            try browser.load()
            try browser.layout()
            try browser.waitForJS("document.querySelectorAll('#buttons [data-aa-native-button]').length === 6")
            try browser.assertJS("""
                ![solid,custom,opaque,grouped,inset,buttons.lastChild].some(n=>n.hasAttribute('data-aa-native-button')) &&
                getComputedStyle(solid).backgroundColor === 'rgb(18, 52, 86)' && getComputedStyle(solid).boxShadow === 'none' &&
                getComputedStyle(custom).backgroundColor === 'rgba(0, 0, 0, 0)' &&
                [opaque,buttons.lastChild].every(n => getComputedStyle(n).backgroundColor === 'rgba(0, 0, 0, 0)' &&
                    getComputedStyle(n).boxShadow === 'none')
                """)
            _ = try browser.evaluate("buttons.firstChild.dataset.aaMaterial='solid'; null")
            try browser.waitForJS("!buttons.firstChild.hasAttribute('data-aa-native-button') && buttons.children[6].hasAttribute('data-aa-native-button')")
            try browser.layout(active: false)
            try browser.waitForJS("!document.querySelector('[data-aa-native-button]')")
        }
        run("button/web fallback preserves actions, disabled state and missing avatar content") {
            let browser = try H5Browser(content: page("""
                <script>customElements.get('aa-icon').registerAvatar('host:member')</script>
                <button data-aa-button id="account" aria-label="Account"><aa-icon id="member" name="host:member"></aa-icon></button>
                <button data-aa-button id="locked" disabled>Save</button>
                <script>
                window.taps = [];
                for (const button of [account,locked]) button.onclick = () => taps.push(button.id);
                </script>
                """), images: AppAgentWorkspaceImageSchemeHandler { _ in nil })
            defer { browser.close() }
            try browser.load()
            try browser.layout(hasSlot: false)
            try browser.waitForJS("member.hasAttribute('data-aa-missing') && !!member.shadowRoot.querySelector('aa-icon')")
            try browser.assertJS("""
                (() => {
                    member.click();
                    locked.click();
                    return taps.join() === 'account' && account.offsetWidth === 44 &&
                        !account.hasAttribute('data-aa-native-button') &&
                        getComputedStyle(account).backgroundColor === 'rgba(0, 0, 0, 0)' &&
                        (getComputedStyle(account).backdropFilter || getComputedStyle(account).webkitBackdropFilter).includes('blur') &&
                        Number(getComputedStyle(locked).opacity) < 1
                })()
                """)
        }
        run("floating/follows sheet, recovers after full height and supports custom material") {
            let browser = try H5Browser(content: page("""
                <div data-aa-floating data-aa-above id="dock" style="top:60px;bottom:56%;--aa-gap:9px;--aa-tint:#2050d0">
                  <button>A</button><button data-aa-press="none">B</button>
                </div>
                <div style="position:fixed;inset:0 0 93px;pointer-events:none">
                  <button data-aa-above="panel" id="absoluteControl" style="position:absolute;left:12px;right:auto">Action</button>
                </div>
                <details data-appagent-sheet data-appagent-initial="240px" id="panel">
                  <summary>Title</summary><div>Body</div></details>
                <script>
                window.gap = () => panel.getBoundingClientRect().top - dock.getBoundingClientRect().bottom;
                </script>
                """, slot: true))
            defer {
                browser.close()
            }
            try browser.load()
            try browser.layout()
            try browser.waitForJS("panel.offsetHeight === 240 && Math.abs(gap()-9)<1")
            try browser.assertJS("Math.abs(panel.getBoundingClientRect().top - absoluteControl.getBoundingClientRect().bottom - 12) < 1")
            try browser.wait("tint and opt-out") {
                let items = browser.messages(ofType: "glass").last?["items"] as? [[String: Any]]
                return items?.contains(where: { item in
                    (item["tint"] as? [Int]) == [32,80,208,255] &&
                        (item["buttons"] as? [Any])?.count == 1
                }) == true
            }
            try browser.assertJS("appAgent.workspace.setSheetSnap(panel,'100%')")
            try browser.waitForJS("!panel.getAnimations().length && getComputedStyle(dock).visibility === 'hidden'")
            try browser.assertJS("appAgent.workspace.setSheetSnap(panel,'collapsed')")
            try browser.waitForJS("!panel.getAnimations().length && getComputedStyle(dock).visibility === 'visible' && Math.abs(gap()-9)<1")
            try browser.assertJS("Math.abs(panel.getBoundingClientRect().top - absoluteControl.getBoundingClientRect().bottom - 12) < 1")
            _ = try browser.evaluate("""
                dock.dataset.aaFloating = 'plain';
                dock.style.background = 'linear-gradient(red,blue)';
                dock.style.border = '2px solid red';
                null
                """)
            try browser.assertJS("""
                getComputedStyle(dock).borderTopWidth === '2px' &&
                getComputedStyle(dock).backgroundImage.includes('gradient')
                """)
            _ = try browser.evaluate("delete dock.dataset.aaAbove; null")
            try browser.waitForJS("!dock.style.getPropertyValue('--aa-sheet-edge') && getComputedStyle(dock).top==='60px'")
        }

        run("floating/an inset sheet follows the WebKit viewport through resize and fades past half") {
            let browser = try H5Browser(content: page("""
                <div data-aa-floating data-aa-above="panel" id="tools" style="position:absolute;bottom:0">
                  <button>Layers</button><button>Locate</button>
                </div>
                <button data-aa-floating style="position:fixed;left:4px;top:20px" id="fixedTool">A</button>
                <details data-appagent-sheet="floating" id="panel" data-appagent-initial="44%"
                  data-appagent-snaps="collapsed 44% 50% 56% 75% 100%" open>
                  <summary>Title</summary><div>Short</div>
                </details>
                <script>
                window.gap = () => panel.getBoundingClientRect().top - tools.getBoundingClientRect().bottom;
                window.fade = () => Number(getComputedStyle(tools).opacity);
                window.snap = s => appAgent.workspace.setSheetSnap(panel,s);
                </script>
                """, slot: true))
            defer { browser.close() }
            try browser.load()
            // Host has reported the next size while WebKit is still 800 pt high.
            _ = try browser.evaluate("window.__appAgentWorkspaceLayout({epoch:7,active:true,hasSlot:true,width:400,height:893});null")
            try browser.waitForJS("panel.offsetHeight===389 && Math.abs(gap()-12)<1")
            try browser.layout()
            try browser.waitForJS("panel.offsetHeight===348 && Math.abs(gap()-12)<1")
            try browser.assertJS("snap('50%')")
            try browser.waitForJS("!panel.getAnimations().length && fade()===1 && Math.abs(gap()-12)<1")
            try browser.assertJS("snap('56%')")
            try browser.waitForJS("!panel.getAnimations().length && fade()>0 && fade()<1 && Math.abs(gap()-12)<1")
            try browser.wait("native material fades with content") {
                let items = browser.messages(ofType: "glass").last?["items"] as? [[String: Any]]
                return items?.contains { abs(($0["opacity"] as? Double ?? 1) - 0.5) < 0.02 } == true
            }
            try browser.assertJS("snap('75%')")
            try browser.waitForJS("!panel.getAnimations().length && getComputedStyle(tools).visibility==='hidden'")
            try browser.assertJS("""
                (() => {
                    const r = tools.getBoundingClientRect();
                    return !tools.contains(document.elementFromPoint(r.x+20,r.y+20)) &&
                        getComputedStyle(fixedTool).opacity==='1' && snap('collapsed')
                })()
                """)
            try browser.waitForJS("!panel.getAnimations().length && fade()===1 && Math.abs(gap()-12)<1 && getComputedStyle(tools).visibility==='visible'")
        }

        run("verify/safe-area rules use the captured layout and retain fallbacks and precedence") {
            let result = try verify("""
                <style>
                @media (min-width:300px) {
                    #top { position:fixed; top:calc(env(safe-area-inset-top, 4px) + 42px) !important }
                }
                </style>
                <div id="top" style="top:12px">Tool</div>
                <div id="bottom" style="height:env(safe-area-inset-bottom, 9px)"></div>
                """, steps: [
                    ["action":"assert","target":"#top","property":"top","equals":82],
                    ["action":"assert","target":"#bottom","property":"height","equals":20]
                ])
            try require(result.objectValue?["passed"] == .bool(true), "\(result)")
        }
        run("verify/tall header and anchored controls settle before the first sheet interaction") {
            let result = try verify("""
                <button data-aa-floating data-aa-above>Tool</button>
                <details open data-appagent-sheet="floating" data-appagent-initial="44%">
                  <summary style="height:80px">Actions</summary><div style="height:1200px">List</div>
                </details>
                """, steps: [
                    ["action":"dragDown","target":"summary","observe":"details","property":"open","equals":false]
                ], slot:true, viewport:true)
            try require(result.objectValue?["passed"] == .bool(true), "\(result)")
        }
        run("verify/expanded panel hides fixed map tools without reporting them as partially covered") {
            let result = try verify("""
                <div data-aa-floating style="position:fixed;right:12px;top:84px">
                  <button style="height:44px">Zoom</button><button style="height:44px">Layers</button>
                </div>
                <details open data-appagent-sheet="fade" data-appagent-initial="48%">
                  <summary>Panel</summary><div style="height:900px">List</div>
                </details>
                """, steps: [
                    ["action":"dragUp","target":"summary","observe":"details","property":"top","equals":40],
                    ["action":"assert","target":"button:first-child","property":"visible","equals":false],
                    ["action":"dragDown","target":"summary","observe":"details","property":"top","change":"increase"],
                    ["action":"assert","target":"button:first-child","property":"visible","equals":true]
                ], slot:true, viewport:true)
            try require(result.objectValue?["passed"] == .bool(true) && result.objectValue?["layoutWarnings"] == nil, "\(result)")
        }
        run("verify/a fully expanded viewport sheet covers independent custom controls") {
            let result = try verify("""
                <div style="position:absolute;right:12px;top:calc(env(safe-area-inset-top) + 50px);display:grid">
                  <button style="height:43px">Zoom</button><button style="height:43px">Layers</button>
                </div>
                <details open data-appagent-sheet data-appagent-initial="43%">
                  <summary>Panel</summary><div style="height:900px">List</div>
                </details>
                """, steps: [
                    ["action":"dragUp","target":"summary","observe":"details","property":"top","equals":40]
                ], slot:true, viewport:true)
            try require(result.objectValue?["passed"] == .bool(true) && result.objectValue?["layoutWarnings"] == nil, "\(result)")
        }
        run("verify/partial clipping of a floating button still warns") {
            let result = try verify("""
                <div data-aa-floating style="position:fixed;right:12px;top:385px">
                  <button id="part" style="height:44px">Tool</button>
                </div>
                <details open data-appagent-sheet="attached" data-appagent-initial="50%">
                  <summary>Panel</summary><div>List</div>
                </details>
                """, steps: [], slot:true, viewport:true)
            let warnings = result.objectValue?["layoutWarnings"]?.arrayValue?.compactMap(\.stringValue) ?? []
            try require(warnings.contains {
                $0.contains("part partially covered") && $0.contains("×") && $0.contains("px")
            }, "\(result)")
        }
        run("verify/advises on custom controls and detects partial panel occlusion without blocking") {
            let report = try verify("""
                <div style="position:fixed;bottom:192px;right:15px;display:grid">
                  <button style="height:44px"><aa-icon name="plus"></aa-icon></button>
                  <button style="height:44px" id="lower"><aa-icon name="house"></aa-icon></button>
                </div>
                <section style="position:fixed;bottom:0;left:0;right:0;height:200px;background:white">
                  <nav style="position:absolute;bottom:10px">
                    <button aria-current="page">A</button><button>B</button><button>C</button>
                  </nav>
                </section>
                """, steps: [], slot: true)
            let hints = report.objectValue?["componentHints"]?.arrayValue?.compactMap(\.stringValue) ?? []
            let warnings = report.objectValue?["layoutWarnings"]?.arrayValue?.compactMap(\.stringValue) ?? []
            try require(hints.count == 2 && warnings.joined().contains("partially covered")
                        && report.objectValue?["passed"] == .bool(true), "\(report)")
        }

        run("floating/one group surface, separate button, explicit plain and untouched ordinary buttons") {
            let browser = try H5Browser(content: page("""
                <style>
                button {
                    background: white; border: 1px solid;
                }
                </style>
                <div id="group" data-aa-floating style="position:fixed;top:32px;left:12px">
                  <button>A</button><button>B</button>
                </div>
                <button id="single" data-aa-floating style="position:fixed;top:140px;left:12px;--aa-button-size:50px">C</button>
                <button data-aa-floating="plain">D</button><button id="ordinary">E</button>
                """, slot: true))
            defer {
                browser.close()
            }
            try browser.load()
            try browser.layout()
            try browser.wait("only floating glass surfaces") {
                guard let items = browser.messages(ofType: "glass").last?["items"] as? [[String: Any]] else {
                    return false
                }
                return items.map { item in
                    (item["buttons"] as? [Any])?.count
                } == [2, 1]
            }
            try browser.assertJS("""
                group.offsetWidth === 44 && group.offsetHeight === 88 && single.offsetWidth === 50
                    && getComputedStyle(group.firstElementChild).borderTopWidth === '0px'
                    && getComputedStyle(ordinary).borderTopWidth === '1px'
                    && getComputedStyle(single).backgroundColor === 'rgba(0, 0, 0, 0)'
                """)
            _ = try browser.evaluate("group.dataset.aaFloating = 'plain'; null")
            try browser.wait("plain replaces shared glass") {
                (browser.messages(ofType: "glass").last?["items"] as? [Any])?.count == 1
            }
        }

        run("glass/shared controls preserve DOM actions and reject covered or stale targets") {
            let browser = try H5Browser(content: page("""
                <nav data-appagent-glass="interactive" style="position:fixed;left:20px;top:20px;width:48px;display:grid">
                  <button style="height:48px" onclick="window.count++">A</button>
                  <button style="height:48px" disabled>B</button>
                </nav>
                <aside data-appagent-glass style="position:fixed;top:220px;width:200px;height:180px"></aside>
                <script>window.count = 0</script>
                """, slot: true))
            defer {
                browser.close()
            }
            try browser.load()
            try browser.layout()
            try browser.wait("two surfaces") {
                (browser.messages(ofType: "glass").last?["items"] as? [Any])?.count == 2
            }
            guard let items = browser.messages(ofType: "glass").last?["items"] as? [[String: Any]],
                  let keys = items[0]["buttons"] as? [[NSNumber]], keys.count == 1,
                  let key = keys.first?.first?.intValue else {
                throw AppAgentWorkspaceH5Error.invalid("expected a single enabled glass button")
            }
            try require((items[1]["buttons"] as? [Any])?.isEmpty == true, "panel is passive")
            try browser.assertJS("getComputedStyle(document.querySelector('nav')).borderTopWidth === '0px'")
            _ = try browser.evaluate("""
                window.__appAgentGlassClick(6, \(key), 35, 35);
                window.__appAgentGlassClick(7, \(key), 35, 85);
                window.__appAgentGlassClick(7, \(key), 35, 35);
                const cover = document.createElement('div');
                cover.style.cssText = 'position:fixed;inset:0';
                document.body.appendChild(cover);
                window.__appAgentGlassClick(7, \(key), 35, 35);
                """)
            try browser.assertJS("window.count === 1")
            _ = try browser.evaluate("document.body.replaceChildren()")
            try browser.wait("removed glass clears native views") {
                (browser.messages(ofType: "glass").last?["items"] as? [Any])?.isEmpty == true
            }
            _ = try browser.evaluate("document.body.innerHTML = '<div data-appagent-glass style=\"height:80px\"></div>'; null")
            try browser.wait("new glass before suspension") {
                (browser.messages(ofType: "glass").last?["items"] as? [Any])?.count == 1
            }
            try browser.layout(epoch: 8, active: false)
            _ = try browser.evaluate("document.body.replaceChildren()")
            try browser.layout(epoch: 9)
            try browser.wait("resume clears material removed while inactive") {
                let report = browser.messages(ofType: "glass").last
                return report?["epoch"] as? Int == 9 && (report?["items"] as? [Any])?.isEmpty == true
            }
            try browser.assertJS("window.count === 1")
        }

        run("verify/initial-only sheet settles before measuring body drags") {
            let report = try verify("""
                <details data-appagent-sheet data-appagent-initial="40%">
                  <summary>Header</summary><div id="body"><p style="height:1200px">Rows</p></div>
                </details>
                """, steps: [
                    ["action": "assert", "target": "details", "property": "height", "equals": 316],
                    ["action": "dragUp", "target": "#body", "observe": "details", "property": "height", "equals": 760],
                    ["action": "dragDown", "target": "#body", "observe": "details", "property": "height", "equals": 316]
                ], slot: true)
            try require(report.objectValue?["passed"] == .bool(true), "\(report)")
        }

        run("glass/native material resists theme overrides and preserves custom surfaces") {
            let browser = try H5Browser(content: page("""
                <style>
                .theme, .theme button, #panel {
                    background: rgba(20,40,60,.88) !important;
                    -webkit-backdrop-filter: blur(12px);
                    border: 2px solid red;
                    box-shadow: 0 0 3px blue;
                    border-radius: 23px;
                }
                </style>
                <div class="theme" data-aa-floating><button>A</button></div>
                <div class="theme" data-appagent-glass="interactive"><button>B</button></div>
                <button class="theme" id="custom" data-aa-floating="plain">C</button>
                <details id="panel" data-appagent-sheet data-appagent-initial="37%">
                    <summary>Header</summary><div>Body</div>
                </details>
                """, slot: true))
            defer {
                browser.close()
            }
            try browser.load()
            try browser.layout()
            try browser.waitForJS("panel.offsetHeight === 296")
            try browser.assertJS("""
                Array.from(document.querySelectorAll(".theme:not(#custom),.theme button,#panel")).every(node => {
                    const style = getComputedStyle(node);
                    return style.backgroundColor === "rgba(0, 0, 0, 0)" && style.borderTopWidth === "0px"
                        && style.borderRadius === "23px" && style.boxShadow === "none"
                        && (style.backdropFilter || style.webkitBackdropFilter) === "none";
                }) && getComputedStyle(custom).borderTopWidth === "2px"
                """)
            _ = try browser.evaluate("panel.dataset.appagentSheetMaterial = 'plain'; null")
            try browser.assertJS("getComputedStyle(panel).borderTopWidth === '2px'")
        }

        run("verify/opaque slot backgrounds warn even when touches pass through") {
            let anchor = #"<div data-appagent-slot="canvas" style="height:300px"></div>"#
            for html in ["<style>body{background:#101628}</style>",
                         "<style>body{background:linear-gradient(navy,black)}</style>" + anchor,
                         "<section style='background:navy;pointer-events:none'>" + anchor + "</section>",
                         "<style>[data-appagent-slot]{background:white}</style>" + anchor] {
                let result = try verify(html, steps: [], slot: true)
                let warnings = result.objectValue?["layoutWarnings"]?.arrayValue ?? []
                let warnsAboutVisibility = warnings.contains {
                    $0.stringValue?.contains("hide the native slot") == true
                }
                try require(warnsAboutVisibility && result.objectValue?["passed"] == .bool(true), "\(result)")
            }
            let panels = "<style>body{background:linear-gradient(navy,transparent)}</style><header style='background:navy'>Header</header>" + anchor
            let visible = try verify(panels, steps: [], slot: true)
            try require(visible.objectValue?["layoutWarnings"] == nil, "\(visible)")
            let standalone = try verify("<style>body{background:navy}</style>", steps: [])
            try require(standalone.objectValue?["layoutWarnings"] == nil, "\(standalone)")
        }

        run("verify/default field and tab glass do not report their own fallback colors") {
            let html = """
                <details data-appagent-sheet="attached" data-appagent-initial="40%">
                  <summary><div data-aa-field><input placeholder="Find"></div></summary><div>Body</div>
                </details>
                <aa-tabbar><aa-tab selected>Home</aa-tab><aa-tab>More</aa-tab></aa-tabbar>
                """
            let report = try verify(html, steps: [
                ["action": "assert", "target": "aa-tabbar", "property": "visible", "equals": true]
            ], slot: true, viewport: true)
            let hints = report.objectValue?["layoutWarnings"]?.arrayValue?.compactMap(\.stringValue) ?? []
            try require(report.objectValue?["passed"] == .bool(true) && !hints.joined().contains("masks native glass"), "\(report)")
        }
        run("verify/warn only when a solid backing obstructs requested field glass") {
            @MainActor func hints(_ mode: String, _ material: String) throws -> [String] {
                let report = try verify("""
                    <details data-appagent-sheet="\(mode)" data-appagent-sheet-material="solid">
                        <summary><div data-aa-field \(material)><input></div></summary><div>Body</div>
                    </details>
                    """, steps: [], slot: true, viewport: true)
                return report.objectValue?["componentHints"]?.arrayValue?.compactMap(\.stringValue) ?? []
            }
            let glass = "data-aa-material=glass"
            let blocked = try hints("rounded", glass)
            let automatic = try hints("rounded", "")
            let fading = try hints("fade", glass)
            try require(blocked.contains {
                $0.contains("Solid sheet")
            } && automatic.isEmpty && fading.isEmpty,
                        "\(blocked), \(automatic), \(fading)")
        }
        run("verify/glass flags opaque controls and duplicate decoration, respects plain surfaces") {
            let html = """
                <div data-aa-floating><button id="dark" style="background:rgba(10,30,60,.85)!important">Dark</button></div>
                <div data-appagent-glass="interactive"><button id="light" style="background:white!important">Light</button></div>
                <button id="custom" data-aa-floating="plain">Solid</button>
                <details id="panel" data-appagent-sheet data-appagent-initial="240px"
                  style="border:2px solid blue!important;-webkit-backdrop-filter:blur(7px)!important;backdrop-filter:blur(7px)!important">
                  <summary>Panel</summary><div>Body</div></details>
                """
            let report = try verify(html, steps: [], slot: true)
            let hints = report.objectValue?["layoutWarnings"]?.arrayValue?.compactMap(\.stringValue) ?? []
            try require(hints.count == 4 && !hints.joined().contains("#custom")
                        && report.objectValue?["passed"] == .bool(true), "\(report)")
            let standalone = try verify(html, steps: [])
            try require(standalone.objectValue?["layoutWarnings"] == nil, "\(standalone)")
        }

        run("sheet/floating fits glass controls, safe area and reported detents with layered material") {
            let browser = try H5Browser(content: page("""
                <button id="tool" data-aa-above>Tool</button>
                <details id="panel" data-appagent-sheet="floating">
                  <summary><div data-aa-field id="field"><input id="query"></div><button id="user" data-appagent-glass>Me</button></summary>
                  <div id="rows"><div style="height:1200px">Body</div></div>
                </details>
                """, slot: true))
            defer {
                browser.close()
            }
            try browser.load()
            _ = try browser.evaluate("""
                window.rect = node => node.getBoundingClientRect();
                panel.addEventListener("appagent:sheetchange", e => window.positionInfo=e.detail);
                window.layoutSheet = () => window.__appAgentWorkspaceLayout({
                    epoch:7,active:true,width:400,height:800,hasSlot:true,
                    insets:{
                        left:0,right:0,top:40,bottom:34
                    }
                });
                layoutSheet();
                null
                """)
            try browser.waitForJS("rect(panel).top===403 && rect(panel).bottom===792 && rect(panel).left===8")
            try browser.waitForJS("rect(field).left===24 && rect(user).right===376 && rect(user).left-rect(field).right===8")
            try browser.assertJS("""
                rect(field).height===44 && rect(user).height===44 && rect(field).top===rect(user).top &&
                getComputedStyle(panel).borderBottomLeftRadius==="36px" && !panel.hasAttribute("data-aa-fading") &&
                rect(rows).bottom===792
                """)
            try browser.wait("independent header surfaces") { browser.glassMaterials == ["glass", "clear", "clear"] }
            _ = try browser.evaluate("user.dataset.aaMaterial='glass';query.focus();null")
            try browser.wait("explicit regular glass") { browser.glassMaterials == ["glass", "clear", "glass"] }
            try browser.assertJS("document.activeElement===query && appAgent.workspace.setSheetSnap(panel,'collapsed')")
            try browser.waitForJS("rect(panel).top===positionInfo.collapsedTop && rect(panel).top===positionInfo.top && rect(user).bottom<=766")
            try browser.waitForJS("rect(tool).bottom===rect(panel).top-12")
            try browser.assertJS("appAgent.workspace.setSheetSnap(panel,'100%')")
            try browser.waitForJS("rect(panel).top===40 && rect(panel).bottom===792 && !panel.getAnimations().length")
            _ = try browser.evaluate("""
                panel.style.setProperty("--aa-sheet-bottom","0px");
                panel.style.setProperty("--aa-sheet-inset","16px");
                panel.style.setProperty("--aa-header-inset","6px");
                layoutSheet();
                null
                """)
            try browser.waitForJS("rect(panel).bottom===800 && rect(panel).top===40 && rect(panel).left===16 && rect(field).left===22")
        }

        run("sheet/fading top rejects theme corners and preserves the header and bottom corners") {
            let browser = try H5Browser(content: page("""
                <style>
                #panel {
                    border-radius:30px!important;
                }
                </style>
                <details id="panel" data-appagent-sheet>
                  <summary><div data-aa-field id="field" style="border-radius:21px">Find</div></summary>
                  <div>Body</div>
                </details>
                """, slot: true))
            defer {
                browser.close()
            }
            try browser.load()
            try browser.layout()
            try browser.waitForJS("getComputedStyle(panel).backgroundImage.includes('gradient')")
            try browser.assertJS("""
                getComputedStyle(panel).borderTopLeftRadius==='0px' && getComputedStyle(panel).borderTopRightRadius==='0px' &&
                getComputedStyle(panel).borderBottomLeftRadius==='30px' && getComputedStyle(field).borderRadius==='21px'
                """)
            _ = try browser.evaluate("panel.style.setProperty('border-radius','18px','important');null")
            try browser.assertJS("getComputedStyle(panel).borderTopLeftRadius==='18px'")
            _ = try browser.evaluate("panel.style.removeProperty('border-radius');null")
            _ = try browser.evaluate("panel.dataset.appagentSheet='rounded';null")
            try browser.waitForJS("getComputedStyle(panel).borderTopLeftRadius==='30px' && getComputedStyle(panel).backgroundImage==='none'")
        }

        run("verify/material hint survives interaction steps and respects opaque custom panels") {
            let html = """
                <details data-appagent-sheet data-appagent-sheet-material="plain" style="backdrop-filter:blur(24px)">
                  <summary>Title</summary><div>Body</div>
                </details>
                """
            let steps: [[String: Any]] = [
                ["action":"assert","target":"summary","property":"visible","equals":true]
            ]
            let report = try verify(html, steps: steps, slot: true, viewport: true)
            try require(report.objectValue?["passed"] == .bool(true) &&
                        report.objectValue?["componentHints"]?.arrayValue?.count == 1, "\(report)")
            let solid = try verify(html.replacingOccurrences(of:"blur(24px)",with:"none"), steps:steps,slot:true,viewport:true)
            try require(solid.objectValue?["componentHints"] == nil, "\(solid)")
        }

        run("sheet/only embedded headers fade automatically and both side gaps can be zero") {
            let browser = try H5Browser(content: page("""
                <input type="search" id="outside">
                <details id="panel" data-appagent-sheet data-appagent-initial="40%">
                  <summary id="head"><span id="title">Nearby</span></summary>
                  <div><input type="search"></div>
                </details>
                """, slot: true))
            defer {
                browser.close()
            }
            try browser.load()
            try browser.layout()
            _ = try browser.evaluate("""
                window.rect = node => node.getBoundingClientRect();
                window.fades = () => getComputedStyle(panel).backgroundImage.includes("linear-gradient");
                window.heading = panel.firstElementChild;
                null
                """)
            try browser.waitForJS("!fades() && getComputedStyle(panel).borderTopLeftRadius==='14px' && getComputedStyle(panel).borderBottomLeftRadius==='0px'")
            _ = try browser.evaluate("heading.firstElementChild.dataset.aaField='';null")
            try browser.waitForJS("fades() && rect(heading.firstElementChild).left===rect(panel).left+8")
            _ = try browser.evaluate("""
                panel.style.setProperty("--aa-sheet-inset","16px");
                panel.style.setProperty("--aa-header-inset","0px");
                null
                """)
            try browser.waitForJS("rect(heading.firstElementChild).left===rect(panel).left && rect(heading.firstElementChild).right===rect(panel).right")
            _ = try browser.evaluate("panel.dataset.appagentSheet='rounded';null")
            try browser.waitForJS("!fades() && getComputedStyle(heading).paddingLeft==='0px'")
            _ = try browser.evaluate("panel.dataset.appagentSheet='';heading.replaceChildren('Places');null")
            try browser.waitForJS("!fades()")
            _ = try browser.evaluate("heading.append(outside);null")
            try browser.waitForJS("fades()")
            _ = try browser.evaluate("outside.remove();null")
            try browser.waitForJS("!fades()")
            _ = try browser.evaluate("heading.innerHTML='<div data-appagent-glass>Title</div>';null")
            try browser.waitForJS("fades()")
            _ = try browser.evaluate("heading.replaceChildren('Custom');panel.dataset.appagentSheet='fade';null")
            try browser.waitForJS("fades()")
        }
        run("sheet/fade header is independent of fill, inset, toggle and input avoidance") {
            let browser = try H5Browser(content: page("""
                <details id="panel" data-appagent-sheet="fade" data-appagent-initial="40%">
                  <summary><div data-aa-field id="field"><button>Find</button><button>Voice</button></div></summary>
                  <div id="rows" style="height:1100px">Body</div>
                </details>
                <aa-tabbar id="dock"><aa-tab selected>Home</aa-tab><aa-tab>More</aa-tab></aa-tabbar>
                """, slot: true))
            defer {
                browser.close()
            }
            try browser.load()
            _ = try browser.evaluate("""
                window.arrange = input => window.__appAgentWorkspaceLayout({
                    epoch:7,active:true,width:400,height:800,hasSlot:true,
                    insets:{
                        left:10,right:6,top:40,bottom:34
                    },
                    overlays:[{
                        kind:"workspaceToggle",rect:{
                            x:16,y:46,width:44,height:44
                        }
                    }].concat(input ? [{
                        kind:"inputBar",rect:{
                            x:6,y:640,width:388,height:60
                        }
                    }] : [])
                });
                window.rect = node => node.getBoundingClientRect();
                arrange(false);
                null
                """)
            try browser.waitForJS("rect(panel).left===10 && rect(panel).right===394 && rect(field).left===18")
            try browser.assertJS("rect(field).top===rect(panel).top")
            _ = try browser.evaluate("panel.style.setProperty('--aa-header-inset','6px 12px 0');null")
            try browser.assertJS("rect(field).left===22 && rect(field).top===rect(panel).top")
            _ = try browser.evaluate("panel.style.removeProperty('--aa-header-inset');null")
            try browser.wait("fading field and floating tabs both use regular glass") {
                browser.glassMaterials == ["glass", "glass"]
            }
            try browser.assertJS("""
                getComputedStyle(panel).backgroundImage.includes('linear-gradient') && rect(field).height===52 &&
                getComputedStyle(field).opacity==="1" && parseFloat(getComputedStyle(field).borderRadius)>=26 &&
                rect(rows).bottom===innerHeight && getComputedStyle(rows).paddingBottom==="90px" &&
                getComputedStyle(dock,"::before").content==="none" &&
                !decodeURIComponent(getComputedStyle(panel).maskImage).includes("fill-opacity")
                """)
            _ = try browser.evaluate("field.dataset.aaMaterial='clear'; dock.dataset.aaMaterial='blur'; null")
            try browser.wait("explicit field and bar materials still win") {
                browser.glassMaterials == ["clear", "blur"]
            }
            _ = try browser.evaluate("arrange(true);null")
            try browser.waitForJS("rect(rows).bottom===640 && rect(dock).top===710")
            try browser.assertJS("appAgent.workspace.setSheetSnap(panel,'100%')")
            try browser.waitForJS("rect(panel).top===40 && rect(field).left>=60")
            _ = try browser.evaluate("field.replaceChildren('Title'); panel.style.setProperty('--aa-sheet-inset','18px');null")
            try browser.waitForJS("rect(panel).left===28 && rect(panel).right===376")
            try browser.assertJS("appAgent.workspace.setSheetSnap(panel,'collapsed')")
            try browser.waitForJS("rect(field).left===36 && rect(field).bottom<=640")
            _ = try browser.evaluate("""
                panel.dataset.appagentSheet="attached";
                panel.style.removeProperty("--aa-sheet-inset");
                null
                """)
            try browser.waitForJS("rect(panel).left===10 && rect(panel).right===394 && rect(field).left===18")
            _ = try browser.evaluate("panel.style.setProperty('--aa-sheet-inset','8px');null")
            try browser.waitForJS("rect(panel).left===18 && rect(panel).right===386 && rect(field).left===26")
            _ = try browser.evaluate("panel.style.setProperty('--aa-sheet-inset','0px');null")
            try browser.waitForJS("rect(panel).left===10 && rect(panel).right===394")
        }
        run("glass/measure resolves native materials, explicit fade and plain fallback") {
            let browser = try H5Browser(content: page("""
                <details id="panel" data-appagent-sheet="fade" data-appagent-sheet-material="solid">
                    <summary><div id="field" data-aa-field><input></div></summary><div>Body</div>
                </details>
                <aa-tabbar id="tabs" data-aa-material="clear"><aa-tab>A</aa-tab></aa-tabbar>
                """, slot: true))
            defer {
                browser.close()
            }
            try browser.load()
            try browser.layout()
            try browser.wait("explicit fade exposes the field") {
                browser.glassMaterials == ["glass", "clear"]
            }
            let surfaces = browser.messages(ofType: "glass").last?["items"] as? [[String: Any]]
            let id = surfaces?.first?["id"] as? Int ?? -1
            try browser.assertJS("""
                (() => {
                    const [sheet,field,tabs]=__appAgentMeasure(['#panel','#field','#tabs'],{\(id):'regular'},7).rows;
                    return sheet.header==='fade' && field.material==='regular' && !field.backing && tabs.material==='pending';
                })()
                """)
            _ = try browser.evaluate("tabs.dataset.aaMaterial='plain'; null")
            try browser.waitForJS("__appAgentMeasure(['#tabs'],{},7).rows[0].material==='css'")
        }
        run("glass/floating tabs and fading fields keep regular glass on crowded pages") {
            let groups = (0..<8).map {
                "<button data-aa-floating>\($0)</button>"
            }.joined()
            let browser = try H5Browser(content: page("""
                \(groups)
                <details id=panel data-appagent-sheet data-appagent-initial="40%">
                  <summary><div data-aa-field id=field data-aa-material="glass"><input></div></summary>
                  <div>Body</div>
                </details>
                <aa-tabbar id=dock><aa-tab selected>Home</aa-tab></aa-tabbar>
                """, slot: true))
            defer {
                browser.close()
            }
            try browser.load()
            try browser.layout()
            try browser.waitForJS("""
                panel.hasAttribute("data-aa-fading") && field.hasAttribute("data-aa-native-surface") &&
                dock.hasAttribute("data-aa-native-surface") && parseFloat(getComputedStyle(field).borderRadius)>=26
                """)
            try browser.wait("two regular surfaces with a light tint") {
                let items = browser.messages(ofType: "glass").last?["items"] as? [[String: Any]]
                return items?.filter { ($0["level"] as? Int ?? 0) > 0 && $0["material"] as? String == "glass"
                    && ($0["tint"] as? [Int])?.count == 4 }.count == 2
            }
            _ = try browser.evaluate("""
                panel.dataset.appagentSheet='rounded'; panel.dataset.appagentSheetMaterial='solid';
                dock.dataset.aaMaterial='clear';null
                """)
            try browser.waitForJS("""
                !panel.hasAttribute('data-aa-fading') && !field.hasAttribute('data-aa-native-surface') &&
                getComputedStyle(field).backgroundColor !== 'rgba(0, 0, 0, 0)'
                """)
            try browser.wait("explicit clear glass keeps its own appearance") {
                let items = browser.messages(ofType: "glass").last?["items"] as? [[String: Any]]
                return items?.contains {
                    $0["material"] as? String == "clear" && $0["tint"] is NSNull
                } == true
            }
        }
        run("glass/fields and buttons leave liquid glass edges and color to the system") {
            let browser = try H5Browser(content: page("""
                <button id="standalone" data-aa-button>Standalone</button>
                <details data-appagent-sheet="floating">
                  <summary>
                    <div id="bar" data-aa-field>
                      <button id="searchAction" data-aa-button>Search</button>
                      <button id="voiceAction" data-aa-button>Voice</button>
                    </div>
                    <button id="profile" data-aa-button>Me</button>
                  </summary>
                  <div><button id="submitAction" data-aa-button data-aa-material="solid"
                    style="--aa-fill:#123456">Submit</button></div>
                </details>
                """, slot: true))
            defer { browser.close() }
            try browser.load()
            try browser.layout()
            try browser.waitForJS("standalone.hasAttribute('data-aa-native-button')")
            _ = try browser.evaluate("""
                window.noPaint = n => {
                    const s = getComputedStyle(n);
                    return s.backgroundColor === 'rgba(0, 0, 0, 0)' && s.backgroundImage === 'none'
                        && s.borderTopWidth === '0px' && !s.boxShadow.includes('inset');
                }; null
                """)
            try browser.assertJS("""
                [standalone,searchAction,voiceAction].every(noPaint) &&
                getComputedStyle(submitAction).backgroundColor === 'rgb(18, 52, 86)'
                """)
            try browser.wait("one field, no child surfaces") { browser.glassMaterials == ["glass","glass","clear","clear"] }
            _ = try browser.evaluate("""
                window.panel = bar.closest('details');
                panel.dataset.appagentSheetMaterial='blur'; bar.dataset.aaMaterial='blur';
                profile.dataset.aaMaterial='blur'; null
                """)
            try browser.wait("same IDs, new materials") { browser.glassMaterials == ["glass","blur","blur","blur"] }
            try browser.assertJS("""
                [panel,bar,profile,standalone,searchAction,voiceAction].every(n => noPaint(n) &&
                    getComputedStyle(n).boxShadow === 'none' &&
                    (getComputedStyle(n).backdropFilter || getComputedStyle(n).webkitBackdropFilter) === 'none') &&
                getComputedStyle(searchAction).justifyContent === 'flex-start'
                """)
            _ = try browser.evaluate("""
                panel.dataset.appagentSheetMaterial='solid'; delete bar.dataset.aaMaterial;
                delete profile.dataset.aaMaterial; null
                """)
            try browser.wait("opaque panel needs no hidden glass") { browser.glassMaterials == ["glass"] }
            try browser.assertJS("!noPaint(bar) && [searchAction,voiceAction].every(noPaint)")
            _ = try browser.evaluate("""
                panel.dataset.appagentSheetMaterial='blur'; bar.dataset.aaMaterial='outline';
                profile.dataset.aaMaterial='plain'; null
                """)
            try browser.wait("explicit non-glass materials") { browser.glassMaterials == ["glass","blur"] }
            try browser.assertJS("getComputedStyle(bar).borderTopWidth==='1px' && noPaint(profile)")
            _ = try browser.evaluate("delete bar.dataset.aaMaterial; null")
            try browser.wait("clear on blur") { browser.glassMaterials == ["glass","blur","clear"] }
            try browser.assertJS("noPaint(bar)")
        }
        run("glass/fields and floating tabs add no automatic shadow or duplicate blur") {
            for slot in [true, false] {
                let browser = try H5Browser(content: page("""
                    <div data-aa-field id="bar"><input type="search" id="query"></div>
                    <aa-tabbar id="dock"><aa-tab>Home</aa-tab></aa-tabbar>
                    """, slot: slot))
                defer { browser.close() }
                try browser.load()
                try browser.layout(hasSlot: slot)
                try browser.wait("only visible native surfaces") {
                    browser.glassMaterials.count == (slot ? 2 : 1)
                }
                try browser.assertJS("""
                    (bar.hasAttribute('data-aa-native-surface') === \(slot)) &&
                    getComputedStyle(bar).boxShadow === 'none' && getComputedStyle(bar).borderTopWidth === '0px' &&
                    [dock,query].every(n => {
                        const s = getComputedStyle(n);
                        return s.boxShadow === 'none' && s.backgroundColor === 'rgba(0, 0, 0, 0)' &&
                            s.borderTopWidth === '0px' && (s.backdropFilter || s.webkitBackdropFilter) === 'none';
                    })
                    """)
            }
        }
        run("field/leading icons align with labeled buttons while custom padding and icon targets survive") {
            let browser = try H5Browser(content: page("""
                <div data-aa-field id=direct><aa-icon name="magnifyingglass"></aa-icon><button id=go>Find</button></div>
                <div data-aa-field id=labelled><button><aa-icon name="magnifyingglass"></aa-icon>Find</button></div>
                <div data-aa-field id=custom style="padding:0 23px"><aa-icon name="star"></aa-icon><input></div>
                <div data-aa-field id=actions><button data-aa-button icon="plus"></button><input></div>
                """, slot: true))
            defer {
                browser.close()
            }
            try browser.load()
            try browser.layout()
            try browser.waitForJS("""
                [direct,labelled,custom].every((field,i) =>
                    field.querySelector("aa-icon").getBoundingClientRect().left - field.getBoundingClientRect().left === [16,16,23][i]) &&
                getComputedStyle(go).justifyContent === "flex-start" &&
                actions.firstElementChild.offsetWidth === 44 && getComputedStyle(actions).paddingLeft === "6px"
                """)
        }
        run("field/real input keeps focus, custom material releases the native surface") {
            let browser = try H5Browser(content: page("""
                <div data-aa-field id="field"><input id="query"><button>OK</button></div>
                """, slot: true))
            defer {
                browser.close()
            }
            try browser.load()
            try browser.layout()
            try browser.wait("native field") {
                (browser.messages(ofType:"glass").last?["items"] as? [Any])?.count == 1
            }
            _ = try browser.evaluate("query.focus();query.value='hello';field.dataset.aaField='plain';null")
            try browser.wait("custom field") {
                (browser.messages(ofType:"glass").last?["items"] as? [Any])?.count == 0
            }
            try browser.assertJS("document.activeElement===query && query.value==='hello' && query.offsetWidth>200")
        }
        run("verify/a single optional hint for repeated translucent custom material") {
            let html = """
                <style>
                button {
                    background:rgba(255,255,255,.85)
                }
                </style>
                <button data-aa-floating="plain">A</button><button data-aa-floating="plain">B</button>
                """
            let result = try verify(html, steps: [], slot: true)
            let tips = result.objectValue?["componentHints"]?.arrayValue
            try require(tips?.count == 1 && tips?.first?.stringValue?.contains("--aa-tint") == true, "\(result)")
            let solid = try verify(html.replacingOccurrences(of: ".85", with: "1"), steps: [], slot: true)
            try require(solid.objectValue?["componentHints"] == nil, "\(solid)")
        }
        run("controls/default floating bar supplies native buttons and page lift without a sheet") {
            let browser = try H5Browser(content: page("""
                <aa-tabbar id=dock><aa-tab selected>Home</aa-tab><aa-tab>Other</aa-tab></aa-tabbar>
                """, slot: true))
            defer {
                browser.close()
            }
            try browser.load()
            try browser.layout()
            @MainActor func lift() -> Int? {
                browser.messages(ofType: "pageBottom").last?["lift"] as? Int
            }
            @MainActor func glass() -> [[String: Any]] {
                browser.messages(ofType: "glass").last?["items"] as? [[String: Any]] ?? []
            }
            try browser.wait("automatic lift and glass") {
                lift() == 60 && (glass().first?["buttons"] as? [Any])?.count == 2
            }
            _ = try browser.evaluate("dock.style.setProperty('--aa-height','63px');dock.dataset.aaPress='none';null")
            try browser.wait("custom size and press opt out") {
                lift() == 67 && (glass().first?["buttons"] as? [Any])?.isEmpty == true
            }
            _ = try browser.evaluate("document.body.dataset.aaInputLift='84';dock.setAttribute('material','plain');null")
            try browser.wait("custom lift and plain override") {
                lift() == 84 && glass().isEmpty
            }
            _ = try browser.evaluate("document.body.dataset.aaInputLift='0';null")
            try browser.wait("explicit zero") {
                lift() == 0
            }
            _ = try browser.evaluate("delete document.body.dataset.aaInputLift;null")
            try browser.wait("reset to measured lift") {
                lift() == 67
            }
            _ = try browser.evaluate("dock.remove(); null")
            try browser.wait("page releases lift") {
                lift() == 0
            }
        }
        run("sheet/map glass, icons and hit targets are covered while page tools stay above") {
            let browser = try H5Browser(content: page("""
                <div id=tools data-aa-floating style="position:fixed;right:24px;top:90px;z-index:99">
                  <button id=upper>A</button><button>B</button>
                </div>
                <button id=global data-aa-floating data-aa-layer=page style="position:fixed;left:24px;top:90px">P</button>
                <details id=panel data-appagent-sheet="attached" data-appagent-initial="40%" data-appagent-sheet-material="plain">
                  <summary>Search</summary><div style="height:900px">Rows</div>
                </details>
                <aa-tabbar><aa-tab selected>Home</aa-tab></aa-tabbar>
                """, slot: true))
            defer {
                browser.close()
            }
            try browser.load()
            try browser.layout()
            try browser.waitForJS("panel.hasAttribute('data-aa-page-glass') && getComputedStyle(panel).maskImage.includes('url')")
            try browser.assertJS("appAgent.workspace.setSheetSnap(panel,'100%')")
            try browser.waitForJS("!panel.getAnimations().length && tools.hasAttribute('data-aa-clipped')")
            try browser.assertJS("panel.contains(document.elementFromPoint(350,110))")
            try browser.assertJS("document.elementFromPoint(40,110)===global && !global.hasAttribute('data-aa-clipped')")
            try browser.wait("occluded surface removed") {
                let items = browser.messages(ofType:"glass").last?["items"] as? [[String:Any]]
                return items?.count == 2
            }
            try browser.assertJS("appAgent.workspace.setSheetSnap(panel,'collapsed')")
            try browser.waitForJS("!panel.getAnimations().length && !tools.hasAttribute('data-aa-clipped') && document.elementFromPoint(350,110)===upper")
        }
        run("controls/page bar stays put across overlay changes while inline bars stay in flow") {
            let browser = try H5Browser(content: page("""
                <aa-tabbar id=dock><aa-tab>Home</aa-tab></aa-tabbar>
                <div><aa-tabbar id=embedded><aa-tab>More</aa-tab></aa-tabbar></div>
                """, slot: true))
            defer {
                browser.close()
            }
            try browser.load()
            _ = try browser.evaluate("""
                window.resizeBars = y => window.__appAgentWorkspaceLayout({
                    epoch:7, active:true, hasSlot:true, width:400, height:800,
                    insets:{
                        bottom:34, left:20, right:10
                    },
                    overlays:[{kind:"inputBar",rect:{
                        x:0, y, width:400, height:50
                    }}]
                });
                resizeBars(716);
                null
                """)
            try browser.waitForJS("dock.getBoundingClientRect().bottom===766 && dock.getBoundingClientRect().left===36")
            try browser.assertJS("""
                dock.offsetHeight===56 && dock.getBoundingClientRect().right===innerWidth-26 &&
                    parseFloat(getComputedStyle(dock).borderBottomLeftRadius)>=28 &&
                    parseFloat(getComputedStyle(dock).paddingBottom)===3
                """)
            _ = try browser.evaluate("resizeBars(790); null")
            try browser.waitForJS("dock.getBoundingClientRect().bottom===766 && getComputedStyle(embedded).position==='static'")
        }
        run("controls/full, floating and inline variants keep button bounds and local ownership") {
            let browser = try H5Browser(content: page("""
                <aa-tabbar id=dock variant=full><aa-tab selected id=item>Home</aa-tab></aa-tabbar>
                <section><aa-tabbar id=localBar><aa-tab selected id=one>One</aa-tab></aa-tabbar></section>
                """, slot: true))
            defer {
                browser.close()
            }
            try browser.load()
            _ = try browser.evaluate("""
                window.layoutTabs = y => window.__appAgentWorkspaceLayout({
                    epoch:7, active:true, hasSlot:true, width:400, height:800,
                    insets:{
                        bottom:34, left:20, right:10
                    },
                    overlays:[{kind:"inputBar",rect:{
                        x:0, y, width:400, height:50
                    }}]
                });
                window.box = e => e.getBoundingClientRect();
                layoutTabs(800);
                null
                """)
            try browser.waitForJS("box(dock).bottom===800 && box(dock).height===90 && box(item).bottom===763")
            try browser.assertJS("""
                box(dock).left===0 && box(item).left===23 &&
                getComputedStyle(dock).borderTopLeftRadius==='16px' && getComputedStyle(dock).borderBottomLeftRadius==='0px' &&
                box(localBar).height===44 && getComputedStyle(one).borderRadius==='0px' &&
                getComputedStyle(one).boxShadow.includes('inset')
                """)
            _ = try browser.evaluate("layoutTabs(710); null")
            try browser.waitForJS("box(dock).bottom===800 && box(dock).height===90 && box(item).bottom===763")
            _ = try browser.evaluate("""
                dock.setAttribute('variant','inline');
                localBar.setAttribute('variant','floating');
                null
                """)
            try browser.assertJS("""
                getComputedStyle(dock).position==='static' && box(dock).height===44 &&
                getComputedStyle(localBar).position==='static' && box(localBar).height===56 &&
                getComputedStyle(one).boxShadow==='none'
                """)
        }
        run("glass/full bar sends only top corners, floating restores four and radius can be disabled") {
            let browser = try H5Browser(content: page("""
                <aa-tabbar id=dock variant=full data-appagent-glass><aa-tab selected>Home</aa-tab></aa-tabbar>
                """, slot: true))
            defer {
                browser.close()
            }
            try browser.load()
            try browser.layout()
            @MainActor func glass() -> [String: Any]? {
                (browser.messages(ofType: "glass").last?["items"] as? [[String: Any]])?.first
            }
            try browser.wait("top corners") {
                glass()?["topOnly"] as? Bool == true && glass()?["radius"] as? Int == 16
            }
            _ = try browser.evaluate("dock.setAttribute('variant','floating'); null")
            try browser.wait("four corners") {
                glass()?["topOnly"] as? Bool == false && glass()?["radius"] as? Int == 999
            }
            _ = try browser.evaluate("dock.setAttribute('variant','full'); dock.style.setProperty('--aa-radius','0px'); null")
            try browser.wait("square") {
                glass()?["radius"] as? Int == 0
            }
        }
        run("sheet/body scrolls through safe area and clears its last row, custom footer reserves only one inset") {
            let browser = try H5Browser(content: page("""
                <details id=panel data-appagent-sheet="attached">
                  <summary id=headline>Search</summary>
                  <div id=rows><div id=content style="height:1200px"></div></div>
                </details>
                """, slot: true))
            defer {
                browser.close()
            }
            try browser.load()
            _ = try browser.evaluate("""
                window.__appAgentWorkspaceLayout({
                    epoch:7, active:true, hasSlot:true, prefersViewportSheet:true, width:400, height:800,
                    insets:{
                        top:50, bottom:34
                    }
                });
                window.edge = n => n.getBoundingClientRect().bottom;
                null
                """)
            try browser.waitForJS("edge(panel)===800 && edge(rows)===800 && edge(headline)<766")
            try browser.assertJS("appAgent.workspace.setSheetSnap(panel,'100%')")
            try browser.waitForJS("panel.getBoundingClientRect().top===50")
            _ = try browser.evaluate("rows.scrollTop=rows.scrollHeight; null")
            try browser.waitForJS("edge(content)===766")
            try browser.assertJS("appAgent.workspace.setSheetSnap(panel,'collapsed')")
            try browser.waitForJS("!panel.open && edge(headline)===766 && edge(panel)===800")
            _ = try browser.evaluate("""
                panel.insertAdjacentHTML("beforeend","<div id=custom><aa-tabbar id=bar><aa-tab>Home</aa-tab></aa-tabbar></div>");
                null
                """)
            try browser.waitForJS("edge(bar)===766 && edge(headline)===722 && edge(panel)===800")
            try browser.assertJS("appAgent.workspace.setSheetSnap(panel,'50%')")
            try browser.waitForJS("edge(rows)===722 && edge(custom)===766 && edge(bar)===766")
        }
        run("sheet/floating bar clears the last row and keeps explicit appearance overrides") {
            let browser = try H5Browser(content: page("""
                <details id=panel data-appagent-sheet="attached" data-appagent-initial="100%">
                  <summary><div id=field data-aa-field style="--aa-radius:9px"><input></div></summary>
                  <div id=rows style="padding:12px"><div id=content style="height:1200px"></div></div>
                </details>
                <aa-tabbar id=dock style="--aa-height:64px;--aa-selection:red"><aa-tab id=tab selected>Home</aa-tab></aa-tabbar>
                """, slot: true))
            defer {
                browser.close()
            }
            try browser.load()
            try browser.layout()
            try browser.waitForJS("panel.hasAttribute('data-aa-scroll-under') && dock.offsetHeight===64")
            try browser.assertJS("""
                getComputedStyle(field).borderRadius==="9px" && getComputedStyle(tab).backgroundColor==="rgb(255, 0, 0)"
                """)
            _ = try browser.evaluate("rows.scrollTop=rows.scrollHeight; null")
            try browser.waitForJS("rows.scrollTop>0 && content.getBoundingClientRect().bottom<=dock.getBoundingClientRect().top+1")
            _ = try browser.evaluate("dock.style.position='absolute'; null")
            try browser.layout(epoch: 8)
            try browser.assertJS("appAgent.workspace.setSheetSnap(panel,'collapsed')")
            try browser.waitForJS("!panel.open && field.getBoundingClientRect().bottom<=dock.getBoundingClientRect().top+1")
            try browser.assertJS("appAgent.workspace.setSheetSnap(panel,'100%')")
            _ = try browser.evaluate("dock.setAttribute('material','plain'); null")
            try browser.waitForJS("!panel.hasAttribute('data-aa-scroll-under') && rows.getBoundingClientRect().bottom<=dock.getBoundingClientRect().top+1")
        }
        run("sheet/dock clearance is independent of a pending WebKit viewport resize") {
            let browser = try H5Browser(content: page("""
                <details id=panel data-appagent-sheet="attached" data-appagent-initial="40%">
                  <summary>Search</summary><div id=rows><div style="height:1200px"></div></div>
                </details>
                <aa-tabbar id=dock><aa-tab selected>Home</aa-tab></aa-tabbar>
                """, slot: true))
            defer {
                browser.close()
            }
            try browser.load()
            _ = try browser.evaluate("""
                window.__appAgentWorkspaceLayout({
                    epoch:7, active:true, hasSlot:true, prefersViewportSheet:true, width:400, height:893,
                    insets:{
                        top:59, bottom:34
                    }
                });
                window.seam = () => Math.abs(rows.getBoundingClientRect().bottom - dock.getBoundingClientRect().top);
                null
                """)
            try browser.waitForJS("innerHeight===800 && rows.getBoundingClientRect().bottom===innerHeight && panel.offsetHeight===388")
            _ = try browser.evaluate("dock.setAttribute('variant','full'); null")
            try browser.waitForJS("dock.offsetHeight===90 && seam()<=1 && panel.offsetHeight===388")
        }
        run("sheet/page navigation and local tabs have independent selection, size and lifetime") {
            let browser = try H5Browser(content: page("""
                <details id=panel data-appagent-sheet="attached" data-appagent-initial="300px">
                  <summary id=grip>Search</summary>
                  <div id=rows><div style="height:1400px"></div></div>
                  <aa-tabbar id=localTabs><aa-tab selected>List</aa-tab><aa-tab id=grid>Grid</aa-tab></aa-tabbar>
                </details>
                <aa-tabbar id=pageTabs><aa-tab selected id=home>Home</aa-tab><aa-tab id=profile>Profile</aa-tab></aa-tabbar>
                """, slot: true))
            defer {
                browser.close()
            }
            try browser.load()
            _ = try browser.evaluate("""
                window.mount = bottom => window.__appAgentWorkspaceLayout({
                    epoch:7, active:true, hasSlot:true, prefersViewportSheet:true, width:400, height:800,
                    insets:{
                        top:50, bottom
                    }
                });
                window.edge = n => n.getBoundingClientRect().bottom;
                mount(34);
                null
                """)
            try browser.waitForJS("edge(pageTabs)===766 && edge(localTabs)===710 && edge(rows)===666")
            _ = try browser.evaluate("grid.click(); null")
            try browser.assertJS("grid.hasAttribute('selected') && home.hasAttribute('selected')")
            try browser.assertJS("appAgent.workspace.setSheetSnap(panel,'collapsed')")
            try browser.waitForJS("edge(grip)===666 && edge(pageTabs)===766")
            _ = try browser.evaluate("pageTabs.style.height='66px'; null")
            try browser.waitForJS("edge(grip)===656 && edge(localTabs)===700")
            _ = try browser.evaluate("mount(20); null")
            try browser.waitForJS("edge(grip)===670 && edge(pageTabs)===780")
            _ = try browser.evaluate("pageTabs.remove(); null")
            try browser.waitForJS("edge(grip)===736 && edge(localTabs)===780")
            _ = try browser.evaluate("""
                document.body.insertAdjacentHTML('beforeend','<nav id=custom data-aa-dock style="height:60px">Menu</nav>');
                null
                """)
            try browser.waitForJS("edge(grip)===676 && edge(custom)===780 && edge(localTabs)===720")
            _ = try browser.evaluate("custom.style.cssText='height:60px;box-sizing:content-box;padding-bottom:10px'; null")
            try browser.waitForJS("edge(localTabs)===710")
            _ = try browser.evaluate("panel.remove(); null")
            try browser.assertJS("custom.isConnected && edge(custom)===780")
        }
        run("sheet/attached search follows drag while footer and standalone top search stay pinned") {
            let page = """
                <button id=top style="position:fixed;top:60px;left:10px">Separate search</button>
                <details data-appagent-sheet="attached" data-appagent-initial="300px">
                  <summary><button id=search onclick="this.textContent='Ready'">Search</button></summary>
                  <div id=body><div style="height:1600px">Rows</div></div>
                </details>
                <aa-tabbar><aa-tab selected>Home</aa-tab><aa-tab>More</aa-tab></aa-tabbar>
                """
            let report = try verify(page, steps: [
                ["action":"tap", "target":"#search", "property":"text", "equals":"Ready"],
                ["action":"assert", "target":"details", "property":"height", "equals":376],
                ["action":"dragUp", "target":"#body", "observe":"#search", "property":"top", "change":"decrease"],
                ["action":"assert", "target":"aa-tabbar", "property":"top", "equals":724],
                ["action":"dragDown", "target":"summary", "observe":"details", "property":"top", "change":"increase"],
                ["action":"assert", "target":"#top", "property":"top", "equals":60],
                ["action":"assert", "target":"aa-tabbar", "property":"top", "equals":724]
            ], slot: true, viewport: true)
            try require(report.objectValue?["passed"] == .bool(true), "\(report)")
        }
        run("sheet/footer reserves space even collapsed and updates after resizing or removal") {
            let browser = try H5Browser(content: page("""
                <details id=panel data-appagent-sheet="attached" data-appagent-initial="300px">
                  <summary style="height:55px">Search</summary>
                  <div id=rows><div style="height:900px"></div></div>
                  <footer id=bar style="height:64px">Pinned</footer>
                </details>
                """, slot: true))
            defer {
                browser.close()
            }
            try browser.load()
            try browser.layout()
            try browser.waitForJS("panel.offsetHeight===300 && rows.offsetHeight===181 && bar.getBoundingClientRect().top===736")
            try browser.assertJS("appAgent.workspace.setSheetSnap(panel,'collapsed')")
            try browser.waitForJS("panel.offsetHeight===119 && !panel.getAnimations().length && bar.getBoundingClientRect().top===736")
            _ = try browser.evaluate("bar.style.height='72px'; null")
            try browser.waitForJS("panel.offsetHeight===127 && bar.getBoundingClientRect().top===728")
            try browser.assertJS("appAgent.workspace.setSheetSnap(panel,'300px')")
            try browser.waitForJS("rows.offsetHeight===173 && !panel.getAnimations().length")
            _ = try browser.evaluate("bar.remove(); null")
            try browser.waitForJS("rows.offsetHeight===245 && !panel.querySelector('summary').hasAttribute('aria-expanded')")
        }
        run("verify/local panel check targets connected bars and scroll-only bottom panels") {
            let sheet = """
                <details data-appagent-sheet="attached" data-appagent-initial="300px">
                    <summary>Panel</summary><div>Body</div>
                </details>
                """
            let fixed = """
                <section style="position:fixed;inset:auto 0 0;height:320px">
                  <div style="height:240px;overflow:auto"><div style="height:1300px">List</div></div>
                </section>
                """
            let adjacent = "<button style='position:fixed;left:5%;width:90%;height:50px;bottom:330px'>Search</button>"
            let top = "<input type=search style='position:fixed;left:5%;width:90%;top:50px;height:48px'>"
            let pinned = "<button data-aa-above style='width:90%;height:50px'>Search</button>"
            let bottom = "<button style='position:fixed;bottom:0;width:90%;height:40px'>Bottom</button>"
            for sample in [top + sheet, pinned + sheet, bottom + sheet] {
                let report = try verify(sample, steps: [], slot: true, viewport: true)
                try require(report.objectValue?["layoutWarnings"] == nil && report.objectValue?["componentHints"] == nil, "\(report)")
            }
            let standalone = try verify(fixed, steps: [], slot: true)
            try require(standalone.objectValue?["layoutWarnings"] == nil, "\(standalone)")
            for (sample,expected) in [(adjacent + sheet,"did not follow"), (fixed, "stayed fixed")] {
                let report = try verify(sample, steps: [], slot: true, viewport: true)
                let messages = report.objectValue?["layoutWarnings"]?.arrayValue?.compactMap(\.stringValue) ?? []
                try require(messages.contains {
                    $0.contains(expected) && $0.contains("px")
                }, "\(report)")
            }
        }
        run("verify/custom moving panel and explicit single stop are allowed") {
            let custom = """
                <section id="panel" style="position:fixed;bottom:0;left:0;right:0;height:320px">
                  <div style="height:240px;overflow:auto">Custom list</div>
                </section>
                <script>
                panel.addEventListener('touchmove', () => {
                    panel.style.height = '420px';
                });
                </script>
                """
            let fixed = """
                <details data-appagent-sheet data-appagent-snaps="300px">
                    <summary>Fixed</summary><div>Content</div>
                </details>
                """
            for sample in [custom, fixed] {
                let report = try verify(sample, steps: [], slot: true, viewport: true)
                try require(report.objectValue?["layoutWarnings"] == nil, "\(report)")
            }
        }
        run("verify/DOM result is separate from a device receipt without repeated component hints") {
            let report = try verify("""
                <nav style="position:fixed;bottom:24px">
                    <button id=first class=active onclick="hostApp.send('search');this.textContent='Ready'">Home</button>
                    <button>Explore</button><button>Profile</button>
                </nav>
                """, steps: [
                    ["action":"tap", "target":"#first", "property":"text", "equals":"Ready"]
                ], slot: true, viewport: true)
            try require(report.objectValue?["domPassed"] == .bool(true) &&
                        report.objectValue?["passed"] == .bool(false) &&
                        report.objectValue?["requiresDevice"] == .array([.string("send")]) &&
                        report.objectValue?["componentHints"] == nil, "\(report)")
        }
        run("sheet/slot material and initial height are independent from explicit stops") {
            let browser = try H5Browser(content: page("""
                <details data-appagent-sheet data-appagent-initial="225px" id="panel">
                  <summary>Title</summary><div>Body</div></details>
                """, slot: true))
            defer {
                browser.close()
            }
            try browser.load()
            try browser.layout()
            try browser.waitForJS("panel.offsetHeight === 225")
            try browser.wait("default sheet has native glass") {
                (browser.messages(ofType: "glass").last?["items"] as? [Any])?.count == 1
            }
            try browser.assertJS("""
                getComputedStyle(panel).backgroundColor === "rgba(0, 0, 0, 0)" &&
                !appAgent.workspace.setSheetSnap(panel, "50%") && appAgent.workspace.setSheetSnap(panel, "100%")
                """)
            try browser.waitForJS("panel.offsetHeight === 800")
            _ = try browser.evaluate("""
                panel.dataset.appagentSheetMaterial = "plain";
                panel.dataset.appagentSnaps = "collapsed 225px 75%";
                null
                """)
            try browser.waitForJS("panel.offsetHeight === 600")
            try browser.assertJS("!appAgent.workspace.setSheetSnap(panel, '100%')")
            try browser.wait("plain material removes native glass") {
                (browser.messages(ofType: "glass").last?["items"] as? [Any])?.isEmpty == true
            }
        }

        run("verify/body drag preserves a usable wrapped summary and verifies content transitions") {
            let html = """
                <details id="sheet" data-appagent-sheet open>
                <summary><span style="display:block;height:60px">Nearby</span>
                <input id="query" oninput="output.textContent=this.value"><button id="clear" onclick="query.value='';output.textContent='Cleared'">Clear</button>
                </summary><div id="body" style="height:100px">Drag here</div></details>
                <span id="output"></span><script>hostApp.invoke("optional", {})</script>
                """
            let report = try verify(html, steps: [
                ["action": "dragDown", "target": "#body", "observe": "#sheet", "property": "open", "equals": false],
                ["action": "assert", "target": "#body", "property": "visible", "equals": false],
                ["action": "assert", "target": "#query", "property": "visible", "equals": true],
                ["action": "input", "target": "#query", "value": "Library", "observe": "#output", "property": "text", "equals": "Library"],
                ["action": "tap", "target": "#clear", "observe": "#output", "property": "text", "equals": "Cleared"],
                ["action": "dragUp", "target": "summary span", "observe": "#sheet", "property": "open", "equals": true]
            ])
            try require(report.objectValue?["passed"] == .bool(true)
                        && report.objectValue?["skippedNativeDuringLoad"] == .array([.string("invoke")]), "\(report)")
        }
        run("verify/tap uses the part exposed by a horizontal scroll container") {
            let report = try verify("""
                <div id="strip" style="margin-left:110px;width:160px;overflow:auto;white-space:nowrap">
                  <button id="off" style="width:100px">Off</button><button id="part" style="width:120px"
                    onclick="this.textContent='Selected'">Choose</button><span style="display:inline-block;width:300px"></span>
                </div>
                <script>document.getElementById('strip').scrollLeft = 190;</script>
                """, steps: [
                ["action": "assert", "target": "#off", "property": "visible", "equals": false],
                ["action": "assert", "target": "#part", "property": "visible", "equals": true],
                ["action": "tap", "target": "#part", "property": "text", "equals": "Selected"]
            ])
            try require(report.objectValue?["passed"] == .bool(true), "\(report)")
        }
        run("verify/decorative handle fails with unchanged measured height") {
            let report = try verify("<aside style='height:140px'><div>Handle</div></aside>", steps: [
                ["action": "dragDown", "target": "div", "observe": "aside", "property": "height", "change": "decrease"]
            ])
            let step = report.objectValue?["steps"]?.arrayValue?.first?.objectValue
            try require(report.objectValue?["passed"] == .bool(false) && step?["before"] == .number(140)
                        && step?["after"] == .number(140), "\(report)")
        }
        run("verify/collection text, unchanged expectation and pre-commit input") {
            let report = try verify("""
                <input type=number min=1 max=10 value=5 oninput="document.querySelector('b').textContent=this.value">
                <b>5</b><b>constant</b>
                """, steps: [
                ["action":"type", "target":"input", "value":"25", "property":"valid", "equals":false],
                ["action":"input", "target":"input", "value":"25"],
                ["action":"assert", "target":"b", "property":"text", "equals":["10","constant"]],
                ["action":"input", "target":"input", "value":"7", "observe":"b:last-of-type", "property":"text", "equals":"constant"]
            ])
            let steps = report.objectValue?["steps"]?.arrayValue
            try require(report.objectValue?["passed"] == .bool(true) && steps?.last?.objectValue?["changed"] == .bool(false),
                        "\(report)")
        }
        run("verify/shared changes update the isolated page before resolving") {
            let report = try verify("""
                <button onclick="appAgent.workspace.setShared('choice','B').then(() => this.textContent=appAgent.workspace.shared.choice)">A</button>
                """, steps: [
                ["action":"tap", "target":"button", "property":"text", "equals":"B"]
            ])
            try require(report.objectValue?["passed"] == .bool(true), "\(report)")
        }
        run("verify/cached data follows the input on the isolated page") {
            let report = try verify("""
                <button onclick="choose(this)">start</button>
                <script>
                async function choose(button) {
                    const w = appAgent.workspace;
                    await w.setShared("choice", "A");
                    await w.setCachedData("result", "A1", w.shared);
                    await w.setShared("choice", "B");
                    if (w.data.result !== undefined) return;
                    await w.setShared("choice", "A");
                    button.textContent = w.data.result;
                }
                </script>
                """, steps: [
                ["action":"tap", "target":"button", "property":"text", "equals":"A1"]
            ], cacheKeys: ["result": ["choice"]])
            try require(report.objectValue?["passed"] == .bool(true), "\(report)")
        }
        run("verify/no-op clicks cannot prove an interaction") {
            let report = try verify("<button>Done</button>", steps: [
                ["action":"tap", "target":"button", "property":"text", "equals":"Done"]
            ])
            try require(report.objectValue?["passed"] == .bool(false), "\(report)")
        }
        run("verify/layout initialization is separate from user actions") {
            let report = try verify("""
                <script>window.addEventListener("appagent:layout", () => hostApp.send("bootstrap",{}), {
                    once:true
                })</script>
                <button onclick="this.textContent='Ready'">Start</button>
                """, steps: [
                ["action": "tap", "target": "button", "property": "text", "equals": "Ready"]
            ])
            try require(report.objectValue?["passed"] == .bool(true)
                        && report.objectValue?["skippedNativeDuringLoad"] == .array([.string("send")]), "\(report)")
        }
        run("verify/native effects require a device even after an optimistic update") {
            let report = try verify("<button onclick=\"hostApp.send('open',{});this.textContent='Done'\">Go</button>", steps: [
                ["action": "tap", "target": "button", "property": "text", "equals": "Done"]
            ])
            try require(report.objectValue?["passed"] == .bool(false) && report.objectValue?["requiresDevice"] == .array([.string("send")]),
                        "\(report)")
        }
        run("verify/scroll then commit bounded numeric input and update dependents") {
            let report = try verify("""
                <div style="overflow:auto;height:120px"><div style="height:1100px"></div>
                <input type=number min=5 max=30 value=9 oninput="document.querySelector('output').textContent=this.value">
                <output>9</output></div>
                """, steps: [
                ["action": "scroll", "target": "input", "property": "visible", "equals": true],
                ["action": "input", "target": "input", "value": "300", "property": "value", "equals": "30"],
                ["action": "input", "target": "input", "value": "-1", "observe": "output", "property": "text", "equals": "5"],
                ["action": "assert", "target": "input", "property": "valid", "equals": true]
            ])
            try require(report.objectValue?["passed"] == .bool(true), "\(report)")
        }
        run("verify/form validation stays with the page") {
            let report = try verify("<form><input type=number min=1 max=10></form>", steps: [
                ["action": "input", "target": "input", "value": "30", "property": "valid", "equals": false],
                ["action": "assert", "target": "input", "property": "value", "equals": "30"]
            ])
            try require(report.objectValue?["passed"] == .bool(true), "\(report)")
        }
        run("webkit/real custom-scheme HTML, external JS/CSS/SVG, initial bridge state") {
            let browser = try H5Browser(content: page("""
                <link rel="stylesheet" href="assets/main.css">
                <script src="assets/main.js"></script>
                <body><div id="fixture">hello</div><img id="icon" src="assets/icon.svg"></body>
                """, resources: [
                    "assets/main.js": """
                    window.resourceLoaded = true;
                    window.stateAtLoad = window.appAgent.workspace.state.initial;
                    window.layoutEvents = [];
                    window.addEventListener("appagent:layout", event => {
                        window.layoutEvents.push(event.detail);
                    });
                    """,
                    "assets/main.css": """
                    #fixture {
                        color: rgb(12, 34, 56);
                    }
                    """,
                    "assets/icon.svg": """
                    <svg xmlns="http://www.w3.org/2000/svg" width="2" height="3"></svg>
                    """
                ], slot: true), state: ["initial": "中文", "nested": "{\"value\":1}"])
            defer {
                browser.close()
            }
            try browser.load()
            try browser.assertJS("""
            window.resourceLoaded === true && window.stateAtLoad === "中文"
                && getComputedStyle(document.getElementById("fixture")).color === "rgb(12, 34, 56)"
                && document.getElementById("icon").naturalWidth === 2
                && getComputedStyle(document.body).backgroundColor === "rgba(0, 0, 0, 0)"
            """)
            schemeTests(webView: browser.webView)
            bridgeTests(browser)
            cspTests(browser)
        }
        run("sheet/custom bottom sheet follows the finger, settles and cancels") {
            let browser = try H5Browser(content: page("""
                <details id="sheet" open style="position:fixed;bottom:0;padding-bottom:16px">
                    <summary style="display:block;height:44px"><span id="grip">Places</span></summary>
                    <div id="rows" style="max-height:180px;overflow-y:auto"><p style="height:500px">Body</p></div>
                </details>
                """, slot: true))
            defer {
                browser.close()
            }
            try browser.load()
            try browser.assertJS("""
                (() => {
                    const bind = appAgent.workspace.enableSheetSwipe;
                    if (!bind(sheet) || !bind(sheet) || bind(grip)) {
                        return false;
                    }
                    function touch(type, y, target = grip) {
                        const event = new Event(type, {bubbles: true, cancelable: true});
                        const point = {identifier: 1, clientX: 10, clientY: y};
                        event.touches = type === "touchstart" || type === "touchmove" ? [point] : [];
                        event.changedTouches = [point];
                        target.dispatchEvent(event);
                        return event.defaultPrevented;
                    }
                    const top = () => sheet.getBoundingClientRect().top;
                    const expanded = top();
                    touch("touchstart", 30);
                    if (!touch("touchmove", 70) || top() !== expanded + 40) {
                        return false;
                    }
                    touch("touchcancel", 70);
                    if (!sheet.open || top() !== expanded) {
                        return false;
                    }
                    touch("touchstart", 30);
                    touch("touchmove", 130);
                    if (!touch("touchend", 130) || sheet.open) {
                        return false;
                    }
                    const collapsed = top();
                    touch("touchstart", 140);
                    touch("touchmove", 90);
                    if (top() !== collapsed - 50) {
                        return false;
                    }
                    touch("touchmove", 136);
                    touch("touchend", 136);
                    if (sheet.open || top() !== collapsed) {
                        return false;
                    }
                    touch("touchstart", 140);
                    touch("touchmove", 40);
                    touch("touchend", 40);
                    touch("touchstart", 30, rows);
                    if (touch("touchmove", 120, rows) || touch("touchend", 120, rows)) {
                        return false;
                    }
                    rows.scrollTop = 60;
                    return sheet.open && top() === expanded && rows.scrollTop === 60;
                })()
                """)
        }
        run("sheet/plain HTML disclosure keeps browser interaction") {
            let browser = try H5Browser(content: page("""
                <details id="plain"><summary>More</summary><p>Body</p></details>
                """))
            defer {
                browser.close()
            }
            try browser.load()
            try browser.assertJS("""
                (() => {
                    const summary = plain.firstElementChild;
                    for (const [type, y] of [["touchstart", 80], ["touchmove", 45], ["touchend", 20]]) {
                        const event = new Event(type, {
                            bubbles: true, cancelable: true
                        });
                        const point = {
                            identifier: 1, clientX: 5, clientY: y
                        };
                        event.touches = type === "touchend" ? [] : [point];
                        event.changedTouches = [point];
                        summary.dispatchEvent(event);
                        if (event.defaultPrevented || plain.open) {
                            return false;
                        }
                    }
                    summary.click();
                    return plain.open;
                })()
                """)
        }
        run("images/pending avatar does not occupy the page action channel") {
            var pending: CheckedContinuation<Data?, Never>?
            let images = AppAgentWorkspaceImageSchemeHandler { _ in
                await withCheckedContinuation { continuation in
                    pending = continuation
                }
            }
            let browser = try H5Browser(content: page("<img id='avatar'><button id='search'>Search</button>"), images: images)
            defer {
                pending?.resume(returning: nil)
                browser.close()
            }
            try browser.load()
            _ = try browser.evaluate("""
                avatar.src = "app-host-image://asset/user-avatar";
                search.onclick = () => hostApp.invoke("open_page", {}).then(r => window.opened = r.ok);
                null
                """)
            try browser.wait("image lookup") {
                pending != nil
            }
            _ = try browser.evaluate("search.click(); null")
            try browser.wait("search action while avatar pending") {
                !browser.messages(ofType: "invoke").isEmpty
            }
            guard let id = browser.messages(ofType: "invoke").last?["callID"] as? Int else {
                throw H5TestFailure(description: "missing action ID")
            }
            _ = try browser.evaluate("window.__appAgentInvokeResult(\(id), {ok: true}); null")
            try browser.waitForJS("window.opened === true && !avatar.complete")
        }
        run("images/named runtime image loads and missing or invalid images fall back") {
            var names: Set<String> = []
            let images = AppAgentWorkspaceImageSchemeHandler { name in
                names.insert(name)
                guard name == "user-avatar" else {
                    return nil
                }
                return Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jRZkAAAAASUVORK5CYII=")
            }
            let browser = try H5Browser(content: page("""
                <img id="avatar" src="app-host-image://asset/user-avatar">
                <img id="missing" src="app-host-image://asset/unavailable" onerror="this.hidden=true">
                <img id="invalid" src="app-host-image://asset/sub/user-avatar" onerror="this.hidden=true">
                """), images: images)
            defer {
                browser.close()
            }
            try browser.load()
            try browser.waitForJS("avatar.naturalWidth === 1 && missing.hidden && invalid.hidden")
            try require(names == ["user-avatar", "unavailable"])
        }
        run("sheet/grabber moves one stop at a time and updates position-specific content") {
            let browser = try H5Browser(content: page("""
                <style>
                    .panel { height: 44vh; min-height: 300px; }
                    #sheet {
                        --appagent-sheet-summary-height: 65px;
                        --appagent-sheet-mid-height: 44vh;
                        --appagent-sheet-max-height: 72vh;
                    }
                    #sheet:not([open][data-appagent-sheet-size="large"]) .extra { display: none; }
                </style>
                <details id="sheet" class="panel" data-appagent-sheet="attached" data-appagent-sheet-size="medium" open>
                    <summary id="grip">Places</summary><div id="rows"><p>Nearby</p><p class="extra">All places</p></div>
                </details>
                """, slot: true))
            defer {
                browser.close()
            }
            try browser.load()
            try browser.assertJS("""
                (() => {
                    const top = () => sheet.getBoundingClientRect().top;
                    const extraShown = () => rows.querySelector(".extra").getBoundingClientRect().height > 0;
                    function touch(type, y) {
                        const event = new Event(type, {bubbles: true, cancelable: true});
                        const point = {identifier: 1, clientX: 60, clientY: y};
                        event.touches = type === "touchend" || type === "touchcancel" ? [] : [point];
                        event.changedTouches = [point];
                        grip.dispatchEvent(event);
                    }
                    function drag(dy, end = "touchend") {
                        touch("touchstart", 180);
                        touch("touchmove", 180 + dy);
                        touch(end, 180 + dy);
                    }
                    const middle = top();
                    drag(45, "touchcancel");
                    if (top() !== middle || extraShown()) {
                        return false;
                    }
                    drag(75);
                    const collapsed = top();
                    if (sheet.open || Math.abs(innerHeight - collapsed - 65) > 1 || collapsed <= middle || extraShown()) {
                        return false;
                    }
                    drag(-75);
                    if (!sheet.open || top() !== middle || extraShown()) {
                        return false;
                    }
                    touch("touchstart", 180);
                    touch("touchmove", 150);
                    if (Math.abs(top() - (middle - 30)) > 1) {
                        return false;
                    }
                    touch("touchend", 112);
                    if (top() >= middle || !extraShown() || sheet.getBoundingClientRect().bottom !== innerHeight) {
                        return false;
                    }
                    grip.dispatchEvent(new KeyboardEvent("keydown", {key: "ArrowDown", bubbles: true}));
                    return top() === middle && !extraShown();
                })()
                """)
        }
        run("sheet/progressive updates bind a replacement grip before its first drag") {
            let browser = try H5Browser(content: page("<main id='root'></main>"))
            defer {
                browser.close()
            }
            try browser.load()
            _ = try browser.evaluate("""
                root.innerHTML = '<details id="sheet" data-appagent-sheet open><summary>Places</summary><div>Nearby</div></details>';
                null
                """)
            try browser.waitForJS("sheet.firstElementChild.style.touchAction === 'none'")
            _ = try browser.evaluate("""
                sheet.firstElementChild.outerHTML = '<summary id="newGrip">Updated</summary>';
                null
                """)
            try browser.waitForJS("newGrip.style.touchAction === 'none'")
            try browser.assertJS("""
                (() => {
                    for (const [type, y] of [["touchstart", 80], ["touchmove", 110], ["touchend", 140]]) {
                        const event = new Event(type, {bubbles: true, cancelable: true});
                        const point = {identifier: 1, clientX: 10, clientY: y};
                        event.touches = type === "touchend" ? [] : [point];
                        event.changedTouches = [point];
                        newGrip.dispatchEvent(event);
                    }
                    return !sheet.open;
                })()
                """)
        }
        run("sheet/attached panel meets the bottom and its content scrolls within the design height") {
            let browser = try H5Browser(content: page("""
                <details id="sheet" data-appagent-sheet="attached" open style="--appagent-sheet-max-height:40vh">
                <summary>Places</summary><div id="rows"><p style="height:1400px">Distances</p></div></details>
                """, slot: true))
            defer {
                browser.close()
            }
            try browser.load()
            try browser.assertJS("""
                (() => {
                    document.documentElement.style.setProperty("--appagent-safe-bottom", "34px");
                    const rect = sheet.getBoundingClientRect();
                    rows.scrollTop = 100;
                    const contentFits = rect.bottom === innerHeight && Math.abs(rect.height - innerHeight * 0.4) <= 1
                        && rows.getBoundingClientRect().bottom === innerHeight - 34 && rows.scrollTop === 100;
                    sheet.open = false;
                    return contentFits && sheet.getBoundingClientRect().bottom === innerHeight
                        && sheet.querySelector("summary").getBoundingClientRect().bottom === innerHeight - 34;
                })()
                """)
        }
        run("sheet/page CSS controls the panel material and corners") {
            let browser = try H5Browser(content: page("""
                <style>
                details {
                    background: linear-gradient(white, transparent);
                    border-radius: 34px;
                }
                </style>
                <details data-appagent-sheet><summary>Places</summary><div>Nearby</div></details>
                """, slot: true))
            defer {
                browser.close()
            }
            try browser.load()
            try browser.assertJS("""
                (() => {
                    const style = getComputedStyle(document.querySelector("details"));
                    return style.backgroundImage.includes("linear-gradient")
                        && style.borderTopLeftRadius === "34px" && style.position === "fixed";
                })()
                """)
        }
        run("sheet/first-write markup respects safe edges, native controls and available height") {
            let browser = try H5Browser(content: page("""
                <span id="titleChip" data-appagent-top style="margin-inline:0;right:auto">Route</span>
                <details id="sheet" data-appagent-sheet><summary><span id="handle">Three stops</span></summary>
                <div id="rows"><p style="height:1600px">Distances</p></div></details>
                """, slot: true))
            defer {
                browser.close()
            }
            try browser.load()
            _ = try browser.evaluate("""
                window.testLayout = {
                    epoch: 1, active: true, hasSlot: true, width: innerWidth, height: innerHeight,
                    insets: {
                        top: 54, left: 30, right: 18, bottom: 34
                    },
                    overlays: [{kind: "inputBar", rect: {
                        x: 0, y: innerHeight - 100, width: innerWidth, height: 50
                    }}]
                };
                window.__appAgentWorkspaceLayout(testLayout);
                null
                """)
            try browser.waitForJS("titleChip.getBoundingClientRect().left === 86")
            try browser.assertJS("""
                (() => {
                    const bounds = () => sheet.getBoundingClientRect();
                    if (sheet.open || bounds().height !== 48 || bounds().bottom !== innerHeight - 108
                        || titleChip.getBoundingClientRect().top !== 62 || bounds().left < 30
                        || bounds().right > innerWidth - 18) {
                        return false;
                    }
                    const collapsedTop = bounds().top;
                    for (const [type, y] of [["touchstart", 90], ["touchmove", 55], ["touchend", 20]]) {
                        const event = new Event(type, {bubbles: true, cancelable: true});
                        const point = {identifier: 5, clientX: 12, clientY: y};
                        event.touches = type === "touchend" ? [] : [point];
                        event.changedTouches = [point];
                        handle.dispatchEvent(event);
                        if (type === "touchmove" && bounds().top !== collapsedTop - 35) {
                            return false;
                        }
                    }
                    rows.scrollTop = 80;
                    if (!sheet.open || rows.scrollTop !== 80 || bounds().height > innerHeight * 0.6 + 1) {
                        return false;
                    }
                    sheet.querySelector("summary").click();
                    testLayout.insets = {
                        top: 54, left: 30, right: 18, bottom: 21
                    };
                    testLayout.overlays = [
                        {kind: "ball", rect: {
                            x: 8, y: 160, width: 48, height: 48
                        }},
                        {kind: "workspaceToggle", rect: {
                            x: 240, y: 160, width: 44, height: 44
                        }}
                    ];
                    window.__appAgentWorkspaceLayout(testLayout);
                    return !sheet.open && bounds().bottom === innerHeight - 29
                        && titleChip.getBoundingClientRect().left === 86 && titleChip.getBoundingClientRect().top === 62;
                })()
                """)
        }
        run("sheet/first-screen clearance indents only overlapping content and stays fixed during scroll and docking") {
            let browser = try H5Browser(content: page("""
                <style>
                body {
                    min-height:2000px
                }
                #card {
                    position:absolute;
                    left:16px;
                    right:16px;
                    top:19px;
                    padding:12px;
                    background:#fff
                }
                #title, #other, #later {
                    margin:0;
                    line-height:22px;
                    font-size:18px
                }
                #later {
                    position:absolute;
                    top:180px;
                    left:28px;
                    right:28px
                }
                </style>
                <section id="card"><h1 id="title" data-appagent-avoid-toggle>四条骑行路线</h1>
                <p id="other" data-appagent-avoid-toggle>Stops</p></section>
                <p id="later" data-appagent-avoid-toggle>Below the header</p>
                """, slot: true))
            defer {
                browser.close()
            }
            try browser.load()
            _ = try browser.evaluate("""
                window.setLayout = (active, x, y) => window.__appAgentWorkspaceLayout({
                    epoch:1, active, hasSlot:true, width:innerWidth, height:innerHeight,
                    overlays:[{kind:"workspaceToggle", rect:{
                        x, y, width:44, height:44
                    }}]
                });
                window.rectOfText = row => {
                    const range = document.createRange();
                    range.selectNodeContents(row);
                    return range.getBoundingClientRect();
                };
                window.before = [card.getBoundingClientRect().top, rectOfText(title).top,
                    rectOfText(other).top, rectOfText(other).left];
                setLayout(false, 6, 6);
                null
                """)
            try browser.assertJS("getComputedStyle(title).paddingLeft === '0px'")
            _ = try browser.evaluate("setLayout(true, 6, 6); null")
            try browser.waitForJS("getComputedStyle(title).paddingLeft === '28px'")
            try browser.assertJS("""
                card.getBoundingClientRect().top === before[0] && card.getBoundingClientRect().left === 16
                && rectOfText(title).top === before[1] && rectOfText(title).left === 56
                && rectOfText(other).top === before[2] && rectOfText(other).left === before[3]
                && rectOfText(later).left === 28
                """)
            _ = try browser.evaluate("""
                window.scrollTo(0, 153);
                requestAnimationFrame(() => requestAnimationFrame(() => {
                    window.didScroll = true;
                }));
                null
                """)
            try browser.waitForJS("window.didScroll === true")
            try browser.assertJS("""
                window.scrollY === 153 && rectOfText(later).top < 50
                && rectOfText(later).left === 28 && rectOfText(title).left === 56
                """)
            _ = try browser.evaluate("""
                setLayout(true, innerWidth - 50, 28);
                window.dispatchEvent(new Event("resize"));
                requestAnimationFrame(() => requestAnimationFrame(() => {
                    window.didDock = true;
                }));
                null
                """)
            try browser.waitForJS("window.didDock === true")
            try browser.assertJS("""
                rectOfText(later).left === 28 && rectOfText(title).left === 56
                && rectOfText(other).left === before[3] && card.getBoundingClientRect().left === 16
                """)
        }
        run("sheet/a wide first-screen floating label clears the corner below when needed") {
            let browser = try H5Browser(content: page("""
                <div id="wideLabel" data-appagent-top style="width:auto">Heading</div>
                """, slot: true))
            defer {
                browser.close()
            }
            try browser.load()
            _ = try browser.evaluate("""
                window.__appAgentWorkspaceLayout({
                    epoch:1, active:true, hasSlot:true, width:innerWidth, height:innerHeight,
                    insets:{
                        top:20, left:10, right:12, bottom:0
                    }, overlays:[]
                });
                null
                """)
            try browser.waitForJS("wideLabel.getBoundingClientRect().top === 76")
            try browser.assertJS("wideLabel.getBoundingClientRect().left === 18")
        }
        run("bridge/auto passthrough: transparent areas reach the slot view, painted elements keep touches") {
            let browser = try H5Browser(content: page("""
                <div id="wrap" style="position:absolute;inset:0">
                    <div id="card" style="position:absolute;top:0;left:0;right:0;height:60px;
                        background:linear-gradient(#fff, rgba(255,255,255,0))">标题</div>
                    <div id="hint" style="position:absolute;top:300px;left:0;right:0;height:40px;
                        pointer-events:none;background:#fff">不挡插槽</div>
                    <button id="go" style="position:absolute;bottom:20px;left:20px;width:100px;height:40px">导航</button>
                </div>
                """, slot: true))
            defer {
                browser.close()
            }
            try browser.load()
            try browser.layout()
            let latestAuto = { @MainActor () -> [String: Any]? in
                browser.messages(ofType: "setTouchRegions").last { message in
                    (message["rects"] as? [Any])?.isEmpty == false
                }
            }
            try browser.wait("automatic touch regions") {
                latestAuto() != nil
            }
            guard let message = latestAuto(),
                  let revision = message["revision"] as? Int,
                  let rects = message["rects"] as? [[Double]],
                  let blocks = message["blocks"] as? [[Double]] else {
                throw H5TestFailure(description: "malformed automatic payload")
            }
            try require(rects == [[0, 0, 400, 800]], "auto mode hands the whole viewport to the slot view: \(rects)")
            var policy = AppAgentWorkspaceUIPolicy()
            for _ in 0..<7 {
                policy.invalidate(size: CGSize(width: 400, height: 800))
            }
            let toRect = { (values: [Double]) -> CGRect in
                CGRect(x: values[0], y: values[1], width: values[2], height: values[3])
            }
            try require(policy.accept(epoch: 7, revision: revision, viewport: CGSize(width: 400, height: 800),
                                      rects: rects.map(toRect), blocks: blocks.map(toRect)))
            let size = policy.nativeSize
            try require(policy.resolve(.touch(point: CGPoint(x: 200, y: 450), size: size, occlusions: [])) == .slot, "empty area → slot")
            try require(policy.resolve(.touch(point: CGPoint(x: 200, y: 320), size: size, occlusions: [])) == .slot, "pointer-events:none → slot")
            try require(policy.resolve(.touch(point: CGPoint(x: 200, y: 30), size: size, occlusions: [])) == .web, "card keeps touches")
            try require(policy.resolve(.touch(point: CGPoint(x: 60, y: 760), size: size, occlusions: [])) == .web, "button keeps touches")

            // 面板遮挡移动但网页布局未变：发布布局事件，无需扫描 DOM 或重发区域。
            let measurements = try browser.evaluate("""
            (() => {
                let scans = 0;
                let events = 0;
                function observeLayout() {
                    events++;
                }
                const original = document.createTreeWalker;
                document.createTreeWalker = function (...args) {
                    scans++;
                    return original.apply(this, args);
                };
                window.addEventListener("appagent:layout", observeLayout);
                try {
                    const current = window.appAgent.workspace.layout;
                    for (let y = 0; y < 12; y++) {
                        const rect = {x: 8, y, width: 40, height: 40};
                        window.__appAgentWorkspaceLayout({...current, overlays: [{kind: "ball", rect}]});
                    }
                    return [events, scans];
                } finally {
                    window.removeEventListener("appagent:layout", observeLayout);
                    document.createTreeWalker = original;
                }
            })()
            """)
            try require(measurements as? [Int] == [12, 0], "overlay events and touch scans: \(String(describing: measurements))")

            // 页面自己上报后接管：之后的内容变化既不撤销页面的区域，也不再自动上报。
            try browser.assertJS("window.appAgent.workspace.setTouchRegions([[0, 100, 400, 100]]) === true")
            try require(browser.messages(ofType: "setTouchRegions").last?["blocks"] as? [Any] != nil)
            let count = browser.messages(ofType: "setTouchRegions").count
            _ = try browser.evaluate("document.getElementById('card').textContent = '改了'; null")
            let deadline = Date().addingTimeInterval(0.5)
            try browser.wait("animation frames") {
                Date() >= deadline
            }
            try require(browser.messages(ofType: "setTouchRegions").count == count,
                        "manual mode stops automatic reports and keeps page regions")
        }
    }

    static func schemeTests(webView: WKWebView) {
        run("scheme/GET bytes, MIME, headers and exact callback sequence") {
            let handler = AppAgentWorkspaceSchemeHandler(content: try page("<main>page</main>", resources: [
                "a.js": "window.a=1;", "a.css": "body { color: red; }",
                "a.json": "{\"ok\":true}", "a.svg": "<svg/>"
            ]))
            for (path, mime, body) in [
                ("a.js", "application/javascript", "window.a=1;"),
                ("a.css", "text/css", "body { color: red; }"),
                ("a.json", "application/json", "{\"ok\":true}"),
                ("a.svg", "image/svg+xml", "<svg/>"),
                ("index.html", "text/html", "")
            ] {
                let task = H5SchemeTask(handler.documentURL.deletingLastPathComponent().appendingPathComponent(path))
                handler.webView(webView, start: task)
                try require(task.events == ["response", "data", "finish"], "\(path): \(task.events)")
                try require(task.response?.statusCode == 200 && task.response?.mimeType == mime)
                try require(task.response?.value(forHTTPHeaderField: "Cache-Control") == "no-store")
                try require(task.response?.value(forHTTPHeaderField: "X-Content-Type-Options") == "nosniff")
                try require(task.response?.value(forHTTPHeaderField: "Referrer-Policy") == "no-referrer")
                try require(task.response?.value(forHTTPHeaderField: "Content-Security-Policy") != nil)
                if path == "index.html" {
                    try require(String(decoding: task.data, as: UTF8.self).contains("<main>page</main>"))
                } else {
                    try require(task.data == Data(body.utf8))
                }
            }
        }
        run("scheme/reject cross-document, network, path traversal, query, auth and non-GET") {
            let handler = AppAgentWorkspaceSchemeHandler(content: try page(resources: ["a.js": "secret"]))
            let other = AppAgentWorkspaceSchemeHandler(content: try page())
            let origin = "\(AppAgentWorkspaceSchemeHandler.scheme)://\(handler.documentID)"
            let urls = [
                other.documentURL.absoluteString, "https://example.invalid/a.js",
                "file:///a.js", "\(origin)/missing.js", "\(origin)/../a.js",
                "\(origin)/%2e%2e/a.js", "\(origin)/%252e%252e/a.js",
                "\(origin)/a%2ejs", "\(origin)//a.js", "\(origin)/./a.js",
                "\(origin)/a.js?q=1", "\(origin)/a.js#fragment",
                "\(AppAgentWorkspaceSchemeHandler.scheme)://user@\(handler.documentID)/a.js",
                "\(AppAgentWorkspaceSchemeHandler.scheme)://\(handler.documentID):80/a.js"
            ]
            for text in urls {
                guard let url = URL(string: text) else {
                    throw H5TestFailure(description: "invalid test URL: \(text)")
                }
                let task = H5SchemeTask(url)
                handler.webView(webView, start: task)
                try require(task.events == ["error"] && task.data.isEmpty && task.response == nil, text)
            }
            for method in ["POST", "HEAD", "PUT"] {
                let task = H5SchemeTask(handler.documentURL, method: method)
                handler.webView(webView, start: task)
                try require(task.events == ["error"], method)
            }
        }
        run("scheme/invalidation revokes old page and resources without affecting new handler") {
            let first = AppAgentWorkspaceSchemeHandler(content: try page(resources: ["a.js": "old"]))
            let second = AppAgentWorkspaceSchemeHandler(content: try page(resources: ["a.js": "new"]))
            try require(first.documentID != second.documentID)
            first.invalidate()
            for path in ["index.html", "a.js"] {
                let task = H5SchemeTask(first.documentURL.deletingLastPathComponent().appendingPathComponent(path))
                first.webView(webView, start: task)
                try require(task.events == ["error"] && task.data.isEmpty)
            }
            let task = H5SchemeTask(second.documentURL.deletingLastPathComponent().appendingPathComponent("a.js"))
            second.webView(webView, start: task)
            try require(task.data == Data("new".utf8) && task.events.last == "finish")
        }
    }

    static func bridgeTests(_ browser: H5Browser) {
        run("bridge/state copy isolation and pre-layout data writes") {
            try browser.assertJS("""
            (() => {
                const copy = window.appAgent.workspace.state;
                copy.initial = "changed";
                return window.appAgent.workspace.state.initial === "中文"
                    && Object.isFrozen(window.appAgent) && Object.isFrozen(window.appAgent.workspace)
                    && Object.isFrozen(window.hostApp)
                    && Object.getOwnPropertyDescriptor(window, "appAgent").writable === false
                    && Object.getOwnPropertyDescriptor(window, "hostApp").writable === false
                    && window.appWorkspace === undefined;
            })()
            """)
            try browser.assertJS("window.appAgent.workspace.setTouchRegions([[1, 2, 30, 40]]) === false")
            _ = try browser.evaluate("""
            window.appAgent.workspace.setState("queued", "1");
            window.appAgent.workspace.setState("queued", "2");
            null
            """)
            try browser.wait("pre-layout state delivered") {
                browser.messages(ofType: "setState").count == 2
            }
            let states = browser.messages(ofType: "setState")
            try require(states[0]["value"] as? String == "1" && states[1]["value"] as? String == "2")
            try require(states[0]["documentID"] as? String == browser.handler.documentID)
            try browser.layout()
            try browser.assertJS("window.layoutEvents.at(-1).epoch === 7")
        }
        run("bridge/setState is text by key: message, delete, type and byte limits") {
            let initialCount = browser.messages(ofType: "setState").count
            _ = try browser.evaluate("window.appAgent.workspace.setState(\"text\", \"中文\"); null")
            try browser.wait("setState") {
                browser.messages(ofType: "setState").count > initialCount
            }
            let message = browser.messages(ofType: "setState").last!
            try require(message["key"] as? String == "text" && message["value"] as? String == "中文")
            _ = try browser.evaluate("window.appAgent.workspace.setState(\"text\", null); null")
            try browser.wait("delete") {
                browser.messages(ofType: "setState").last?["value"] is NSNull
            }
            try browser.assertJS("""
            (() => {
                if ("text" in window.appAgent.workspace.state) {
                    return false;
                }
                for (const [key, value] of [["", "x"], ["a".repeat(257), "x"], [1, "x"], ["k", 1], ["k", {}], ["k", undefined]]) {
                    try {
                        window.appAgent.workspace.setState(key, value);
                        return false;
                    } catch (error) {
                        if (!(error instanceof TypeError)) {
                            return false;
                        }
                    }
                }
                try {
                    window.appAgent.workspace.setState("p", "a".repeat(131072));
                    return false;
                } catch (error) {
                    return error instanceof RangeError && !("p" in window.appAgent.workspace.state);
                }
            })()
            """)
        }
        run("bridge/state pushed from native replaces state and fires appagent:state without reload") {
            _ = try browser.evaluate("""
            window.stateEvents = [];
            window.addEventListener("appagent:state", event => {
                window.stateEvents.push(event.detail);
            });
            window.__appAgentWorkspaceState({"tab": "2"});
            null
            """)
            try browser.assertJS("""
            window.appAgent.workspace.state.tab === "2" && !("initial" in window.appAgent.workspace.state)
                && window.stateEvents.length === 1 && window.stateEvents[0].tab === "2"
                && window.resourceLoaded === true
            """)
        }
        run("bridge/data review restores draft on layout change and submits only the chosen item") {
            let browser = try H5Browser(content: page("""
                <section id="list"></section><button id="submit">Apply</button>
                <script>
                const workspace = appAgent.workspace;
                addEventListener('appagent:layout', async () => {
                  const {
                      result
                  } = await hostApp.invoke('collection', {
                      source:workspace.state.source
                  });
                  for (const item of result.items) {
                    const box = document.createElement('input');
                    box.type = 'checkbox';
                    box.value = item.id;
                    box.checked = item.id === workspace.state.selected;
                    list.append(box);
                  }
                  submit.onclick = () => hostApp.requestChanges('collection', {
                    version: result.version, selection: [...list.querySelectorAll(':checked')].map(box => box.value)
                  }).then(r => window.saved = r.ok);
                }, {
                    once:true
                });
                </script>
                """), state: ["source": "snapshot", "selected": "b"])
            defer {
                browser.close()
            }
            try browser.load()
            try browser.layout(hasSlot: false)
            try browser.wait("read collection") {
                browser.messages(ofType: "invoke").count == 1
            }
            guard let read = browser.messages(ofType: "invoke").first, let id = read["callID"] as? Int,
                  (read["args"] as? [String: String])?["source"] == "snapshot" else {
                throw H5TestFailure(description: "missing source")
            }
            _ = try browser.evaluate("""
                window.__appAgentInvokeResult(\(id),{ok:true,result:{version:'v',items:[{id:'a'},{id:'b'}]}})
                """)
            try browser.waitForJS("list.children.length === 2 && list.children[1].checked")
            _ = try browser.evaluate("list.style.display='grid'; list.children[0].click(); list.children[1].click()")
            try require(browser.messages(ofType: "requestChanges").isEmpty)
            _ = try browser.evaluate("submit.click()")
            try browser.wait("submit draft") {
                browser.messages(ofType: "requestChanges").count == 1
            }
            guard let change = browser.messages(ofType: "requestChanges").first, let commit = change["callID"] as? Int,
                  let args = change["args"] as? [String: Any], args["version"] as? String == "v",
                  args["selection"] as? [String] == ["a"] else {
                throw H5TestFailure(description: "incorrect selection")
            }
            _ = try browser.evaluate("window.__appAgentInvokeResult(\(commit),{ok:true})")
            try browser.waitForJS("window.saved === true")
        }

        run("bridge/change request is separate from invoke and cancellation keeps the draft") {
            let before = browser.messages(ofType: "invoke").count
            _ = try browser.evaluate("""
                window.__appAgentWorkspaceState({
                    draft: 'p1'
                });
                window.hostApp.requestChanges('collection', {
                    items:[appAgent.workspace.state.draft]
                })
                  .then(reply => window.changeResult = reply);
                null
                """)
            try browser.wait("change request") {
                !browser.messages(ofType: "requestChanges").isEmpty
            }
            guard let call = browser.messages(ofType: "requestChanges").last,
                  let id = call["callID"] as? Int, call["tool"] as? String == "collection",
                  let args = call["args"] as? [String: Any], args["items"] as? [String] == ["p1"] else {
                throw H5TestFailure(description: "invalid change request")
            }
            try require(browser.messages(ofType: "invoke").count == before)
            _ = try browser.evaluate("window.__appAgentInvokeResult(\(id),{ok:false,error:'cancelled'})")
            try browser.waitForJS("changeResult.error === 'cancelled' && appAgent.workspace.state.draft === 'p1'")
        }

        run("bridge/invoke posts one call at a time and resolves only on its own callID") {
            let count = browser.messages(ofType: "invoke").count
            _ = try browser.evaluate("""
            window.invokeResults = [];
            window.slotConflict = null;
            window.hostApp.invoke("open_page", {route: "search", params: {query: "咖啡"}})
                .then(result => window.invokeResults.push(result));
            window.appAgent.workspace.slot("map").invoke("read", {}).then(r => window.slotConflict = r.code);
            window.hostApp.invoke("open_page", {route: "search", params: {query: "第二次"}})
                .then(result => window.invokeResults.push(result));
            null
            """)
            try browser.wait("invoke message") {
                browser.messages(ofType: "invoke").count > count
            }
            let message = browser.messages(ofType: "invoke").last!
            let args = message["args"] as? [String: Any]
            let params = args?["params"] as? [String: String]
            guard let callID = message["callID"] as? Int,
                  message["tool"] as? String == "open_page",
                  params?["query"] == "咖啡" else {
                throw H5TestFailure(description: "malformed invoke payload: \(message)")
            }
            try browser.waitForJS("window.invokeResults.length === 1 && !window.invokeResults[0].ok && window.invokeResults[0].code === 'busy' && window.slotConflict === 'busy'")
            try require(browser.messages(ofType: "invoke").count == count + 1)
            _ = try browser.evaluate("window.__appAgentInvokeResult(\(callID + 100), {ok: true, result: 'stale'}); null")
            _ = try browser.evaluate("window.__appAgentInvokeResult(\(callID), {ok: true, result: 'opened'}); null")
            try browser.waitForJS("window.invokeResults.length === 2 && window.invokeResults[1].result === 'opened'")
        }
        run("bridge/independent read allows one slot command, keeps host exclusive and cancels both on rebind") {
            let count = browser.messages(ofType: "invoke").count
            let slots = browser.messages(ofType: "slotCommand").count
            _ = try browser.evaluate("""
                window.priorLayout = appAgent.workspace.layout;
                window.__appAgentWorkspaceLayout({active:true,hasSlot:true,epoch:10,slot:'canvas',
                    binding:'paint',width:400,height:800,commands:{paint:'draw'}});
                window.replies = {};
                window.paint = () => appAgent.workspace.slot('canvas').invoke('paint', {});
                window.readRows = () => hostApp.invoke('rows', {}, {allowSlotCommands:true});
                readRows().then(r => replies.read = r.code);
                paint().then(r => replies.paint = r.result);
                paint().then(r => replies.slotBlocked = r.code);
                hostApp.requestChanges('save', {}).then(r => replies.blocked = r.code);
                null
                """)
            try browser.wait("parallel read and slot") {
                browser.messages(ofType: "invoke").count == count + 1 &&
                    browser.messages(ofType: "slotCommand").count == slots + 1
            }
            let id = browser.messages(ofType: "slotCommand").last!["callID"] as! Int
            _ = try browser.evaluate("window.__appAgentInvokeResult(\(id), {ok:true,result:42}); null")
            try browser.waitForJS("replies.paint===42 && replies.blocked==='busy' && replies.slotBlocked==='busy'")
            _ = try browser.evaluate("""
                paint().then(r => replies.second = r.code);
                window.__appAgentWorkspaceState({}, {}, 'parallel-turn', {});
                paint().then(r => replies.third = r.code);
                readRows().then(r => replies.fresh = r.code);
                window.__appAgentWorkspaceState({}, {}, 'after-parallel', {});
                window.__appAgentWorkspaceLayout(window.priorLayout);
                null
                """)
            try browser.waitForJS("['second','read','third','fresh'].every(k => replies[k]==='stale')")
        }
        run("bridge/rebinding settles old calls without releasing the new call on a late reply") {
            let count = browser.messages(ofType: "invoke").count
            _ = try browser.evaluate("""
                window.rebound = [];
                hostApp.invoke('old', {}).then(r => rebound.push(r.code));
                appAgent.workspace.setShared('selection','A').then(r => rebound.push(r.code));
                window.__appAgentWorkspaceState({}, {}, 'new-binding', {});
                hostApp.invoke('new', {}).then(r => rebound.push(r.result));
                null
                """)
            try browser.waitForJS("rebound.join(',') === 'stale,stale'")
            try browser.wait("new request") { browser.messages(ofType: "invoke").count == count + 2 }
            let calls = browser.messages(ofType: "invoke")
            let old = calls[count]["callID"] as! Int
            let new = calls[count+1]["callID"] as! Int
            _ = try browser.evaluate("""
                window.__appAgentInvokeResult(\(old), {ok:true, result:'wrong'});
                window.__appAgentInvokeResult(\(new), {ok:true, result:'fresh'});
                null
                """)
            try browser.waitForJS("rebound.join(',') === 'stale,stale,fresh'")
        }
        run("bridge/send posts without a pending call and rejects non-object args") {
            let count = browser.messages(ofType: "send").count
            try browser.assertJS("""
            window.hostApp.send("log_event", {name: "open"}) === true
                && window.hostApp.send("log_event", [1]) === false
                && window.hostApp.send("", {}) === false
            """)
            try browser.wait("send message") {
                browser.messages(ofType: "send").count > count
            }
            let message = browser.messages(ofType: "send").last!
            let args = message["args"] as? [String: String]
            guard message["tool"] as? String == "log_event", args?["name"] == "open", message["callID"] == nil else {
                throw H5TestFailure(description: "malformed send payload: \(message)")
            }
            try require(browser.messages(ofType: "send").count == count + 1)
        }
        run("bridge/real touch message accepted by native policy, stale replay revoked") {
            let count = browser.messages(ofType: "setTouchRegions").count
            try browser.assertJS("window.appAgent.workspace.setTouchRegions([[10, 20, 100, 150]]) === true")
            try browser.wait("touch message") {
                browser.messages(ofType: "setTouchRegions").count > count
            }
            let message = browser.messages(ofType: "setTouchRegions").last!
            try require(message["documentID"] as? String == browser.handler.documentID)
            try require(message["epoch"] as? Int == 7)
            guard let revision = message["revision"] as? Int,
                  let viewport = message["viewport"] as? [String: Double],
                  let width = viewport["width"], let height = viewport["height"],
                  let rects = message["rects"] as? [[Double]], rects == [[10, 20, 100, 150]] else {
                throw H5TestFailure(description: "malformed touch payload: \(message)")
            }
            var policy = AppAgentWorkspaceUIPolicy()
            for _ in 0..<7 {
                policy.invalidate(size: CGSize(width: width, height: height))
            }
            let converted = rects.map {
                CGRect(x: $0[0], y: $0[1], width: $0[2], height: $0[3])
            }
            try require(policy.accept(epoch: 7, revision: revision,
                                      viewport: CGSize(width: width, height: height), rects: converted))
            try require(policy.resolve(.touch(point: CGPoint(x: 20, y: 30), size: policy.nativeSize, occlusions: [])) == .slot)
            try require(!policy.accept(epoch: 7, revision: revision,
                                       viewport: CGSize(width: width, height: height), rects: converted))
            try require(policy.regions.isEmpty)
        }
        run("bridge/viewport resize and visualViewport changes revoke manual regions") {
            for event in [
                "window.dispatchEvent(new Event('resize'))",
                "window.visualViewport.dispatchEvent(new Event('resize'))",
                "window.visualViewport.dispatchEvent(new Event('scroll'))"
            ] {
                try browser.assertJS("window.appAgent.workspace.setTouchRegions([[10, 20, 30, 40]]) === true")
                let count = browser.messages(ofType: "setTouchRegions").count
                _ = try browser.evaluate(event + "; null")
                try browser.wait("layout invalidation after \(event)") {
                    browser.messages(ofType: "setTouchRegions").count > count
                }
                try require((browser.messages(ofType: "setTouchRegions").last?["rects"] as? [Any])?.isEmpty == true)
            }
        }
        run("bridge/manual regions survive DOM mutation and scroll until the page updates them") {
            try browser.assertJS("window.appAgent.workspace.setTouchRegions([[10, 20, 30, 40]]) === true")
            let count = browser.messages(ofType: "setTouchRegions").count
            _ = try browser.evaluate("""
            window.layoutEvents.length = 0;
            const previous = window.appAgent.workspace.layout;
            window.__appAgentWorkspaceLayout({...previous, inputMode: 'ball', overlays: []});
            document.getElementById('fixture').textContent = 'changed';
            window.dispatchEvent(new Event('scroll'));
            null
            """)
            try browser.assertJS("window.layoutEvents.length === 1")
            try require(browser.messages(ofType: "setTouchRegions").count == count,
                        "overlay and content changes must not revoke page-owned regions")
            try browser.assertJS("window.appAgent.workspace.setTouchRegions([[50, 60, 70, 80]]) === true")
            try require(browser.messages(ofType: "setTouchRegions").last?["rects"] as? [[Int]] == [[50, 60, 70, 80]])
        }
        run("bridge/scroll and DOM changes measure touch once when quiet, without layout events") {
            let browser = try H5Browser(content: page("""
                <div id="probe" style="position:absolute;top:10px;left:10px">Hi</div>
                <div style="height:1400px"></div>
                """, slot: true))
            defer {
                browser.close()
            }
            try browser.load()
            try browser.layout()
            try browser.wait("initial map regions") {
                (browser.messages(ofType: "setTouchRegions").last?["rects"] as? [Any])?.isEmpty == false
            }
            browser.messages.removeAll()
            _ = try browser.evaluate("""
                window.layoutCount = 0;
                window.addEventListener("appagent:layout", () => {
                    window.layoutCount++;
                });
                window.scrollTo(0, 70);
                for (let i = 0; i < 8; i++) {
                    window.dispatchEvent(new Event("scroll"));
                    probe.style.left = (40 + i) + "px";
                }
                null
                """)
            try browser.wait("one touch revoke and one rescan") {
                browser.messages(ofType: "setTouchRegions").count >= 2
            }
            try require(browser.messages(ofType: "setTouchRegions").map {
                ($0["rects"] as? [Any])?.isEmpty
            } == [true, false])
            try browser.assertJS("window.scrollY === 70 && window.layoutCount === 0")

            browser.messages.removeAll()
            _ = try browser.evaluate("""
                probe.style.position = "fixed";
                probe.style.left = "105px";
                null
                """)
            try browser.wait("updated touch region for moved DOM content") {
                let blocks = browser.messages(ofType: "setTouchRegions").last?["blocks"] as? [[Double]]
                return blocks?.contains(where: {
                    $0.first == 105
                }) == true
            }
            try require(browser.messages(ofType: "setTouchRegions").count == 2)
            try browser.assertJS("window.layoutCount === 0")
        }
        run("bridge/sheet drag suspends automatic passthrough until release") {
            let browser = try H5Browser(content: page("""
                <details id="sheet" data-appagent-sheet><summary id="grip">Routes</summary>
                <div style="height:500px">Stops</div></details>
                """, slot: true))
            defer {
                browser.close()
            }
            try browser.load()
            try browser.layout()
            try browser.wait("initial map regions") {
                (browser.messages(ofType: "setTouchRegions").last?["rects"] as? [Any])?.isEmpty == false
            }
            browser.messages.removeAll()
            _ = try browser.evaluate("""
                window.layoutCount = 0;
                window.addEventListener("appagent:layout", () => {
                    window.layoutCount++;
                });
                window.dragSheet = (type, y) => {
                    const event = new Event(type, {
                        bubbles:true, cancelable:true
                    });
                    const point = {
                        identifier:1, clientX:50, clientY:y
                    };
                    event.touches = type === "touchend" ? [] : [point];
                    event.changedTouches = [point];
                    grip.dispatchEvent(event);
                };
                dragSheet("touchstart", 180);
                dragSheet("touchmove", 130);
                requestAnimationFrame(() => {
                    dragSheet("touchmove", 100);
                    requestAnimationFrame(() => {
                        dragSheet("touchmove", 75);
                        requestAnimationFrame(() => {
                            window.dragged = true;
                        });
                    });
                });
                null
                """)
            try browser.waitForJS("window.dragged === true && sheet.hasAttribute('data-appagent-sheet-dragging')")
            try require(browser.messages(ofType: "setTouchRegions").map {
                ($0["rects"] as? [Any])?.isEmpty
            } == [true])
            _ = try browser.evaluate("dragSheet('touchend', 50); null")
            try browser.wait("new touch regions after release") {
                browser.messages(ofType: "setTouchRegions").count >= 2
            }
            try require(browser.messages(ofType: "setTouchRegions").map {
                ($0["rects"] as? [Any])?.isEmpty
            } == [true, false])
            try browser.assertJS("sheet.open && window.layoutCount === 0")
        }
        run("sheet/one continuous contact expands, scrolls, reverses and cancels") {
            let browser = try H5Browser(content: page("""
                <details id="panel" data-appagent-sheet>
                    <summary>Places</summary>
                    <div id="rows"><div style="height:1600px">List</div><input id="field"></div>
                </details>
                """, slot: true))
            defer {
                browser.close()
            }
            try browser.load()
            _ = try browser.evaluate("""
                window.__appAgentWorkspaceLayout({
                    epoch:7, active:true, hasSlot:true, prefersViewportSheet:true, width:400, height:800,
                    insets:{
                        top:50, bottom:30
                    }
                });
                window.drag = (type, y, x = 100, node = rows) => {
                    const e = new Event(type, {
                        bubbles:true, cancelable:true
                    });
                    const p = {
                        identifier:1, clientX:x, clientY:y
                    };
                    e.touches = type === "touchcancel" || type === "touchend" ? [] : [p];
                    e.changedTouches = [p];
                    node.dispatchEvent(e);
                    return e.defaultPrevented;
                };
                window.at = (y, offset) => Math.abs(panel.getBoundingClientRect().top - y) < 1 &&
                    Math.abs(rows.scrollTop - offset) < 1;
                null
                """)
            try browser.waitForJS("panel.open && at(410, 0)")
            try browser.assertJS("""
                (() => {
                    drag("touchstart", 720);
                    if (!drag("touchmove", 620) || !at(310, 0)) {
                        return false;
                    }
                    drag("touchmove", 360);
                    if (!at(50, 0)) {
                        return false;
                    }
                    drag("touchmove", 280);
                    if (!at(50, 80)) {
                        return false;
                    }
                    drag("touchmove", 320);
                    if (!at(50, 40)) {
                        return false;
                    }
                    drag("touchmove", 400);
                    if (!at(90, 0)) {
                        return false;
                    }
                    drag("touchcancel", 400);
                    drag("touchstart", 600);
                    const horizontal = drag("touchmove", 598, 190);
                    drag("touchstart", 620, 100, field);
                    const editing = drag("touchmove", 520, 100, field);
                    return !horizontal && !editing && at(410, 0);
                })()
                """)
            _ = try browser.evaluate("""
                drag("touchstart", 720);
                drag("touchmove", 210);
                drag("touchcancel", 210);
                rows.firstElementChild.style.height = "30px";
                drag("touchstart", 720);
                drag("touchmove", 110);
                null
                """)
            try browser.assertJS("at(50, 0) && rows.scrollHeight <= rows.clientHeight")
        }

        run("sheet/momentum crosses full height and stops on the next contact") {
            let browser = try H5Browser(content: page("""
                <details id="panel" data-appagent-sheet data-appagent-snaps="collapsed 40% 90%">
                    <summary>Places</summary><div id="rows"><div style="height:2300px">List</div></div>
                </details>
                """, slot: true))
            defer {
                browser.close()
            }
            try browser.load()
            try browser.layout()
            try browser.waitForJS("panel.open && panel.getBoundingClientRect().height === 320")
            _ = try browser.evaluate("""
                const original = window.matchMedia.bind(window);
                window.matchMedia = query => query === "(prefers-reduced-motion: reduce)"
                    ? {
                        matches:false
                    } : original(query);
                window.drag = (type, y, time) => {
                    const e = new Event(type, {
                        bubbles:true, cancelable:true
                    });
                    Object.defineProperty(e, "timeStamp", {
                        value:time
                    });
                    const p = {
                        identifier:1, clientX:50, clientY:y
                    };
                    e.touches = type === "touchend" ? [] : [p];
                    e.changedTouches = [p];
                    rows.dispatchEvent(e);
                };
                drag("touchstart", 730, 0);
                drag("touchmove", 410, 160);
                drag("touchend", 410, 165);
                window.atRelease = rows.scrollTop;
                null
                """)
            try browser.assertJS("window.atRelease === 0")
            try browser.waitForJS("rows.scrollTop > 30 && panel.getBoundingClientRect().top === 80")
            _ = try browser.evaluate("""
                drag("touchstart", 200, 500);
                window.stopped = rows.scrollTop;
                setTimeout(() => {
                    window.didWait = true;
                }, 100);
                null
                """)
            try browser.waitForJS("window.didWait")
            try browser.assertJS("stopped === rows.scrollTop && stopped > 0")
            _ = try browser.evaluate("""
                const endTime = 500 + stopped + 50;
                drag("touchmove", 200 + stopped + 50, endTime);
                drag("touchend", 200 + stopped + 50, endTime + 1);
                null
                """)
            try browser.waitForJS("rows.scrollTop === 0 && panel.getBoundingClientRect().height === 320")
        }

        run("sheet/arbitrary stops, resizing, defaults and layout feedback") {
            let browser = try H5Browser(content: page("""
                <details data-appagent-sheet="attached" data-appagent-snaps="collapsed 35% 70% 100% 70% bad"
                         id="panel"><summary>Stops</summary><section>Rows</section></details>
                """, slot: true))
            defer {
                browser.close()
            }
            try browser.load()
            _ = try browser.evaluate("""
                window.snapEvents = [];
                panel.addEventListener('appagent:sheetchange', event => snapEvents.push(event.detail));
                window.resizePanel = height => window.__appAgentWorkspaceLayout({
                    epoch:7, active:true, hasSlot:true, binding:"main", width:400, height, prefersViewportSheet:true,
                    insets:{
                        top:30, right:0, bottom:30, left:0
                    }
                });
                resizePanel(800);
                null
                """)
            try browser.waitForJS("snapEvents[0]?.snap === '35%'")
            try browser.assertJS("""
                !appAgent.workspace.setSheetSnap(panel, '90%') && appAgent.workspace.setSheetSnap(panel, '70%')
                    && snapEvents.at(-1).index === 2 && !snapEvents.at(-1).changedByUser
                    && Math.abs(snapEvents.at(-1).top - 252) < 1
                """)
            _ = try browser.evaluate("resizePanel(600); null")
            try browser.waitForJS("snapEvents.at(-1).snap === '70%' && Math.abs(snapEvents.at(-1).height - 408) < 1")
            _ = try browser.evaluate("panel.firstElementChild.click(); null")
            try browser.assertJS("snapEvents.at(-1).changedByUser && snapEvents.at(-1).detent === 'full'")
            _ = try browser.evaluate("panel.dataset.appagentSnaps = '180px'; null")
            try browser.waitForJS("snapEvents.at(-1).snap === '180px' && snapEvents.at(-1).height === 210")
            _ = try browser.evaluate("panel.firstElementChild.click(); null")
            try browser.assertJS("panel.open && snapEvents.at(-1).index === 0")
        }
        run("bridge/feedback is local, deduplicated, and restores button state on error") {
            let browser = try H5Browser(content: page("""
                <button id="start" aria-busy="false">Start</button>
                <aa-empty title="Nothing"><button>Retry</button></aa-empty>
                <aa-skeleton rows="3"></aa-skeleton>
                """))
            defer {
                browser.close()
            }
            try browser.load()
            try browser.layout(hasSlot: false)
            _ = try browser.evaluate("""
                const toast = appAgent.ui.toast;
                toast('done');
                toast('done');
                toast('<b>updated</b>');
                window.count = 0;
                const begin = () => appAgent.workspace.runAction(start, () => new Promise((resolve,reject) => {
                    window.count++;
                    window.abortTask = reject;
                })).catch(() => window.caught = true);
                begin();
                begin();
                null
                """)
            try browser.assertJS("""
                document.querySelectorAll('[data-message]').length === 1 &&
                document.querySelector('[data-message]').textContent === '<b>updated</b>' &&
                document.querySelector('aa-empty').shadowRoot.querySelector('strong').textContent === 'Nothing' &&
                document.querySelector('aa-skeleton').shadowRoot.querySelectorAll('i').length === 3
                """)
            try browser.waitForJS("start.disabled && count === 1 && !!start.querySelector('aa-loading')")
            _ = try browser.evaluate("abortTask(Error('retry')); null")
            try browser.waitForJS("window.caught && !start.disabled && !start.querySelector('aa-loading') && start.getAttribute('aria-busy') === 'false'")
            try browser.layout(active: false, hasSlot: false)
            try browser.assertJS("!document.querySelector('[data-message]')")
        }
        run("bridge/settled viewport sheet publishes its final touch geometry") {
            let browser = try H5Browser(content: page("""
                <details id="sheet" data-appagent-sheet="attached" data-appagent-sheet-layout="viewport"
                    data-appagent-sheet-size="medium"><summary>Routes</summary><ul><li>One route</li></ul></details>
                """, slot: true))
            defer {
                browser.close()
            }
            try browser.load()
            _ = try browser.evaluate("""
                window.__appAgentWorkspaceLayout({epoch:7, active:true, hasSlot:true, width:400, height:800,
                    insets:{
                        top:30, right:0, bottom:34, left:0
                    }});
                null
                """)
            try browser.wait("initial map regions") {
                (browser.messages(ofType: "setTouchRegions").last?["rects"] as? [Any])?.isEmpty == false
            }
            browser.messages.removeAll()
            try browser.assertJS("""
                (() => {
                    const original = window.matchMedia.bind(window);
                    window.matchMedia = query => query === "(prefers-reduced-motion: reduce)"
                        ? {
                            matches:false
                        } : original(query);
                    sheet.querySelector("summary").click();
                    const animation = sheet.getAnimations()[0];
                    if (!animation) {
                        return false;
                    }
                    animation.finished.then(() => {
                        window.sheetFinished = true;
                    });
                    return true;
                })()
                """)
            try browser.waitForJS("window.sheetFinished === true")
            guard let top = try browser.evaluate("sheet.getBoundingClientRect().top") as? Double else {
                throw H5TestFailure(description: "sheet top is unavailable")
            }
            try browser.wait("a touch snapshot that contains the settled sheet header") {
                let blocks = browser.messages(ofType: "setTouchRegions").last?["blocks"] as? [[Double]] ?? []
                return blocks.contains { rect in
                    rect[0] <= 370 && rect[0] + rect[2] > 370 && rect[1] <= top + 2 && rect[1] + rect[3] > top + 2
                }
            }
            try require(browser.messages(ofType: "setTouchRegions").filter {
                ($0["rects"] as? [Any])?.isEmpty == false
            }.count == 1, "publish one usable snapshot after animation")
        }
        run("bridge/transparent built-in sheet header owns its complete touch area") {
            let browser = try H5Browser(content: page("""
                <style>details[data-appagent-sheet] {
                    background: transparent;
                    box-shadow: none;
                }</style>
                <details id="sheet" data-appagent-sheet open><summary><span>Routes</span></summary><div>One route</div></details>
                """, slot: true))
            defer {
                browser.close()
            }
            try browser.load()
            try browser.layout()
            try browser.wait("automatic touch regions") {
                (browser.messages(ofType: "setTouchRegions").last?["rects"] as? [Any])?.isEmpty == false
            }
            guard let top = try browser.evaluate("sheet.querySelector('summary').getBoundingClientRect().top") as? Double,
                  let blocks = browser.messages(ofType: "setTouchRegions").last?["blocks"] as? [[Double]] else {
                throw H5TestFailure(description: "summary touch geometry is unavailable")
            }
            try require(blocks.contains { rect in
                rect[0] <= 360 && rect[0] + rect[2] > 360 && rect[1] <= top + 2 && rect[1] + rect[3] > top + 2
            }, "transparent part of the header must receive its initial touch")
        }
        run("bridge/pure H5 scroll and DOM changes skip the touch bridge") {
            let browser = try H5Browser(content: page("<p id='text'>Only H5</p>"))
            defer {
                browser.close()
            }
            try browser.load()
            try browser.layout(hasSlot: false)
            _ = try browser.evaluate("""
                window.layoutCount = 0;
                window.scanCount = 0;
                window.addEventListener("appagent:layout", () => {
                    window.layoutCount++;
                });
                const original = document.createTreeWalker;
                document.createTreeWalker = (...args) => {
                    window.scanCount++;
                    return original.apply(document, args);
                };
                text.textContent = "Updated";
                window.dispatchEvent(new Event("scroll"));
                window.dispatchEvent(new Event("resize"));
                requestAnimationFrame(() => requestAnimationFrame(() => {
                    window.painted = true;
                }));
                null
                """)
            try browser.waitForJS("window.painted === true")
            try browser.assertJS("window.layoutCount === 0 && window.scanCount === 0")
            try require(browser.messages(ofType: "setTouchRegions").isEmpty)
        }
        run("bridge/animation: manual regions honored, automatic mode suppressed until end") {
            for (start, end) in [("animationstart", "animationend"), ("transitionrun", "transitioncancel")] {
                _ = try browser.evaluate("""
                document.dispatchEvent(new Event("\(start)"));
                window.appAgent.workspace.setTouchRegions([[10, 20, 30, 40]]);
                null
                """)
                try require(browser.messages(ofType: "setTouchRegions").last?["rects"] as? [[Int]] == [[10, 20, 30, 40]])
                try browser.assertJS("window.appAgent.workspace.useAutoTouchRegions() === true")
                try require((browser.messages(ofType: "setTouchRegions").last?["rects"] as? [Any])?.isEmpty == true,
                            "automatic report stays empty while animating")
                _ = try browser.evaluate("""
                document.dispatchEvent(new Event("\(end)"));
                null
                """)
                try browser.wait("automatic report after \(end)") {
                    (browser.messages(ofType: "setTouchRegions").last?["rects"] as? [Any])?.isEmpty == false
                }
            }
            try browser.assertJS("window.appAgent.workspace.setTouchRegions([[10, 20, 30, 40]]) === true")
        }
        run("bridge/polygon regions reach native policy with even-odd hit testing") {
            try browser.assertJS("""
            window.appAgent.workspace.setTouchRegions([
                [0, 0, 50, 50],
                {points: [[100, 100], [300, 100], [200, 300]]}
            ]) === true
            """)
            let message = browser.messages(ofType: "setTouchRegions").last!
            guard let revision = message["revision"] as? Int,
                  let rects = message["rects"] as? [[Double]],
                  let polygons = message["polygons"] as? [[[Double]]], polygons.count == 1 else {
                throw H5TestFailure(description: "malformed polygon payload: \(message)")
            }
            var policy = AppAgentWorkspaceUIPolicy()
            for _ in 0..<7 {
                policy.invalidate(size: CGSize(width: 400, height: 800))
            }
            let points = polygons[0].map { pair in
                CGPoint(x: pair[0], y: pair[1])
            }
            let rect = CGRect(x: rects[0][0], y: rects[0][1], width: rects[0][2], height: rects[0][3])
            try require(policy.accept(epoch: 7, revision: revision, viewport: CGSize(width: 400, height: 800),
                                      rects: [rect], polygons: [points]))
            let size = policy.nativeSize
            try require(policy.resolve(.touch(point: CGPoint(x: 10, y: 10), size: size, occlusions: [])) == .slot, "rect region")
            try require(policy.resolve(.touch(point: CGPoint(x: 200, y: 150), size: size, occlusions: [])) == .slot, "inside triangle")
            try require(policy.resolve(.touch(point: CGPoint(x: 110, y: 280), size: size, occlusions: [])) == .web, "outside triangle")
            try require(!policy.accept(epoch: 7, revision: revision + 1, viewport: CGSize(width: 400, height: 800),
                                       rects: [], polygons: [[CGPoint(x: 0, y: 0), CGPoint(x: 10, y: 10)]]),
                        "polygon needs at least 3 points")
            try require(!policy.accept(epoch: 7, revision: revision + 2, viewport: CGSize(width: 400, height: 800),
                                       rects: [], polygons: [[CGPoint(x: 0, y: 0), CGPoint(x: 500, y: 0),
                                                              CGPoint(x: 0, y: 10)]]),
                        "polygon must stay inside the viewport")
        }
        run("bridge/inactive data delivered, touch suppressed and epoch resync") {
            try browser.layout(epoch: 8, active: false)
            let count = browser.messages(ofType: "setState").count
            _ = try browser.evaluate("window.appAgent.workspace.setState(\"inactive\", \"1\"); null")
            try browser.assertJS("window.appAgent.workspace.setTouchRegions([[1, 2, 3, 4]]) === false")
            try browser.wait("inactive state delivered") {
                browser.messages(ofType: "setState").count == count + 1
            }
            // Replacing the page snapshot cannot make a later layout replay an earlier data write.
            _ = try browser.evaluate("window.__appAgentWorkspaceState({inactive: 'newer'}); null")
            try browser.layout(epoch: 9, hasSlot: false)
            try browser.assertJS("window.appAgent.workspace.setTouchRegions([[1, 2, 3, 4]]) === false")
            try browser.layout(epoch: 10)
            try browser.wait("reset of the new epoch") {
                browser.messages(ofType: "setTouchRegions").last?["epoch"] as? Int == 10
            }
            try browser.assertJS("""
            window.layoutEvents.at(-1).epoch === 10
                && window.layoutEvents.at(-1).width === 400
                && window.layoutEvents.every(event => event.active === true)
            """)
            let other = try H5Browser(content: page(slot: true), state: ["page": "2"])
            defer {
                other.close()
            }
            try other.load()
            try other.layout()
            _ = try other.evaluate("window.appAgent.workspace.setState(\"page\", \"3\"); null")
            try require(other.messages(ofType: "setState").last?["documentID"] as? String == other.handler.documentID)
            try require(other.handler.documentID != browser.handler.documentID)
            try browser.assertJS("window.appAgent.workspace.state.inactive === \"newer\"")
            try require(browser.messages(ofType: "setState").count == count + 1, "layout must not replay state writes")
            try other.assertJS("window.appAgent.workspace.state.page === \"3\"")
        }
        run("bridge/layout event detail cannot mutate native layout epoch") {
            _ = try browser.evaluate("""
            window.addEventListener("appagent:layout", event => {
                event.detail.epoch = -100;
            }, {
                once: true
            });
            null
            """)
            try browser.layout(epoch: 11)
            let count = browser.messages(ofType: "setTouchRegions").count
            _ = try browser.evaluate("window.appAgent.workspace.setTouchRegions([[1, 2, 3, 4]]); null")
            try browser.wait("touch with native epoch") {
                browser.messages(ofType: "setTouchRegions").count > count
            }
            try require(browser.messages(ofType: "setTouchRegions").last?["epoch"] as? Int == 11)
        }
    }

    static func cspTests(_ browser: H5Browser) {
        run("csp/browser rejects network fetch/script/image/frame with violation events") {
            _ = try browser.evaluate("""
            window.cspViolations = [];
            document.addEventListener("securitypolicyviolation", event => {
                window.cspViolations.push({
                    directive: event.effectiveDirective,
                    blocked: event.blockedURI
                });
            });
            window.fetchBlocked = false;
            fetch("https://workspace-test.invalid/data").catch(() => {
                window.fetchBlocked = true;
            });
            const remoteScript = document.createElement("script");
            remoteScript.src = "https://workspace-test.invalid/evil.js";
            document.body.appendChild(remoteScript);
            const remoteImage = document.createElement("img");
            remoteImage.src = "https://workspace-test.invalid/image.png";
            document.body.appendChild(remoteImage);
            const remoteFrame = document.createElement("iframe");
            remoteFrame.src = "https://workspace-test.invalid/frame";
            document.body.appendChild(remoteFrame);
            null
            """)
            var observed = false
            try browser.wait("four browser CSP violations") {
                observed = (try? browser.evaluate("""
                window.fetchBlocked && ["connect-src", "script-src-elem", "img-src", "frame-src"].every(
                    directive => window.cspViolations.some(item => item.directive === directive)
                )
                """)) as? Bool == true
                return observed
            }
            try require(observed)
        }
        run("csp/browser rejects resources belonging to an old document origin") {
            let old = AppAgentWorkspaceSchemeHandler(content: try page())
            let encoded = String(decoding: try JSONEncoder().encode(old.documentURL.absoluteString), as: UTF8.self)
            _ = try browser.evaluate("""
            window.crossOriginBlocked = false;
            fetch(\(encoded)).catch(() => {
                window.crossOriginBlocked = true;
            });
            null
            """)
            try browser.wait("cross-document fetch rejection") {
                (try? browser.evaluate("window.crossOriginBlocked")) as? Bool == true
            }
            try browser.assertJS("""
            window.cspViolations.some(item => item.directive === "connect-src"
                && item.blocked.includes("\(old.documentID)"))
            """)
        }
    }
}
