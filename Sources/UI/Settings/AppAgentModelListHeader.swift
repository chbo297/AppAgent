#if canImport(UIKit)
import UIKit

/// 搜索与测速操作区。页面提供进度和列表状态，按钮只发出操作。
final class AppAgentModelListHeader: UIStackView {
    struct Progress {
        var total = 0
        var completed = 0
        var running = false
        var paused = false
    }

    let search = UISearchTextField()
    let imageFilter = UIButton(type: .system)
    private let searchBar = UIStackView()
    private let imageHint = UILabel()
    let testSelectedButton = UIButton(type: .system)
    let testListButton = UIButton(type: .system)
    private let status = UILabel()
    private let live: Bool

    init(live: Bool, importing: Bool, size: UIContentSizeCategory) {
        self.live = live
        super.init(frame: .zero)
        let title = UILabel()
        title.text = "模型优先级"
        title.font = .preferredFont(forTextStyle: .headline)
        title.adjustsFontForContentSizeCategory = true
        title.textColor = AppAgentAppearance.primaryText
        title.accessibilityTraits = .header
        title.numberOfLines = 0

        let actions = UIStackView(arrangedSubviews: [testSelectedButton, testListButton])
        actions.spacing = 16
        for button in [testSelectedButton, testListButton] {
            button.titleLabel?.font = .preferredFont(forTextStyle: .subheadline)
            button.titleLabel?.adjustsFontForContentSizeCategory = true
            button.tintColor = AppAgentAppearance.accent
            button.heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
            button.setContentHuggingPriority(.required, for: .horizontal)
            button.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
        }
        testListButton.accessibilityIdentifier = "appagent_test_list"
        testSelectedButton.accessibilityIdentifier = "appagent_test_selected"

        let heading = UIStackView(arrangedSubviews: [title, actions])
        let large = size >= .extraExtraLarge
        heading.axis = large ? .vertical : .horizontal
        heading.alignment = large ? .leading : .center
        if size.isAccessibilityCategory {
            actions.axis = .vertical
            actions.alignment = .leading
            actions.spacing = 0
        }
        heading.spacing = 8
        search.accessibilityIdentifier = "appagent_model_search"
        search.accessibilityLabel = "搜索模型名称或协议"
        search.accessibilityHint = "可连续勾选多个模型，清空搜索后按勾选顺序置顶"
        search.clearButtonMode = .always
        search.spellCheckingType = .no
        let searchHeight = search.heightAnchor.constraint(greaterThanOrEqualToConstant: 40)
        searchHeight.priority = .defaultHigh
        searchHeight.isActive = true

        axis = .vertical
        isLayoutMarginsRelativeArrangement = true
        directionalLayoutMargins = NSDirectionalEdgeInsets(top: 8, leading: 2, bottom: 8, trailing: 2)
        addArrangedSubview(heading)
        if importing || live {
            status.font = .preferredFont(forTextStyle: .subheadline)
            status.adjustsFontForContentSizeCategory = true
            status.textColor = AppAgentAppearance.secondaryText
            status.numberOfLines = 0
            status.accessibilityIdentifier = "appagent_import_status"
            addArrangedSubview(status)
            setCustomSpacing(8, after: status)
        }
        if live {
            setCustomSpacing(8, after: heading)
        }
        imageHint.font = .preferredFont(forTextStyle: .footnote)
        imageHint.adjustsFontForContentSizeCategory = true
        imageHint.textColor = AppAgentAppearance.secondaryText
        imageHint.numberOfLines = 0
        imageHint.accessibilityIdentifier = "appagent_image_hint"
        addArrangedSubview(imageHint)
        setCustomSpacing(8, after: imageHint)

        imageFilter.accessibilityIdentifier = "appagent_image_filter"
        imageFilter.accessibilityHint = "只显示支持图片的模型，保留已选和优先级"
        imageFilter.setContentCompressionResistancePriority(.required, for: .horizontal)
        imageFilter.heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
        imageFilter.configurationUpdateHandler = { button in
            var config = UIButton.Configuration.plain()
            config.title = "支持图片"
            config.image = button.isSelected ? UIImage(systemName: "checkmark") : nil
            config.preferredSymbolConfigurationForImage = .init(pointSize: 12, weight: .medium)
            config.imagePadding = 4
            config.baseForegroundColor = button.isSelected ? AppAgentModelServicePicker.blue : AppAgentAppearance.secondaryText
            config.background.backgroundColor = button.isSelected ? AppAgentModelServicePicker.blue.withAlphaComponent(0.12) : .clear
            config.background.strokeColor = button.isSelected ? .clear : .separator
            config.background.strokeWidth = 1
            config.background.cornerRadius = 9
            config.background.backgroundInsets = .init(top: 5, leading: 0, bottom: 5, trailing: 0)
            config.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { attrs in
                var updated = attrs
                updated.font = .preferredFont(forTextStyle: .footnote)
                return updated
            }
            button.configuration = config
        }
        imageFilter.configuration = .plain()
        searchBar.axis = large ? .vertical : .horizontal
        searchBar.spacing = 8
        searchBar.addArrangedSubview(search)
        searchBar.addArrangedSubview(imageFilter)
        addArrangedSubview(searchBar)
    }

    @available(*, unavailable)
    required init(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    func render(_ models: AppAgentModelList, message: String?, loaded: Bool, progress: Progress) {
        status.text = message
        status.isHidden = live && message?.isEmpty != false
        searchBar.isHidden = models.rows.isEmpty
        imageHint.isHidden = models.rows.isEmpty
        let chosen = models.selectedRows
        let supported = chosen.filter(\.supportsImages)
        let checks = chosen.map(\.imageCheck)
        if !supported.isEmpty && supported.allSatisfy(\.imageOnly) {
            imageHint.text = "已选模型可识别图片，尚未确认能同时调用工具。"
        } else if !supported.isEmpty {
            imageHint.text = (live ? "已启用 " : "已选 ") + "\(supported.count) 个支持图片的模型。"
        } else if progress.running && checks.contains(.untested) {
            imageHint.text = "正在检测已选模型的图片能力…"
        } else if imageFilter.isSelected && !models.rows.contains(where: \.supportsImages) {
            imageHint.text = "暂未找到支持图片的模型，可取消筛选或重新测速。"
        } else if !models.rows.isEmpty && models.rows.lazy.map(\.imageCheck).allSatisfy({
            $0 == .unsupported
        }) {
            imageHint.text = "当前列表没有支持图片的模型，可切换接口。"
        } else if checks.contains(.unconfirmed) || checks.contains(.untested) {
            imageHint.text = "识别截图需启用至少一个支持图片的模型，可测速确认。"
        } else {
            imageHint.text = "识别图片和截图需至少启用一个支持图片的模型。"
        }
        testListButton.isHidden = !progress.running && models.rows.isEmpty
        testListButton.isEnabled = progress.running || (live ? loaded : models.visibleModelCount > 0)
        let count = models.rows.lazy.filter(\.enabled).count
        testSelectedButton.isHidden = live || progress.running || count == 0 ||
            (models.matches == nil && count == models.rows.count)
        testSelectedButton.setTitle("测试已选 (\(count))", for: .normal)
        updateProgress(progress, matches: models.matches)
    }

    func updateProgress(_ progress: Progress, matches: [Int]?) {
        let action: String
        if progress.running {
            action = progress.total > 0 ? "停止 \(progress.completed)/\(progress.total)" : "停止"
        } else if live {
            action = progress.paused ? "继续测速" : "测速"
        } else if let matches {
            action = matches.isEmpty ? "无匹配项" : "测试这 \(matches.count) 项"
        } else {
            action = "测试全部"
        }
        if live {
            var config = UIButton.Configuration.plain()
            config.title = action
            config.baseForegroundColor = AppAgentAppearance.secondaryText
            config.image = UIImage(systemName: progress.running ? "stop.fill" : "speedometer")
            config.preferredSymbolConfigurationForImage = .init(pointSize: 13, weight: .regular)
            config.imagePadding = 4
            config.contentInsets = .init(top: 0, leading: 10, bottom: 0, trailing: 2)
            config.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { attributes in
                var result = attributes
                result.font = .preferredFont(forTextStyle: .subheadline)
                return result
            }
            testListButton.configuration = config
        } else {
            testListButton.setTitle(action, for: .normal)
        }
        if progress.running {
            testListButton.accessibilityHint = "保留已经完成的测试结果"
        } else if progress.paused {
            testListButton.accessibilityHint = "只测速未完成的模型"
        } else {
            testListButton.accessibilityHint = live ? "检测文字响应速度、工具和图片能力，保留已选和顺序" : nil
        }
    }
}
#endif
