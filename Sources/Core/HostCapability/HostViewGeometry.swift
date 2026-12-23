#if canImport(UIKit)
import UIKit

/// One observation in the coordinate space of the containing window (or a test root).
/// Geometry alone cannot establish occlusion, business identity or permission to tap.
@MainActor
struct HostViewGeometry {
    let frame: CGRect
    let visible: CGRect
    let hidden: Bool
    let reveal: [Scroll]

    struct Scroll {
        let view: UIScrollView
        let direction: String
    }

    var inViewport: Bool {
        !visible.isNull && visible.width > 1 && visible.height > 1
    }

    var state: String {
        if hidden {
            return "hidden"
        }
        if inViewport {
            return visible.contains(frame) ? "full" : "partial"
        }
        return reveal.isEmpty ? "outside" : "scrollable"
    }

    func summary(in bounds: CGRect) -> String {
        if let step = reveal.first {
            return "scrollable \(step.direction)"
        }
        guard inViewport, !bounds.isEmpty else {
            return state
        }
        let x = (visible.midX - bounds.minX) / bounds.width
        let y = (visible.midY - bounds.minY) / bounds.height
        let zone = y < 0.33 ? "top" : y > 0.67 ? "bottom" : "center"
        let side = x < 0.33 ? "-left" : x > 0.67 ? "-right" : ""
        let share = visible.width / bounds.width * visible.height / bounds.height
        return "\(state) \(zone)\(side) \(Int((share * 100).rounded()))% of window"
    }

    static func isInactive(_ view: UIView) -> Bool {
        guard let controller = view.next as? UIViewController, controller.viewIfLoaded === view else {
            return false
        }
        if let tabs = controller.parent as? UITabBarController {
            return tabs.selectedViewController !== controller
        }
        if let navigation = controller.parent as? UINavigationController {
            return navigation.topViewController !== controller
        }
        return false
    }

    init(_ view: UIView, in root: UIView, target: CGRect? = nil, scope: HostInspectionScope = .host) {
        let original = view.convert(target ?? view.bounds, to: root)
        frame = original
        var clip = original
        var projected = original
        var steps: [Scroll] = []
        var opacity: CGFloat = 1
        var current: UIView? = view
        while let node = current {
            opacity *= node.alpha
            if node.isHidden || opacity <= 0.01 || Self.isInactive(node)
                || !HostInspectionUIKit.canTraverse(node, context: HostInspectionContext(scope: scope)) {
                break
            }
            if node.clipsToBounds || node === root {
                let bounds = node.convert(node.bounds, to: root)
                clip = clip.intersection(bounds)
                if let scroll = node as? UIScrollView, scroll.isScrollEnabled, !projected.isEmpty,
                   bounds.intersection(projected).isEmpty {
                    // Only offer a scroll if the clipped region is in the scrollable content.
                    let rect = scroll.convert(projected, from: root)
                    let content = CGRect(x: 0, y: 0, width: max(scroll.bounds.width, scroll.contentSize.width),
                                         height: max(scroll.bounds.height, scroll.contentSize.height))
                    let viewport = scroll.bounds.inset(by: scroll.adjustedContentInset)
                    if !viewport.isEmpty, !content.intersection(rect).isEmpty {
                        let x = rect.maxX <= viewport.minX ? "left" : rect.minX >= viewport.maxX ? "right" : ""
                        let y = rect.maxY <= viewport.minY ? "up" : rect.minY >= viewport.maxY ? "down" : ""
                        if !x.isEmpty || !y.isEmpty {
                            steps.append(Scroll(view: scroll, direction: y.isEmpty ? x : y))
                            var next = rect.intersection(content)
                            if !x.isEmpty {
                                next.origin.x = viewport.midX - next.width / 2
                            }
                            if !y.isEmpty {
                                next.origin.y = viewport.midY - next.height / 2
                            }
                            projected = scroll.convert(next, to: root)
                        }
                    }
                }
                projected = projected.intersection(bounds)
            }
            if node === root {
                hidden = false
                visible = clip
                reveal = projected.isEmpty ? [] : steps
                return
            }
            current = node.superview
        }
        hidden = true
        visible = .null
        reveal = []
    }
}
#endif
