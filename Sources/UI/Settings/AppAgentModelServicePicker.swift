#if canImport(UIKit)
import UIKit

/// A preset belongs to the editor. Hosts and the runtime share the existing endpoint contract.
enum AppAgentModelService: Int, CaseIterable {
    case openAI, claude, custom

    var title: String {
        switch self {
        case .openAI: return "OpenAI"
        case .claude: return "Claude"
        case .custom: return "自定义"
        }
    }

    var symbol: String {
        switch self {
        case .openAI: return "bubble.left.and.bubble.right"
        case .claude: return "sun.max"
        case .custom: return "server.rack"
        }
    }

    var baseURL: String {
        switch self {
        case .openAI: return "https://api.openai.com/v1"
        case .claude: return "https://api.anthropic.com/v1"
        case .custom: return ""
        }
    }

    var protocols: [APIProtocol] {
        switch self {
        case .openAI: return [.openaiResponses]
        case .claude: return [.anthropicMessages]
        case .custom: return AppAgentModelDiscovery.defaultCandidateProtocols
        }
    }

    static func initial(for settings: AppAgentEndpointSettings) -> Self {
        guard settings.customHeaders.isEmpty else {
            return .custom
        }
        let base = AppAgentModelDiscovery.normalizedBase(settings.baseURL)
        switch base {
        case "" where settings == AppAgentEndpointSettings(), Self.openAI.baseURL: return .openAI
        case Self.claude.baseURL, "https://api.anthropic.com": return .claude
        default: return .custom
        }
    }
}

@MainActor
final class AppAgentModelServicePicker: UIStackView {
    static let buttonBlue = UIColor(red: 0.19, green: 0.39, blue: 0.91, alpha: 1)
    static let blue = UIColor { traits in
        traits.userInterfaceStyle == .dark ? UIColor(red: 0.53, green: 0.69, blue: 1, alpha: 1) : buttonBlue
    }

    var onSelect: ((AppAgentModelService) -> Void)?
    var onSelectEndpoint: ((String) -> Void)?
    private let choices = UIStackView()
    let endpointsButton = UIButton(type: .system)

    init() {
        super.init(frame: .zero)
        axis = .vertical
        spacing = 12
        isLayoutMarginsRelativeArrangement = true
        directionalLayoutMargins = NSDirectionalEdgeInsets(top: 16, leading: 20, bottom: 4, trailing: 20)
        let heading = UILabel()
        heading.font = .preferredFont(forTextStyle: .headline)
        heading.adjustsFontForContentSizeCategory = true
        heading.textColor = AppAgentAppearance.primaryText
        heading.text = "选择模型服务"
        heading.accessibilityTraits = .header
        endpointsButton.setTitle("切换或新增接口", for: .normal)
        endpointsButton.setContentHuggingPriority(.required, for: .horizontal)
        endpointsButton.showsMenuAsPrimaryAction = true
        endpointsButton.accessibilityIdentifier = "appagent_switch_custom_endpoint"
        endpointsButton.isHidden = true
        addArrangedSubview(heading)
        choices.spacing = 8
        choices.distribution = .fillEqually
        addArrangedSubview(choices)
        for service in AppAgentModelService.allCases {
            let button = UIButton(type: .system)
            var config = UIButton.Configuration.filled()
            config.title = service.title
            config.image = UIImage(systemName: service.symbol)
            config.imagePlacement = .top
            config.preferredSymbolConfigurationForImage = .init(pointSize: 20, weight: .medium)
            config.imagePadding = 7
            config.cornerStyle = .fixed
            config.background.cornerRadius = 16
            config.contentInsets = NSDirectionalEdgeInsets(top: 14, leading: 4, bottom: 14, trailing: 4)
            config.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { attributes in
                var attributes = attributes
                attributes.font = .preferredFont(forTextStyle: .subheadline)
                return attributes
            }
            button.configuration = config
            button.accessibilityIdentifier = "appagent_model_service_\(service)"
            button.tag = service.rawValue
            button.addTarget(self, action: #selector(choose(_:)), for: .touchUpInside)
            choices.addArrangedSubview(button)
        }
    }

    required init(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    @objc private func choose(_ button: UIButton) {
        if let service = AppAgentModelService(rawValue: button.tag) {
            onSelect?(service)
        }
    }

    func setCustomEndpoints(_ endpoints: [AppAgentEndpointSettings]) {
        guard !endpoints.isEmpty else {
            endpointsButton.menu = nil
            endpointsButton.isHidden = true
            return
        }
        var actions = endpoints.map { endpoint in
            let id = endpoint.endpointID
            let title = endpoint.enabledModels.first?.modelId ?? endpoint.baseURL
            return UIAction(title: title, subtitle: endpoint.baseURL) { [weak self] _ in
                self?.onSelectEndpoint?(id)
            }
        }
        actions.append(UIAction(title: "新增接口", image: UIImage(systemName: "plus")) { [weak self] _ in
            self?.onSelectEndpoint?("")
        })
        endpointsButton.menu = UIMenu(children: actions)
    }

    func render(_ selected: AppAgentModelService) {
        endpointsButton.isHidden = selected != .custom || endpointsButton.menu == nil
        for (service, view) in zip(AppAgentModelService.allCases, choices.arrangedSubviews) {
            guard let button = view as? UIButton, var config = button.configuration else {
                continue
            }
            let active = service == selected
            config.baseBackgroundColor = active ? Self.blue.withAlphaComponent(0.10) : AppAgentAppearance.inputBarBackground
            config.baseForegroundColor = active ? Self.blue : AppAgentAppearance.primaryText
            config.background.strokeColor = active ? Self.blue : AppAgentAppearance.inputBarBorder
            config.background.strokeWidth = active ? 1.5 : 1
            config.background.strokeOutset = -0.75
            button.configuration = config
            button.accessibilityTraits = active ? [.button, .selected] : .button
        }
    }

    override func layoutSubviews() {
        choices.axis = traitCollection.preferredContentSizeCategory.isAccessibilityCategory ? .vertical : .horizontal
        super.layoutSubviews()
    }
}
#endif
