#if canImport(UIKit)
import UIKit

/// 只在显示时本地化。历史记录、日志、调试窗口仍保留原始诊断。
struct ChatFailure: Equatable {
    enum Action {
        case configure, edit, switchModel, retry
    }

    let answer: String
    let message: String
    private(set) var action: Action?
    private(set) var buttonTitle: String?

    mutating func removeRetry() {
        guard action == .retry else {
            return
        }
        action = nil
        buttonTitle = nil
    }

    static var usesChinese: Bool {
        Locale.preferredLanguages.first?.hasPrefix("zh") ?? true
    }

    init(_ failure: TurnFailure, answer: String = "",
         canRetry: Bool = false, chinese: Bool = usesChinese) {
        self.answer = answer
        let (zh, en, proposed) = Self.describe(failure)
        message = chinese ? zh : en
        action = proposed == .retry && !canRetry ? nil : proposed
        switch action {
        case .configure: buttonTitle = chinese ? "去配置" : "Set up"
        case .edit: buttonTitle = chinese ? "修改配置" : "Edit settings"
        case .switchModel: buttonTitle = chinese ? "切换模型" : "Switch model"
        case .retry: buttonTitle = chinese ? "重试" : "Retry"
        case nil: buttonTitle = nil
        }
    }

    private static func describe(_ failure: TurnFailure) -> (String, String, Action?) {
        switch failure {
        case .missingProvider: return ("请先配置大模型接口。", "Set up a model provider first.", .configure)
        case .invalidEndpoint: return ("模型接口地址无效。", "The model endpoint URL is invalid.", .edit)
        case .sessionUnavailable: return ("当前会话不可用，请新建会话。", "This chat is unavailable. Start a new chat.", nil)
        case .unsupportedProtocol: return ("暂不支持该接口协议。", "This API protocol isn't supported.", .edit)
        case .stepLimit: return ("已达到本轮执行步数上限，请拆分任务。", "Step limit reached. Try a smaller task.", nil)
        case .toolTimeout: return ("工具执行超时。", "The tool timed out.", nil)
        case .toolDenied: return ("已拒绝工具调用。", "Tool request declined.", nil)
        case .toolFailed: return ("工具未能完成操作。", "The tool couldn't complete the action.", nil)
        case .invalidResponse: return ("无法解析模型返回的内容。", "Couldn't read the model response.", nil)
        case .forbidden: return ("当前账号没有访问权限。", "This account doesn't have access.", .edit)
        case .model(let reason): return describeModelFailure(reason)
        }
    }

    private static func describeModelFailure(_ kind: FailoverReason) -> (String, String, Action?) {
        switch kind {
        case .authError: return ("API Key 无效或已过期。", "The API key is invalid or expired.", .edit)
        case .billing: return ("模型服务额度不足。", "Model service quota exhausted.", .switchModel)
        case .modelNotFound: return ("当前模型不可用。", "This model is unavailable.", .switchModel)
        case .rateLimited: return ("请求过于频繁，请稍后再试。", "Too many requests. Try again later.", nil)
        case .overloaded, .serverError: return ("模型服务暂时不可用，请稍后再试。", "Service unavailable. Try again later.", nil)
        case .contextOverflow: return ("对话内容过长，请精简内容或新建会话。", "Shorten the message or start a new chat.", nil)
        case .formatError: return ("模型无法处理本次请求。", "The model couldn't process this request.", nil)
        case .offline: return ("网络未连接，请检查网络。", "You're offline. Check your connection.", .retry)
        case .timeout: return ("请求超时。", "The request timed out.", .retry)
        case .transport: return ("与模型服务的连接已中断。", "Connection to the model was lost.", .retry)
        case .connection, .dns: return ("无法连接模型服务。", "Can't connect to the model service.", .retry)
        case .conflict, .unknown:
            return ("本次请求未完成，请稍后再试。", "Request incomplete. Try again later.", nil)
        }
    }
}

/// 标签按内容收紧，弹性留白放在操作之后。窄屏优先让提示换行。
final class ChatFailureRow: UIStackView {
    let label = UILabel()
    let button = UIButton(type: .system)
    private let separator = UIView()

    init() {
        super.init(frame: .zero)
        alignment = .center
        separator.backgroundColor = .separator
        separator.translatesAutoresizingMaskIntoConstraints = false
        addSubview(separator)
        NSLayoutConstraint.activate([
            separator.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),
            separator.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14),
            separator.topAnchor.constraint(equalTo: topAnchor),
            separator.heightAnchor.constraint(equalToConstant: 0.5)
        ])
        isLayoutMarginsRelativeArrangement = true
        directionalLayoutMargins = .init(top: 0, leading: 14, bottom: 0, trailing: 14)
        label.numberOfLines = 0
        label.font = .systemFont(ofSize: 16)
        label.setContentHuggingPriority(.required, for: .horizontal)
        addArrangedSubview(label)
        setCustomSpacing(6, after: label)
        button.accessibilityIdentifier = "appagent.failure.action"
        button.titleLabel?.font = .systemFont(ofSize: 16, weight: .medium)
        button.tintColor = AppAgentAppearance.accent
        button.setContentCompressionResistancePriority(.required, for: .horizontal)
        button.setContentHuggingPriority(.required, for: .horizontal)
        addArrangedSubview(button)
        addArrangedSubview(UIView())
        let height = button.heightAnchor.constraint(greaterThanOrEqualToConstant: 44)
        let width = button.widthAnchor.constraint(greaterThanOrEqualToConstant: 44)
        height.priority = .defaultHigh
        width.priority = .defaultHigh
        NSLayoutConstraint.activate([height, width])
    }

    required init(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func configure(_ failure: ChatFailure) {
        separator.isHidden = failure.answer.isEmpty
        directionalLayoutMargins.top = !failure.answer.isEmpty && failure.action == nil ? 12 : 0
        label.text = failure.message
        label.textColor = failure.answer.isEmpty ? AppAgentAppearance.primaryText : AppAgentAppearance.errorText
        button.setTitle(failure.buttonTitle.map {
            $0 + " ›"
        }, for: .normal)
        button.accessibilityLabel = failure.buttonTitle
        button.isHidden = failure.action == nil
    }
}
#endif
