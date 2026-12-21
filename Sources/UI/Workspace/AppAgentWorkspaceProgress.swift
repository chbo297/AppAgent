#if canImport(UIKit)
import UIKit

/// One passive overlay above the entire canvas, independent of the document and native slots.
@MainActor
final class AppAgentWorkspaceProgressView: UIView {
    private let dot = UIView()
    private let title = UILabel()
    private let detail = UILabel()
    private var summary: ToolActivitySummary?

    init() {
        super.init(frame: .zero)
        isUserInteractionEnabled = false
        isAccessibilityElement = true
        accessibilityIdentifier = "appagent.workspace.progress"
        isHidden = true
        backgroundColor = UIColor(red: 31 / 255, green: 39 / 255, blue: 50 / 255, alpha: 0.94)
        layer.cornerRadius = 14
        layer.shadowColor = UIColor.black.cgColor
        layer.shadowOpacity = 0.16
        layer.shadowRadius = 5
        layer.shadowOffset = CGSize(width: 0, height: 2)

        dot.backgroundColor = UIColor(red: 141 / 255, green: 227 / 255, blue: 188 / 255, alpha: 1)
        dot.layer.cornerRadius = 3
        title.font = UIFontMetrics(forTextStyle: .caption1).scaledFont(for: .systemFont(ofSize: 12, weight: .semibold))
        title.adjustsFontForContentSizeCategory = true
        title.textColor = .white
        detail.font = UIFontMetrics(forTextStyle: .footnote).scaledFont(for: .systemFont(ofSize: 13))
        detail.adjustsFontForContentSizeCategory = true
        detail.textColor = UIColor(red: 224 / 255, green: 230 / 255, blue: 236 / 255, alpha: 1)
        detail.numberOfLines = 2
        addSubview(dot)
        addSubview(title)
        addSubview(detail)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is unavailable")
    }

    func display(_ next: ToolActivitySummary?) {
        guard summary != next else {
            return
        }
        summary = next
        isHidden = next == nil
        title.text = next?.title
        detail.text = next?.details.joined(separator: "\n")
        accessibilityLabel = next.map {
            ([$0.title] + $0.details).joined(separator: " ")
        }
        superview?.setNeedsLayout()
    }

    func place(in safeArea: CGRect, avoiding obstacles: [CGRect]) {
        guard let summary, safeArea.width > 60, safeArea.height > 20 else {
            return
        }
        let safe = safeArea.insetBy(dx: 10, dy: 10)
        let width = min(256, ceil(safeArea.width * 0.62))
        let headingHeight = ceil(title.font.lineHeight)
        let bodyHeight = summary.details.isEmpty ? 0 : ceil(detail.sizeThatFits(
            CGSize(width: width - 24, height: .greatestFiniteMagnitude)
        ).height) + 2
        var box = CGRect(x: safe.maxX - width, y: safe.minY, width: width, height: headingHeight + 16 + bodyHeight)
        for obstacle in obstacles.sorted(by: {
            $0.minY < $1.minY
        }) where box.intersects(obstacle) {
            if obstacle.maxY + 8 + box.height <= safe.maxY {
                box.origin.y = obstacle.maxY + 8
            } else {
                box.origin.x = max(safe.minX, obstacle.minX - width - 8)
                box.size.height = headingHeight + 16
            }
        }
        frame = box
        dot.frame = CGRect(x: 12, y: 8 + (headingHeight - 6) / 2, width: 6, height: 6)
        title.frame = CGRect(x: 24, y: 8, width: width - 36, height: headingHeight)
        detail.frame = CGRect(x: 12, y: 10 + headingHeight, width: width - 24,
                              height: max(0, box.height - headingHeight - 18))
    }
}
#endif
