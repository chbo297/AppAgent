#if canImport(UIKit)
import UIKit

/// 管理连接区的控件与遮罩。只读授权不向可编辑文本框填入密钥。
@MainActor
final class AppAgentModelConnectionForm: NSObject {
    let baseURLField = UITextField()
    let apiKeyField = UITextField()
    let probeButton = UIButton(type: .system)
    let refreshButton = UIButton(type: .system)
    private let apiKeyVisibilityButton = UIButton(type: .system)
    private weak var summaryButton: UIButton?
    private var readOnlyCredentials = false
    private let live: Bool
    var onToggle: (() -> Void)?

    init(live: Bool) {
        self.live = live
        super.init()
        baseURLField.keyboardType = .URL
        var probe = UIButton.Configuration.tinted()
        probe.title = "获取列表并测试已选模型"
        probe.image = UIImage(systemName: "waveform.path.ecg")
        probe.imagePadding = 8
        probe.baseForegroundColor = AppAgentAppearance.accent
        probe.cornerStyle = .medium
        if live {
            probe = .filled()
            probe.title = "加载"
            probe.baseBackgroundColor = AppAgentModelServicePicker.buttonBlue
            probe.baseForegroundColor = .white
            probe.cornerStyle = .fixed
            probe.background.cornerRadius = 14
            probe.imagePadding = 7
            probeButton.configurationUpdateHandler = { button in
                guard var config = button.configuration else {
                    return
                }
                let active = button.isEnabled || config.showsActivityIndicator
                config.background.backgroundColor = active ? AppAgentModelServicePicker.buttonBlue : AppAgentModelServicePicker.blue.withAlphaComponent(0.10)
                config.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { attributes in
                    var result = attributes
                    result.font = .preferredFont(forTextStyle: .headline)
                    result.foregroundColor = active ? .white : AppAgentModelServicePicker.blue
                    return result
                }
                button.configuration = config
            }
        }
        probeButton.configuration = probe
        probeButton.accessibilityIdentifier = "appagent_discover_models"
        apiKeyVisibilityButton.accessibilityIdentifier = "appagent_toggle_api_key_visibility"
        apiKeyVisibilityButton.addTarget(self, action: #selector(toggleAPIKeyVisibility), for: .touchUpInside)
        apiKeyField.rightView = apiKeyVisibilityButton
        updateAPIKeyVisibility()
        NotificationCenter.default.addObserver(self, selector: #selector(concealAPIKey),
                                               name: UIApplication.willResignActiveNotification, object: nil)
        if live {
            refreshButton.setContentHuggingPriority(.required, for: .horizontal)
            refreshButton.setContentCompressionResistancePriority(.required, for: .horizontal)
            refreshButton.setTitle(" 刷新模型列表", for: .normal)
            refreshButton.setImage(UIImage(systemName: "arrow.clockwise", withConfiguration: UIImage.SymbolConfiguration(pointSize: 14)), for: .normal)
            refreshButton.titleLabel?.font = .preferredFont(forTextStyle: .subheadline)
            refreshButton.tintColor = AppAgentModelServicePicker.blue
            refreshButton.accessibilityHint = "只更新列表，保留已选模型和顺序"
        }
    }

    func display(address: String, editableKey: String?) {
        readOnlyCredentials = editableKey == nil
        baseURLField.text = address
        baseURLField.isUserInteractionEnabled = !readOnlyCredentials
        apiKeyField.text = editableKey
        concealAPIKey()
    }

    func updateSummary(_ text: String) {
        summaryButton?.configuration?.subtitle = text
    }

    @objc private func toggleConnection() {
        onToggle?()
    }

    @objc private func toggleAPIKeyVisibility() {
        guard !readOnlyCredentials, apiKeyField.hasText else {
            return
        }
        let selection = apiKeyField.selectedTextRange
        apiKeyField.isSecureTextEntry.toggle()
        if let selection {
            apiKeyField.selectedTextRange = selection
        }
        updateAPIKeyVisibility()
    }

    @objc func concealAPIKey() {
        apiKeyField.isSecureTextEntry = true
        updateAPIKeyVisibility()
    }

    private func updateAPIKeyVisibility() {
        let hidden = apiKeyField.isSecureTextEntry
        apiKeyField.rightViewMode = apiKeyField.hasText && !readOnlyCredentials ? .always : .never
        // 图标表示当前状态，读屏提示点按动作。缩小图标时保留原有触控范围。
        var config = UIButton.Configuration.plain()
        config.image = UIImage(systemName: hidden ? "eye.slash" : "eye")
        config.preferredSymbolConfigurationForImage = .init(pointSize: 14, weight: .regular)
        config.baseForegroundColor = AppAgentAppearance.secondaryText.withAlphaComponent(0.8)
        // UITextField 按按钮的拟合尺寸布局，内边距同时为小图标提供触控空间。
        config.contentInsets = .init(top: 16, leading: 40, bottom: 16, trailing: 12)
        apiKeyVisibilityButton.configuration = config
        apiKeyVisibilityButton.accessibilityLabel = hidden ? "显示 API Key" : "隐藏 API Key"
        apiKeyVisibilityButton.accessibilityValue = hidden ? "已隐藏" : "已显示"
    }

    func header(expanded: Bool, loaded: Bool, name: String, authorization: String?,
                summary: String, endpoints: UIButton?) -> UIView {
        guard live else {
            return draftHeader(endpoints: endpoints)
        }
        let stack = UIStackView()
        stack.alignment = .center
        stack.isLayoutMarginsRelativeArrangement = true
        stack.directionalLayoutMargins = .init(top: 10, leading: 0, bottom: 10, trailing: 0)
        if expanded && !loaded {
            let title = UILabel()
            title.text = authorization ?? "接口设置"
            title.font = .preferredFont(forTextStyle: .headline)
            title.textColor = AppAgentAppearance.primaryText
            stack.addArrangedSubview(title)
        } else {
            let heading = UIButton(type: .system)
            var config = UIButton.Configuration.plain()
            config.title = authorization ?? name
            if !expanded {
                summaryButton = heading
                config.subtitle = summary
            }
            config.image = UIImage(systemName: expanded ? "chevron.down" : "chevron.right")
            config.preferredSymbolConfigurationForImage = .init(pointSize: 13, weight: .semibold)
            config.imagePadding = 8
            config.contentInsets = .init(top: 6, leading: 0, bottom: 6, trailing: 0)
            config.baseForegroundColor = AppAgentModelServicePicker.blue
            config.titleAlignment = .leading
            config.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { attributes in
                var result = attributes
                result.font = .preferredFont(forTextStyle: .headline)
                return result
            }
            config.subtitleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { attributes in
                var result = attributes
                result.font = .preferredFont(forTextStyle: .footnote)
                result.foregroundColor = AppAgentAppearance.secondaryText
                return result
            }
            heading.configuration = config
            heading.contentHorizontalAlignment = .leading
            heading.accessibilityIdentifier = "appagent_connection_settings"
            heading.accessibilityValue = expanded ? "已展开" : "已收起"
            heading.accessibilityHint = expanded ? "收起连接设置" : "展开连接设置"
            heading.addTarget(self, action: #selector(toggleConnection), for: .touchUpInside)
            stack.addArrangedSubview(heading)
        }
        if !expanded {
            stack.addArrangedSubview(refreshButton)
        } else if let endpoints {
            stack.addArrangedSubview(endpoints)
        }
        return stack
    }

    private func draftHeader(endpoints: UIButton?) -> UIView {
        let header = UIStackView()
        header.isLayoutMarginsRelativeArrangement = true
        header.directionalLayoutMargins = NSDirectionalEdgeInsets(top: 18, leading: 2, bottom: 8, trailing: 2)
        header.alignment = .center
        let label = UILabel()
        label.font = .preferredFont(forTextStyle: .headline)
        label.adjustsFontForContentSizeCategory = true
        label.textColor = AppAgentAppearance.primaryText
        label.accessibilityTraits = .header
        label.numberOfLines = 0
        label.text = "连接信息"
        header.addArrangedSubview(label)
        if let endpoints {
            header.addArrangedSubview(endpoints)
        }
        return header
    }

    func cell(row: Int, custom: Bool, hasKey: Bool, width: CGFloat) -> UITableViewCell {
        if custom && row == 0 {
            return fieldCell(baseURLField, width: width, title: "接口地址")
        }
        if row == (custom ? 1 : 0) {
            if readOnlyCredentials {
                if live {
                    let mask = UITextField()
                    mask.text = "••••••••    已授权"
                    mask.isUserInteractionEnabled = false
                    return fieldCell(mask, width: width, title: "API Key")
                }
                // 导入密钥只留在草稿里，固定遮罩既不泄露长度也不进入可复制的文本框。
                let cell = UITableViewCell(style: .value1, reuseIdentifier: nil)
                cell.backgroundColor = AppAgentAppearance.inputBarBackground
                cell.selectionStyle = .none
                cell.textLabel?.text = "API Key"
                cell.detailTextLabel?.text = hasKey ? "••••••••  已填入" : "未填入"
                cell.accessibilityLabel = hasKey ? "API Key 已填入" : "API Key 未填入"
                return cell
            }
            return fieldCell(apiKeyField, width: width, title: "API Key")
        }
        let cell = UITableViewCell()
        cell.selectionStyle = .none
        cell.backgroundColor = AppAgentAppearance.inputBarBackground
        cell.contentView.addSubview(probeButton)
        probeButton.translatesAutoresizingMaskIntoConstraints = false
        let margins = cell.contentView.layoutMarginsGuide
        NSLayoutConstraint.activate([
            probeButton.topAnchor.constraint(equalTo: margins.topAnchor),
            probeButton.bottomAnchor.constraint(equalTo: margins.bottomAnchor),
            probeButton.leadingAnchor.constraint(equalTo: margins.leadingAnchor),
            probeButton.trailingAnchor.constraint(equalTo: margins.trailingAnchor),
            probeButton.heightAnchor.constraint(greaterThanOrEqualToConstant: live ? 50 : 44)
        ])
        return cell
    }

    /// 接口地址和密钥共用上方标题、下方输入框。
    private func fieldCell(_ field: UITextField, width: CGFloat, title: String) -> UITableViewCell {
        let cell = UITableViewCell(style: .default, reuseIdentifier: nil)
        cell.backgroundColor = AppAgentAppearance.inputBarBackground
        cell.selectionStyle = .none

        let titleLabel = UILabel()
        titleLabel.text = title
        titleLabel.font = .preferredFont(forTextStyle: live ? .subheadline : .caption1)
        titleLabel.adjustsFontForContentSizeCategory = true
        titleLabel.textColor = live ? AppAgentAppearance.primaryText : AppAgentAppearance.secondaryText
        if live {
            if let placeholder = field.placeholder {
                field.attributedPlaceholder = NSAttributedString(string: placeholder, attributes: [.foregroundColor: AppAgentAppearance.placeholderText])
            }
            if field !== baseURLField {
                cell.separatorInset = UIEdgeInsets(top: 0, left: width * 2, bottom: 0, right: 0)
            }
        }
        field.accessibilityLabel = title
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        titleLabel.setContentHuggingPriority(.required, for: .horizontal)

        field.translatesAutoresizingMaskIntoConstraints = false
        cell.contentView.addSubview(titleLabel)
        cell.contentView.addSubview(field)
        NSLayoutConstraint.activate([
            titleLabel.leadingAnchor.constraint(equalTo: cell.contentView.leadingAnchor, constant: 16),
            titleLabel.topAnchor.constraint(equalTo: cell.contentView.topAnchor, constant: 12),
            field.leadingAnchor.constraint(equalTo: titleLabel.leadingAnchor),
            field.trailingAnchor.constraint(equalTo: cell.contentView.trailingAnchor, constant: -16),
            field.topAnchor.constraint(equalTo: titleLabel.bottomAnchor),
            field.heightAnchor.constraint(greaterThanOrEqualToConstant: 44),
            field.bottomAnchor.constraint(equalTo: cell.contentView.bottomAnchor, constant: -6)
        ])
        field.textAlignment = .natural
        return cell
    }
}
#endif
