//
//  AppAgentAttachmentPicker.swift
//  AppAgentUI
//
//  加号面板固定行三项能力背后的系统选择器：
//   - 拍照：系统相机（UIImagePickerController），宿主 Info.plist 需有 NSCameraUsageDescription，没有就提示不可用；
//   - 图片：PHPicker（独立进程，只拿用户选中的那几张，不需要相册权限，也不用加 Info.plist 文案）；
//   - 文件：系统文件选择器，以副本方式打开，再拷进 agent 工作区；
//   - 面板里的最近照片：只在 App 已有相册权限时读，SDK 从不申请权限。
//

#if canImport(UIKit)
import Photos
import PhotosUI
import UIKit
import UniformTypeIdentifiers

/// 加号面板里的一个相册：「所有照片」或系统相册（个人收藏、截屏、自拍…）/ 用户自建相册。
/// 在后台读出、交回主线程用；`PHAsset` 是不可变的模型对象，跨线程只读是安全的。
struct AppAgentPhotoAlbum: Equatable, @unchecked Sendable {
    static let allPhotosTitle = "所有照片"

    /// `PHAssetCollection.localIdentifier`；nil 表示「所有照片」。
    let collectionID: String?
    let title: String
    let count: Int
    /// 列表里当封面的那张（最新的一张）。
    let coverAsset: PHAsset?
}

/// 面板里照片与相册的数据源。只读已有授权（含「有限访问」），未授权 / 未决定都返回 nil，不弹权限框。
/// 不限张数：`PHFetchResult` 按需取对象，格子只在显示时请求缩略图，整个相册也不会一次读进内存。
@MainActor
enum AppAgentRecentPhotos {
    /// 列表里展示的系统相册，按「照片」App 的顺序。视频、已隐藏、最近删除这类不放。
    nonisolated private static let smartAlbumSubtypes: [PHAssetCollectionSubtype] = [
        .smartAlbumFavorites,
        .smartAlbumRecentlyAdded,
        .smartAlbumScreenshots,
        .smartAlbumSelfPortraits,
        .smartAlbumDepthEffect,
        .smartAlbumLivePhotos,
        .smartAlbumPanoramas,
        .smartAlbumBursts
    ]

    nonisolated static var isAuthorized: Bool {
        let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        return status == .authorized || status == .limited
    }

    /// 某个相册里的照片，新的在前；`collectionID` 为 nil 是所有照片。相册已不存在时返回 nil。
    static func fetchPhotos(in collectionID: String?) -> PHFetchResult<PHAsset>? {
        guard isAuthorized else {
            return nil
        }
        let options = photoOptions()
        guard let collectionID else {
            return PHAsset.fetchAssets(with: .image, options: options)
        }
        guard let collection = PHAssetCollection.fetchAssetCollections(
            withLocalIdentifiers: [collectionID],
            options: nil
        ).firstObject else {
            return nil
        }
        return PHAsset.fetchAssets(in: collection, options: options)
    }

    /// 在后台读相册列表，读完回到主线程交回；没有相册权限交回空列表。
    /// 读计数要逐个相册查询，相册多、照片多时要几百毫秒，放在主线程上点下拉会卡住。
    nonisolated static func loadAlbums(completion: @escaping @MainActor ([AppAgentPhotoAlbum]) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            let albums = fetchAlbums() ?? []
            DispatchQueue.main.async {
                completion(albums)
            }
        }
    }

    /// 相册列表：「所有照片」在最前，然后是系统相册、用户相册；没有照片的相册不列。
    /// 只读计数和第一张，不会把照片读进内存。同步执行，调用方放在后台线程。
    nonisolated static func fetchAlbums() -> [AppAgentPhotoAlbum]? {
        guard isAuthorized else {
            return nil
        }
        let all = PHAsset.fetchAssets(with: .image, options: photoOptions())
        var albums = [
            AppAgentPhotoAlbum(collectionID: nil, title: AppAgentPhotoAlbum.allPhotosTitle, count: all.count, coverAsset: all.firstObject)
        ]
        var collections: [PHAssetCollection] = []
        for subtype in smartAlbumSubtypes {
            if let collection = PHAssetCollection.fetchAssetCollections(with: .smartAlbum, subtype: subtype, options: nil).firstObject {
                collections.append(collection)
            }
        }
        PHAssetCollection.fetchAssetCollections(with: .album, subtype: .any, options: nil).enumerateObjects { collection, _, _ in
            collections.append(collection)
        }
        for collection in collections {
            let photos = PHAsset.fetchAssets(in: collection, options: photoOptions())
            guard photos.count > 0 else {
                continue
            }
            albums.append(AppAgentPhotoAlbum(
                collectionID: collection.localIdentifier,
                title: collection.localizedTitle ?? "",
                count: photos.count,
                coverAsset: photos.firstObject
            ))
        }
        return albums
    }

    nonisolated private static func photoOptions() -> PHFetchOptions {
        let options = PHFetchOptions()
        options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
        options.predicate = NSPredicate(format: "mediaType == %d", PHAssetMediaType.image.rawValue)
        return options
    }
}

@MainActor
final class AppAgentAttachmentPicker: NSObject {
    weak var presenter: UIViewController?
    /// 文件附件落到哪个工作区；由控制器按当前 agent 的文件资源给出。
    var workspaceRoot: () -> URL? = {
        nil
    }
    var onPicked: (([AIAgentMessage.Attachment]) -> Void)?
    var onError: ((String) -> Void)?

    func present(_ source: AppAgentInputBarAttachmentSource, remainingImageSlots: Int) {
        guard let presenter, presenter.presentedViewController == nil else {
            return
        }
        switch source {
        case .camera:
            guard remainingImageSlots > 0 else {
                onError?("最多只能选 \(AppAgentInputBar.maximumImageAttachmentCount) 张图片。")
                return
            }
            // 没有相机（模拟器）或宿主没写相机权限说明（直接调用会崩溃）都不打开。
            guard UIImagePickerController.isSourceTypeAvailable(.camera) else {
                onError?("当前设备没有可用的相机。")
                return
            }
            guard Self.hasCameraUsageDescription else {
                onError?("拍照不可用：App 未配置相机权限说明。")
                return
            }
            let picker = UIImagePickerController()
            picker.sourceType = .camera
            picker.mediaTypes = [UTType.image.identifier]
            picker.delegate = self
            presenter.present(picker, animated: true)
        case .photoLibrary:
            guard remainingImageSlots > 0 else {
                onError?("最多只能选 \(AppAgentInputBar.maximumImageAttachmentCount) 张图片。")
                return
            }
            var configuration = PHPickerConfiguration()
            configuration.filter = .images
            configuration.selectionLimit = remainingImageSlots
            let picker = PHPickerViewController(configuration: configuration)
            picker.delegate = self
            presenter.present(picker, animated: true)
        case .file:
            let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.item], asCopy: true)
            picker.allowsMultipleSelection = false
            picker.delegate = self
            presenter.present(picker, animated: true)
        }
    }

    /// 面板里勾选了一张最近照片：按 id 读原图，走和相册选择器同一套压缩，造好的附件交给 `completion`
    /// （读失败时为 nil，已提示）。不经 `onPicked`：调用方要把照片和附件对上，才能在取消勾选时移除它。
    func loadRecentPhoto(
        localIdentifier: String,
        completion: @escaping @MainActor (AIAgentMessage.Attachment?) -> Void
    ) {
        guard let asset = PHAsset.fetchAssets(withLocalIdentifiers: [localIdentifier], options: nil).firstObject else {
            onError?("这张照片读取失败。")
            completion(nil)
            return
        }
        let name = PHAssetResource.assetResources(for: asset).first.map { resource in
            (resource.originalFilename as NSString).deletingPathExtension + ".jpg"
        } ?? "image.jpg"
        Task {
            let data = await Self.loadImageData(from: asset)
            let attachment = await makeImageAttachment(from: data, name: name)
            if attachment == nil {
                onError?("这张照片读取失败。")
            }
            completion(attachment)
        }
    }

    /// nonisolated：PhotoKit 不保证在主线程回调，闭包不能继承主 actor 隔离。
    private nonisolated static func loadImageData(from asset: PHAsset) async -> Data? {
        let options = PHImageRequestOptions()
        options.deliveryMode = .highQualityFormat
        options.isNetworkAccessAllowed = true
        options.version = .current
        return await withCheckedContinuation { continuation in
            PHImageManager.default().requestImageDataAndOrientation(for: asset, options: options) { data, _, _, _ in
                continuation.resume(returning: data)
            }
        }
    }

    /// 缩放压缩（后台）→ 造附件；缩略图先放进缓存：附件条与气泡都按 id 取，不必再从 base64 解一遍。
    private func makeImageAttachment(from data: Data?, name: String) async -> AIAgentMessage.Attachment? {
        guard let data else {
            return nil
        }
        let prepared = await Task.detached(priority: .userInitiated) {
            AttachmentImageProcessing.prepareAttachment(from: data, name: name)
        }.value
        guard let (attachment, bytes) = prepared else {
            return nil
        }
        if let thumbnail = AppAgentAttachmentImageCache.downsample(bytes, maxPixelSize: 240) {
            AppAgentAttachmentImageCache.shared.store(thumbnail, for: attachment.id)
        }
        return attachment
    }

    /// 读图 → 缩放压缩（后台）→ 造附件，保持用户选择的顺序；读失败的那张跳过并提示。
    private func loadImages(from providers: [NSItemProvider]) async {
        var attachments: [AIAgentMessage.Attachment] = []
        var failedCount = 0
        for provider in providers {
            let data = await Self.loadImageData(from: provider)
            let name = provider.suggestedName.map { name in
                name + ".jpg"
            } ?? "image.jpg"
            guard let attachment = await makeImageAttachment(from: data, name: name) else {
                failedCount += 1
                continue
            }
            attachments.append(attachment)
        }
        if !attachments.isEmpty {
            onPicked?(attachments)
        }
        if failedCount > 0 {
            onError?("有 \(failedCount) 张图片读取失败，已跳过。")
        }
    }

    private static func loadImageData(from provider: NSItemProvider) async -> Data? {
        let type = provider.registeredTypeIdentifiers.contains(UTType.png.identifier) ? UTType.png.identifier : UTType.image.identifier
        guard provider.hasItemConformingToTypeIdentifier(type) else {
            return nil
        }
        return await withCheckedContinuation { continuation in
            provider.loadDataRepresentation(forTypeIdentifier: type) { data, _ in
                continuation.resume(returning: data)
            }
        }
    }

    private func stageFile(at url: URL) async {
        guard let root = workspaceRoot() else {
            onError?(AttachmentFileStaging.StagingError.unreadable.localizedDescription)
            return
        }
        let result = await Task.detached(priority: .userInitiated) {
            Result {
                try AttachmentFileStaging.stage(fileAt: url, workspaceRoot: root)
            }
        }.value
        switch result {
        case .success(let attachment):
            onPicked?([attachment])
        case .failure(let error):
            onError?(error.localizedDescription)
        }
    }
}

extension AppAgentAttachmentPicker: PHPickerViewControllerDelegate {
    func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
        picker.dismiss(animated: true)
        let providers = results.map(\.itemProvider)
        guard !providers.isEmpty else {
            return
        }
        Task {
            await loadImages(from: providers)
        }
    }
}

extension AppAgentAttachmentPicker: UIImagePickerControllerDelegate, UINavigationControllerDelegate {
    static var hasCameraUsageDescription: Bool {
        let text = Bundle.main.object(forInfoDictionaryKey: "NSCameraUsageDescription") as? String
        return !(text?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
    }

    /// 拍完：取原图，走和相册同一套缩放压缩（长边 1568、JPEG），再放回输入栏。
    func imagePickerController(
        _ picker: UIImagePickerController,
        didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]
    ) {
        picker.dismiss(animated: true)
        guard let image = info[.originalImage] as? UIImage, let data = image.jpegData(compressionQuality: 0.95) else {
            onError?("这张照片读取失败。")
            return
        }
        Task {
            guard let attachment = await makeImageAttachment(from: data, name: "photo.jpg") else {
                onError?("这张照片读取失败。")
                return
            }
            onPicked?([attachment])
        }
    }

    func imagePickerControllerDidCancel(_ picker: UIImagePickerController) {
        picker.dismiss(animated: true)
    }
}

extension AppAgentAttachmentPicker: UIDocumentPickerDelegate {
    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        guard let url = urls.first else {
            return
        }
        Task {
            await stageFile(at: url)
        }
    }
}
#endif
