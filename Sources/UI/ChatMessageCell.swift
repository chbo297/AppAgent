//
//  ChatMessageCell.swift
//  AppAgentUI
//
//  一条消息：assistant 消息在气泡上方多一块可折叠的「思考 / 执行过程」区，
//  气泡本身只放最终结果（对齐 Codex CLI / ChatGPT app 的呈现方式）。
//

#if canImport(UIKit)
import UIKit

public final class ChatMessageCell: UITableViewCell {
    public static let reuseIdentifier = "ChatMessageCell"

    /// 点击过程区折叠行时回调（由列表转发给 ViewController）。
    var onToggleActivity: (() -> Void)?

    /// 用户滚过过程明细后回调。阅读位置**存在列表侧**（按 `ChatRowIdentity`），
    /// cell 只做透传：cell 会被复用，存在这里等于存在「谁碰巧复用了这一格」上。
    var onActivityDetailPositionChanged: ((AppAgentActivityDetailPosition) -> Void)?

    private static let replySpacing: CGFloat = 8
    var onBrowseWorkspace: (() -> Void)?
    let browseButton = UIButton(type: .custom)
    private let browseRow = UIView()
    private let browseGlyph = AppAgentPageToggleGlyph(drawsOutline: false)
    private let rootStack = UIStackView()
    private let activityView = AppAgentActivityView()
    /// 用户随提问发出的图片 / 文件，排在用户气泡上方、右对齐。
    let attachmentRow = AppAgentAttachmentStripView()
    private let fileCards = UIStackView()
    var onOpenReminder: ((UUID) -> Void)?
    var onChatAction: (() -> Void)?
    var onFailureAction: (() -> Void)?
    private var failureRow: ChatFailureRow?
    private var shownAction: ChatAction?
    private(set) var actionButton: UIButton?
    private var shownReminders: [UUID] = []
    private var shownFiles: [ChatFile] = []
    private let bubbleRow = UIView()
    private let bubbleView = UIView()
    /// 正文用非滚动 UITextView 承载，换取系统原生的长按选择 / 拷贝 / 全选菜单。
    let messageTextView = UITextView()
    /// 流式输出中贴在正文末尾的闪烁竖杠：让用户看出「还在吐字，没结束」。
    let streamingCaretView = UIView()
    private var isStreamingCaretVisible = false
    private static let caretBlinkKey = "appagent.streamingCaret.blink"
    private static let caretWidth: CGFloat = 2

    private struct TextRenderInput: Equatable {
        let source: String
        let role: ChatMessage.Role
        let font: UIFont
        let color: UIColor
        let linkColor: UIColor
    }
    private var renderedTextInput: TextRenderInput?
    private var displayedMessageID: UUID?
    private var appliedRole: ChatMessage.Role?

    private var leadingConstraint: NSLayoutConstraint!
    private var trailingConstraint: NSLayoutConstraint!
    private var userWidthConstraint: NSLayoutConstraint!
    private var textLeadingConstraint: NSLayoutConstraint!
    private var textTrailingConstraint: NSLayoutConstraint!
    private var textBottom: NSLayoutConstraint!
    private var browseHeight: NSLayoutConstraint!
    private var glyphTop: NSLayoutConstraint!

    override public init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        setupCell()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func setupCell() {
        selectionStyle = .none
        backgroundColor = .clear
        contentView.backgroundColor = .clear
        // 行高缩小时子视图可能尚未完成本轮布局，按当前 cell 边界裁切，避免文字越到下一行。
        clipsToBounds = true
        contentView.clipsToBounds = true

        bubbleView.layer.cornerRadius = 12
        bubbleView.translatesAutoresizingMaskIntoConstraints = false
        bubbleRow.addSubview(bubbleView)

        messageTextView.isEditable = false
        messageTextView.isSelectable = true
        messageTextView.delegate = self
        // 关键：关掉滚动，UITextView 才能参与 self-sizing，也才不会被 BODragScroll
        // 当成内部可滚动 participant 抢走面板手势。
        messageTextView.isScrollEnabled = false
        messageTextView.backgroundColor = .clear
        messageTextView.textContainerInset = .zero
        messageTextView.textContainer.lineFragmentPadding = 0
        messageTextView.font = .systemFont(ofSize: 15)
        messageTextView.dataDetectorTypes = []
        messageTextView.translatesAutoresizingMaskIntoConstraints = false
        bubbleView.addSubview(messageTextView)

        // 光标挂在正文 textView 里，按文末插入点的 rect 手动定位（见 positionStreamingCaret）。
        // 不进正文字符串：那样每个 delta 都要重解析 markdown，还会让行高抖动。
        streamingCaretView.isUserInteractionEnabled = false
        streamingCaretView.layer.cornerRadius = Self.caretWidth / 2
        streamingCaretView.isHidden = true
        messageTextView.addSubview(streamingCaretView)

        activityView.onToggle = { [weak self] in self?.onToggleActivity?() }
        activityView.onDetailPositionChanged = { [weak self] position in
            self?.onActivityDetailPositionChanged?(position)
        }

        rootStack.axis = .vertical
        rootStack.spacing = 6
        rootStack.translatesAutoresizingMaskIntoConstraints = false
        attachmentRow.horizontalInset = 12
        attachmentRow.isHidden = true
        rootStack.addArrangedSubview(activityView)
        rootStack.addArrangedSubview(attachmentRow)
        rootStack.addArrangedSubview(bubbleRow)
        browseGlyph.translatesAutoresizingMaskIntoConstraints = false
        browseButton.addSubview(browseGlyph)
        browseButton.translatesAutoresizingMaskIntoConstraints = false
        browseButton.accessibilityLabel = "填充到工作区"
        browseButton.addAction(UIAction { [weak self] _ in
            self?.onBrowseWorkspace?()
        }, for: .touchUpInside)
        browseRow.addSubview(browseButton)
        browseRow.isHidden = true
        rootStack.addArrangedSubview(browseRow)
        browseHeight = browseButton.heightAnchor.constraint(equalToConstant: 44)
        browseHeight.priority = .defaultHigh

        // 单独展示时贴近正文。同排时以链接的实际文字为准，保留按钮下方的点击区域。
        glyphTop = browseGlyph.topAnchor.constraint(equalTo: browseButton.topAnchor)
        glyphTop.priority = .fittingSizeLevel
        NSLayoutConstraint.activate([
            browseButton.widthAnchor.constraint(equalToConstant: 44),
            browseHeight,
            browseButton.topAnchor.constraint(equalTo: browseRow.topAnchor),
            browseButton.bottomAnchor.constraint(equalTo: browseRow.bottomAnchor),
            browseButton.centerXAnchor.constraint(equalTo: browseGlyph.centerXAnchor),
            browseGlyph.leadingAnchor.constraint(equalTo: messageTextView.leadingAnchor),
            glyphTop
        ])
        fileCards.axis = .vertical
        fileCards.spacing = 6
        fileCards.isLayoutMarginsRelativeArrangement = true
        fileCards.directionalLayoutMargins = NSDirectionalEdgeInsets(top: 0, leading: 14, bottom: 0, trailing: 14)
        fileCards.isHidden = true
        rootStack.addArrangedSubview(fileCards)
        contentView.addSubview(rootStack)

        textBottom = messageTextView.bottomAnchor.constraint(equalTo: bubbleView.bottomAnchor)
        NSLayoutConstraint.activate([
            rootStack.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 4),
            // 最新回复按当前面板的初始留白基准只增不减，cell 可能比内容高一截。
            // 用 equal 的话多出来的空间会把气泡拉高；用 <= 则内容顶对齐、余量留在下方。
            rootStack.bottomAnchor.constraint(lessThanOrEqualTo: contentView.bottomAnchor, constant: -4),
            rootStack.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            rootStack.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),

            bubbleView.topAnchor.constraint(equalTo: bubbleRow.topAnchor),
            bubbleView.bottomAnchor.constraint(equalTo: bubbleRow.bottomAnchor),

            messageTextView.topAnchor.constraint(equalTo: bubbleView.topAnchor, constant: 8),
            textBottom
        ])

        // 低优先级的 equal：测量（`systemLayoutSizeFitting`）时它决定内容高度；
        // 实际布局里 cell 被给了更大的高度时它被打破，交给上面的 <= 约束。
        let stackBottomHug = rootStack.bottomAnchor.constraint(
            equalTo: contentView.bottomAnchor,
            constant: -4
        )
        stackBottomHug.priority = .fittingSizeLevel
        stackBottomHug.isActive = true

        leadingConstraint = bubbleView.leadingAnchor.constraint(equalTo: bubbleRow.leadingAnchor, constant: 12)
        trailingConstraint = bubbleView.trailingAnchor.constraint(equalTo: bubbleRow.trailingAnchor, constant: -12)
        userWidthConstraint = bubbleView.widthAnchor.constraint(
            lessThanOrEqualTo: contentView.widthAnchor, multiplier: 0.78
        )
        textLeadingConstraint = messageTextView.leadingAnchor.constraint(equalTo: bubbleView.leadingAnchor)
        textTrailingConstraint = messageTextView.trailingAnchor.constraint(equalTo: bubbleView.trailingAnchor)
        NSLayoutConstraint.activate([textLeadingConstraint, textTrailingConstraint])
    }

    func setWorkspaceButton(enabled: Bool, selected: Bool) {
        browseButton.isEnabled = enabled
        browseButton.isSelected = selected
        browseButton.accessibilityValue = selected ? "当前工作区内容" : "未选中"
        browseGlyph.setActive(selected)
        browseGlyph.alpha = enabled ? 1 : 0.45
    }

    override public func prepareForReuse() {
        super.prepareForReuse()
        activityView.clearRenderedDetails()
        // 复用前清掉上一条消息残留的选中态，避免选中高亮跟着 cell 漂移。
        messageTextView.selectedRange = NSRange(location: 0, length: 0)
        displayedMessageID = nil
        renderedTextInput = nil
        onBrowseWorkspace = nil
        onChatAction = nil
        onFailureAction = nil
        onOpenReminder = nil
        onToggleActivity = nil
        onActivityDetailPositionChanged = nil
        hideStreamingCaret()
    }

    /// - Parameter activityDetailPosition: 过程明细的阅读位置，由列表按行身份给出；
    ///   `nil` 表示没有记录（新行，或模板 cell 只是在测高度）。
    public func configure(
        with message: ChatMessage,
        activityDetailPosition: AppAgentActivityDetailPosition? = nil
    ) {
        configure(with: message, activityDetailPosition: activityDetailPosition, markdownCache: nil)
    }

    func configure(
        with message: ChatMessage,
        activityDetailPosition: AppAgentActivityDetailPosition? = nil,
        markdownCache: AppAgentMarkdown.Cache?
    ) {
        // 同行按钮已提供 44pt 的点击高度，不再额外垫高阶段栏与提示的距离。
        let compactFailure = message.failure?.action != nil && message.failure?.answer.isEmpty == true
        rootStack.setCustomSpacing(compactFailure ? 0 : UIStackView.spacingUseDefault, after: activityView)

        let baseFont = UIFont.systemFont(ofSize: 15)
        if displayedMessageID != message.id {
            messageTextView.selectedRange = NSRange(location: 0, length: 0)
            displayedMessageID = message.id
        }

        // 用户保留窄气泡；assistant 横向铺满，正文与过程区统一留 14pt 边距。
        // 同一条回复折叠/逐字更新时，不反复拆装完全相同的约束。
        let roleChanged = appliedRole != message.role
        if roleChanged {
            leadingConstraint.isActive = false
            trailingConstraint.isActive = false
            userWidthConstraint.isActive = false
        }

        var textColor = AppAgentAppearance.primaryText
        switch message.role {
        case .user:
            if roleChanged {
                trailingConstraint.constant = -12
                trailingConstraint.isActive = true
                userWidthConstraint.isActive = true
                textLeadingConstraint.constant = 12
                textTrailingConstraint.constant = -12
            }
            bubbleView.backgroundColor = AppAgentAppearance.userBubbleBackground
            textColor = .white
            // 深色气泡上用白色选择手柄/放大镜，否则几乎看不见。
            messageTextView.tintColor = .white
        case .assistant:
            if roleChanged {
                leadingConstraint.constant = 14
                trailingConstraint.constant = -14
                leadingConstraint.isActive = true
                trailingConstraint.isActive = true
                textLeadingConstraint.constant = 0
                textTrailingConstraint.constant = 0
            }
            bubbleView.backgroundColor = .clear
            messageTextView.tintColor = nil
        }
        appliedRole = message.role

        if message.status == .error && message.failure == nil {
            if message.role == .user {
                bubbleView.backgroundColor = AppAgentAppearance.errorBackground
            }
            textColor = AppAgentAppearance.errorText
            messageTextView.tintColor = nil
        }

        applyText(message, baseFont: baseFont, color: textColor, markdownCache: markdownCache)

        // 还在吐字的 agent 回复：正文末尾挂一个闪烁光标。没有正文时由过程区的
        // 「思考中…」表示进行中，这里不重复提示。
        if message.role == .assistant, message.status == .streaming, !message.text.isEmpty {
            showStreamingCaret(color: textColor)
        } else {
            hideStreamingCaret()
        }

        // 成功完成轮在「回答后保留处理过程」关闭时抑制过程入口；报错/异常回合不受影响。
        if message.role == .assistant,
           let activity = message.activity,
           activity.shouldDisplayActivity,
           !message.suppressResolvedActivity {
            activityView.isHidden = false
            activityView.configure(
                with: activity,
                expanded: message.isActivityExpanded,
                detailPosition: activityDetailPosition
            )
        } else {
            activityView.isHidden = true
        }

        // 主要结果的短链接和工作区共用一行。复用时即使操作相同，工作区入口也可能变化。
        let content = message.chatAction?.content
        let inline = message.offersWorkspace && content?.isPrimary == true
            && content?.subtitle == nil && content?.imageAsset == nil
        let hasReplyContent = message.offersWorkspace || content != nil
            || !message.reminderIDs.isEmpty || !message.files.isEmpty
        rootStack.setCustomSpacing(hasReplyContent ? 0 : UIStackView.spacingUseDefault, after: bubbleRow)

        // 文件紧跟工作区时，把正文下方的间距也留给按钮，避免按钮和文件的点击区域重叠。
        let fileFollowsWorkspace = message.offersWorkspace && !message.files.isEmpty && (content == nil || inline)
        textBottom.constant = fileFollowsWorkspace ? 0 : -Self.replySpacing
        glyphTop.constant = fileFollowsWorkspace ? Self.replySpacing : 0
        browseHeight.constant = fileFollowsWorkspace
            ? browseGlyph.intrinsicContentSize.height + 2 * Self.replySpacing : 44
        browseHeight.isActive = !(fileFollowsWorkspace && inline)
        rootStack.setCustomSpacing(fileFollowsWorkspace ? 0 : UIStackView.spacingUseDefault, after: browseRow)

        if shownAction != message.chatAction || shownFiles != message.files || shownReminders != message.reminderIDs
            || (actionButton?.superview === browseRow) != inline {
            shownAction = message.chatAction
            actionButton?.removeFromSuperview()
            actionButton = nil
            shownReminders = message.reminderIDs
            shownFiles = message.files
            for card in fileCards.arrangedSubviews {
                card.removeFromSuperview()
            }
            if let actionContent = shownAction?.content {
                let button = makeActionButton(actionContent, aboveFile: fileFollowsWorkspace)
                actionButton = button
                if inline {
                    button.translatesAutoresizingMaskIntoConstraints = false
                    button.configuration?.titleLineBreakMode = .byWordWrapping
                    browseRow.addSubview(button)
                    if let title = button.titleLabel {
                        browseGlyph.centerYAnchor.constraint(equalTo: title.centerYAnchor).isActive = true
                    }
                    NSLayoutConstraint.activate([
                        button.leadingAnchor.constraint(equalTo: browseButton.trailingAnchor),
                        button.trailingAnchor.constraint(lessThanOrEqualTo: browseRow.trailingAnchor, constant: -14),
                        button.topAnchor.constraint(equalTo: browseRow.topAnchor),
                        button.bottomAnchor.constraint(equalTo: browseRow.bottomAnchor)
                    ])
                } else {
                    fileCards.addArrangedSubview(button)
                }
            }
            for file in shownFiles {
                fileCards.addArrangedSubview(ChatFileCard(file: file))
            }
            for id in shownReminders {
                let button = ChatReminderButton(id: id)
                button.animatesAppearance = message.status == .streaming
                button.addAction(UIAction { [weak self] _ in
                    self?.onOpenReminder?(id)
                }, for: .touchUpInside)
                fileCards.addArrangedSubview(button)
            }
            fileCards.isHidden = fileCards.arrangedSubviews.isEmpty
        }
        browseRow.isHidden = !message.offersWorkspace
        browseButton.isHidden = browseRow.isHidden

        attachmentRow.alignsTrailing = message.role == .user
        attachmentRow.setAttachments(message.attachments)
        attachmentRow.isHidden = message.attachments.isEmpty

        // 流式且还没有正文时，气泡先不占位，避免出现空的 "..." 泡。
        let hideEmptyStreamingBubble = message.status == .streaming
            && message.text.isEmpty
            && !activityView.isHidden
        let hasMedia = shownAction != nil || !message.attachments.isEmpty || !shownFiles.isEmpty || !shownReminders.isEmpty
        if let failure = message.failure {
            if failureRow == nil {
                let row = ChatFailureRow()
                row.button.addAction(UIAction { [weak self] _ in
                    self?.onFailureAction?()
                }, for: .touchUpInside)
                let index = rootStack.arrangedSubviews.firstIndex(of: bubbleRow)!
                rootStack.insertArrangedSubview(row, at: index + 1)
                failureRow = row
            }
            failureRow?.configure(failure)
        }
        failureRow?.isHidden = message.failure == nil
        bubbleRow.isHidden = hideEmptyStreamingBubble || (hasMedia && message.text.isEmpty)
            || message.failure?.answer.isEmpty == true
    }

    private func makeActionButton(_ actionContent: ChatActionContent, aboveFile: Bool) -> UIButton {
        let button = UIButton(type: .system)
        let subtitle = actionContent.subtitle?.trimmingCharacters(in: .whitespacesAndNewlines)
        let thumbnail = actionContent.imageAsset.flatMap { asset in
            UIImage(named: asset)?.preparingThumbnail(of: CGSize(width: 44, height: 44))
        }
        let isLink = (subtitle ?? "").isEmpty && thumbnail == nil
        var style: UIButton.Configuration = isLink ? .plain() : .tinted()
        if isLink {
            // 标题紧贴点击区左上沿；系统按钮的默认圆角会裁掉首字笔画。
            style.cornerStyle = .fixed
            style.background.cornerRadius = 0
            style.baseForegroundColor = .systemBlue
            let inset = aboveFile ? Self.replySpacing : 0
            style.contentInsets = NSDirectionalEdgeInsets(top: inset, leading: 0, bottom: inset, trailing: 0)
            button.contentVerticalAlignment = .top
            style.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { attributes in
                var text = attributes
                text.font = .preferredFont(forTextStyle: .subheadline)
                return text
            }
            style.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(textStyle: .caption2)
        }
        style.title = actionContent.title
        style.subtitle = isLink ? nil : subtitle
        style.titleAlignment = .leading
        style.titlePadding = 3
        if let thumbnail {
            style.image = thumbnail
        } else {
            style.image = UIImage(systemName: "chevron.forward")
            style.imagePlacement = .trailing
        }
        style.imagePadding = isLink ? 4 : 8
        button.configuration = style
        button.contentHorizontalAlignment = .leading
        if !aboveFile {
            button.heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
        }
        button.addAction(UIAction { [weak self] _ in
            self?.onChatAction?()
        }, for: .touchUpInside)
        return button
    }

    func setChatActionAvailable(_ available: Bool) {
        guard let button = actionButton, let shownAction else {
            return
        }
        button.isEnabled = available
        button.configuration?.title = available ? shownAction.content.title : "此入口已不可用"
    }

    /// agent 的回复按 markdown 渲染；用户自己的话保持原样，不做任何解释。
    private func applyText(
        _ message: ChatMessage, baseFont: UIFont, color: UIColor, markdownCache: AppAgentMarkdown.Cache?
    ) {
        let source = message.failure?.answer ?? (message.text.isEmpty ? "..." : message.text)
        let input = TextRenderInput(
            source: source, role: message.role, font: baseFont, color: color,
            linkColor: messageTextView.tintColor ?? AppAgentAppearance.primaryText
        )
        // 只变过程区/展开态时，保留 textStorage 和选区，避免无效 Markdown 解析与文本重绘。
        guard renderedTextInput != input else { return }
        switch message.role {
        case .user:
            messageTextView.attributedText = NSAttributedString(string: source, attributes: [
                .font: baseFont,
                .foregroundColor: color
            ])
        case .assistant:
            messageTextView.attributedText = markdownCache?.attributed(source, baseFont: baseFont, color: color)
                ?? AppAgentMarkdown.attributed(source, baseFont: baseFont, color: color)
        }
        messageTextView.linkTextAttributes = [
            .foregroundColor: input.linkColor,
            .underlineStyle: NSUnderlineStyle.single.rawValue
        ]
        renderedTextInput = input
    }

    // MARK: - 流式光标

    override public func layoutSubviews() {
        super.layoutSubviews()
        guard isStreamingCaretVisible else { return }
        // 切后台 / 移出窗口会把动画从 layer 上摘掉，回来时补一次。
        startCaretBlinkIfNeeded()
        positionStreamingCaret()
    }

    private func showStreamingCaret(color: UIColor) {
        streamingCaretView.backgroundColor = color
        streamingCaretView.isHidden = false
        isStreamingCaretVisible = true
        startCaretBlinkIfNeeded()
        // 正文刚变过，位置要等这轮文本布局完成后再算。
        setNeedsLayout()
    }

    private func hideStreamingCaret() {
        isStreamingCaretVisible = false
        streamingCaretView.isHidden = true
        // 离屏 / 已结束的 cell 不留着动画空转。
        streamingCaretView.layer.removeAnimation(forKey: Self.caretBlinkKey)
    }

    private func startCaretBlinkIfNeeded() {
        guard streamingCaretView.layer.animation(forKey: Self.caretBlinkKey) == nil else { return }
        let blink = CABasicAnimation(keyPath: "opacity")
        blink.fromValue = 1
        blink.toValue = 0
        blink.duration = 0.55
        blink.autoreverses = true
        blink.repeatCount = .greatestFiniteMagnitude
        blink.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        streamingCaretView.layer.add(blink, forKey: Self.caretBlinkKey)
    }

    /// 位置直接问 UITextInput 要「文末插入点」的矩形：自己按行高算的话，
    /// 换行、markdown 派生字号、末尾空白都会让光标偏到别处。
    private func positionStreamingCaret() {
        let caret = messageTextView.caretRect(for: messageTextView.endOfDocument)
        guard caret.minX.isFinite, caret.minY.isFinite, caret.height.isFinite, caret.height > 0 else {
            // 文本还没排版好（宽度为 0 等）：这一轮先不画，下次布局再来。
            streamingCaretView.isHidden = true
            return
        }
        streamingCaretView.isHidden = false
        streamingCaretView.frame = CGRect(
            x: caret.minX + 1,
            y: caret.minY + 1,
            width: Self.caretWidth,
            height: max(caret.height - 2, 1)
        )
    }
}

extension ChatMessageCell: UITextViewDelegate {
    public func textView(_ textView: UITextView, shouldInteractWith url: URL, in characterRange: NSRange,
                         interaction: UITextItemInteraction) -> Bool {
        guard interaction == .invokeDefaultAction, AppAgentWebBrowser.accepts(url) else {
            return true
        }
        var owner = textView.window?.rootViewController
        while let presented = owner?.presentedViewController {
            owner = presented
        }
        guard let owner else {
            return true
        }
        return !AppAgentWebBrowser.open(url, from: owner)
    }
}

#endif
