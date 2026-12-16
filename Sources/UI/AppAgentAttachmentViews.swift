//
//  AppAgentAttachmentViews.swift
//  AppAgentUI
//
//  输入栏「+」相关的三块视图：
//   - 功能面板：点加号后从屏幕底部升起、托着输入栏。面板从上到下是固定行（拍照 / 图片 / 文件，图标 + 文字都在浅灰格里，
//     第四格空着）和相册照片列表（App 已有相册权限时才有照片），4 列正方形格子，整块一起拖动；
//   - 附件条：选好的图片 / 文件以缩略图排在输入栏最上面一行，右上角的叉可以移除；
//   - 缩略图：附件条与用户气泡共用，气泡里不带叉。
//

#if canImport(UIKit)
import BOUIKit
import ImageIO
import Photos
import UIKit

/// 「+」面板固定行里的一项能力。
public enum AppAgentInputBarAttachmentSource: CaseIterable, Sendable {
    /// 系统相机拍一张（宿主 Info.plist 需有 `NSCameraUsageDescription`）。
    case camera
    /// 系统相册（PHPicker，无需相册权限）。
    case photoLibrary
    /// 系统文件选择器。
    case file

    var title: String {
        switch self {
        case .camera:
            return "拍照"
        case .photoLibrary:
            return "图片"
        case .file:
            return "文件"
        }
    }

    var symbolName: String {
        switch self {
        case .camera:
            return "camera"
        case .photoLibrary:
            return "photo"
        case .file:
            return "folder"
        }
    }
}

// MARK: - Panel

/// 加号面板，由 `AppAgentAttachmentPanelCoordinator` 放进 `BODragScrollView`，展开、收起、下拉都是整块一起动。
///
/// 尺寸固定为最高档位时的大小，上下拖动只改变展示高度，不改尺寸。面板本身是不透明底色的容器，透明度变化都只发生在
/// 里面的 `contentView` 上，收起、展开途中不露出面板后面的内容。`contentView` 里三层（从下到上）：
/// - 固定行（拍照 / 图片 / 文件，第四格空），在面板顶部，不随列表滚动；
/// - 标题栏（左上角叉，点了回到默认高度），默认时顶边与照片列表顶边对齐、藏在列表下面；
/// - 照片列表，紧接在固定行下面，App 已有相册权限时才有内容。
/// 高于默认高度时按露出进度换布局（`setHeaderReveal`）：列表上移到标题栏下面，标题栏上移得更多、移到面板顶部，
/// 从列表上方露出来（标题栏本身不变透明度，只是不再被列表盖住）；固定行原地淡出。
/// 进度 1 时面板从上到下是标题栏、照片列表。默认高度及以下不变，面板始终是一个整体。
/// 照片点一下选中（右上角编号），再点取消。
final class AppAgentAttachmentPanelView: UIView, UICollectionViewDataSource, UICollectionViewDelegate {
    /// 照片勾选 / 取消勾选，参数是 `PHAsset.localIdentifier` 与新的选中状态。
    var onTogglePhoto: ((String, Bool) -> Void)?
    /// 标题栏的叉。
    var onHeaderClose: (() -> Void)?

    /// 当前浏览的相册；nil 是「所有照片」。
    private(set) var currentAlbumID: String?
    let albumListView = AppAgentAttachmentAlbumListView()
    /// 有没有相册读取权限；同时决定面板档位和是否显示相册内容。测试可替换为固定授权结果。
    var canBrowseAlbums: @MainActor () -> Bool = {
        AppAgentRecentPhotos.isAuthorized
    }
    /// 读相册列表（名字、张数、封面），读完在主线程回调。默认在后台读。测试替换它，控制数据什么时候回来。
    var albumsLoader: @MainActor (@escaping @MainActor ([AppAgentPhotoAlbum]) -> Void) -> Void = { completion in
        AppAgentRecentPhotos.loadAlbums(completion: completion)
    }
    /// 本次面板展示期间读到的相册列表。收起相册列表不清，再展开直接用；面板关闭时由 `discardAlbumCache` 清掉。
    private(set) var cachedAlbums: [AppAgentPhotoAlbum]?
    private var isLoadingAlbums = false
    /// 每次清缓存加一；面板关掉后才回来的读取结果直接丢弃。
    private var albumLoadGeneration = 0

    private(set) var recentPhotos: PHFetchResult<PHAsset>?
    /// 已勾选的照片，按勾选顺序；由宿主经 `setSelectedPhotos` 同步，面板只负责展示。
    private(set) var selectedPhotoIDs: [String] = []
    /// 面板内容层：固定行、标题栏、照片列表、相册列表都在它里面；靠近收起档时淡出的是它，不是面板。
    let contentView = UIView()
    let sourceRowView: AppAgentAttachmentSourceRowView
    let headerView = AppAgentAttachmentPanelHeader()
    let collectionView: UICollectionView
    private let flowLayout = UICollectionViewFlowLayout()
    private let imageManager = PHCachingImageManager()
    private var headerReveal: CGFloat = 0
    private var sourceRowHeight: CGFloat = 0

    init(sources: [AppAgentInputBarAttachmentSource]) {
        sourceRowView = AppAgentAttachmentSourceRowView(sources: sources)
        collectionView = UICollectionView(frame: .zero, collectionViewLayout: flowLayout)
        super.init(frame: .zero)
        // 与输入栏同底色、始终不透明；只有上面两个角是圆角，底边贴屏幕底。
        backgroundColor = AppAgentAppearance.inputBarBackground
        isOpaque = true
        layer.cornerRadius = AppAgentAttachmentPanelGeometry.panelCornerRadius
        layer.maskedCorners = [.layerMinXMinYCorner, .layerMaxXMinYCorner]
        clipsToBounds = true

        addSubview(contentView)
        contentView.addSubview(sourceRowView)

        headerView.closeButton.addTarget(self, action: #selector(headerCloseTapped), for: .touchUpInside)
        headerView.albumButton.addTarget(self, action: #selector(albumButtonTapped), for: .touchUpInside)
        contentView.addSubview(headerView)

        flowLayout.scrollDirection = .vertical
        flowLayout.minimumInteritemSpacing = AppAgentAttachmentPanelGeometry.tileSpacing
        flowLayout.minimumLineSpacing = AppAgentAttachmentPanelGeometry.tileSpacing
        // 列表与面板同底色，盖住下面的标题栏；列表上移时标题栏从它上方露出来。
        collectionView.backgroundColor = AppAgentAppearance.inputBarBackground
        collectionView.showsVerticalScrollIndicator = false
        collectionView.contentInsetAdjustmentBehavior = .never
        collectionView.dataSource = self
        collectionView.delegate = self
        collectionView.register(
            AppAgentAttachmentPhotoCell.self,
            forCellWithReuseIdentifier: AppAgentAttachmentPhotoCell.reuseIdentifier
        )
        contentView.addSubview(collectionView)

        // 相册列表盖在照片列表上面，只在标题栏完全露出、点了中间的相册名时出现。
        albumListView.onSelectAlbum = { [weak self] album in
            self?.selectAlbum(album)
        }
        contentView.addSubview(albumListView)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        layoutLayers()
    }

    var isAlbumListVisible: Bool {
        albumListView.isExpanded
    }

    @objc func albumButtonTapped() {
        setAlbumListVisible(!isAlbumListVisible, animated: true)
    }

    /// 展开不等数据：有缓存直接用，没有就先展开一张空白底，后台读完再填进去。没有相册权限就不展开。
    func setAlbumListVisible(_ visible: Bool, animated: Bool) {
        guard visible != isAlbumListVisible else {
            return
        }
        if visible {
            guard canBrowseAlbums() else {
                return
            }
            albumListView.setAlbums(cachedAlbums ?? [], selectedCollectionID: currentAlbumID)
            loadAlbumsIfNeeded()
        }
        headerView.setAlbumListExpanded(visible, animated: animated)
        albumListView.setExpanded(visible, animated: animated && window != nil)
    }

    /// 面板关闭：清掉相册列表缓存，还在读的结果回来也不要了。
    func discardAlbumCache() {
        albumLoadGeneration += 1
        cachedAlbums = nil
        isLoadingAlbums = false
    }

    private func loadAlbumsIfNeeded() {
        guard cachedAlbums == nil, !isLoadingAlbums else {
            return
        }
        isLoadingAlbums = true
        let generation = albumLoadGeneration
        albumsLoader { [weak self] albums in
            guard let self, self.albumLoadGeneration == generation else {
                return
            }
            self.isLoadingAlbums = false
            self.cachedAlbums = albums
            // 收起了也先存着，下次展开直接用。
            if self.isAlbumListVisible {
                self.albumListView.setAlbums(albums, selectedCollectionID: self.currentAlbumID)
            }
        }
    }

    /// 切换相册：标题换名、照片列表换内容并回到顶部、收起相册列表。已勾选的照片不受影响。
    func selectAlbum(_ album: AppAgentPhotoAlbum) {
        if album.collectionID != currentAlbumID {
            currentAlbumID = album.collectionID
            recentPhotos = AppAgentRecentPhotos.fetchPhotos(in: album.collectionID)
            collectionView.reloadData()
            collectionView.setContentOffset(CGPoint(x: 0, y: -collectionView.contentInset.top), animated: false)
        }
        headerView.setAlbumTitle(album.title)
        setAlbumListVisible(false, animated: true)
    }

    /// 露出进度 0…1，见类型说明。
    func setHeaderReveal(_ progress: CGFloat) {
        let clamped = min(1, max(0, progress))
        guard abs(clamped - headerReveal) > 0.001 else {
            return
        }
        headerReveal = clamped
        layoutLayers()
    }

    private func layoutLayers() {
        contentView.bo_setFrame(bounds)
        let headerHeight = AppAgentAttachmentPanelGeometry.headerHeight
        let progress = headerReveal
        // 固定行钉在面板顶部，只淡出；透明后不接收点击，免得点到看不见的按钮。
        sourceRowView.bo_setFrame(CGRect(x: 0, y: 0, width: bounds.width, height: sourceRowHeight))
        sourceRowView.alpha = 1 - progress
        sourceRowView.isUserInteractionEnabled = progress < 0.01

        // 列表顶边从固定行底边移到标题栏底边。
        let listTop = (sourceRowHeight + (headerHeight - sourceRowHeight) * progress).rounded()
        collectionView.bo_setFrame(CGRect(x: 0, y: listTop, width: bounds.width, height: max(0, bounds.height - listTop)))

        // 标题栏顶边从列表顶边（被不透明的列表整个盖住）移到面板顶部，比列表多走一个标题栏高度，于是逐渐从列表上方露出。
        // 不改透明度：露出多少就看到多少。
        let headerTop = (sourceRowHeight * (1 - progress)).rounded()
        headerView.bo_setFrame(CGRect(x: 0, y: headerTop, width: bounds.width, height: headerHeight))
        // 没完全露出时不接收点击，免得半露的叉被误点。
        headerView.isUserInteractionEnabled = progress > 0.99

        // 相册列表铺在标题栏下面，盖住照片列表。标题栏一开始收回（往下拉回默认高度）就收起它。
        albumListView.bo_setFrame(CGRect(
            x: 0,
            y: headerView.frame.maxY,
            width: bounds.width,
            height: max(0, bounds.height - headerView.frame.maxY)
        ))
        if progress < 0.99, isAlbumListVisible {
            setAlbumListVisible(false, animated: false)
        }
    }

    @objc private func headerCloseTapped() {
        onHeaderClose?()
    }

    /// 按新几何更新格子边长、留白和固定行高度（首次布局、旋转、分屏）。
    func apply(_ geometry: AppAgentAttachmentPanelGeometry) {
        collectionView.isHidden = !geometry.showsRecentPhotos
        headerView.isHidden = !geometry.showsRecentPhotos
        sourceRowView.apply(geometry)
        if abs(sourceRowHeight - geometry.sourceRowHeight) > 0.5 {
            sourceRowHeight = geometry.sourceRowHeight
            setNeedsLayout()
        }
        let itemSize = CGSize(width: geometry.tileSide, height: geometry.tileSide)
        guard flowLayout.itemSize != itemSize || flowLayout.sectionInset != geometry.sectionInset else {
            return
        }
        flowLayout.itemSize = itemSize
        flowLayout.sectionInset = geometry.sectionInset
        // 展开到全屏时最后一行照片不压在底部安全区里。
        collectionView.contentInset.bottom = geometry.bottomSafeAreaInset
        albumListView.setBottomInset(geometry.bottomSafeAreaInset)
        flowLayout.invalidateLayout()
    }

    /// 每次展开面板时重读一次照片：回到「所有照片」，收起相册列表。没有相册权限就是空列表，固定行照常可用。
    func reloadRecentPhotos() {
        currentAlbumID = nil
        headerView.setAlbumTitle(AppAgentPhotoAlbum.allPhotosTitle)
        setAlbumListVisible(false, animated: false)
        recentPhotos = canBrowseAlbums() ? AppAgentRecentPhotos.fetchPhotos(in: nil) : nil
        collectionView.reloadData()
    }

    /// 同步勾选状态：只刷新可见格子的编号，不整表 reload，滚动位置和图片都不动。
    func setSelectedPhotos(_ ids: [String]) {
        guard ids != selectedPhotoIDs else {
            return
        }
        selectedPhotoIDs = ids
        for cell in collectionView.visibleCells {
            guard let photoCell = cell as? AppAgentAttachmentPhotoCell, let id = photoCell.assetIdentifier else {
                continue
            }
            photoCell.setSelection(order: selectionOrder(of: id), animated: true)
        }
    }

    private func selectionOrder(of id: String) -> Int? {
        selectedPhotoIDs.firstIndex(of: id).map { index in
            index + 1
        }
    }

    // MARK: UICollectionViewDataSource

    func collectionView(_ collectionView: UICollectionView, numberOfItemsInSection section: Int) -> Int {
        recentPhotos?.count ?? 0
    }

    func collectionView(
        _ collectionView: UICollectionView,
        cellForItemAt indexPath: IndexPath
    ) -> UICollectionViewCell {
        let cell = collectionView.dequeueReusableCell(
            withReuseIdentifier: AppAgentAttachmentPhotoCell.reuseIdentifier,
            for: indexPath
        )
        if let photoCell = cell as? AppAgentAttachmentPhotoCell,
           let asset = photoAsset(at: indexPath.item) {
            let pixelSide = flowLayout.itemSize.width * max(1, traitCollection.displayScale)
            photoCell.configure(
                asset: asset,
                imageManager: imageManager,
                targetSize: CGSize(width: pixelSide, height: pixelSide)
            )
            photoCell.setSelection(order: selectionOrder(of: asset.localIdentifier), animated: false)
        }
        return cell
    }

    // MARK: UICollectionViewDelegate

    func collectionView(_ collectionView: UICollectionView, didSelectItemAt indexPath: IndexPath) {
        collectionView.deselectItem(at: indexPath, animated: false)
        guard let asset = photoAsset(at: indexPath.item) else {
            return
        }
        let id = asset.localIdentifier
        onTogglePhoto?(id, !selectedPhotoIDs.contains(id))
    }

    private func photoAsset(at index: Int) -> PHAsset? {
        guard let photos = recentPhotos, index >= 0, index < photos.count else {
            return nil
        }
        return photos.object(at: index)
    }
}

/// 加号面板顶部固定的一行：拍照 / 图片 / 文件，4 列格子，第四格空着。随面板整体移动，不随照片列表滚动。
final class AppAgentAttachmentSourceRowView: UIView {
    var onSelect: ((AppAgentInputBarAttachmentSource) -> Void)?

    private(set) var tiles: [AppAgentAttachmentSourceTile] = []
    private var geometry: AppAgentAttachmentPanelGeometry?

    init(sources: [AppAgentInputBarAttachmentSource]) {
        super.init(frame: .zero)
        backgroundColor = AppAgentAppearance.inputBarBackground
        for source in sources.prefix(AppAgentAttachmentPanelGeometry.columnCount) {
            let tile = AppAgentAttachmentSourceTile(source: source)
            tile.addTarget(self, action: #selector(tileTapped(_:)), for: .touchUpInside)
            addSubview(tile)
            tiles.append(tile)
        }
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func apply(_ geometry: AppAgentAttachmentPanelGeometry) {
        guard geometry != self.geometry else {
            return
        }
        self.geometry = geometry
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard let geometry else {
            return
        }
        let side = geometry.tileSide
        let spacing = AppAgentAttachmentPanelGeometry.tileSpacing
        for (index, tile) in tiles.enumerated() {
            tile.bo_setFrame(CGRect(
                x: geometry.sectionInset.left + CGFloat(index) * (side + spacing),
                y: AppAgentAttachmentPanelGeometry.topInset,
                width: side,
                height: side
            ))
        }
    }

    @objc private func tileTapped(_ tile: AppAgentAttachmentSourceTile) {
        onSelect?(tile.source)
    }
}

/// 面板顶部的标题栏：左上角一个叉，中间是当前相册名 + 箭头，点了展开 / 收起相册列表（参考系统「照片」选择器）。
final class AppAgentAttachmentPanelHeader: UIView {
    private static let closeSide: CGFloat = 36

    let closeButton = UIButton(type: .system)
    let albumButton = UIButton(type: .system)
    private let albumTitleLabel = UILabel()
    private let albumChevron = UIImageView()

    /// 相册列表是否展开；箭头朝上表示展开。
    private(set) var isAlbumListExpanded = false

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = AppAgentAppearance.inputBarBackground
        // 只缩图标；按钮 36pt 加 6pt 热区外扩不变，点击范围不受影响。
        closeButton.setImage(
            UIImage(
                systemName: "xmark",
                withConfiguration: UIImage.SymbolConfiguration(pointSize: 14, weight: .medium)
            ),
            for: .normal
        )
        closeButton.tintColor = AppAgentAppearance.icon
        closeButton.accessibilityLabel = "收起到默认高度"
        closeButton.bo_hitAreaOutsets = UIEdgeInsets(top: 6, left: 6, bottom: 6, right: 6)
        addSubview(closeButton)

        albumTitleLabel.font = .systemFont(ofSize: 17, weight: .semibold)
        albumTitleLabel.textColor = AppAgentAppearance.primaryText
        albumTitleLabel.textAlignment = .center
        albumTitleLabel.lineBreakMode = .byTruncatingMiddle
        albumTitleLabel.isUserInteractionEnabled = false
        albumChevron.tintColor = AppAgentAppearance.primaryText
        albumChevron.contentMode = .center
        albumChevron.isUserInteractionEnabled = false
        albumChevron.image = UIImage(
            systemName: "chevron.down",
            withConfiguration: UIImage.SymbolConfiguration(pointSize: 12, weight: .bold)
        )
        albumButton.addSubview(albumTitleLabel)
        albumButton.addSubview(albumChevron)
        albumButton.bo_hitAreaOutsets = UIEdgeInsets(top: 6, left: 6, bottom: 6, right: 6)
        addSubview(albumButton)
        setAlbumTitle(AppAgentPhotoAlbum.allPhotosTitle)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    var albumTitle: String? {
        albumTitleLabel.text
    }

    func setAlbumTitle(_ title: String) {
        albumTitleLabel.text = title
        updateAlbumAccessibility()
        setNeedsLayout()
    }

    func setAlbumListExpanded(_ expanded: Bool, animated: Bool) {
        guard expanded != isAlbumListExpanded else {
            return
        }
        isAlbumListExpanded = expanded
        updateAlbumAccessibility()
        let rotate = {
            self.albumChevron.transform = expanded ? CGAffineTransform(rotationAngle: .pi) : .identity
        }
        if animated, !UIAccessibility.isReduceMotionEnabled {
            UIView.animate(withDuration: 0.2, animations: rotate)
        } else {
            rotate()
        }
    }

    private func updateAlbumAccessibility() {
        albumButton.accessibilityLabel = "相册：\(albumTitleLabel.text ?? "")"
        albumButton.accessibilityHint = isAlbumListExpanded ? "收起相册列表" : "展开相册列表，切换要浏览的相册"
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let side = Self.closeSide
        closeButton.frame = CGRect(
            x: safeAreaInsets.left + 10,
            y: (bounds.height - side) / 2,
            width: side,
            height: side
        )
        // 标题居中；左右各让出叉那么宽，长名字中间省略，不压到叉上。
        let chevronWidth: CGFloat = 14
        let spacing: CGFloat = 6
        let maxTitleWidth = max(0, bounds.width - 2 * (closeButton.frame.maxX + 12) - chevronWidth - spacing)
        let titleWidth = min(ceil(albumTitleLabel.intrinsicContentSize.width), maxTitleWidth)
        let buttonWidth = titleWidth + spacing + chevronWidth
        albumButton.frame = CGRect(x: (bounds.width - buttonWidth) / 2, y: 0, width: buttonWidth, height: bounds.height)
        albumTitleLabel.frame = CGRect(x: 0, y: 0, width: titleWidth, height: bounds.height)
        albumChevron.bounds = CGRect(x: 0, y: 0, width: chevronWidth, height: chevronWidth)
        albumChevron.center = CGPoint(x: titleWidth + spacing + chevronWidth / 2, y: bounds.height / 2)
    }
}

/// 相册列表：标题栏下面整块铺开，一行一个相册（封面、名字、张数），点一行切换相册。
final class AppAgentAttachmentAlbumListView: UIView, UITableViewDataSource, UITableViewDelegate {
    static let rowHeight: CGFloat = 84
    private static let coverSide: CGFloat = 64

    /// 展开 / 收起动画时长。
    static let revealDuration: TimeInterval = 0.2

    var onSelectAlbum: ((AppAgentPhotoAlbum) -> Void)?

    let tableView = UITableView(frame: .zero, style: .plain)
    private(set) var albums: [AppAgentPhotoAlbum] = []
    /// 逻辑上展开与否；收起动画还在走时已经是 false。
    private(set) var isExpanded = false
    private var selectedCollectionID: String?
    private let imageManager = PHCachingImageManager()
    /// 露出部分：从顶边往下长，裁掉还没露出的那段。底色在它身上，没露出的地方透出下面的照片。
    private let revealView = UIView()
    private var revealProgress: CGFloat = 0

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isHidden = true
        revealView.backgroundColor = AppAgentAppearance.inputBarBackground
        revealView.clipsToBounds = true
        addSubview(revealView)
        tableView.backgroundColor = .clear
        tableView.separatorStyle = .none
        tableView.rowHeight = Self.rowHeight
        tableView.contentInsetAdjustmentBehavior = .never
        tableView.dataSource = self
        tableView.delegate = self
        tableView.register(AppAgentAttachmentAlbumCell.self, forCellReuseIdentifier: AppAgentAttachmentAlbumCell.reuseIdentifier)
        revealView.addSubview(tableView)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        revealView.bo_setFrame(CGRect(x: 0, y: 0, width: bounds.width, height: (bounds.height * revealProgress).rounded()))
        // 列表始终是完整高度，露出部分变高时内容不挤压，像帘子一样从上往下拉开。
        tableView.bo_setFrame(bounds)
    }

    /// 从上往下展开 / 从下往上收回，`revealDuration` 秒；动画中途反向从当前位置接着走。
    func setExpanded(_ expanded: Bool, animated: Bool) {
        guard expanded != isExpanded else {
            return
        }
        isExpanded = expanded
        if expanded {
            isHidden = false
        }
        let apply = {
            self.revealProgress = expanded ? 1 : 0
            self.setNeedsLayout()
            self.layoutIfNeeded()
        }
        guard animated, !UIAccessibility.isReduceMotionEnabled else {
            apply()
            isHidden = !expanded
            return
        }
        // 从 0 起步的这一帧先落位，否则会从上次收起时的高度开始长。
        layoutIfNeeded()
        UIView.animate(
            withDuration: Self.revealDuration,
            delay: 0,
            options: [.beginFromCurrentState, .curveEaseOut],
            animations: apply,
            completion: { _ in
                // 动画中途又展开了就不藏。
                if !self.isExpanded {
                    self.isHidden = true
                }
            }
        )
    }

    func setAlbums(_ albums: [AppAgentPhotoAlbum], selectedCollectionID: String?) {
        self.albums = albums
        self.selectedCollectionID = selectedCollectionID
        tableView.reloadData()
        tableView.setContentOffset(.zero, animated: false)
    }

    func setBottomInset(_ inset: CGFloat) {
        tableView.contentInset.bottom = inset
    }

    func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        albums.count
    }

    func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: AppAgentAttachmentAlbumCell.reuseIdentifier, for: indexPath)
        if let albumCell = cell as? AppAgentAttachmentAlbumCell, indexPath.row < albums.count {
            let album = albums[indexPath.row]
            let pixelSide = Self.coverSide * max(1, traitCollection.displayScale)
            albumCell.configure(
                album: album,
                isSelected: album.collectionID == selectedCollectionID,
                imageManager: imageManager,
                targetSize: CGSize(width: pixelSide, height: pixelSide)
            )
        }
        return cell
    }

    func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: false)
        guard indexPath.row < albums.count else {
            return
        }
        onSelectAlbum?(albums[indexPath.row])
    }
}

/// 相册列表的一行：左边方形封面，右边相册名和张数；当前相册右侧打勾。
final class AppAgentAttachmentAlbumCell: UITableViewCell {
    static let reuseIdentifier = "AppAgentAttachmentAlbumCell"
    private static let coverSide: CGFloat = 64

    let coverView = UIImageView()
    let titleLabel = UILabel()
    let countLabel = UILabel()
    private let checkView = UIImageView()
    private var assetIdentifier: String?
    private var requestID: PHImageRequestID?
    private weak var imageManager: PHImageManager?

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        backgroundColor = .clear
        selectionStyle = .default
        coverView.contentMode = .scaleAspectFill
        coverView.clipsToBounds = true
        coverView.layer.cornerRadius = 6
        coverView.backgroundColor = AppAgentAppearance.attachmentTileBackground
        titleLabel.font = .systemFont(ofSize: 17, weight: .medium)
        titleLabel.textColor = AppAgentAppearance.primaryText
        countLabel.font = .systemFont(ofSize: 14)
        countLabel.textColor = AppAgentAppearance.secondaryText
        checkView.image = UIImage(
            systemName: "checkmark",
            withConfiguration: UIImage.SymbolConfiguration(pointSize: 15, weight: .semibold)
        )
        checkView.tintColor = AppAgentAppearance.accent
        checkView.contentMode = .center
        contentView.addSubview(coverView)
        contentView.addSubview(titleLabel)
        contentView.addSubview(countLabel)
        contentView.addSubview(checkView)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func configure(album: AppAgentPhotoAlbum, isSelected: Bool, imageManager: PHImageManager, targetSize: CGSize) {
        titleLabel.text = album.title
        countLabel.text = "\(album.count)"
        checkView.isHidden = !isSelected
        accessibilityLabel = "\(album.title)，\(album.count) 张"
        accessibilityTraits = isSelected ? [.button, .selected] : .button
        cancelImageRequest()
        coverView.image = nil
        guard let asset = album.coverAsset else {
            assetIdentifier = nil
            return
        }
        let identifier = asset.localIdentifier
        assetIdentifier = identifier
        self.imageManager = imageManager
        let options = PHImageRequestOptions()
        options.deliveryMode = .opportunistic
        options.resizeMode = .fast
        options.isNetworkAccessAllowed = false
        requestID = imageManager.requestImage(
            for: asset,
            targetSize: targetSize,
            contentMode: .aspectFill,
            options: options
        ) { [weak self] image, _ in
            guard let self, self.assetIdentifier == identifier else {
                return
            }
            self.coverView.image = image
        }
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        cancelImageRequest()
        assetIdentifier = nil
        coverView.image = nil
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let side = Self.coverSide
        let bounds = contentView.bounds
        let left = safeAreaInsets.left + 16
        coverView.frame = CGRect(x: left, y: (bounds.height - side) / 2, width: side, height: side)
        let checkSide: CGFloat = 24
        checkView.frame = CGRect(
            x: bounds.width - safeAreaInsets.right - 16 - checkSide,
            y: (bounds.height - checkSide) / 2,
            width: checkSide,
            height: checkSide
        )
        let textX = coverView.frame.maxX + 14
        let textWidth = max(0, checkView.frame.minX - 8 - textX)
        titleLabel.frame = CGRect(x: textX, y: bounds.height / 2 - 23, width: textWidth, height: 22)
        countLabel.frame = CGRect(x: textX, y: bounds.height / 2 + 3, width: textWidth, height: 20)
    }

    private func cancelImageRequest() {
        if let requestID {
            imageManager?.cancelImageRequest(requestID)
        }
        requestID = nil
    }
}

/// 固定行里的一格：整格浅灰圆角底，图标和文字都在格子里上下居中。
final class AppAgentAttachmentSourceTile: UIControl {
    private static let iconHeight: CGFloat = 30
    private static let titleHeight: CGFloat = 18
    private static let titleSpacing: CGFloat = 6

    let source: AppAgentInputBarAttachmentSource
    private let iconView = UIImageView()
    let titleLabel = UILabel()

    init(source: AppAgentInputBarAttachmentSource) {
        self.source = source
        super.init(frame: .zero)
        layer.cornerRadius = AppAgentAttachmentPanelGeometry.tileCornerRadius
        backgroundColor = AppAgentAppearance.attachmentTileBackground
        iconView.image = UIImage(
            systemName: source.symbolName,
            withConfiguration: UIImage.SymbolConfiguration(pointSize: 24, weight: .regular)
        )
        iconView.tintColor = AppAgentAppearance.icon
        iconView.contentMode = .center
        iconView.isUserInteractionEnabled = false
        titleLabel.text = source.title
        titleLabel.font = .systemFont(ofSize: 13)
        titleLabel.textColor = AppAgentAppearance.secondaryText
        titleLabel.textAlignment = .center
        addSubview(iconView)
        addSubview(titleLabel)
        accessibilityLabel = source.title
        accessibilityTraits = .button
        isAccessibilityElement = true
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let groupHeight = Self.iconHeight + Self.titleSpacing + Self.titleHeight
        let top = (bounds.height - groupHeight) / 2
        iconView.frame = CGRect(x: 0, y: top, width: bounds.width, height: Self.iconHeight)
        titleLabel.frame = CGRect(
            x: 4,
            y: top + Self.iconHeight + Self.titleSpacing,
            width: bounds.width - 8,
            height: Self.titleHeight
        )
    }

    override var isHighlighted: Bool {
        didSet {
            alpha = isHighlighted ? 0.6 : 1
        }
    }
}

/// 面板里的一张最近照片：铺满裁切（aspect fill），无底色，圆角 + 1 像素浅色描边。
///
/// 选中态：未选时什么都不画；选中后右上角出现主题色圆圈并显示选中顺序，图片同时压一层浅色遮罩。
final class AppAgentAttachmentPhotoCell: UICollectionViewCell {
    static let reuseIdentifier = "AppAgentAttachmentPhotoCell"
    static let badgeSide: CGFloat = 22
    private static let badgeInset: CGFloat = 6

    private let imageView = UIImageView()
    private let dimView = UIView()
    let badgeView = UIView()
    let badgeLabel = UILabel()
    private(set) var assetIdentifier: String?
    private(set) var selectionOrder: Int?
    private var requestID: PHImageRequestID?
    private weak var imageManager: PHImageManager?

    override init(frame: CGRect) {
        super.init(frame: frame)
        contentView.layer.cornerRadius = AppAgentAttachmentPanelGeometry.tileCornerRadius
        contentView.clipsToBounds = true
        imageView.contentMode = .scaleAspectFill
        imageView.clipsToBounds = true
        contentView.addSubview(imageView)

        dimView.backgroundColor = UIColor.white.withAlphaComponent(0.28)
        dimView.isUserInteractionEnabled = false
        dimView.isHidden = true
        contentView.addSubview(dimView)

        // 编号圈要压在任意照片上都看得清：白描边 + 轻阴影。
        badgeView.isUserInteractionEnabled = false
        badgeView.layer.cornerRadius = Self.badgeSide / 2
        badgeView.layer.borderWidth = 1.5
        badgeView.layer.borderColor = UIColor.white.cgColor
        badgeView.layer.shadowColor = UIColor.black.cgColor
        badgeView.layer.shadowOpacity = 0.25
        badgeView.layer.shadowRadius = 2
        badgeView.layer.shadowOffset = .zero
        badgeLabel.font = .systemFont(ofSize: 12, weight: .semibold)
        badgeLabel.textColor = .white
        badgeLabel.textAlignment = .center
        badgeView.addSubview(badgeLabel)
        contentView.addSubview(badgeView)

        updateBorder()
        applySelection()
        accessibilityTraits = .button
        isAccessibilityElement = true
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func configure(asset: PHAsset, imageManager: PHImageManager, targetSize: CGSize) {
        cancelImageRequest()
        let identifier = asset.localIdentifier
        assetIdentifier = identifier
        self.imageManager = imageManager
        let options = PHImageRequestOptions()
        options.deliveryMode = .opportunistic
        options.resizeMode = .fast
        // 格子里只要本地缩略图，不为它去 iCloud 下载；选中后读原图时才允许联网。
        options.isNetworkAccessAllowed = false
        // 异步请求的回调在主线程；opportunistic 会先给一张低清图再给清晰图，两次都按当前身份校验，防止复用串图。
        requestID = imageManager.requestImage(
            for: asset,
            targetSize: targetSize,
            contentMode: .aspectFill,
            options: options
        ) { [weak self] image, _ in
            guard let self, self.assetIdentifier == identifier else {
                return
            }
            self.imageView.image = image
        }
    }

    /// `order` 非 nil 表示选中，值是第几张（从 1 起）。
    func setSelection(order: Int?, animated: Bool) {
        guard order != selectionOrder else {
            return
        }
        let becameSelected = selectionOrder == nil && order != nil
        selectionOrder = order
        applySelection()
        guard animated, becameSelected, !UIAccessibility.isReduceMotionEnabled else {
            return
        }
        // 勾上时轻轻弹一下，和系统相册的选中反馈一致。
        badgeView.transform = CGAffineTransform(scaleX: 0.7, y: 0.7)
        UIView.animate(
            withDuration: 0.3,
            delay: 0,
            usingSpringWithDamping: 0.55,
            initialSpringVelocity: 0,
            options: [.allowUserInteraction, .beginFromCurrentState],
            animations: {
                self.badgeView.transform = .identity
            }
        )
    }

    private func applySelection() {
        let selected = selectionOrder != nil
        badgeView.isHidden = !selected
        badgeView.backgroundColor = AppAgentAppearance.accent
        badgeLabel.text = selectionOrder.map(String.init)
        dimView.isHidden = !selected
        accessibilityLabel = selected ? "照片，已选第 \(selectionOrder ?? 0) 张" : "照片"
        if selected {
            accessibilityTraits.insert(.selected)
        } else {
            accessibilityTraits.remove(.selected)
        }
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        cancelImageRequest()
        assetIdentifier = nil
        imageView.image = nil
        badgeView.transform = .identity
        selectionOrder = nil
        applySelection()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        imageView.frame = contentView.bounds
        dimView.frame = contentView.bounds
        let side = Self.badgeSide
        badgeView.bounds = CGRect(x: 0, y: 0, width: side, height: side)
        badgeView.center = CGPoint(
            x: contentView.bounds.maxX - Self.badgeInset - side / 2,
            y: Self.badgeInset + side / 2
        )
        badgeLabel.frame = badgeView.bounds
        updateBorder()
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        updateBorder()
        applySelection()
    }

    override var isHighlighted: Bool {
        didSet {
            contentView.alpha = isHighlighted ? 0.6 : 1
        }
    }

    private func updateBorder() {
        contentView.layer.borderWidth = 1 / max(1, traitCollection.displayScale)
        contentView.layer.borderColor = AppAgentAppearance.inputBarBorder.resolvedColor(with: traitCollection).cgColor
    }

    private func cancelImageRequest() {
        if let requestID {
            imageManager?.cancelImageRequest(requestID)
        }
        requestID = nil
    }
}

// MARK: - Thumbnail

/// 一个附件的方形缩略图：图片铺满裁切，文件显示文档图标 + 文件名。
/// `onRemove` 非 nil 时右上角压一个叉（附件条用）；气泡里只展示，不带叉。
final class AppAgentAttachmentThumbnailView: UIView {
    static let side: CGFloat = 72
    /// 叉的圆心落在缩略图右上角，一半露在外面，所以整格要比缩略图大出这么一圈。
    static let removeOverhang: CGFloat = 7
    private static let removeButtonSide: CGFloat = removeOverhang * 2 + 6

    let attachment: AIAgentMessage.Attachment
    private let contentBox = UIButton(type: .custom)
    private let imageView = UIImageView()
    private let fileIconView = UIImageView()
    private let fileNameLabel = UILabel()
    let removeButton = UIButton(type: .custom)

    var onRemove: ((String) -> Void)? {
        didSet {
            removeButton.isHidden = onRemove == nil
        }
    }

    /// 带叉时整格的尺寸（缩略图 + 右上角外伸）。
    static var removableSize: CGSize {
        CGSize(width: side + removeOverhang, height: side + removeOverhang)
    }

    init(attachment: AIAgentMessage.Attachment, allowsPreview: Bool) {
        self.attachment = attachment
        super.init(frame: .zero)

        contentBox.layer.cornerRadius = 10
        contentBox.clipsToBounds = true
        contentBox.backgroundColor = AppAgentAppearance.attachmentTileBackground
        addSubview(contentBox)

        let canPreview = allowsPreview && attachment.image != nil && attachment.kind == .image
        contentBox.isUserInteractionEnabled = canPreview
        contentBox.isAccessibilityElement = canPreview
        if canPreview {
            contentBox.accessibilityLabel = "查看图片 " + attachment.name
            contentBox.addTarget(self, action: #selector(openImage), for: .touchUpInside)
        }

        switch attachment.kind {
        case .image:
            imageView.contentMode = .scaleAspectFill
            imageView.image = AppAgentAttachmentImageCache.shared.thumbnail(for: attachment)
            contentBox.addSubview(imageView)
            accessibilityLabel = "图片"
        case .file:
            fileIconView.image = UIImage(
                systemName: "doc.text",
                withConfiguration: UIImage.SymbolConfiguration(pointSize: 22, weight: .regular)
            )
            fileIconView.tintColor = AppAgentAppearance.icon
            fileIconView.contentMode = .center
            fileNameLabel.text = attachment.name
            fileNameLabel.font = .systemFont(ofSize: 10)
            fileNameLabel.textColor = AppAgentAppearance.secondaryText
            fileNameLabel.textAlignment = .center
            fileNameLabel.numberOfLines = 2
            fileNameLabel.lineBreakMode = .byTruncatingMiddle
            contentBox.addSubview(fileIconView)
            contentBox.addSubview(fileNameLabel)
            accessibilityLabel = "文件 \(attachment.name)"
        }
        isAccessibilityElement = !canPreview

        removeButton.setImage(
            UIImage(
                systemName: "xmark.circle.fill",
                withConfiguration: UIImage.SymbolConfiguration(pointSize: 16, weight: .semibold)
            ),
            for: .normal
        )
        removeButton.tintColor = UIColor.black.withAlphaComponent(0.65)
        removeButton.backgroundColor = .white
        removeButton.layer.cornerRadius = Self.removeButtonSide / 2
        removeButton.accessibilityLabel = "移除"
        removeButton.bo_hitAreaOutsets = UIEdgeInsets(top: 6, left: 6, bottom: 6, right: 6)
        removeButton.addTarget(self, action: #selector(removeTapped), for: .touchUpInside)
        removeButton.isHidden = true
        addSubview(removeButton)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let side = Self.side
        let top = removeButton.isHidden ? 0 : Self.removeOverhang
        contentBox.frame = CGRect(x: 0, y: top, width: side, height: side)
        imageView.frame = contentBox.bounds
        fileIconView.frame = CGRect(x: 0, y: 8, width: side, height: 28)
        fileNameLabel.frame = CGRect(x: 4, y: 38, width: side - 8, height: side - 42)
        let buttonSide = Self.removeButtonSide
        removeButton.frame = CGRect(
            x: contentBox.frame.maxX - buttonSide / 2 - 3,
            y: contentBox.frame.minY - buttonSide / 2 + 3,
            width: buttonSide,
            height: buttonSide
        )
    }

    @objc private func openImage() {
        guard let base64 = attachment.image?.base64, let data = Data(base64Encoded: base64),
              let image = UIImage(data: data) else {
            return
        }
        presentChatAttachment(ChatImagePreview(image: image, sourceView: contentBox))
    }

    @objc private func removeTapped() {
        onRemove?(attachment.id)
    }
}

// MARK: - Strip

/// 一排缩略图，横向放不下时可以左右滑。附件条与用户气泡共用：
/// 附件条左对齐、带叉；气泡右对齐（贴着用户气泡）、不带叉。
final class AppAgentAttachmentStripView: UIScrollView {
    static let spacing: CGFloat = 8

    /// 非 nil 表示可移除（附件条），缩略图右上角显示叉。
    var onRemove: ((String) -> Void)?
    /// 点最后那个加号格（附件条用）。
    var onAdd: (() -> Void)?
    /// 是否在缩略图右边显示加号格；图片选满后由输入栏关掉。
    var showsAddButton = false {
        didSet {
            addButton.isHidden = !showsAddButton
            setNeedsLayout()
        }
    }
    var alignsTrailing = false
    /// 首尾留白：气泡里与用户气泡的右边距对齐。
    var horizontalInset: CGFloat = 0

    private(set) var thumbnails: [AppAgentAttachmentThumbnailView] = []
    let addButton = UIButton(type: .custom)

    override init(frame: CGRect) {
        super.init(frame: frame)
        showsHorizontalScrollIndicator = false
        showsVerticalScrollIndicator = false
        alwaysBounceHorizontal = false
        clipsToBounds = true

        addButton.setImage(
            UIImage(
                systemName: "plus",
                withConfiguration: UIImage.SymbolConfiguration(pointSize: 22, weight: .light)
            ),
            for: .normal
        )
        addButton.tintColor = AppAgentAppearance.secondaryText
        addButton.backgroundColor = AppAgentAppearance.attachmentTileBackground
        addButton.layer.cornerRadius = 10
        addButton.accessibilityLabel = "添加图片"
        addButton.addTarget(self, action: #selector(addTapped), for: .touchUpInside)
        addButton.isHidden = true
        addSubview(addButton)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    /// 高度：可移除时要把叉的外伸算进去。
    var preferredHeight: CGFloat {
        onRemove == nil ? AppAgentAttachmentThumbnailView.side : AppAgentAttachmentThumbnailView.removableSize.height
    }

    override var intrinsicContentSize: CGSize {
        CGSize(width: UIView.noIntrinsicMetric, height: thumbnails.isEmpty ? 0 : preferredHeight)
    }

    @objc private func addTapped() {
        onAdd?()
    }

    func setAttachments(_ attachments: [AIAgentMessage.Attachment]) {
        let ids = attachments.map(\.id)
        guard ids != thumbnails.map(\.attachment.id) else {
            return
        }
        for view in thumbnails {
            view.removeFromSuperview()
        }
        thumbnails = attachments.map { attachment in
            let view = AppAgentAttachmentThumbnailView(attachment: attachment, allowsPreview: onRemove == nil)
            view.onRemove = onRemove
            addSubview(view)
            return view
        }
        invalidateIntrinsicContentSize()
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let removable = onRemove != nil
        let size = removable
            ? AppAgentAttachmentThumbnailView.removableSize
            : CGSize(width: AppAgentAttachmentThumbnailView.side, height: AppAgentAttachmentThumbnailView.side)
        let showsAdd = showsAddButton && !thumbnails.isEmpty
        let count = CGFloat(thumbnails.count + (showsAdd ? 1 : 0))
        let contentWidth = count > 0 ? count * size.width + (count - 1) * Self.spacing : 0
        let startX = alignsTrailing
            ? max(horizontalInset, bounds.width - horizontalInset - contentWidth)
            : horizontalInset
        for (index, view) in thumbnails.enumerated() {
            let x = startX + CGFloat(index) * (size.width + Self.spacing)
            view.frame = CGRect(origin: CGPoint(x: x, y: 0), size: size)
        }
        // 加号格与缩略图本体对齐（不含叉的外伸），排在最后一张右边。
        addButton.isHidden = !showsAdd
        if showsAdd {
            let side = AppAgentAttachmentThumbnailView.side
            let x = startX + CGFloat(thumbnails.count) * (size.width + Self.spacing)
            addButton.frame = CGRect(x: x, y: size.height - side, width: side, height: side)
        }
        let newContentSize = CGSize(
            width: max(contentWidth + horizontalInset * 2, bounds.width),
            height: bounds.height
        )
        if contentSize != newContentSize {
            contentSize = newContentSize
        }
    }
}

// MARK: - Image cache

/// 图片附件缩略图缓存：消息里存的是发给模型的整张 JPEG（base64），列表滚动时不能每次都整张解码。
/// 按附件 id 缓存一张小图；id 随附件落盘，跨重建、跨重启都稳定。
@MainActor
final class AppAgentAttachmentImageCache {
    static let shared = AppAgentAttachmentImageCache()
    private static let thumbnailPixelSize = 240

    private let cache = NSCache<NSString, UIImage>()

    init() {
        cache.countLimit = 64
    }

    func store(_ image: UIImage, for id: String) {
        cache.setObject(image, forKey: id as NSString)
    }

    func thumbnail(for attachment: AIAgentMessage.Attachment) -> UIImage? {
        if let cached = cache.object(forKey: attachment.id as NSString) {
            return cached
        }
        guard let base64 = attachment.image?.base64,
              let data = Data(base64Encoded: base64),
              let image = Self.downsample(data, maxPixelSize: Self.thumbnailPixelSize) else {
            return nil
        }
        store(image, for: attachment.id)
        return image
    }

    static func downsample(_ data: Data, maxPixelSize: Int) -> UIImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else {
            return nil
        }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return nil
        }
        return UIImage(cgImage: image)
    }
}
#endif
