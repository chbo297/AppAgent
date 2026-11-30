#if canImport(UIKit)
import UIKit

/// 菜单几何与命中。index 0 始终是固定的小球行，其他索引按离小球从近到远排列。
/// 超出可用高度时只缩短操作列表的视口，不缩小行高或丢弃入口。
struct AppAgentQuickActionsLayout: Equatable {
    static let rowHeight: CGFloat = AppAgentInputBarMetrics.menuButtonSide
    static let contentInset: CGFloat = 6
    static let screenMargin: CGFloat = 8
    static let arrowSlotWidth: CGFloat = 44
    static let verticalSlop: CGFloat = 16
    static let horizontalSlop: CGFloat = 32

    let anchorFrame: CGRect
    let cardFrame: CGRect
    let opensLeft: Bool
    let growsUpward: Bool
    let itemCount: Int
    let visibleRowCount: Int

    var cornerRadius: CGFloat {
        Self.rowHeight / 2 + Self.contentInset
    }

    static func cardHeight(itemCount: Int) -> CGFloat {
        contentInset * 2 + rowHeight * CGFloat(itemCount)
    }

    static func minimumWidth() -> CGFloat {
        contentInset * 2 + rowHeight + arrowSlotWidth
    }

    static func make(
        anchorFrame: CGRect,
        width: CGFloat,
        itemCount: Int,
        bounds: CGRect,
        safeAreaInsets: UIEdgeInsets
    ) -> AppAgentQuickActionsLayout {
        let opensLeft = anchorFrame.midX > bounds.midX
        let availableWidth = opensLeft
            ? anchorFrame.maxX + contentInset - (bounds.minX + safeAreaInsets.left + screenMargin)
            : bounds.maxX - safeAreaInsets.right - screenMargin - (anchorFrame.minX - contentInset)
        let cardWidth = min(max(width, minimumWidth()), max(0, availableWidth))
        let x = opensLeft ? anchorFrame.maxX + contentInset - cardWidth : anchorFrame.minX - contentInset

        let minY = bounds.minY + safeAreaInsets.top + screenMargin
        let maxY = bounds.maxY - screenMargin
        let top = anchorFrame.midY - rowHeight / 2 - contentInset
        let bottom = anchorFrame.midY + rowHeight / 2 + contentInset
        let above = max(0, bottom - minY)
        let below = max(0, maxY - top)
        let growsUpward = cardHeight(itemCount: itemCount) <= above || above >= below
        let availableHeight = growsUpward ? above : below
        let capacity = max(1, Int((availableHeight - contentInset * 2) / rowHeight))
        let visibleRows = min(itemCount, capacity)
        let height = cardHeight(itemCount: visibleRows)
        return AppAgentQuickActionsLayout(
            anchorFrame: anchorFrame,
            cardFrame: CGRect(x: x, y: growsUpward ? bottom - height : top, width: cardWidth, height: height),
            opensLeft: opensLeft,
            growsUpward: growsUpward,
            itemCount: itemCount,
            visibleRowCount: visibleRows
        )
    }

    /// 操作列表的视口（面板坐标系），不包含固定的小球行。
    var listFrame: CGRect {
        let height = CGFloat(max(0, visibleRowCount - 1)) * Self.rowHeight
        return CGRect(
            x: Self.contentInset,
            y: growsUpward ? Self.contentInset : Self.contentInset + Self.rowHeight,
            width: max(0, cardFrame.width - Self.contentInset * 2),
            height: height
        )
    }

    var listContentHeight: CGFloat {
        CGFloat(max(0, itemCount - 1)) * Self.rowHeight
    }

    var maximumContentOffset: CGFloat {
        max(0, listContentHeight - listFrame.height)
    }

    /// 向上展开时先显示列表尾部：第1项始终紧挨小球。
    var initialContentOffset: CGFloat {
        growsUpward ? maximumContentOffset : 0
    }

    func listRowFrame(at index: Int) -> CGRect {
        let position = growsUpward ? itemCount - 1 - index : index - 1
        return CGRect(x: 0, y: CGFloat(position) * Self.rowHeight, width: listFrame.width, height: Self.rowHeight)
    }

    func rowFrame(at index: Int, contentOffset: CGFloat? = nil) -> CGRect {
        if index == 0 {
            return CGRect(
                x: Self.contentInset,
                y: growsUpward ? cardFrame.height - Self.contentInset - Self.rowHeight : Self.contentInset,
                width: listFrame.width,
                height: Self.rowHeight
            )
        }
        return listRowFrame(at: index).offsetBy(dx: listFrame.minX, dy: listFrame.minY - (contentOffset ?? initialContentOffset))
    }

    var ballFrameInCard: CGRect {
        anchorFrame.offsetBy(dx: -cardFrame.minX, dy: -cardFrame.minY)
    }

    var arrowCenterInCard: CGPoint {
        let row = rowFrame(at: 0)
        return CGPoint(x: opensLeft ? row.minX + Self.arrowSlotWidth / 2 : row.maxX - Self.arrowSlotWidth / 2, y: row.midY)
    }

    var scaleOrigin: CGPoint {
        CGPoint(x: ballFrameInCard.midX, y: ballFrameInCard.midY)
    }

    /// 命中只看视口内实际显示的行，绝不选中被裁切的入口。
    func itemIndex(at point: CGPoint, contentOffset: CGFloat? = nil) -> Int? {
        guard cardFrame.insetBy(dx: -Self.horizontalSlop, dy: -Self.verticalSlop).contains(point) else {
            return nil
        }
        let y = point.y - cardFrame.minY
        if listFrame.height == 0 || (growsUpward ? y >= listFrame.maxY : y < listFrame.minY) {
            return 0
        }
        let visibleY = min(max(0, y - listFrame.minY), listFrame.height - 0.001)
        let offset = min(max(0, contentOffset ?? initialContentOffset), maximumContentOffset)
        let position = Int((visibleY + offset) / Self.rowHeight)
        return min(itemCount - 1, max(1, growsUpward ? itemCount - 1 - position : position + 1))
    }
}
#endif
