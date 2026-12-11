#if canImport(UIKit)
import UIKit

/// Full-screen viewer shared by sent photos and images delivered in a reply.
final class ChatImagePreview: UIViewController, UIScrollViewDelegate {
    private let scrollView = UIScrollView()
    private let imageView: UIImageView
    private let fileURL: URL?

    init(image: UIImage, sourceView: UIView?, fileURL: URL? = nil) {
        imageView = UIImageView(image: image)
        self.fileURL = fileURL
        super.init(nibName: nil, bundle: nil)
        modalPresentationStyle = .fullScreen
        modalTransitionStyle = .crossDissolve
        #if !targetEnvironment(macCatalyst) && compiler(>=6.0)
        if #available(iOS 18.0, *), let sourceView, !UIAccessibility.isReduceMotionEnabled {
            let options = UIViewController.Transition.ZoomOptions()
            options.alignmentRectProvider = { [weak self] _ in
                guard let self else {
                    return nil
                }
                return self.imageView.convert(self.imageView.bounds, to: self.view)
            }
            options.interactiveDismissShouldBegin = { _ in
                false
            }
            preferredTransition = .zoom(options: options) { [weak sourceView] _ in
                sourceView
            }
        }
        #endif
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var supportedInterfaceOrientations: UIInterfaceOrientationMask {
        appAgentOrientationOwner?.orientationMaskOverride ?? super.supportedInterfaceOrientations
    }

    override var shouldAutorotate: Bool {
        appAgentOrientationOwner?.autorotationOverride ?? super.shouldAutorotate
    }

    override var prefersStatusBarHidden: Bool {
        true
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        scrollView.delegate = self
        scrollView.maximumZoomScale = 6
        scrollView.contentInsetAdjustmentBehavior = .never
        scrollView.showsHorizontalScrollIndicator = false
        scrollView.showsVerticalScrollIndicator = false
        view.addSubview(scrollView)
        imageView.contentMode = .scaleAspectFit
        scrollView.addSubview(imageView)
        scrollView.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(close)))

        let safe = view.safeAreaLayoutGuide
        let closeButton = button(symbol: "xmark", compact: true, label: "关闭", action: #selector(close))
        closeButton.leadingAnchor.constraint(equalTo: safe.leadingAnchor, constant: 8).isActive = true
        if fileURL != nil {
            let shareButton = button(symbol: "square.and.arrow.up", label: "分享原图", action: #selector(share(_:)))
            shareButton.trailingAnchor.constraint(equalTo: safe.trailingAnchor, constant: -8).isActive = true
        }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let size = view.bounds.size
        guard scrollView.bounds.size != size, let image = imageView.image else {
            return
        }
        scrollView.frame = view.bounds
        scrollView.zoomScale = 1
        let fit = min(size.width / image.size.width, size.height / image.size.height)
        imageView.frame = CGRect(x: 0, y: 0, width: image.size.width * fit, height: image.size.height * fit)
        scrollView.contentSize = imageView.bounds.size
        scrollViewDidZoom(scrollView)
        scrollView.contentOffset = CGPoint(x: -scrollView.contentInset.left, y: -scrollView.contentInset.top)
    }

    func viewForZooming(in scrollView: UIScrollView) -> UIView? {
        imageView
    }

    func scrollViewDidZoom(_ scrollView: UIScrollView) {
        let horizontal = max(0, (scrollView.bounds.width - imageView.frame.width) / 2)
        let vertical = max(0, (scrollView.bounds.height - imageView.frame.height) / 2)
        scrollView.contentInset = UIEdgeInsets(top: vertical, left: horizontal, bottom: vertical, right: horizontal)
    }

    private func button(symbol: String, compact: Bool = false, label: String, action: Selector) -> UIButton {
        var style = UIButton.Configuration.plain()
        style.image = UIImage(systemName: symbol)
        style.baseForegroundColor = .white
        style.contentInsets = .zero
        style.cornerStyle = .capsule
        style.background.backgroundColor = UIColor.black.withAlphaComponent(0.55)
        if compact {
            style.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(pointSize: 13, weight: .semibold)
            style.background.backgroundInsets = NSDirectionalEdgeInsets(top: 7, leading: 7, bottom: 7, trailing: 7)
        }
        let button = UIButton(configuration: style)
        button.accessibilityLabel = label
        button.addTarget(self, action: action, for: .touchUpInside)
        button.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(button)
        NSLayoutConstraint.activate([
            button.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 4),
            button.widthAnchor.constraint(equalToConstant: 44),
            button.heightAnchor.constraint(equalToConstant: 44)
        ])
        return button
    }

    @objc private func close() {
        dismiss(animated: true)
    }

    @objc private func share(_ sender: UIButton) {
        guard let fileURL else {
            return
        }
        let share = UIActivityViewController(activityItems: [fileURL], applicationActivities: nil)
        share.popoverPresentationController?.sourceView = sender
        share.popoverPresentationController?.sourceRect = sender.bounds
        present(share, animated: true)
    }
}

extension UIView {
    func presentChatAttachment(_ controller: UIViewController) {
        guard var presenter = window?.rootViewController else {
            return
        }
        while let presented = presenter.presentedViewController {
            presenter = presented
        }
        guard !presenter.isBeingDismissed, !presenter.isBeingPresented else {
            return
        }
        presenter.present(controller, animated: true)
    }
}
#endif
