#if canImport(UIKit)
import UIKit
import WebKit

/// A transient excerpt of the displayed Workspace run.
struct AppAgentWorkspaceProgress: Equatable {
    let isGenerating: Bool
    let title: String
    let detail: String

    init(stage: AIAgentRunStage, text: String, toolTitle: String?,
         request: SessionRunActivity.RequestProgress? = nil) {
        if stage == .streaming, request?.phase == .backoff, let action = request?.actionTitle {
            isGenerating = false
            detail = ""
            title = action + "…"
            return
        }
        isGenerating = stage == .streaming
        detail = isGenerating ? text.split(whereSeparator: \.isWhitespace).joined(separator: " ") : ""
        switch stage {
        case .preparing:
            title = "正在准备…"
        case .requesting:
            title = (request?.actionTitle ?? "等待模型响应") + "…"
        case .streaming:
            title = "正在生成"
        case .tooling:
            title = toolTitle ?? "正在处理…"
        case .finished:
            title = ""
        }
    }

    /// Private to the SDK's WebKit content world. The generated page only sees the inert host element.
    @MainActor
    static func display(_ progress: Self?, in webView: WKWebView,
                        completion: (@MainActor (Result<Any, any Error>) -> Void)? = nil) {
        webView.callAsyncJavaScript(script, arguments: [
            "title": progress?.title ?? "",
            "generating": progress?.isGenerating == true,
            "detail": progress?.detail ?? ""
        ], in: nil, in: .defaultClient, completionHandler: completion)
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
        return true;
        """
}

/// Used over a native slot or while the existing H5 document is getting ready.
@MainActor
final class AppAgentWorkspaceProgressView: UIView {
    private let title = UILabel()
    private let detail = UILabel()
    private var progress: AppAgentWorkspaceProgress?

    init() {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        isUserInteractionEnabled = false
        isAccessibilityElement = true
        isHidden = true
        backgroundColor = UIColor(red: 31 / 255, green: 39 / 255, blue: 50 / 255, alpha: 0.94)
        layer.cornerRadius = 14
        layer.shadowColor = UIColor.black.cgColor
        layer.shadowOpacity = 0.16
        layer.shadowRadius = 5
        layer.shadowOffset = CGSize(width: 0, height: 2)

        title.font = .systemFont(ofSize: 12, weight: .semibold)
        title.textColor = .white
        detail.font = .systemFont(ofSize: 13)
        detail.textColor = UIColor(white: 0.91, alpha: 1)
        detail.numberOfLines = 2

        let stack = UIStackView(arrangedSubviews: [title, detail])
        stack.axis = .vertical
        stack.spacing = 2
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: topAnchor, constant: 8),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -8)
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is unavailable")
    }

    func display(_ progress: AppAgentWorkspaceProgress?) {
        guard self.progress != progress else {
            return
        }
        self.progress = progress
        isHidden = progress == nil
        title.text = progress.map {
            $0.title + ($0.isGenerating ? "…" : "")
        }
        detail.text = progress?.detail
        detail.isHidden = progress?.detail.isEmpty != false
        accessibilityLabel = [title.text, detail.text].compactMap { text in
            guard let text, !text.isEmpty else {
                return nil
            }
            return text
        }.joined(separator: " ")
    }
}
#endif
