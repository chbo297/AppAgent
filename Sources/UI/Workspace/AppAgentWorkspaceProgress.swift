#if canImport(UIKit)
import WebKit

/// A transient excerpt of the chat row belonging to the displayed Workspace run.
struct AppAgentWorkspaceProgress: Equatable {
    let isGenerating: Bool
    let title: String
    let detail: String

    init(activity: AppAgentActivityTimeline, text: String) {
        let excerpt = text.suffix(96).split(whereSeparator: \.isWhitespace).joined(separator: " ")
        isGenerating = !excerpt.isEmpty || (activity.isRunning && activity.items.isEmpty && activity.stage == .streaming)
        title = isGenerating ? "正在生成" : activity.headerTitle()
        detail = excerpt.isEmpty ? (activity.headerSummary ?? "") : excerpt
    }

    /// Private to the SDK's WebKit content world. The generated page only sees the inert host element.
    @MainActor
    static func display(_ progress: Self?, in webView: WKWebView) {
        webView.callAsyncJavaScript(script, arguments: [
            "title": progress?.title ?? "",
            "generating": progress?.isGenerating == true,
            "detail": progress?.detail ?? ""
        ], in: nil, in: .defaultClient, completionHandler: nil)
    }

    private static let script = """
        let card = globalThis.appAgentProgressCard;
        if (!title) {
            if (card) {
                card.host.remove();
                delete globalThis.appAgentProgressCard;
            }
            return;
        }
        if (!card) {
            const host = document.createElement('div');
            host.setAttribute('data-appagent-progress', '');
            const root = host.attachShadow({
                mode: 'closed'
            });
            const style = document.createElement('style');
            style.textContent = `
                :host {
                    all: initial !important;
                    position: fixed !important;
                    top: calc(env(safe-area-inset-top, 0px) + 10px) !important;
                    right: calc(env(safe-area-inset-right, 0px) + 10px) !important;
                    width: min(256px, 62vw) !important;
                    z-index: 2147483647 !important;
                    pointer-events: none !important;
                }
                aside {
                    box-sizing: border-box;
                    padding: 8px 12px;
                    border-radius: 14px;
                    background: rgba(31, 39, 50, .94);
                    color: white;
                    box-shadow: 0 2px 10px rgba(0, 0, 0, .16);
                    font: 13px/18px -apple-system, sans-serif;
                    text-align: start;
                }
                strong {
                    display: block;
                    overflow: hidden;
                    text-overflow: ellipsis;
                    white-space: nowrap;
                    font-size: 12px;
                }
                strong::before {
                    content: '';
                    display: inline-block;
                    width: 6px;
                    height: 6px;
                    margin-right: 6px;
                    border-radius: 50%;
                    background: #8de3bc;
                    vertical-align: 2px;
                }
                .dots:not([hidden]) {
                    display: inline-block;
                    font-family: monospace;
                    width: 3ch;
                    animation: generation-dots 1.2s step-end infinite;
                }
                @keyframes generation-dots {
                    0%, 100% {
                        clip-path: inset(0 2ch 0 0);
                    }
                    33.333% {
                        clip-path: inset(0 1ch 0 0);
                    }
                    66.667% {
                        clip-path: inset(0);
                    }
                }
                @media (prefers-reduced-motion: reduce) {
                    .dots:not([hidden]) {
                        animation: none;
                    }
                }
                div {
                    max-height: 36px;
                    overflow: hidden;
                    overflow-wrap: anywhere;
                    color: #e0e6ec;
                }
            `;
            const panel = document.createElement('aside');
            const heading = document.createElement('strong');
            const label = document.createTextNode('');
            const dots = document.createElement('span');
            dots.className = 'dots';
            dots.textContent = '...';
            dots.setAttribute('aria-hidden', 'true');
            heading.append(label, dots);
            const body = document.createElement('div');
            panel.append(heading, body);
            root.append(style, panel);
            card = {
                host, label, dots, body
            };
            globalThis.appAgentProgressCard = card;
        }
        if (!card.host.isConnected) {
            document.documentElement.append(card.host);
        }
        card.label.data = title;
        card.dots.hidden = !generating;
        card.body.textContent = detail;
        card.body.scrollTop = card.body.scrollHeight;
        """
}
#endif
