#if canImport(UIKit) && canImport(WebKit)
import XCTest
import UIKit
import WebKit
import ObjectiveC.runtime
@testable import AppAgent

/// Real HTML and UIKit overlays. Hosted runners use UIWindow; hostless runners inject
/// one UIView root. Production scene selection remains separate from fixture discovery.
@MainActor
final class WebInspectViewTests: XCTestCase {

    /// Hold real WebKit results to force clear/cancel/reselect before a late callback.
    @MainActor private final class GeometryGate {
        var holdGeometry = false
        var heldGeometry: [() -> Void] = []

        func receive(_ callback: @escaping @MainActor () -> Void) {
            if holdGeometry {
                heldGeometry.append(callback)
            } else {
                callback()
            }
        }

        func deliverGeometry() {
            let callbacks = heldGeometry
            heldGeometry.removeAll()
            for callback in callbacks {
                callback()
            }
        }
    }

    @MainActor private final class Page: NSObject, WKNavigationDelegate {
        let window: UIView
        let web: WKWebView
        let geometry = GeometryGate()
        let provider: DefaultWebInspectProvider
        let context: HostInspectionContext
        let id: String
        var loaded = false

        init(window: UIView) {
            self.window = window
            window.frame = CGRect(x: 0, y: 0, width: 390, height: 700)
            web = WKWebView(frame: CGRect(x: 0, y: 0, width: 390, height: 650))
            web.scrollView.contentInsetAdjustmentBehavior = .never
            window.addSubview(web)
            let binding = UUID().uuidString
            context = HostInspectionContext(scope: .host, sceneIdentifier: binding)
            provider = DefaultWebInspectProvider(testingRoot: window, binding: binding)
            id = DefaultWebInspectProvider.identity(for: web)
            super.init()
            WebInspectHighlight.controller(for: web).geometryDelivery = { [weak geometry] callback in
                if let geometry {
                    geometry.receive(callback)
                } else {
                    callback()
                }
            }
            web.navigationDelegate = self
            window.isHidden = false
            window.layoutIfNeeded()
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            loaded = true
        }

        func close() {
            provider.stopAllInspections()
            WebInspectHighlight.existingController(for: web)?.stop()
            geometry.holdGeometry = false
            geometry.deliverGeometry()
            web.stopLoading()
            web.navigationDelegate = nil
            web.removeFromSuperview()
            window.isHidden = true
        }

        func highlight(selector: String? = "#target", path: String? = nil) async -> String {
            await provider.highlight(webviewId: id, selector: selector, path: path, context: context)
        }
    }

    private func page(url: String = "https://webinspect.invalid/") async throws -> Page {
        let scene = UIApplication.shared.connectedScenes.compactMap { scene in
            scene as? UIWindowScene
        }.first { scene in
            scene.activationState == .foregroundActive
        }
        let window: UIView
        if let scene {
            window = UIWindow(windowScene: scene)
        } else {
            window = UIView(frame: CGRect(x: 0, y: 0, width: 390, height: 700))
        }
        let page = Page(window: window)
        page.web.loadHTMLString(Self.html, baseURL: URL(string: url))
        do {
            try await eventually(attempts: 1500) {
                page.loaded && !page.web.isLoading
            }
        } catch {
            page.close()
            throw error
        }
        return page
    }

    private func eventually(attempts: Int = 250, _ predicate: @MainActor () -> Bool) async throws {
        for _ in 0..<attempts {
            if predicate() {
                return
            }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTFail("Timed out waiting for WebKit/overlay state")
        throw NSError(domain: "WebInspectViewTests", code: 1)
    }

    private func js(_ source: String, in web: WKWebView) async throws {
        let message: String? = await withCheckedContinuation { continuation in
            web.evaluateJavaScript(source) { _, error in
                continuation.resume(returning: error?.localizedDescription)
            }
        }
        XCTAssertNil(message)
    }

    private func control(_ p: Page, path: String? = nil) async throws -> (String, String) {
        var query: [String: JSONValue] = ["fields": .array([.string("path"), .string("ref")])]
        if let path {
            query["path"] = .string(path)
        } else {
            query["selector"] = .string("#control")
        }
        let result = await p.provider.read(webviewId: p.id, requests: [
            .object(query)
        ], maxBytes: 1024, context: p.context)
        let json = try JSONDecoder().decode(JSONValue.self, from: Data(result.utf8))
        let row = try XCTUnwrap(json["results"]?.arrayValue?.first?["rows"]?.arrayValue?.first)
        return (try XCTUnwrap(row["path"]?.stringValue), try XCTUnwrap(row["ref"]?.stringValue))
    }

    func testNativeAndDOMScrollTogetherOnlyAfterMatchingAControl() async throws {
        let p = try await page()
        defer {
            p.close()
        }
        let outer = UIScrollView(frame: CGRect(x: 0, y: 40, width: 390, height: 360))
        outer.contentInsetAdjustmentBehavior = .never
        outer.contentSize = CGSize(width: 390, height: 1900)
        p.window.addSubview(outer)
        outer.addSubview(p.web)
        p.web.frame.origin.y = 900
        try await js("""
            document.body.innerHTML = '<div style="height:2800px"></div><button id="control">Choose</button>';
            window.count = 0;
            document.querySelector('#control').onclick = () => window.count++;
            void 0;
            """, in: p.web)
        let (path, ref) = try await control(p)
        let before = try XCTUnwrap(p.provider.screenSummary(context: p.context))
        XCTAssertTrue(before.contains("scrollable down"), before)
        let listing = await p.provider.targets(context: p.context)
        XCTAssertTrue(listing.contains("offscreen"), listing)
        XCTAssertEqual(outer.contentOffset, .zero)
        let stale = await p.provider.interact(.click, webviewId: p.id, path: path, ref: "stale", context: p.context)
        XCTAssertNotNil(WebInspectError.providerFailure(stale))
        XCTAssertEqual(outer.contentOffset, .zero)
        let result = await p.provider.interact(.click, webviewId: p.id, path: path, ref: ref, context: p.context)
        XCTAssertTrue(result.contains("dispatched"), result)
        XCTAssertGreaterThan(outer.contentOffset.y, 0)
        let once = try await p.web.evaluateJavaScript("[window.count, scrollY, document.getElementById('control').getBoundingClientRect().top, innerHeight]")
        let values = try XCTUnwrap(once as? [Double])
        XCTAssertEqual(values.first, 1, String(describing: values))
        XCTAssertGreaterThan(values[1], 0, String(describing: values))
        let after = try XCTUnwrap(p.provider.screenSummary(context: p.context))
        XCTAssertTrue(after.contains("partial"), after)
        let replay = await p.provider.interact(.click, webviewId: p.id, path: path, ref: ref, context: p.context)
        XCTAssertNotNil(WebInspectError.providerFailure(replay))
    }

    func testScreenHintUsesOnlyHostGeometryAndClearsHiddenAndUnreachableViews() async throws {
        let p = try await page(url: "https://private.invalid/sensitive")
        defer {
            p.close()
        }
        try await js("document.title = 'private title'; void 0", in: p.web)
        let panel = UIView(frame: CGRect(x: 0, y: 0, width: 390, height: 350))
        panel.clipsToBounds = true
        p.window.addSubview(panel)
        panel.addSubview(p.web)
        let hint = try XCTUnwrap(p.provider.screenSummary(context: p.context))
        XCTAssertTrue(hint.contains("partial top 50%"), hint)
        XCTAssertFalse(hint.contains("private") || hint.contains(p.id))
        XCTAssertThrowsError(try p.provider.screenSummary(context: .init(sceneIdentifier: "wrong")))
        panel.isHidden = true
        XCTAssertNil(try p.provider.screenSummary(context: p.context))
        panel.isHidden = false
        panel.alpha = 0
        XCTAssertNil(try p.provider.screenSummary(context: p.context))
        panel.alpha = 1
        p.web.frame.origin.y = 500
        XCTAssertNil(try p.provider.screenSummary(context: p.context))
        p.web.frame.origin.y = 0
        HostInspectionUIKit.markAppAgentOwned(panel)
        XCTAssertNil(try p.provider.screenSummary(context: p.context))
    }

    func testMultipleWebViewsAndOffscreenTextStaySeparate() async throws {
        let p = try await page()
        defer {
            p.close()
        }
        let web = WKWebView(frame: CGRect(x: 0, y: 600, width: 390, height: 100))
        p.window.addSubview(web)
        p.web.frame.size.height = 300
        let hint = try XCTUnwrap(p.provider.screenSummary(context: p.context))
        XCTAssertTrue(hint.contains("top 43%") && hint.contains("bottom 14%"), hint)
        let limited = try XCTUnwrap(p.provider.screenSummary(context: p.context, limit: 2))
        XCTAssertTrue(limited.contains("partial"), limited)
        let totals = DefaultRuntimeInspectProvider.stats(of: p.window)
        XCTAssertEqual(totals.webViews, 2)
        XCTAssertEqual(totals.scrolls, 0)
        web.removeFromSuperview()
        let root = UIView(frame: CGRect(x: 0, y: 0, width: 390, height: 200))
        let label = UIView(frame: CGRect(x: 0, y: 280, width: 230, height: 28))
        root.clipsToBounds = true
        p.window.addSubview(root)
        root.addSubview(label)
        let previous = DefaultRuntimeInspectProvider.renderedText
        defer {
            DefaultRuntimeInspectProvider.renderedText = previous
        }
        DefaultRuntimeInspectProvider.renderedText = { view in
            view === label ? "Custom rendered text" : nil
        }
        XCTAssertTrue(DefaultRuntimeInspectProvider.inlineLabel(of: label).contains("Custom rendered text"))
        let output = try await HostVisiblePage(root: root, kind: "list").read(context: p.context, web: p.provider)
        XCTAssertTrue(output.stringValue.contains("Custom rendered text"))
        XCTAssertTrue(output.stringValue.contains("false"))
    }

    func testClickScrollAndSingleUseReceipt() async throws {
        let p = try await page()
        defer {
            p.close()
        }
        try await js("""
            document.body.innerHTML = '<div style="height:3000px"></div><button id="control">Choose</button>';
            window.count = 0;
            document.querySelector('#control').onclick = () => window.count++;
            void 0;
            """, in: p.web)
        let (path, ref) = try await control(p)
        let scroll = await p.provider.interact(.scrollIntoView, webviewId: p.id, path: path, ref: ref, context: p.context)
        XCTAssertEqual(scroll, #"{"visible":true}"#)
        let first = await p.provider.interact(.click, webviewId: p.id, path: path, ref: ref, context: p.context)
        XCTAssertTrue(first.contains("unverified"), first)
        let replay = await p.provider.interact(.click, webviewId: p.id, path: path, ref: ref, context: p.context)
        XCTAssertTrue(replay.contains("stale"), replay)
        let count = await p.provider.eval(webviewId: p.id, script: "(() => window.count)()", inPageWorld: true, context: p.context)
        XCTAssertEqual(count, "1")
    }

    func testClickRevealsOffscreenControlAndChecksFrameAndShadowHits() async throws {
        let p = try await page()
        defer {
            p.close()
        }
        try await js("""
            window.count = 0;
            document.querySelector('iframe').contentDocument.querySelector('button').onclick = () => count++;
            document.querySelector('#open').shadowRoot.querySelector('button').onclick = () => count++;
            document.body.insertAdjacentHTML('beforeend', '<button style="position:absolute;top:1450px" id="control">Go</button>');
            document.querySelector('#control').onclick = () => count++;
            void 0;
            """, in: p.web)
        for target in ["1/frame/0", "2/shadow/0", nil] {
            let (path, ref) = try await control(p, path: target)
            let result = await p.provider.interact(.click, webviewId: p.id, path: path, ref: ref, context: p.context)
            XCTAssertTrue(result.contains("unverified"), path + " " + result)
        }
        let count = await p.provider.eval(webviewId: p.id, script: "count", inPageWorld: true, context: p.context)
        XCTAssertEqual(count, "3")
    }

    func testChangedDisabledCoveredAndHiddenControlsCannotBeClicked() async throws {
        let p = try await page()
        defer {
            p.close()
        }
        for mutation in [
            "el.textContent = 'Cancel'", "el.outerHTML = el.outerHTML", "el.disabled = true",
            "el.parentElement.dataset.itemId = 'another'",
            "el.style.display = 'none'", "el.style.pointerEvents = 'none'",
            "document.body.insertAdjacentHTML('beforeend','<div style=\"position:fixed;inset:0;z-index:999\"></div>')",
            "void 0"
        ] {
            try await js("""
                document.body.innerHTML = '<div><button id="control">Go</button></div>';
                window.count = 0;
                window.el = document.querySelector('#control');
                document.onclick = () => window.count++;
                void 0;
                """, in: p.web)
            let (path, ref) = try await control(p)
            try await js(mutation, in: p.web)
            let cover = UIView(frame: p.web.frame)
            if mutation == "void 0" {
                p.window.addSubview(cover)
            }
            let result = await p.provider.interact(.click, webviewId: p.id, path: path, ref: ref, context: p.context)
            cover.removeFromSuperview()
            XCTAssertNotNil(WebInspectError.providerFailure(result), mutation + result)
            let count = await p.provider.eval(webviewId: p.id, script: "return count", inPageWorld: true, context: p.context)
            XCTAssertEqual(count, "0", mutation)
        }
    }

    func testHighlightExpiryAndRunOwnership() async throws {
        let p = try await page()
        defer {
            p.close()
        }
        let controller = WebInspectHighlight.controller(for: p.web)
        let owner = UUID()
        _ = await AIAgentTurnRecord.$executingRunID.withValue(owner) {
            await p.highlight()
        }
        WebInspectHighlight.clear(runID: UUID())
        XCTAssertNotNil(controller.overlay)
        WebInspectHighlight.clear(runID: owner)
        XCTAssertNil(controller.overlay)
        controller.lifetimeNanoseconds = 300_000_000
        _ = await p.highlight()
        XCTAssertNotNil(controller.overlay)
        try await eventually {
            controller.overlay == nil
        }
    }

    func testVisibleContentSeparatesClippedWebTextAndExcludesInputs() async throws {
        let p = try await page()
        defer {
            p.close()
        }
        try await js("""
            document.body.innerHTML = '<div>Shared</div><p>Shown</p><input value="private">' +
              '<div style="display:none">hidden</div><textarea>draft</textarea>' +
              '<div style="opacity:0">invisible</div><span aria-hidden="true">stale</span>' +
              '<div contenteditable>editing</div><div style="height:1px;overflow:hidden"><div style="margin-top:100px">cut</div></div>' +
              '<div style="position:absolute;top:3000px">below</div>' +
              '<select><option selected>one</option><option>two</option></select>' +
              '<span aria-selected="false">other</span>';
            """, in: p.web)
        let label = UILabel(frame: CGRect(x: 0, y: 655, width: 100, height: 35))
        label.text = "Shared"
        p.window.addSubview(label)
        let page = HostVisiblePage(root: p.window, kind: "mixed", identity: "a")
        XCTAssertFalse(page.matches(HostVisiblePage(root: p.window, kind: "mixed", identity: "b")))
        let result = try await page.read(context: p.context, web: p.provider)
        guard case .json(let object) = result else {
            return XCTFail(result.stringValue)
        }
        XCTAssertEqual(object["truncated"], .bool(false))
        XCTAssertEqual(object["sections"], .array([
            .object(["source": .string("native"), "inViewport": .bool(true), "texts": .array([.string("Shared")])]),
            .object(["source": .string("web"), "inViewport": .bool(true),
                     "texts": .array([.string("Shown"), .string("[selected] one"), .string("[unselected] other")])]),
            .object(["source": .string("web"), "inViewport": .bool(false), "texts": .array([.string("cut"), .string("below")])])
        ]))
    }

    func testVisibleContentKeepsLoadedRowsSeparateFromHiddenStates() async throws {
        let p = try await page()
        defer {
            p.close()
        }
        p.web.isHidden = true
        let list = UIScrollView(frame: CGRect(x: 0, y: 0, width: 200, height: 100))
        list.contentSize = CGSize(width: 200, height: 200)
        list.showsVerticalScrollIndicator = false
        p.window.addSubview(list)
        for i in 1...11 {
            let label = UILabel(frame: CGRect(x: 0, y: (i - 1) * 20, width: 100, height: 20))
            label.text = String(i)
            label.isHidden = i == 11
            list.addSubview(label)
        }
        let options = UISegmentedControl(items: ["A", "B"])
        options.frame = CGRect(x: 0, y: 120, width: 200, height: 35)
        options.selectedSegmentIndex = 0
        p.window.addSubview(options)
        let page = HostVisiblePage(root: p.window, kind: "list")
        for offset in [0, 100] {
            list.contentOffset.y = CGFloat(offset)
            let output = try await page.read(context: p.context, web: p.provider)
            guard case .json(let object) = output, let sections = object["sections"]?.arrayValue,
                  sections.count == 2 else {
                return XCTFail(output.stringValue)
            }
            let first = (1...5).map {
                JSONValue.string(String($0))
            }
            let second = (6...10).map {
                JSONValue.string(String($0))
            }
            XCTAssertEqual(sections[0]["inViewport"], .bool(true))
            XCTAssertEqual(sections[0]["texts"], .array((offset == 0 ? first : second) +
                [.string("[selected] A"), .string("[unselected] B")]))
            XCTAssertEqual(sections[1]["inViewport"], .bool(false))
            XCTAssertEqual(sections[1]["texts"], .array(offset == 0 ? second : first))
        }
    }

    func testVisibleContentBoundsAndOwnership() async throws {
        let p = try await page()
        defer {
            p.close()
        }
        p.web.isHidden = true
        let row = CGRect(x: 0, y: 0, width: 150, height: 24)
        let field = UITextField(frame: row)
        field.isSecureTextEntry = true
        let secret = UILabel(frame: row)
        secret.text = "secret"
        field.addSubview(secret)
        p.window.addSubview(field)
        let owned = UIView(frame: row)
        HostInspectionUIKit.markAppAgentOwned(owned)
        let label = UILabel(frame: row)
        label.text = "agent"
        owned.addSubview(label)
        p.window.addSubview(owned)
        let clipped = UIView(frame: row)
        clipped.clipsToBounds = true
        let below = UILabel(frame: row.offsetBy(dx: 0, dy: 40))
        below.text = "offscreen"
        clipped.addSubview(below)
        p.window.addSubview(clipped)
        let transparent = UILabel(frame: row)
        transparent.text = "transparent"
        transparent.textColor = .clear
        p.window.addSubview(transparent)
        for index in 0..<30 {
            let text = UILabel(frame: row.offsetBy(dx: 0, dy: CGFloat(index * 20)))
            text.text = String(repeating: "界", count: 128)
            p.window.addSubview(text)
        }
        let page = HostVisiblePage(root: p.window, kind: "native")
        let output = try await page.read(context: p.context, web: p.provider)
        guard case .json(let object) = output else {
            return XCTFail(output.stringValue)
        }
        XCTAssertEqual(object["truncated"], .bool(true))
        XCTAssertLessThan(output.stringValue.utf8.count, 8192)
        XCTAssertTrue(output.stringValue.contains("界"))
        for excluded in ["secret", "agent", "transparent"] {
            XCTAssertFalse(output.stringValue.contains(excluded))
        }
        let wrong = try await page.read(context: .init(sceneIdentifier: "wrong"), web: p.provider)
        guard case .error = wrong else {
            return XCTFail("Wrong scene")
        }
    }

    func testIdentityContractAndRegistryDoNotRetainWebView() async throws {
        weak var weakWeb: WKWebView?
        weak var weakControl: WKWebView?
        weak var weakController: WebInspectHighlight?
        var firstID: String?
        autoreleasepool {
            let control = WKWebView()
            weakControl = control
            let web = WKWebView()
            weakWeb = web
            weakController = WebInspectHighlight.controller(for: web)
            let key = unsafeBitCast(NSSelectorFromString("appagent.webview.identity.v1"), to: UnsafeRawPointer.self)
            let externalID = NSUUID().uuidString
            objc_setAssociatedObject(web, key, externalID as NSString, .OBJC_ASSOCIATION_COPY_NONATOMIC)
            firstID = DefaultWebInspectProvider.identity(for: web)
            XCTAssertEqual(firstID, externalID, "Reuse the ID written by an independent component")
            XCTAssertEqual(DefaultWebInspectProvider.identity(for: web), externalID)
        }
        // WebKit schedules initialization/teardown on later run-loop turns. An immediate
        // weak-nil check fails even for the untouched control. A bounded wait still detects
        // a registry/controller retain cycle rather than removing the lifecycle assertion.
        try await eventually {
            weakControl == nil && weakWeb == nil && weakController == nil
        }
        XCTAssertNil(weakControl)
        XCTAssertNil(weakWeb)
        XCTAssertNil(weakController)
        let another = WKWebView()
        let anotherID = DefaultWebInspectProvider.identity(for: another)
        XCTAssertNotEqual(anotherID, firstID)
        XCTAssertNotNil(UUID(uuidString: anotherID))
    }

    func testVisibleHostTargetReadsOnlyTheSelectedPage() async throws {
        let page = try await page()
        defer {
            page.close()
        }
        let provider = page.provider
        let target = try provider.withVisibleTarget(webviewId: page.id, context: page.context) { target, view in
            XCTAssertTrue(view === page.web)
            XCTAssertEqual(target.id, page.id)
            XCTAssertEqual(target.url, view.url)
            XCTAssertTrue(target.isVisible)
            XCTAssertFalse(target.isLoading)
            return target
        }
        let actual = try await provider.domSummary(for: target, maxNodes: 80)
        let expected = await provider.domSummary(webviewId: page.id, path: nil, maxNodes: 80, context: page.context)
        XCTAssertEqual(actual, expected)
        XCTAssertThrowsError(try provider.withVisibleTarget(webviewId: UUID().uuidString, context: page.context) { _, _ in
            XCTFail("Unknown ID selected a default view")
        })
        XCTAssertThrowsError(try provider.withVisibleTarget(webviewId: page.id, context: .init(sceneIdentifier: "other")) { _, _ in
            XCTFail("Wrong scene")
        })
        page.web.isHidden = true
        XCTAssertThrowsError(try provider.withVisibleTarget(webviewId: page.id, context: page.context) { _, _ in
            XCTFail("Hidden target")
        })
        page.web.isHidden = false
        try await js("history.pushState({}, '', '/second')", in: page.web)
        do {
            _ = try await provider.domSummary(for: target)
            XCTFail("Stale snapshot accepted")
        } catch {
            XCTAssertEqual(error as? WebInspectError, .pageChanged)
        }
        HostInspectionUIKit.markAppAgentOwned(page.window)
        XCTAssertThrowsError(try provider.withVisibleTarget(webviewId: page.id, context: page.context) { _, _ in
            XCTFail("Target left the host scope")
        })
    }

    func testBoundedDOMReadTimeoutCancellationAndLateCallback() async throws {
        let provider = DefaultWebInspectProvider()
        var held: CheckedContinuation<String, Never>?
        do {
            _ = try await provider.boundedDOMRead(timeoutNanoseconds: 20_000_000) {
                await withCheckedContinuation { continuation in
                    held = continuation
                }
            }
            XCTFail("Stalled read succeeded")
        } catch {
            XCTAssertEqual(error as? WebInspectError, .timeout)
        }
        do {
            _ = try await provider.boundedDOMRead {
                "unexpected"
            }
            XCTFail("A second read started before WebKit returned")
        } catch {
            XCTAssertEqual(error as? WebInspectError, .busy)
        }
        held?.resume(returning: "late")
        held = nil
        try await eventually {
            !provider.domReadInFlight
        }
        let task = Task {
            try await provider.boundedDOMRead {
                await withCheckedContinuation { continuation in
                    held = continuation
                }
            }
        }
        try await eventually {
            held != nil
        }
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("Cancelled read succeeded")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
        held?.resume(returning: "discard")
        try await eventually {
            !provider.domReadInFlight
        }
        let next = try await provider.boundedDOMRead {
            "new page"
        }
        XCTAssertEqual(next, "new page")
    }

    func testEmbeddedJSONDoesNotCrowdOutTargetOrDOM() async throws {
        let url = "https://webinspect.invalid/a?data=%7B%22id%22%3A%22ABCDEF0123456789ABCDEF%22%7D&from=test"
        let page = try await page(url: url)
        defer {
            page.close()
        }
        let targets = await page.provider.targets(context: page.context)
        let summary = await page.provider.domSummary(webviewId: page.id, path: nil, maxNodes: 30, context: page.context)
        for preview in [targets, summary] {
            XCTAssertTrue(preview.contains("data=…&from=test"), preview)
            XCTAssertFalse(preview.contains("ABCDEF"))
        }
        XCTAssertEqual(page.web.url?.absoluteString, url)
    }

    func testLongPageURLDoesNotCrowdOutDOM() async throws {
        let path = "https://webinspect.invalid/chat/index.html"
        let page = try await page(url: path + "?payload=" + String(repeating: "x", count: 3000))
        defer {
            page.close()
        }
        let targets = await page.provider.targets(context: page.context)
        let summary = await page.provider.domSummary(webviewId: page.id, path: nil, maxNodes: 30, context: page.context)
        let detail = await page.provider.domQuery(webviewId: page.id, selector: "#target", path: nil, context: page.context)
        for output in [targets, summary, detail] {
            XCTAssertTrue(output.contains("url=" + path + "…"), output)
            XCTAssertFalse(output.contains("payload="))
        }
        XCTAssertFalse(detail.contains("documentURL="))
    }

    func testWorkspaceTextRowsPreserveFollowingFields() async throws {
        let p = try await page()
        defer {
            p.close()
        }
        let css = String(decoding: try JSONEncoder().encode(AppAgentWorkspaceControls.styleSheet), as: UTF8.self)
        try await js("""
            const style = document.createElement('style');
            style.textContent = \(css);
            document.head.append(style);
            document.body.innerHTML = '<section data-aa-text-stack style="font:22px/28px sans-serif;width:154px">' +
                '<span data-aa-lines="1">Heading</span><span>' + '长文本'.repeat(60) +
                '</span><span></span><span data-aa-lines="1">09:00–18:00</span></section>';
            """, in: p.web)
        let valid = try await p.web.evaluateJavaScript("""
            (() => {
                const box = document.querySelector('section'), [title, long, blank, end] = box.children;
                if (long.offsetHeight !== 56 || blank.offsetHeight || end.offsetHeight !== 28) return false;
                box.style.height = '92px';
                if (end.offsetHeight !== 28 || long.offsetHeight !== 28 || box.scrollHeight > 92) return false;
                long.textContent = '';
                if (end.offsetTop - title.offsetTop !== 32) return false;
                box.style.height = '32px';
                box.scrollTop = 50;
                return box.scrollTop > 0 && end.offsetHeight === 28;
            })()
            """)
        XCTAssertEqual(valid as? Bool, true)
    }

    func testRemoteImageOptInIsLimitedToImages() {
        let local = AppAgentWorkspacePolicy.contentSecurityPolicy(origin: "app://page", remoteImages: false)
        let enabled = AppAgentWorkspacePolicy.contentSecurityPolicy(origin: "app://page", remoteImages: true)
        XCTAssertFalse(local.contains("https:"))
        XCTAssertTrue(enabled.contains("https:") && enabled.contains("http:"))
        XCTAssertEqual(enabled.split(separator: ";").filter { !$0.contains("img-src") },
                       local.split(separator: ";").filter { !$0.contains("img-src") })
    }

    func testProjectedBatchPaginationAndStaleNode() async throws {
        let p = try await page()
        defer {
            p.close()
        }
        try await js("document.body.innerHTML = '<b id=first>甲</b><b>乙</b><p>' + '文🌍'.repeat(700) + '</p>'", in: p.web)
        func read(_ requests: [[String: JSONValue]]) async throws -> [JSONValue] {
            let result = await p.provider.read(webviewId: p.id, requests: requests.map(JSONValue.object),
                                               maxBytes: 1024, context: p.context)
            XCTAssertLessThanOrEqual(result.utf8.count, 1024)
            let value = try JSONDecoder().decode(JSONValue.self, from: Data(result.utf8))
            return try XCTUnwrap(value["results"]?.arrayValue)
        }
        let batch = try await read([
            ["selector": .string("b"), "limit": .number(1), "fields": .array([.string("text"), .string("ref")])],
            ["selector": .string("["), "fields": .array([.string("text")])],
            ["path": .string("0"), "fields": .array([.string("attr.id")])]
        ])
        XCTAssertEqual(batch.count, 3)
        guard batch.count == 3 else { return }
        let first = try XCTUnwrap(batch[0]["rows"]?.arrayValue?.first)
        XCTAssertEqual(first["text"], .string("甲"))
        XCTAssertNil(first["html"])
        XCTAssertEqual(batch[0]["nextOffset"], .number(1))
        XCTAssertNotNil(batch[1]["error"])
        XCTAssertEqual(batch[2]["rows"]?.arrayValue?.first, .object(["attr.id": .string("first")]))
        let guarded: [String: JSONValue] = ["path": .string("0"), "fields": .array([.string("text")]), "ref": try XCTUnwrap(first["ref"])]
        let same = try await read([guarded])
        XCTAssertNil(same.first?["error"])
        try await js("document.querySelector('b').outerHTML = '<b>丙</b>'", in: p.web)
        let stale = try await read([guarded])
        XCTAssertEqual(stale.first?["error"], .string("stale ref"))
        var request: [String: JSONValue] = ["selector": .string("p"), "fields": .array([.string("html")])]
        var html = ""
        for _ in 0..<12 {
            let rows = try await read([request])
            let part = try XCTUnwrap(rows.first)
            html += try XCTUnwrap(part["rows"]?.arrayValue?.first?["html"]?.stringValue)
            guard let next = part["nextStart"] else { break }
            request["start"] = next
            request["ref"] = part["ref"]
        }
        XCTAssertEqual(html, "<p>" + String(repeating: "文🌍", count: 700) + "</p>")
        try await js("document.querySelector('p').textContent = 'changed'", in: p.web)
        let changed = try await read([request])
        XCTAssertEqual(changed.first?["error"], .string("stale content"))
        try await js("document.querySelector('p').textContent = '文🌍'.repeat(700)", in: p.web)
        let source = await p.provider.pageSource(webviewId: p.id, kind: "html", maxBytes: 1024, context: p.context)
        XCTAssertLessThanOrEqual(source.utf8.count, 1024)
        XCTAssertTrue(source.contains("truncated") && !source.contains("�"))
    }

    func testSummaryFindsRepeatedContentBeyondHeaderAndKeepsPathsLocal() async throws {
        let page = try await page()
        defer {
            page.close()
        }
        try await js("""
            document.body.innerHTML = '<header>' + '<span>•</span>'.repeat(45) + '</header>' +
                '<main>' + Array.from({length:8}, (_, i) =>
                '<article class="card"><a href="/book"><img width="54" height="50"><b>Volume ' + i +
                '</b></a><small hidden>Invisible</small><button>Read</button></article>').join('') + '</main>';
            """, in: page.web)
        let summary = await page.provider.domSummary(webviewId: page.id, path: nil, maxNodes: 24, context: page.context)
        for field in ["repeat", "article.card", "Volume 0", "img", "a link", "button", "1/0/0/1"] {
            XCTAssertTrue(summary.contains(field), summary)
        }
        XCTAssertFalse(summary.contains("Invisible"))
        let large = await page.provider.domSummary(webviewId: page.id, path: nil, maxNodes: 250, context: page.context)
        XCTAssertTrue(large.contains("repeat sample") && large.contains("Volume 0"), large)
        let scoped = await page.provider.domSummary(webviewId: page.id, path: "0", maxNodes: 24, context: page.context)
        XCTAssertFalse(scoped.contains("Volume"), scoped)
        let detail = await page.provider.domQuery(webviewId: page.id, selector: nil, path: "1/0/0/1", context: page.context)
        XCTAssertTrue(detail.contains("Volume 0"), detail)
    }

    func testSummaryAndLoadedTextRetainSmallStructuredFieldsInLongCards() async throws {
        let p = try await page()
        defer {
            p.close()
        }
        try await js("""
            document.body.innerHTML = '<main>' + ('<article style="height:180px">' +
                '<span style="font-size:8px">x</span>'.repeat(55) +
                '<h3>Gallery</h3><img width="36" height="36" alt="Facade">' +
                '<address style="font-size:9px">8 Main St</address><small>16:00</small></article>').repeat(3) +
                '</main><div>' + '<div>Comment</div>'.repeat(200) +
                '<address>West entrance</address><div>09:30–18:00</div><time hidden>03:00</time></div>';
            """, in: p.web)
        let summary = await p.provider.domSummary(webviewId: p.id, path: nil, maxNodes: 20, context: p.context)
        let result = try await HostVisiblePage(root: p.window, kind: "list").read(context: p.context, web: p.provider)
        for key in ["Gallery", "Facade", "8 Main St", "16:00"] {
            XCTAssertTrue(summary.contains(key), summary)
            XCTAssertTrue(result.stringValue.contains(key))
        }
        XCTAssertTrue(result.stringValue.contains("West entrance"))
        XCTAssertTrue(result.stringValue.contains("09:30–18:00"))
        XCTAssertFalse(result.stringValue.contains("03:00"))
    }

    func testSummaryHandlesDecorativeImagesAndDoesNotInferClicks() async throws {
        let page = try await page()
        defer {
            page.close()
        }
        try await js("""
            document.body.innerHTML = '<section>' +
                '<div class="tile" style="height:85px;background-image:linear-gradient(red,blue)"><strong>Report</strong></div>'.repeat(3) +
                '</section><section hidden>' + '<div class="tile">Hidden</div>'.repeat(15) + '</section>';
            """, in: page.web)
        let summary = await page.provider.domSummary(webviewId: page.id, path: nil, maxNodes: 30, context: page.context)
        XCTAssertTrue(summary.contains("repeat"), summary)
        XCTAssertTrue(summary.contains("background"), summary)
        XCTAssertFalse(summary.contains("Hidden"), summary)
        XCTAssertFalse(summary.contains(" link"), summary)
    }

    func testSummaryPrefersLargerVisibleRowsAndHonorsScope() async throws {
        let page = try await page()
        defer {
            page.close()
        }
        try await js("""
            document.body.innerHTML =
                '<nav style="display:flex">' +
                '<button class="option" style="width:84px;height:44px"><b>Choice</b></button>'.repeat(3) +
                '</nav><section>' + '<article style="height:100px"><a href="/read">Story</a></article>'.repeat(20) +
                '</section><aside style="display:none">' + '<div><b>Unseen</b></div>'.repeat(100) + '</aside>';
            """, in: page.web)
        let summary = await page.provider.domSummary(webviewId: page.id, path: nil, maxNodes: 180, context: page.context)
        let sample = summary.components(separatedBy: "outline (expand by path)").first ?? ""
        XCTAssertTrue(sample.contains("article") && sample.contains("Story"), summary)
        XCTAssertFalse(sample.contains("Unseen") || sample.contains("Choice"), summary)
        let local = await page.provider.domSummary(webviewId: page.id, path: "0", maxNodes: 10, context: page.context)
        XCTAssertFalse(local.contains("Story"), local)
        XCTAssertTrue(local.contains("Choice"), local)
    }

    func testDOMQueryReadsNestedTextInOrder() async throws {
        let page = try await page()
        defer {
            page.close()
        }
        try await js("""
            document.getElementById('target').innerHTML =
                '<p>距<strong>车站</strong>约 9 米<span hidden>隐藏文本</span></p>';
            """, in: page.web)
        let detail = await page.provider.domQuery(webviewId: page.id, selector: "#target", path: nil, context: page.context)
        XCTAssertTrue(detail.contains(#"innerText="距车站约 9 米""#), detail)
        XCTAssertFalse(detail.contains("隐藏文本"))
    }

    func testDOMPathsAttributesAndIframeShadowBoundaries() async throws {
        let page = try await page()
        defer {
            page.close()
        }
        let summary = await page.provider.domSummary(webviewId: page.id, path: nil, maxNodes: 30, context: page.context)
        XCTAssertTrue(summary.contains("open shadow root: path=2/shadow"), summary)
        XCTAssertTrue(summary.contains("same-origin iframe: path=1/frame"), summary)
        let detail = await page.provider.domQuery(webviewId: page.id, selector: "#inside", path: "1/frame", context: page.context)
        XCTAssertTrue(detail.contains("path=1/frame/0"), detail)
        XCTAssertTrue(detail.contains("\"data-fixture\":\"iframe\""), detail)
        XCTAssertTrue(detail.contains("owner-document layout viewport"), detail)
        XCTAssertTrue(detail.contains("documentURL="), detail)
        let shadow = await page.provider.domQuery(webviewId: page.id, selector: nil, path: "2/shadow/0", context: page.context)
        XCTAssertTrue(shadow.contains("button#shadow-button"), shadow)
        let closed = await page.provider.domQuery(webviewId: page.id, selector: nil, path: "3/shadow/0", context: page.context)
        XCTAssertTrue(closed.hasPrefix("JS error: Unsupported closed"), closed)
        let crossOrigin = await page.provider.domQuery(webviewId: page.id, selector: nil, path: "4/frame/0", context: page.context)
        XCTAssertTrue(crossOrigin.contains("Unsupported cross-origin or sandboxed"), crossOrigin)
        for path in ["1/frame/0", "2/shadow/0"] {
            let result = await page.highlight(selector: nil, path: path)
            XCTAssertTrue(result.hasPrefix("OK."), result)
            XCTAssertNotNil(WebInspectHighlight.existingController(for: page.web)?.overlay?.outline.path)
        }
    }

    func testNativeOutlineIsAccurateTouchTransparentAndDoesNotMutateDOM() async throws {
        let page = try await page()
        defer {
            page.close()
        }
        try await js("window.mutations = 0; new MutationObserver(function () { window.mutations++; }).observe(document.body, {subtree:true, childList:true, attributes:true});", in: page.web)
        let point = CGPoint(x: 45, y: 320)
        let before = page.web.hitTest(point, with: nil)
        XCTAssertNotNil(before, "Touch transparency must compare actual hit targets")
        let result = await page.highlight()
        XCTAssertTrue(result.hasPrefix("OK."), result)
        let overlay = try XCTUnwrap(WebInspectHighlight.existingController(for: page.web)?.overlay)
        let rect = try XCTUnwrap(overlay.outline.path?.boundingBoxOfPath)
        XCTAssertEqual(rect.minX, 20, accuracy: 2)
        XCTAssertEqual(rect.minY, 300, accuracy: 2)
        XCTAssertEqual(rect.width, 100, accuracy: 2)
        XCTAssertEqual(rect.height, 40, accuracy: 2)
        XCTAssertFalse(overlay.isUserInteractionEnabled)
        XCTAssertNil(overlay.hitTest(point, with: nil))
        XCTAssertTrue(page.web.hitTest(point, with: nil) === before)
        let mutationCount = await page.provider.eval(webviewId: page.id, script: "return window.mutations;", inPageWorld: true, context: page.context)
        XCTAssertEqual(mutationCount, "0")
        _ = await page.provider.clearHighlight(webviewId: page.id, context: page.context)
        XCTAssertNil(overlay.superview)
    }

    func testScrollLayoutAndNavigationClearAndLateSamplesCannotRedraw() async throws {
        let page = try await page()
        defer {
            page.close()
        }
        let result = await page.highlight()
        XCTAssertTrue(result.hasPrefix("OK."), result)
        let controller = try XCTUnwrap(WebInspectHighlight.existingController(for: page.web))
        try await js("window.scrollTo(0, 100);", in: page.web)
        try await eventually {
            guard let rect = controller.overlay?.outline.path?.boundingBoxOfPath else {
                return false
            }
            return abs(rect.minY - 200) < 3
        }
        try await js("document.getElementById('target').style.width = '140px';", in: page.web)
        try await eventually {
            guard let rect = controller.overlay?.outline.path?.boundingBoxOfPath else {
                return false
            }
            return abs(rect.width - 140) < 3
        }
        page.web.frame.size.width = 340
        try await eventually {
            controller.overlay?.frame.width == 340
        }
        controller.refresh()
        page.loaded = false
        page.web.loadHTMLString("<body><button id='target'>new document</button></body>", baseURL: nil)
        try await eventually {
            page.loaded && controller.overlay == nil
        }
        // Drain WebKit's queue after the old sample and verify that it stayed cleared.
        _ = await page.provider.domSummary(webviewId: page.id, path: nil, maxNodes: 10, context: page.context)
        XCTAssertNil(controller.overlay)
    }

    func testHiddenDetachedAndScopeChangedTargetsCannotDraw() async throws {
        let page = try await page()
        defer {
            page.close()
        }
        let result = await page.highlight()
        XCTAssertTrue(result.hasPrefix("OK."), result)
        let controller = try XCTUnwrap(WebInspectHighlight.existingController(for: page.web))
        controller.refresh()
        page.window.isHidden = true
        controller.refresh()
        XCTAssertNil(controller.overlay)
        let hidden = await page.highlight()
        XCTAssertTrue(hidden.hasPrefix("Inspection denied:"), hidden)
        let defaultResult = await page.provider.domQuery(webviewId: nil, selector: "#target", path: nil, context: page.context)
        XCTAssertFalse(defaultResult.contains("data-fixture"), "A default query must not select this hidden fixture")
        page.window.isHidden = false
        let outsideScope = await page.provider.domQuery(webviewId: page.id, selector: "#target", path: nil,
                                                       context: .init(scope: .appagent, sceneIdentifier: page.context.sceneIdentifier))
        XCTAssertTrue(outsideScope.hasPrefix("Inspection denied:"), outsideScope)
        _ = await page.highlight()
        page.web.removeFromSuperview()
        controller.refresh()
        XCTAssertNil(controller.overlay)
    }

    func testClearInvalidatesOutstandingGeometry() async throws {
        let page = try await page()
        defer {
            page.close()
        }
        let result = await page.highlight()
        XCTAssertTrue(result.hasPrefix("OK."), result)
        let controller = try XCTUnwrap(WebInspectHighlight.existingController(for: page.web))
        page.geometry.holdGeometry = true
        controller.refresh()
        try await eventually {
            !page.geometry.heldGeometry.isEmpty
        }
        let clear = await page.provider.clearHighlight(webviewId: page.id, context: page.context)
        XCTAssertTrue(clear.hasPrefix("OK."), clear)
        page.geometry.deliverGeometry()
        XCTAssertNil(controller.overlay, "The old asynchronous geometry must not resurrect a cleared selection")
    }

    func testPendingSelectionCancellationAndReplacementIgnoreLateResults() async throws {
        let page = try await page()
        defer {
            page.close()
        }
        page.geometry.holdGeometry = true
        var firstResult: String?
        let first = Task { @MainActor in
            firstResult = await page.highlight()
        }
        defer {
            first.cancel()
        }
        try await eventually {
            page.geometry.heldGeometry.count == 1
        }
        first.cancel()
        try await eventually {
            firstResult != nil
        }
        XCTAssertTrue(try XCTUnwrap(firstResult).hasPrefix("Inspection denied:"))
        let controller = try XCTUnwrap(WebInspectHighlight.existingController(for: page.web))
        XCTAssertNil(controller.overlay)
        page.geometry.holdGeometry = false
        let secondResult = await page.highlight(selector: nil, path: "2/shadow/0")
        XCTAssertTrue(secondResult.hasPrefix("OK."), secondResult)
        let overlay = try XCTUnwrap(controller.overlay)
        let rect = overlay.outline.path?.boundingBoxOfPath
        page.geometry.deliverGeometry()
        XCTAssertTrue(controller.overlay === overlay)
        XCTAssertEqual(overlay.outline.path?.boundingBoxOfPath, rect)
        let statePath = await page.provider.eval(
            webviewId: page.id, script: "return window.__appagentHighlight.node.id;",
            inPageWorld: false, context: page.context
        )
        XCTAssertEqual(statePath, "shadow-button")
    }

    func testScopeChangeDeactivationAndDOMReplacementClearSelection() async throws {
        let page = try await page()
        defer {
            page.close()
        }
        let result = await page.highlight()
        XCTAssertTrue(result.hasPrefix("OK."), result)
        let controller = try XCTUnwrap(WebInspectHighlight.existingController(for: page.web))
        NotificationCenter.default.post(name: UIApplication.willResignActiveNotification, object: nil)
        XCTAssertNil(controller.overlay)
        _ = await page.highlight()
        try await js("document.getElementById('target').outerHTML = '<div id=\"target\">replacement</div>';", in: page.web)
        try await eventually {
            controller.overlay == nil
        }
        let replacement = await page.highlight()
        XCTAssertTrue(replacement.hasPrefix("OK."), replacement)
        page.geometry.holdGeometry = true
        controller.refresh()
        try await eventually {
            !page.geometry.heldGeometry.isEmpty
        }
        HostInspectionUIKit.markAppAgentOwned(page.window)
        page.geometry.deliverGeometry()
        XCTAssertNil(controller.overlay, "A host sample must not draw after ownership changes")
        let denied = await page.highlight()
        XCTAssertTrue(denied.hasPrefix("Inspection denied:"), denied)
    }

    func testStopAllInspectionsClearsKnownHighlightsAndOwnConsoleWithoutLateRevival() async throws {
        let page = try await page()
        let other = try await self.page()
        defer {
            page.close()
            other.close()
        }
        let hostScript = WKUserScript(source: "window.hostMarker = true;", injectionTime: .atDocumentStart, forMainFrameOnly: true)
        let content = page.web.configuration.userContentController
        content.addUserScript(hostScript)
        let armed = await page.provider.consoleStart(webviewId: page.id, context: page.context)
        XCTAssertTrue(armed.hasPrefix("OK."), armed)
        let otherArmed = await other.provider.consoleStart(webviewId: other.id, context: other.context)
        XCTAssertTrue(otherArmed.hasPrefix("OK."), otherArmed)
        let selected = await page.highlight()
        XCTAssertTrue(selected.hasPrefix("OK."), selected)
        let otherSelected = await other.highlight()
        XCTAssertTrue(otherSelected.hasPrefix("OK."), otherSelected)
        try await js("console.log('before-reset');", in: page.web)
        try await eventually {
            DefaultWebInspectProvider.consoleStore.read(webviewId: page.id, limit: 10, sinceSeq: nil)
                .contains { record in
                    record.line.contains("before-reset")
                }
        }
        let history = DefaultWebInspectProvider.consoleStore.read(webviewId: page.id, limit: 10, sinceSeq: nil).map(\.line)
        let scripts = content.userScripts.map(\.source)
        let controller = try XCTUnwrap(WebInspectHighlight.existingController(for: page.web))
        let overlay = try XCTUnwrap(controller.overlay)
        page.geometry.holdGeometry = true
        controller.refresh()
        try await eventually {
            !page.geometry.heldGeometry.isEmpty
        }
        // A view added after discovery must neither be inspected nor gain a controller.
        let unknown = WKWebView(frame: .zero)
        page.window.addSubview(unknown)
        page.provider.stopAllInspections()
        page.provider.stopAllInspections()
        XCTAssertNil(controller.overlay)
        XCTAssertNil(overlay.superview, "Removal must happen before stopAllInspections returns")
        XCTAssertNil(WebInspectHighlight.existingController(for: unknown))
        XCTAssertNotNil(WebInspectHighlight.existingController(for: other.web)?.overlay)
        XCTAssertEqual(content.userScripts.map(\.source), scripts)
        page.geometry.deliverGeometry()
        XCTAssertNil(controller.overlay)
        try await js("console.log('after-reset');", in: page.web)
        try await js("console.log('other-still-armed');", in: other.web)
        try await eventually {
            DefaultWebInspectProvider.consoleStore.read(webviewId: other.id, limit: 10, sinceSeq: nil)
                .contains { record in
                    record.line.contains("other-still-armed")
                }
        }
        XCTAssertEqual(DefaultWebInspectProvider.consoleStore.read(webviewId: page.id, limit: 10, sinceSeq: nil).map(\.line), history)

        // Reset also resolves an initial selection whose real WebKit reply is held.
        var pendingResult: String?
        let pending = Task { @MainActor in
            pendingResult = await page.highlight()
        }
        defer {
            pending.cancel()
        }
        try await eventually {
            !page.geometry.heldGeometry.isEmpty
        }
        page.provider.stopAllInspections()
        XCTAssertNil(controller.overlay)
        try await eventually {
            pendingResult != nil
        }
        XCTAssertTrue(try XCTUnwrap(pendingResult).hasPrefix("Inspection denied:"))
        page.geometry.holdGeometry = false
        let nextSelection = await page.highlight(selector: nil, path: "2/shadow/0")
        XCTAssertTrue(nextSelection.hasPrefix("OK."), nextSelection)
        let nextOverlay = try XCTUnwrap(controller.overlay)
        let nextRect = nextOverlay.outline.path?.boundingBoxOfPath
        page.geometry.deliverGeometry()
        XCTAssertTrue(controller.overlay === nextOverlay)
        XCTAssertEqual(nextOverlay.outline.path?.boundingBoxOfPath, nextRect)
        let rearmed = await page.provider.consoleStart(webviewId: page.id, context: page.context)
        XCTAssertTrue(rearmed.hasPrefix("OK."), rearmed)
        XCTAssertEqual(content.userScripts.map(\.source), scripts, "Rearming must not duplicate or remove scripts")
        try await js("console.log('rearmed');", in: page.web)
        try await eventually {
            DefaultWebInspectProvider.consoleStore.read(webviewId: page.id, limit: 10, sinceSeq: nil)
                .contains { record in
                    record.line.contains("rearmed")
                }
        }
        unknown.removeFromSuperview()
    }

    func testActiveHighlightDoesNotRetainRemovedPage() async throws {
        var loadedPage: Page? = try await page()
        weak var weakWeb = loadedPage?.web
        weak var weakWindow = loadedPage?.window
        weak var weakController: WebInspectHighlight?
        weak var weakOverlay: WebInspectHighlightView?
        if let page = loadedPage {
            let result = await page.highlight()
            XCTAssertTrue(result.hasPrefix("OK."), result)
            weakController = WebInspectHighlight.existingController(for: page.web)
            weakOverlay = weakController?.overlay
            XCTAssertNotNil(weakOverlay)
            // Do not call stop/close: detaching the selected view must clean up.
            page.web.removeFromSuperview()
            try await eventually {
                weakController?.overlay == nil
            }
        }
        loadedPage = nil
        try await eventually {
            weakWeb == nil && weakWindow == nil && weakController == nil && weakOverlay == nil
        }
    }

    private static let html = #"""
    <!doctype html><html><head>
    <meta name="viewport" content="width=device-width, initial-scale=1">
    <style>
    body { margin: 0; height: 1800px; }
    #target { position: absolute; left: 20px; top: 300px; width: 100px; height: 40px; }
    iframe { position: absolute; left: 10px; top: 10px; width: 200px; height: 90px; }
    #open { position: absolute; top: 150px; left: 10px; }
    </style></head><body>
    <div id="target" data-fixture="main">Target</div>
    <iframe srcdoc="<body><button id='inside' data-fixture='iframe'>Inside</button></body>"></iframe>
    <div id="open"></div>
    <div id="closed"></div>
    <iframe sandbox srcdoc="<body>Opaque origin</body>" style="top:500px"></iframe>
    <script>
    document.getElementById('open').attachShadow({mode:'open'}).innerHTML = '<button id="shadow-button">Shadow</button>';
    document.getElementById('closed').attachShadow({mode:'closed'}).innerHTML = '<button>Closed</button>';
    </script></body></html>
    """#
}
#endif
