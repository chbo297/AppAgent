#if canImport(UIKit) && canImport(WebKit)
import UIKit
import WebKit

/// 外链和验证窗口共用的浏览器。外部网页不加载工作区的通信桥。
@MainActor
public final class AppAgentWebBrowser: UIViewController, WKUIDelegate, WKNavigationDelegate {
    public let webView: WKWebView
    public var onClose: (() -> Void)?
    public var onOpenExternally: (() -> Void)?
    private let initialURL: URL?
    private let externalURL: URL?
    private let hasOpener: Bool

    public convenience init(url: URL, externalURL: URL? = nil) {
        self.init(configuration: WKWebViewConfiguration(), url: url, externalURL: externalURL ?? url)
    }

    private init(configuration: WKWebViewConfiguration, url: URL?, externalURL: URL?) {
        self.initialURL = url
        self.externalURL = externalURL
        self.hasOpener = url == nil
        webView = WKWebView(frame: .zero, configuration: configuration)
        super.init(nibName: nil, bundle: nil)
        webView.uiDelegate = self
        webView.navigationDelegate = self
        webView.allowsBackForwardNavigationGestures = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError()
    }

    public static func accepts(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme),
              url.host?.isEmpty == false, url.user == nil, url.password == nil else {
            return false
        }
        return true
    }

    @discardableResult
    public static func open(_ url: URL, from owner: UIViewController) -> Bool {
        guard accepts(url), owner.viewIfLoaded?.window != nil, owner.presentedViewController == nil,
              !owner.isBeingDismissed else {
            return false
        }
        let page = AppAgentWebBrowser(url: url)
        owner.present(page.container(), animated: true)
        return true
    }

    /// 宿主已有自己的网页容器时，保留父页，只为新窗口创建浏览器。
    public static func openWindow(configuration: WKWebViewConfiguration, from owner: UIViewController,
                                  externalURL: URL?) -> WKWebView? {
        guard owner.viewIfLoaded?.window != nil, owner.presentedViewController == nil,
              !owner.isBeingDismissed else {
            return nil
        }

        // 使用 WebKit 给出的配置建立 opener 关系，不向新窗口继承宿主的脚本和消息处理器。
        configuration.userContentController = WKUserContentController()
        let page = AppAgentWebBrowser(configuration: configuration, url: nil, externalURL: externalURL)
        owner.present(page.container(), animated: false)
        return page.webView
    }

    public func container() -> UINavigationController {
        let nav = UINavigationController(rootViewController: self)
        nav.modalPresentationStyle = .fullScreen
        nav.isToolbarHidden = false
        return nav
    }

    public override func loadView() {
        view = webView
        navigationItem.leftBarButtonItem = UIBarButtonItem(barButtonSystemItem: .close, target: self, action: #selector(close))
        toolbarItems = [
            item("chevron.backward", "后退", #selector(goBack)),
            UIBarButtonItem(systemItem: .flexibleSpace),
            item("chevron.forward", "前进", #selector(goForward)),
            UIBarButtonItem(systemItem: .flexibleSpace),
            UIBarButtonItem(barButtonSystemItem: .refresh, target: self, action: #selector(reload)),
            UIBarButtonItem(systemItem: .flexibleSpace),
            item("safari", "在浏览器打开", #selector(openExternally))
        ]
        updateControls()
        if let initialURL, Self.accepts(initialURL) {
            webView.load(URLRequest(url: initialURL))
        }
    }

    private func item(_ icon: String, _ label: String, _ action: Selector) -> UIBarButtonItem {
        let button = UIBarButtonItem(image: UIImage(systemName: icon), style: .plain, target: self, action: action)
        button.accessibilityLabel = label
        return button
    }

    private func updateControls() {
        navigationItem.title = webView.url?.host ?? initialURL?.host ?? "新窗口"
        toolbarItems?.first?.isEnabled = webView.canGoBack || hasOpener
        toolbarItems?[2].isEnabled = webView.canGoForward
        toolbarItems?.last?.isEnabled = externalURL != nil
    }

    @objc private func close() {
        guard let nav = navigationController, let index = nav.viewControllers.firstIndex(of: self) else {
            return
        }
        webView.stopLoading()
        if index > 0 {
            var stack = nav.viewControllers
            stack.remove(at: index)
            nav.setViewControllers(stack, animated: false)
        } else if let onClose {
            onClose()
        } else {
            nav.dismiss(animated: true)
        }
    }

    @objc private func goBack() {
        if webView.canGoBack {
            webView.goBack()
        } else if hasOpener {
            close()
        }
    }

    @objc private func goForward() {
        webView.goForward()
    }

    @objc private func reload() {
        webView.reload()
    }

    @objc private func openExternally() {
        guard let externalURL, Self.accepts(externalURL) else {
            return
        }
        UIApplication.shared.open(externalURL, options: [:]) { [weak self] success in
            if success {
                self?.onOpenExternally?()
            }
        }
    }

    public func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        updateControls()
    }

    public func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        updateControls()
    }

    public func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                        for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        guard action.targetFrame == nil, let nav = navigationController, nav.topViewController === self else {
            return nil
        }
        let child = AppAgentWebBrowser(configuration: configuration, url: nil, externalURL: externalURL)
        child.onOpenExternally = onOpenExternally
        nav.pushViewController(child, animated: false)
        return child.webView
    }

    public func webViewDidClose(_ webView: WKWebView) {
        if webView === self.webView && hasOpener {
            close()
        }
    }

    public func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                        decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
        guard action.targetFrame?.isMainFrame != false, let url = action.request.url else {
            decisionHandler(.allow)
            return
        }
        if url.host?.lowercased() == "accounts.google.com" {
            decisionHandler(.cancel)
            let parent = navigationController?.viewControllers.first as? AppAgentWebBrowser
            if hasOpener && parent !== self {
                close()
            }
            (parent ?? self).offerExternalLogin()
            return
        }
        let local = ["about", "blob"].contains(url.scheme?.lowercased() ?? "")
        decisionHandler(local || Self.accepts(url) ? .allow : .cancel)
    }

    private func offerExternalLogin() {
        guard presentedViewController == nil else {
            return
        }
        let alert = UIAlertController(title: "Google 登录需要系统浏览器",
                                      message: "可在浏览器打开原链接，或返回选择其他登录方式。浏览器的登录状态不会传回会话。",
                                      preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "返回", style: .cancel))
        alert.addAction(UIAlertAction(title: "打开原链接", style: .default) { [weak self] _ in
            self?.openExternally()
        })
        present(alert, animated: true)
    }

    public func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String,
                        initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping @MainActor () -> Void) {
        showDialog(frame, message: message, cancel: false) { _ in
            completionHandler()
        }
    }

    public func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String,
                        initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping @MainActor (Bool) -> Void) {
        showDialog(frame, message: message, cancel: true) { response in
            completionHandler(response != nil)
        }
    }

    public func webView(_ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String,
                        defaultText: String?, initiatedByFrame frame: WKFrameInfo,
                        completionHandler: @escaping @MainActor (String?) -> Void) {
        showDialog(frame, message: prompt, cancel: true, text: defaultText ?? "", done: completionHandler)
    }

    private func showDialog(_ frame: WKFrameInfo, message: String, cancel: Bool, text: String? = nil,
                            done: @escaping @MainActor (String?) -> Void) {
        guard navigationController?.topViewController === self, presentedViewController == nil,
              viewIfLoaded?.window != nil else {
            done(nil)
            return
        }
        let alert = UIAlertController(title: frame.securityOrigin.host, message: message, preferredStyle: .alert)
        if let text {
            alert.addTextField { field in
                field.text = text
            }
        }
        if cancel {
            alert.addAction(UIAlertAction(title: "取消", style: .cancel) { _ in
                done(nil)
            })
        }
        alert.addAction(UIAlertAction(title: "确定", style: .default) { [weak alert] _ in
            done(alert?.textFields?.first?.text ?? "")
        })
        present(alert, animated: true)
    }
}
#endif
