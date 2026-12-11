#if canImport(UIKit)
import ImageIO
import UIKit

/// Each card keeps a stable height while its thumbnail is decoded off the main thread.
@MainActor
final class ChatFileCard: UIButton {
    let file: ChatFile
    private let isImage: Bool
    private var thumbnailTask: Task<Void, Never>?
    private static let thumbnails = NSCache<NSUUID, UIImage>()

    init(file: ChatFile) {
        self.file = file
        self.isImage = file.mediaType.hasPrefix("image/")
        super.init(frame: .zero)
        var style = UIButton.Configuration.tinted()
        style.title = file.name
        style.subtitle = ByteCountFormatter.string(fromByteCount: file.byteCount, countStyle: .file)
        style.image = UIImage(systemName: isImage ? "photo" : "doc")
        style.imagePadding = 10
        style.imagePlacement = isImage ? .top : .leading
        style.titleLineBreakMode = .byTruncatingMiddle
        style.cornerStyle = .medium
        configuration = style
        contentHorizontalAlignment = .leading
        accessibilityLabel = file.name
        accessibilityHint = isImage ? "全屏查看图片" : "分享文件"
        heightAnchor.constraint(equalToConstant: isImage ? 160 : 62).isActive = true
        addTarget(self, action: #selector(openFile), for: .touchUpInside)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        thumbnailTask?.cancel()
        guard window != nil, isImage else {
            return
        }
        if let cached = Self.thumbnails.object(forKey: file.id as NSUUID) {
            configuration?.image = cached
            return
        }
        thumbnailTask = Task { [weak self, file] in
            let thumbnail = await Task.detached(priority: .utility) { () -> CGImage? in
                guard let url = try? file.localURL(),
                      let source = CGImageSourceCreateWithURL(url as CFURL, nil) else {
                    return nil
                }
                let options: [CFString: Any] = [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceThumbnailMaxPixelSize: 324
                ]
                return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
            }.value
            guard !Task.isCancelled, let thumbnail else {
                return
            }
            let scale = CGFloat(max(thumbnail.width, thumbnail.height)) / 108
            let image = UIImage(cgImage: thumbnail, scale: scale, orientation: .up)
                .withRenderingMode(.alwaysOriginal)
            Self.thumbnails.totalCostLimit = 12 * 1024 * 1024
            Self.thumbnails.setObject(image, forKey: file.id as NSUUID,
                                      cost: thumbnail.bytesPerRow * thumbnail.height)
            self?.configuration?.image = image
        }
    }

    @objc private func openFile() {
        presentChatAttachment(destinationController())
    }

    func destinationController() -> UIViewController {
        guard let url = try? file.localURL() else {
            let alert = UIAlertController(title: "文件已不可用", message: file.name, preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: "好", style: .default))
            return alert
        }
        if isImage, let image = UIImage(contentsOfFile: url.path) {
            return ChatImagePreview(image: image, sourceView: imageView, fileURL: url)
        }
        let share = UIActivityViewController(activityItems: [url], applicationActivities: nil)
        share.popoverPresentationController?.sourceView = self
        share.popoverPresentationController?.sourceRect = bounds
        return share
    }
}
#endif
