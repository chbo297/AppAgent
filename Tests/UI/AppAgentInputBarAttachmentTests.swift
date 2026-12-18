#if canImport(UIKit)
import BODragScroll
import UIKit
import XCTest
@testable import AppAgent

/// 输入栏「+」：附件条把 bar 撑高并排在最上面一行、附件也算可发送内容、面板方格按列排开。
@MainActor
final class AppAgentInputBarAttachmentTests: XCTestCase {

    private func image(_ id: String) -> AIAgentMessage.Attachment {
        .image(jpegData: Data([0xFF, 0xD8]), id: id)
    }

    private func file(_ id: String) -> AIAgentMessage.Attachment {
        AIAgentMessage.Attachment(id: id, kind: .file, name: "\(id).pdf", mediaType: "application/pdf", byteCount: 10)
    }

    func testAttachmentsGrowBarAboveInputAreaAndEnableSend() throws {
        let width: CGFloat = 360
        let inputBar = AppAgentInputBar(frame: CGRect(
            x: 0,
            y: 0,
            width: width,
            height: AppAgentInputBarMetrics.barHeight
        ))
        inputBar.layoutIfNeeded()
        let singleLineHeight = inputBar.expandedHeight(forWidth: width)
        XCTAssertEqual(inputBar.trailingAction, .plus)

        inputBar.addAttachments([image("a"), image("b"), image("c"), image("d"), image("e"), file("f1")])
        XCTAssertEqual(inputBar.attachments.map(\.id), ["a", "b", "c", "d", "f1"], "最多 4 张图")
        XCTAssertEqual(inputBar.remainingImageAttachmentSlots, 0)
        inputBar.addAttachments([file("f2")])
        XCTAssertEqual(inputBar.attachments.map(\.id), ["a", "b", "c", "d", "f2"], "文件只留一个，后选的替换前一个")

        // 只有附件、没写字也能发送。
        XCTAssertEqual(inputBar.trailingAction, .send)

        // 单行草稿也长高：多出来的一行在最上面放缩略图，输入区排在它下面。
        let grownHeight = inputBar.expandedHeight(forWidth: width)
        XCTAssertGreaterThan(grownHeight, singleLineHeight + AppAgentAttachmentThumbnailView.side)
        inputBar.frame.size.height = grownHeight
        inputBar.layoutIfNeeded()
        XCTAssertFalse(inputBar.attachmentStrip.isHidden)
        XCTAssertEqual(inputBar.attachmentStrip.thumbnails.count, 5)
        XCTAssertTrue(inputBar.attachmentStrip.addButton.isHidden, "图片选满 4 张后不再显示加号格")
        XCTAssertLessThanOrEqual(inputBar.attachmentStrip.frame.maxY, inputBar.inputAreaContainer.frame.minY)
        XCTAssertEqual(inputBar.attachmentStrip.frame.minX, AppAgentInputBarMetrics.innerPadding, accuracy: 0.001, "缩略图仍沿用原有的8pt内容边距，不跟按钮扩大后的命中边界移动")
        XCTAssertEqual(inputBar.attachmentStrip.frame.maxX, width - AppAgentInputBarMetrics.innerPadding, accuracy: 0.001)
        XCTAssertEqual(inputBar.plusButton.frame.maxY, grownHeight - 8, accuracy: 0.001, "按钮仍贴底")

        // 右上角的叉移除单个附件；全部移除后回到单行高度和加号。
        let first = inputBar.attachmentStrip.thumbnails[0]
        XCTAssertFalse(first.removeButton.isHidden)
        try invokeRegisteredAction(first.removeButton)
        XCTAssertEqual(inputBar.attachments.map(\.id), ["b", "c", "d", "f2"])
        inputBar.attachmentStrip.layoutIfNeeded()
        let addButton = inputBar.attachmentStrip.addButton
        XCTAssertFalse(addButton.isHidden, "删掉一张后加号格回来")
        let lastThumbnail = inputBar.attachmentStrip.thumbnails[3]
        XCTAssertGreaterThan(addButton.frame.minX, lastThumbnail.frame.maxX, "加号格排在最后一张右边")
        XCTAssertEqual(addButton.frame.maxY, lastThumbnail.frame.maxY, accuracy: 0.001)
        inputBar.removeAllAttachments()
        XCTAssertEqual(inputBar.expandedHeight(forWidth: width), singleLineHeight, accuracy: 0.001)
        XCTAssertEqual(inputBar.trailingAction, .plus)
    }

#if !targetEnvironment(macCatalyst)
    func testEmptyInputOffersVoiceUntilKeyboardTakesFocus() throws {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 640))
        let host = UIViewController()
        window.rootViewController = host
        window.isHidden = false
        defer {
            window.isHidden = true
        }
        let bar = AppAgentInputBar(frame: CGRect(x: 0, y: 0, width: 360, height: AppAgentInputBarMetrics.barHeight))
        host.view.addSubview(bar)
        bar.layoutIfNeeded()
        let voicePress = try XCTUnwrap(bar.gestureRecognizers?.first { gesture in
            type(of: gesture) == UILongPressGestureRecognizer.self
        })
        XCTAssertTrue(bar.gestureRecognizerShouldBegin(voicePress))
        XCTAssertEqual(bar.textView.placeholder?.string, "发消息或按住说话...")
        XCTAssertTrue(bar.textView.becomeFirstResponder())
        XCTAssertFalse(bar.gestureRecognizerShouldBegin(voicePress))
        XCTAssertEqual(bar.trailingAction, .plus)
        XCTAssertEqual(bar.textView.placeholder?.string, "发消息...")
        bar.setRunActive(true)
        XCTAssertEqual(bar.textView.placeholder?.string, "发消息...")
        XCTAssertTrue(bar.textView.resignFirstResponder())
        XCTAssertTrue(bar.gestureRecognizerShouldBegin(voicePress))
        XCTAssertEqual(bar.textView.placeholder?.string, "发消息或按住说话...")
    }
#endif

    /// 面板展开时加号变成叉，再点一次收起、变回加号。
    func testPlusButtonTurnsIntoCloseWhilePanelIsShown() {
        let inputBar = AppAgentInputBar(frame: CGRect(x: 0, y: 0, width: 360, height: AppAgentInputBarMetrics.barHeight))
        XCTAssertEqual(inputBar.plusButton.accessibilityLabel, "更多")
        inputBar.showAttachmentPanel()
        XCTAssertTrue(inputBar.isShowingAttachmentPanel)
        XCTAssertEqual(inputBar.plusButton.accessibilityLabel, "收起")
        inputBar.toggleAttachmentPanel()
        XCTAssertFalse(inputBar.isShowingAttachmentPanel)
        XCTAssertEqual(inputBar.plusButton.accessibilityLabel, "更多")
    }

    /// 面板 = 固定行（拍照 / 图片 / 文件，第四格空）+ 照片列表，默认高度 = 三行格子 + 底部安全区。三档 = 收起（0）/ 默认 / 全屏。
    func testFixedRowAndPhotoListLayout() throws {
        let bounds = CGRect(x: 0, y: 0, width: 390, height: 844)
        let safeArea = UIEdgeInsets(top: 47, left: 0, bottom: 34, right: 0)
        let geometry = try XCTUnwrap(AppAgentAttachmentPanelGeometry(
            bounds: bounds,
            safeAreaInsets: safeArea,
            scale: 3,
            showsRecentPhotos: true
        ))
        let side = geometry.tileSide
        let spacing = AppAgentAttachmentPanelGeometry.tileSpacing
        XCTAssertLessThanOrEqual(side * 4 + spacing * 3 + 24, bounds.width, "一行放得下 4 格、3 个间距和左右留白")
        XCTAssertEqual(geometry.sourceRowHeight, 12 + side, accuracy: 0.001)
        XCTAssertEqual(geometry.defaultHeight, 12 + side * 3 + spacing * 2 + 34 - 8, accuracy: 0.001, "三行格子 + 底部安全区 - 与输入栏的空隙")
        XCTAssertEqual(geometry.collapsedHeight, 0, "收起档 = 0：完全收起，不露出底部安全区那一截")
        XCTAssertEqual(geometry.fullHeight, bounds.height - 47, accuracy: 0.001)
        XCTAssertEqual(geometry.panelSize, CGSize(width: bounds.width, height: geometry.fullHeight), "实际尺寸固定为全屏")
        XCTAssertEqual(geometry.detentHeights, [geometry.collapsedHeight, geometry.defaultHeight, geometry.fullHeight])

        let panel = AppAgentAttachmentPanelView(sources: AppAgentInputBarAttachmentSource.allCases)
        panel.frame = CGRect(origin: .zero, size: geometry.panelSize)
        panel.apply(geometry)
        panel.layoutIfNeeded()
        let row = panel.sourceRowView
        row.layoutIfNeeded()
        XCTAssertEqual(row.tiles.map(\.titleLabel.text), ["拍照", "图片", "文件"], "第四格空着")
        let first = row.tiles[0].frame
        XCTAssertEqual(first.width, first.height, accuracy: 0.001, "正方形")
        XCTAssertEqual(first.width, side, accuracy: 0.001)
        XCTAssertEqual(row.tiles[1].frame.minX - first.maxX, spacing, accuracy: 0.5, "格子之间有间距")
        XCTAssertEqual(first.minX, geometry.sectionInset.left, accuracy: 0.5, "和照片列表左边对齐")
        XCTAssertEqual(row.frame.minY, 0, "固定行在面板顶部")
        XCTAssertEqual(panel.collectionView.frame.minY, geometry.sourceRowHeight, accuracy: 0.5, "照片列表紧接在固定行下面")
        XCTAssertEqual(panel.collectionView(panel.collectionView, numberOfItemsInSection: 0), 0, "列表里只有照片，没有功能格")
    }

    func testPanelWithoutPhotoAccessOpensOneRowAndCannotExpandFurther() throws {
        let coordinator = AppAgentAttachmentPanelCoordinator()
        let panel = coordinator.panelView
        let bounds = CGRect(x: 0, y: 0, width: 390, height: 844)
        let safeArea = UIEdgeInsets(top: 47, left: 0, bottom: 34, right: 0)
        panel.canBrowseAlbums = {
            false
        }
        coordinator.updateLayout(frame: bounds, safeAreaInsets: safeArea, scale: 3)
        coordinator.showPanel(animated: false, startHeight: 0)

        let compact = try XCTUnwrap(coordinator.geometry)
        let compactHeight = compact.sourceRowHeight + safeArea.bottom
        XCTAssertEqual(coordinator.displayHeight, compactHeight, accuracy: 0.5)
        XCTAssertEqual(coordinator.dragScrollView.detentHeights.count, 2)
        XCTAssertTrue(panel.collectionView.isHidden)
        XCTAssertTrue(panel.headerView.isHidden)
        XCTAssertTrue(panel.sourceRowView.isUserInteractionEnabled)
        coordinator.dragScrollView.scroll(toDisplayHeight: bounds.height - safeArea.top, animated: false)
        XCTAssertEqual(coordinator.displayHeight, compactHeight, accuracy: 0.5)

        let widerBounds = CGRect(x: 0, y: 0, width: 430, height: 844)
        coordinator.updateLayout(frame: widerBounds, safeAreaInsets: safeArea, scale: 3)
        let resized = try XCTUnwrap(coordinator.geometry)
        XCTAssertGreaterThan(resized.defaultHeight, compactHeight)
        XCTAssertEqual(coordinator.displayHeight, resized.sourceRowHeight + safeArea.bottom, accuracy: 0.5)

        coordinator.collapse(animated: false)
        XCTAssertFalse(coordinator.isPresented)
        panel.canBrowseAlbums = {
            true
        }
        coordinator.updateLayout(frame: bounds, safeAreaInsets: safeArea, scale: 3)
        coordinator.showPanel(animated: false, startHeight: 0)
        let expanded = try XCTUnwrap(coordinator.geometry)
        XCTAssertTrue(coordinator.dragScrollView.panelView === panel)
        XCTAssertEqual(coordinator.displayHeight, expanded.defaultHeight, accuracy: 0.5)
        XCTAssertEqual(coordinator.dragScrollView.detentHeights.count, 3)
        XCTAssertFalse(panel.collectionView.isHidden)
        XCTAssertFalse(panel.headerView.isHidden)
        coordinator.dragScrollView.scroll(toDisplayHeight: expanded.fullHeight, animated: false)
        XCTAssertEqual(coordinator.displayHeight, bounds.height - safeArea.top, accuracy: 0.5)
        XCTAssertTrue(panel.headerView.isUserInteractionEnabled)
    }

    /// 输入栏只避让到默认高度（再加 8pt 空隙）：拉到全屏不再往上，往下拉时跟着往下，退到原位（底部安全区）就停，
    /// 面板继续往下收到 0；内容透明度只在收起档上方 60pt 内渐变。
    func testInputBarAvoidanceAndAlphaFollowDisplayHeight() throws {
        let geometry = try XCTUnwrap(AppAgentAttachmentPanelGeometry(
            bounds: CGRect(x: 0, y: 0, width: 390, height: 844),
            safeAreaInsets: UIEdgeInsets(top: 47, left: 0, bottom: 34, right: 0),
            scale: 3,
            showsRecentPhotos: true
        ))
        let gap = AppAgentAttachmentPanelGeometry.inputBarGap
        XCTAssertEqual(gap, 8)
        XCTAssertEqual(geometry.inputBarAvoidanceHeight(forDisplayHeight: geometry.defaultHeight), geometry.defaultHeight + gap)
        XCTAssertEqual(geometry.inputBarAvoidanceHeight(forDisplayHeight: geometry.fullHeight), geometry.defaultHeight + gap)
        XCTAssertEqual(
            geometry.inputBarAvoidanceHeight(forDisplayHeight: geometry.defaultHeight - 40),
            geometry.defaultHeight - 40 + gap
        )
        XCTAssertEqual(
            geometry.inputBarAvoidanceHeight(forDisplayHeight: 20),
            34,
            "面板低于底部安全区时输入栏停在原位，不跟着掉进安全区"
        )
        XCTAssertEqual(
            geometry.inputBarAvoidanceHeight(forDisplayHeight: geometry.collapsedHeight),
            34,
            "面板收到 0 时输入栏在原位，移除面板时不跳"
        )

        let collapsed = geometry.collapsedHeight
        XCTAssertEqual(geometry.contentAlpha(forDisplayHeight: geometry.defaultHeight), 1)
        XCTAssertEqual(geometry.contentAlpha(forDisplayHeight: collapsed + 60), 1)
        XCTAssertEqual(geometry.contentAlpha(forDisplayHeight: collapsed + 30), 0.5, accuracy: 0.001)
        XCTAssertEqual(geometry.contentAlpha(forDisplayHeight: collapsed), 0)
    }

    func testOpeningInLandscapeLeavesRoomForSourceRowToFadeOnExpansion() throws {
        let coordinator = AppAgentAttachmentPanelCoordinator()
        coordinator.panelView.canBrowseAlbums = {
            true
        }
        coordinator.updateLayout(
            frame: CGRect(x: 110, y: 0, width: 624, height: 390),
            safeAreaInsets: UIEdgeInsets(top: 0, left: 47, bottom: 21, right: 47),
            scale: 3
        )
        let geometry = try XCTUnwrap(coordinator.geometry)
        coordinator.showPanel(animated: false, startHeight: 0)
        XCTAssertEqual(coordinator.displayHeight, geometry.defaultHeight, accuracy: 0.5)
        XCTAssertLessThanOrEqual(geometry.defaultHeight, geometry.fullHeight / 2)
        let panel = coordinator.panelView
        XCTAssertEqual(panel.sourceRowView.alpha, 1)
        let travel = geometry.fullHeight - geometry.defaultHeight
        coordinator.dragScrollView.scroll(toDisplayHeight: geometry.defaultHeight + travel / 4, animated: false)
        XCTAssertEqual(panel.sourceRowView.alpha, 0.5, accuracy: 0.01)
        coordinator.dragScrollView.scroll(toDisplayHeight: geometry.fullHeight, animated: false)
        XCTAssertEqual(panel.sourceRowView.alpha, 0)
        XCTAssertTrue(panel.headerView.isUserInteractionEnabled)
        coordinator.returnToDefaultHeight()
        XCTAssertEqual(panel.sourceRowView.alpha, 1)

        // 只压低窗口，保留原展示高度。新的默认档更低，固定行现在应部分淡出。
        coordinator.updateLayout(
            frame: CGRect(x: 110, y: 0, width: 624, height: 350),
            safeAreaInsets: .zero,
            scale: 3
        )
        let resized = try XCTUnwrap(coordinator.geometry)
        let progress = resized.headerRevealProgress(forDisplayHeight: coordinator.displayHeight)
        XCTAssertGreaterThan(progress, 0)
        XCTAssertEqual(panel.sourceRowView.alpha, 1 - progress, accuracy: 0.01)
    }

    func testAttachmentPanelMatchesChatWidthAfterWindowResize() throws {
        let controller = AppAgentViewController()
        controller.loadViewIfNeeded()
        controller.storedExpandedInputBarWidth = nil
        let coordinator = controller.attachmentPanelCoordinator
        for size in [CGSize(width: 390, height: 844), CGSize(width: 844, height: 390)] {
            controller.view.frame = CGRect(origin: .zero, size: size)
            controller.view.setNeedsLayout()
            controller.view.layoutIfNeeded()
            if !controller.inputBar.isShowingAttachmentPanel {
                controller.inputBar.showAttachmentPanel()
            }
            let geometry = try XCTUnwrap(coordinator.geometry)
            let chatWidth = controller.chatPanelView.bounds.width
            XCTAssertEqual(geometry.panelSize.width, chatWidth)
            XCTAssertEqual(coordinator.containerView.frame.minX, controller.chatPanelContainer.frame.minX, accuracy: 0.5)
            XCTAssertEqual(coordinator.visibleFrame?.width, chatWidth)
            let gridWidth = geometry.tileSide * 4 + AppAgentAttachmentPanelGeometry.tileSpacing * 3
                + geometry.sectionInset.left + geometry.sectionInset.right
            XCTAssertEqual(gridWidth, chatWidth, accuracy: 4)
            if size.width > size.height {
                XCTAssertLessThan(chatWidth, size.width)
            }
        }
    }

    /// 视图层级：面板外层和输入栏同在控制器 view 下、排在输入栏之上；展开后输入栏底边停在面板顶边上方 8pt。
    /// 点叉和下拉到收起档走同一条路：面板移除、输入栏回原位、加号状态复原。
    func testPanelSitsAboveInputBarAndCollapsesBackToRest() throws {
        let viewController = AppAgentViewController()
        viewController.view.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        viewController.loadViewIfNeeded()
        viewController.view.layoutIfNeeded()
        let coordinator = viewController.attachmentPanelCoordinator
        let container = coordinator.containerView
        let subviews = viewController.view.subviews
        let containerIndex = try XCTUnwrap(subviews.firstIndex(of: container))
        let inputBarIndex = try XCTUnwrap(subviews.firstIndex(of: viewController.inputBar))
        XCTAssertGreaterThan(containerIndex, inputBarIndex, "面板盖在输入栏之上")
        XCTAssertTrue(container.isHidden)
        let restingMaxY = viewController.inputBar.frame.maxY

        viewController.inputBar.showAttachmentPanel()
        let geometry = try XCTUnwrap(coordinator.geometry)
        XCTAssertFalse(container.isHidden)
        XCTAssertTrue(coordinator.dragScrollView.panelView === coordinator.panelView)
        // 固定行和照片列表在同一个面板里，随面板整体移动。
        XCTAssertTrue(coordinator.panelView.sourceRowView.isDescendant(of: coordinator.dragScrollView))
        XCTAssertEqual(
            viewController.inputBar.frame.maxY,
            viewController.view.bounds.height - geometry.defaultHeight - AppAgentAttachmentPanelGeometry.inputBarGap,
            accuracy: 0.5,
            "输入栏底边离面板顶边 8pt"
        )
        XCTAssertNotNil(viewController.uiState.frame(of: .attachmentPanel))

        viewController.inputBar.toggleAttachmentPanel()
        XCTAssertTrue(container.isHidden)
        XCTAssertFalse(viewController.inputBar.isShowingAttachmentPanel)
        XCTAssertEqual(viewController.inputBar.frame.maxY, restingMaxY, accuracy: 0.5, "点叉后输入栏回到原位")
        XCTAssertNil(viewController.uiState.frame(of: .attachmentPanel))

        // 下拉到收起档：面板自己停到最低档，附件输入态随之退出，加号复原。
        viewController.inputBar.showAttachmentPanel()
        coordinator.dragScrollView.scroll(toDisplayHeight: geometry.collapsedHeight, animated: false)
        XCTAssertEqual(coordinator.panelView.alpha, 1, "面板底色不跟着淡，收起途中不露出后面的内容")
        XCTAssertEqual(coordinator.panelView.contentView.alpha, 0, accuracy: 0.001, "淡出的是面板里的内容")
        // 停稳回调是异步发布的，这里直接模拟。
        coordinator.dragScrollView(coordinator.dragScrollView, didBecomeIdleAtDisplayHeight: geometry.collapsedHeight)
        XCTAssertTrue(container.isHidden)
        XCTAssertFalse(viewController.inputBar.isShowingAttachmentPanel)
        XCTAssertEqual(viewController.inputBar.plusButton.accessibilityLabel, "更多")
        XCTAssertEqual(viewController.inputBar.frame.maxY, restingMaxY, accuracy: 0.5, "下拉收起后输入栏回到原位")
    }

    func testAttachmentsStayOpaqueUntilKeyboardDidShow() async throws {
        let controller = AppAgentViewController()
        controller.view.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        controller.view.layoutIfNeeded()
        let bar = controller.inputBar
        let coordinator = controller.attachmentPanelCoordinator
        bar.showAttachmentPanel()
        let height = coordinator.displayHeight
        bar.textViewDidBeginEditing(bar.textView)
        NotificationCenter.default.post(name: UIResponder.keyboardWillShowNotification, object: nil)
        controller.handleKeyboardHeightChange(height: 300, animation: .init(duration: 1, options: []))
        try await Task.sleep(nanoseconds: 700_000_000)
        XCTAssertNotNil(controller.attachmentPanelKeyboardHandoff)
        XCTAssertEqual(coordinator.containerView.alpha, 1)
        XCTAssertFalse(coordinator.containerView.isHidden)
        XCTAssertEqual(coordinator.displayHeight, height)
        NotificationCenter.default.post(name: UIResponder.keyboardDidShowNotification, object: nil)
        XCTAssertNil(controller.attachmentPanelKeyboardHandoff)
        XCTAssertEqual(coordinator.containerView.alpha, 0)
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertTrue(coordinator.containerView.isHidden)
        XCTAssertEqual(coordinator.displayHeight, 0, accuracy: 0.5)
    }

    func testKeyboardDidShowBeforeFocusStartsFadeOnEditing() {
        let controller = AppAgentViewController()
        controller.view.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        controller.view.layoutIfNeeded()
        controller.inputBar.showAttachmentPanel()
        NotificationCenter.default.post(name: UIResponder.keyboardDidShowNotification, object: nil)
        XCTAssertEqual(controller.attachmentPanelCoordinator.containerView.alpha, 1)
        controller.inputBar.textViewDidBeginEditing(controller.inputBar.textView)
        XCTAssertNil(controller.attachmentPanelKeyboardHandoff)
        XCTAssertEqual(controller.attachmentPanelCoordinator.containerView.alpha, 0)
    }

    func testReopeningAttachmentsDuringKeyboardFadeKeepsNewPanelVisible() async throws {
        let coordinator = AppAgentAttachmentPanelCoordinator()
        let bounds = CGRect(x: 0, y: 0, width: 390, height: 844)
        coordinator.updateLayout(frame: bounds, safeAreaInsets: .zero, scale: 3)
        coordinator.showPanel(animated: false, startHeight: 0)
        coordinator.dismissAfterKeyboardShown()
        coordinator.showPanel(animated: false, startHeight: 0)
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertTrue(coordinator.avoidsInputBar)
        XCTAssertFalse(coordinator.containerView.isHidden)
        XCTAssertEqual(coordinator.containerView.alpha, 1)
        XCTAssertGreaterThan(coordinator.displayHeight, 0)
    }

    /// 高于默认高度时面板内部换布局：默认时标题栏顶边与列表顶边对齐、藏在列表下面；
    /// 到默认与全屏正中间时标题栏在面板顶部、列表在它下面，固定行透明且不接收点击。层级从下到上：固定行、标题栏、列表。
    func testHeaderRevealsByHalfwayToFullHeight() throws {
        let bounds = CGRect(x: 0, y: 0, width: 390, height: 844)
        let geometry = try XCTUnwrap(AppAgentAttachmentPanelGeometry(
            bounds: bounds,
            safeAreaInsets: UIEdgeInsets(top: 47, left: 0, bottom: 34, right: 0),
            scale: 3,
            showsRecentPhotos: true
        ))
        let halfway = (geometry.defaultHeight + geometry.fullHeight) / 2
        XCTAssertEqual(geometry.headerRevealProgress(forDisplayHeight: geometry.collapsedHeight), 0)
        XCTAssertEqual(geometry.headerRevealProgress(forDisplayHeight: geometry.defaultHeight), 0)
        XCTAssertEqual(geometry.headerRevealProgress(forDisplayHeight: halfway), 1, accuracy: 0.001)
        XCTAssertEqual(geometry.headerRevealProgress(forDisplayHeight: geometry.fullHeight), 1)

        let panel = AppAgentAttachmentPanelView(sources: AppAgentInputBarAttachmentSource.allCases)
        panel.frame = CGRect(origin: .zero, size: geometry.panelSize)
        panel.apply(geometry)
        panel.layoutIfNeeded()
        let header = AppAgentAttachmentPanelGeometry.headerHeight
        let rowHeight = geometry.sourceRowHeight
        let order = [panel.sourceRowView, panel.headerView, panel.collectionView].compactMap { view in
            panel.contentView.subviews.firstIndex(of: view)
        }
        XCTAssertEqual(order.count, 3, "三层都在内容层里")
        XCTAssertEqual(order, order.sorted(), "从下到上：固定行、标题栏、列表")

        XCTAssertEqual(panel.headerView.alpha, 1, "标题栏不变透明度，只是被列表盖住")
        XCTAssertEqual(panel.headerView.frame.minY, panel.collectionView.frame.minY, accuracy: 0.5, "标题栏顶边与列表顶边对齐")
        XCTAssertEqual(panel.collectionView.frame.minY, rowHeight, accuracy: 0.5)
        XCTAssertEqual(panel.sourceRowView.alpha, 1)
        XCTAssertTrue(panel.sourceRowView.isUserInteractionEnabled)
        XCTAssertFalse(panel.headerView.isUserInteractionEnabled, "没露出时透明的叉不能被点到")

        panel.setHeaderReveal(0.5)
        XCTAssertEqual(panel.sourceRowView.alpha, 0.5, accuracy: 0.001)
        XCTAssertLessThan(panel.headerView.frame.minY, panel.collectionView.frame.minY - 0.5, "标题栏比列表走得快，逐渐露出")
        XCTAssertFalse(panel.sourceRowView.isUserInteractionEnabled, "淡出途中固定行不接收点击")
        XCTAssertEqual(panel.sourceRowView.frame.minY, 0, "固定行位置不变，只淡出")

        panel.setHeaderReveal(1)
        XCTAssertEqual(panel.headerView.frame.minY, 0, accuracy: 0.5, "标题栏到面板顶部")
        XCTAssertEqual(panel.collectionView.frame.minY, header, accuracy: 0.5, "列表在标题栏下面")
        XCTAssertEqual(panel.sourceRowView.alpha, 0)
        XCTAssertTrue(panel.headerView.isUserInteractionEnabled)
    }

    /// 标题栏中间的相册下拉：点开铺出相册列表、箭头翻转；选一个相册换标题并收起；标题栏一收回列表就收起；
    /// 没有相册权限点了不展开；重新展开面板回到「所有照片」。
    func testHeaderAlbumDropdown() throws {
        let bounds = CGRect(x: 0, y: 0, width: 390, height: 844)
        let geometry = try XCTUnwrap(AppAgentAttachmentPanelGeometry(
            bounds: bounds,
            safeAreaInsets: UIEdgeInsets(top: 47, left: 0, bottom: 34, right: 0),
            scale: 3,
            showsRecentPhotos: true
        ))
        let panel = AppAgentAttachmentPanelView(sources: AppAgentInputBarAttachmentSource.allCases)
        panel.frame = CGRect(origin: .zero, size: geometry.panelSize)
        panel.apply(geometry)
        panel.layoutIfNeeded()
        let albums = [
            AppAgentPhotoAlbum(collectionID: nil, title: AppAgentPhotoAlbum.allPhotosTitle, count: 120, coverAsset: nil),
            AppAgentPhotoAlbum(collectionID: "favorites", title: "个人收藏", count: 44, coverAsset: nil),
            AppAgentPhotoAlbum(collectionID: "screenshots", title: "截屏", count: 5346, coverAsset: nil),
        ]
        panel.canBrowseAlbums = {
            true
        }
        var pendingLoads: [@MainActor ([AppAgentPhotoAlbum]) -> Void] = []
        panel.albumsLoader = { completion in
            pendingLoads.append(completion)
        }
        panel.setHeaderReveal(1)
        XCTAssertEqual(panel.headerView.albumTitle, AppAgentPhotoAlbum.allPhotosTitle)
        XCTAssertFalse(panel.isAlbumListVisible)
        XCTAssertEqual(
            panel.headerView.albumButton.actions(forTarget: panel, forControlEvent: .touchUpInside),
            ["albumButtonTapped"]
        )

        panel.albumButtonTapped()
        XCTAssertTrue(panel.isAlbumListVisible, "不等数据，先展开")
        XCTAssertTrue(panel.headerView.isAlbumListExpanded, "箭头朝上")
        XCTAssertTrue(panel.albumListView.albums.isEmpty, "数据没回来时是空白列表")
        XCTAssertEqual(pendingLoads.count, 1)
        pendingLoads.removeFirst()(albums)
        XCTAssertEqual(panel.albumListView.albums.map(\.title), ["所有照片", "个人收藏", "截屏"], "数据回来后填进去")
        XCTAssertEqual(panel.albumListView.frame.minY, panel.headerView.frame.maxY, accuracy: 0.5, "列表铺在标题栏下面")
        let listIndex = try XCTUnwrap(panel.contentView.subviews.firstIndex(of: panel.albumListView))
        let photosIndex = try XCTUnwrap(panel.contentView.subviews.firstIndex(of: panel.collectionView))
        XCTAssertGreaterThan(listIndex, photosIndex, "相册列表盖在照片列表上")

        panel.selectAlbum(albums[2])
        XCTAssertEqual(panel.headerView.albumTitle, "截屏")
        XCTAssertEqual(panel.currentAlbumID, "screenshots")
        XCTAssertFalse(panel.isAlbumListVisible)
        XCTAssertFalse(panel.headerView.isAlbumListExpanded)

        panel.albumButtonTapped()
        XCTAssertTrue(panel.isAlbumListVisible)
        XCTAssertEqual(panel.albumListView.albums.count, 3, "再展开直接用缓存")
        XCTAssertTrue(pendingLoads.isEmpty, "缓存在就不再读")
        panel.setHeaderReveal(0.6)
        XCTAssertFalse(panel.isAlbumListVisible, "往下拉、标题栏开始收回就收起相册列表")
        XCTAssertFalse(panel.headerView.isAlbumListExpanded)

        // 面板关闭清缓存：下次展开重新读；关闭前发出的读取晚回来也丢掉。
        panel.setHeaderReveal(1)
        panel.discardAlbumCache()
        XCTAssertNil(panel.cachedAlbums)
        panel.albumButtonTapped()
        XCTAssertEqual(pendingLoads.count, 1, "清了缓存就重读")
        panel.discardAlbumCache()
        pendingLoads.removeFirst()(albums)
        XCTAssertNil(panel.cachedAlbums, "面板关掉后才回来的结果不要")
        panel.albumButtonTapped()

        panel.canBrowseAlbums = {
            false
        }
        panel.albumButtonTapped()
        XCTAssertFalse(panel.isAlbumListVisible, "没有相册权限不展开")

        panel.reloadRecentPhotos()
        XCTAssertEqual(panel.headerView.albumTitle, AppAgentPhotoAlbum.allPhotosTitle)
        XCTAssertNil(panel.currentAlbumID)
    }

    /// 照片选中态：右上角圆圈填色并标出第几张，再点取消；复用时不串状态。
    func testPhotoCellSelectionBadge() {
        let cell = AppAgentAttachmentPhotoCell(frame: CGRect(x: 0, y: 0, width: 80, height: 80))
        cell.layoutIfNeeded()
        XCTAssertNil(cell.badgeLabel.text)
        XCTAssertTrue(cell.badgeView.isHidden, "未选中时不画空心圈")
        XCTAssertEqual(cell.badgeView.frame.maxX, 80 - 6, accuracy: 0.5, "勾在右上角")

        cell.setSelection(order: 2, animated: false)
        XCTAssertFalse(cell.badgeView.isHidden)
        XCTAssertEqual(cell.badgeLabel.text, "2")
        XCTAssertTrue(cell.accessibilityTraits.contains(.selected))

        cell.setSelection(order: nil, animated: false)
        XCTAssertNil(cell.badgeLabel.text)
        XCTAssertTrue(cell.badgeView.isHidden)
        XCTAssertFalse(cell.accessibilityTraits.contains(.selected))

        cell.setSelection(order: 1, animated: false)
        cell.prepareForReuse()
        XCTAssertNil(cell.selectionOrder, "复用后清掉选中态")
    }

    /// 附件面板也是输入态：在输入栏上下滑和收键盘是同一个手势，走同一个收起方法；没在输入态时下滑什么也不做。
    func testSwipeDownOnInputBarEndsAttachmentInputState() {
        let inputBar = AppAgentInputBar(frame: CGRect(x: 0, y: 0, width: 360, height: AppAgentInputBarMetrics.barHeight))
        inputBar.layoutIfNeeded()
        inputBar.showAttachmentPanel()
        XCTAssertTrue(inputBar.isShowingAttachmentPanel)
        XCTAssertTrue(inputBar.isInInputState)

        for region in [AppAgentInputBar.InputBarPanStartRegion.inputArea, .bar, .menuButton] {
            inputBar.showAttachmentPanel()
            inputBar.simulateInputBarPanForTesting(from: region, delta: CGPoint(x: 0, y: 30))
            XCTAssertFalse(inputBar.isShowingAttachmentPanel, "从 \(region) 起手下滑收起附件面板")
            XCTAssertEqual(inputBar.plusButton.accessibilityLabel, "更多", "叉变回加号")
        }

        // 面板展开时上滑不能被当成「唤起键盘」：已经在输入态了。
        inputBar.showAttachmentPanel()
        inputBar.simulateInputBarPanForTesting(from: .inputArea, delta: CGPoint(x: 0, y: -30))
        XCTAssertTrue(inputBar.isShowingAttachmentPanel)
        XCTAssertFalse(inputBar.textView.isFirstResponder)
    }

    /// 下拉松手、目标是收起档的那一刻就退出附件输入态，不等面板滑到底；面板留到停稳再移除。
    /// 目标不是收起档（拖回默认 / 全屏）时什么都不做。
    func testCollapseCommitsWhenReleaseTargetsCollapsedHeight() async throws {
        let viewController = AppAgentViewController()
        viewController.view.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        viewController.loadViewIfNeeded()
        viewController.view.layoutIfNeeded()
        let coordinator = viewController.attachmentPanelCoordinator
        viewController.inputBar.showAttachmentPanel()
        let geometry = try XCTUnwrap(coordinator.geometry)

        XCTAssertTrue(viewController.inputBar.isShowingAttachmentPanel, "展开时从收起档滚上去，不能被当成收起")

        coordinator.dragScrollView(
            coordinator.dragScrollView,
            willMoveToDisplayHeight: geometry.defaultHeight,
            reason: .dragRelease
        )
        await Task.yield()
        XCTAssertTrue(viewController.inputBar.isShowingAttachmentPanel, "落回默认高度不收起")

        coordinator.dragScrollView(
            coordinator.dragScrollView,
            willMoveToDisplayHeight: geometry.collapsedHeight,
            reason: .programmatic
        )
        await Task.yield()
        XCTAssertTrue(viewController.inputBar.isShowingAttachmentPanel, "程序化滚动不算松手")

        coordinator.dragScrollView(
            coordinator.dragScrollView,
            willMoveToDisplayHeight: geometry.collapsedHeight,
            reason: .dragRelease
        )
        // 提交推到下一轮主线程，不在 BODragScroll 的回调里改状态。
        try await waitForMainQueue()
        XCTAssertFalse(viewController.inputBar.isShowingAttachmentPanel, "松手目标是收起档就退出附件输入态，不等滑到底")
        XCTAssertEqual(viewController.inputBar.plusButton.accessibilityLabel, "更多")
        XCTAssertTrue(coordinator.isPresented, "面板还在把剩下的一段滑完，停稳才移除")
        XCTAssertFalse(coordinator.containerView.isHidden)
        XCTAssertFalse(coordinator.dragScrollView.isUserInteractionEnabled, "已提交收起，剩下的减速里不能被拖回来")

        // 收起途中再点加号：撤回这次收起，回到默认高度。
        viewController.inputBar.showAttachmentPanel()
        XCTAssertTrue(viewController.inputBar.isShowingAttachmentPanel)
        XCTAssertTrue(coordinator.dragScrollView.isUserInteractionEnabled)
    }

    private func waitForMainQueue() async throws {
        let drained = expectation(description: "main queue drained")
        DispatchQueue.main.async {
            drained.fulfill()
        }
        await fulfillment(of: [drained], timeout: 1)
    }

    func testAttachmentOnlyUserBubbleShowsThumbnailsWithoutTextBubble() {
        let cell = ChatMessageCell(style: .default, reuseIdentifier: nil)
        cell.configure(with: ChatMessage(role: .user, text: "", attachments: [image("x"), file("y")]))
        XCTAssertFalse(cell.attachmentRow.isHidden)
        XCTAssertEqual(cell.attachmentRow.thumbnails.count, 2)
        XCTAssertTrue(cell.attachmentRow.thumbnails.allSatisfy { thumbnail in
            thumbnail.removeButton.isHidden
        }, "气泡里的缩略图不带叉")

        cell.configure(with: ChatMessage(role: .user, text: "hi"))
        XCTAssertTrue(cell.attachmentRow.isHidden)
    }
}
#endif
