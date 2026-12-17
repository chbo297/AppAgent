#if canImport(UIKit)
import AppAgent
import UIKit
import WebKit
import XCTest

@MainActor
final class AppAgentWebBrowserTests: XCTestCase {
    func testWebLinkBoundary() throws {
        for address in ["http://example.org", "https://example.org/path#part"] {
            XCTAssertTrue(AppAgentWebBrowser.accepts(try XCTUnwrap(URL(string: address))))
        }
        for address in ["file:///tmp/demo", "javascript:void(0)", "https://u:p@example.org", "app://page"] {
            XCTAssertFalse(AppAgentWebBrowser.accepts(try XCTUnwrap(URL(string: address))))
        }
    }

    func testPopupReturnsToOpener() async throws {
        let scene = UIApplication.shared.connectedScenes.compactMap {
            $0 as? UIWindowScene
        }.first {
            $0.activationState == .foregroundActive
        }
        guard let scene else {
            throw XCTSkip("Needs an active iOS window scene")
        }
        let window = UIWindow(windowScene: scene)
        let url = try XCTUnwrap(URL(string: "https://example.invalid/"))
        let page = AppAgentWebBrowser(url: url)
        let nav = page.container()
        window.rootViewController = nav
        window.isHidden = false
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        page.loadViewIfNeeded()
        let web = page.webView
        web.stopLoading()
        web.loadHTMLString("""
            <a id="next" target="_blank" rel="opener" href="about:blank">Open</a>
            <script>
            window.addEventListener('message', event => {
                document.title = event.data;
            });
            document.title = 'ready';
            </script>
            """, baseURL: url)
        try await waitFor {
            web.title == "ready" && !web.isLoading
        }
        _ = try await web.evaluateJavaScript("document.getElementById('next').click()")
        try await waitFor {
            nav.viewControllers.count == 2
        }
        let child = try XCTUnwrap(nav.topViewController as? AppAgentWebBrowser)
        XCTAssertTrue(child !== page)
        try await waitFor {
            child.webView.url?.absoluteString == "about:blank" && !child.webView.isLoading
        }
        let hasOpener = try await child.webView.evaluateJavaScript("window.opener !== null") as? Bool
        XCTAssertEqual(hasOpener, true)
        _ = try await child.webView.evaluateJavaScript("window.opener?.postMessage('delivered','*'); void setTimeout(() => window.close(), 20)")
        try await waitFor {
            web.title == "delivered" && nav.topViewController === page
        }
        XCTAssertEqual(nav.viewControllers.count, 1)
    }

    func testHostPopupKeepsOpenerWithoutHostScripts() async throws {
        let scene = UIApplication.shared.connectedScenes.compactMap {
            $0 as? UIWindowScene
        }.first {
            $0.activationState == .foregroundActive
        }
        guard let scene else {
            throw XCTSkip("Needs an active iOS window scene")
        }
        let window = UIWindow(windowScene: scene)
        let owner = UIViewController()
        let delegate = WindowDelegate(owner: owner)
        let configuration = WKWebViewConfiguration()
        configuration.userContentController.addUserScript(WKUserScript(
            source: "window.testHostMarker = 1", injectionTime: .atDocumentStart, forMainFrameOnly: true
        ))
        let parent = WKWebView(frame: .zero, configuration: configuration)
        parent.uiDelegate = delegate
        owner.view = parent
        window.rootViewController = owner
        window.isHidden = false
        defer {
            parent.stopLoading()
            window.isHidden = true
            window.rootViewController = nil
        }
        parent.loadHTMLString("""
            <script>
            window.addEventListener('message', e => {
                document.title = e.data;
            });
            document.title = 'ready';
            </script>
            """, baseURL: URL(string: "https://example.invalid/"))
        try await waitFor {
            parent.title == "ready" && !parent.isLoading
        }
        let marker = try await parent.evaluateJavaScript("window.testHostMarker") as? Int
        XCTAssertEqual(marker, 1)
        _ = try await parent.evaluateJavaScript("void window.open('about:blank', '_blank')")
        try await waitFor {
            owner.presentedViewController != nil
        }
        let container = try XCTUnwrap(owner.presentedViewController as? UINavigationController)
        let child = try XCTUnwrap(container.topViewController as? AppAgentWebBrowser)
        try await waitFor {
            child.webView.url != nil && !child.webView.isLoading
        }
        let inherited = try await child.webView.evaluateJavaScript("typeof window.testHostMarker") as? String
        XCTAssertEqual(inherited, "undefined")
        _ = try await child.webView.evaluateJavaScript("window.opener.postMessage('done','*'); window.close()")
        try await waitFor {
            parent.title == "done" && owner.presentedViewController == nil
        }
        withExtendedLifetime(delegate) {
            XCTAssertNotNil(parent.uiDelegate)
        }
    }

    @MainActor
    private final class WindowDelegate: NSObject, WKUIDelegate {
        weak var owner: UIViewController?

        init(owner: UIViewController) {
            self.owner = owner
        }

        func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                     for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
            guard let owner else {
                return nil
            }
            return AppAgentWebBrowser.openWindow(configuration: configuration, from: owner, externalURL: webView.url)
        }
    }

    private func waitFor(_ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        for _ in 0..<100 {
            if condition() {
                return
            }
            try await Task.sleep(nanoseconds: 80_000_000)
        }
        XCTFail("Browser state did not settle", file: file, line: line)
        throw URLError(.timedOut)
    }
}
#endif
