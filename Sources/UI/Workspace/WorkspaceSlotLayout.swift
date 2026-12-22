import Foundation
import CoreGraphics

/// 画布坐标中的原生绘制面与可见区域。滚动只改变裁剪，不压缩宿主视图。
struct WorkspaceSlotLayout: Equatable {
    enum Mode: String {
        case full, anchor, pending, hidden, invalid
    }

    let mode: Mode
    let frame: CGRect
    let clip: CGRect

    static func full(_ bounds: CGRect) -> Self {
        Self(mode: .full, frame: bounds, clip: bounds)
    }

    static let pending = Self(mode: .pending, frame: .zero, clip: .zero)
    static let hidden = Self(mode: .hidden, frame: .zero, clip: .zero)
    static let invalid = Self(mode: .invalid, frame: .zero, clip: .zero)

    var status: JSONValue {
        func coordinates(_ rect: CGRect) -> JSONValue {
            .array([rect.minX, rect.minY, rect.width, rect.height].map { value in
                .number(Double(value))
            })
        }
        return .object(["mode": .string(mode.rawValue), "frame": coordinates(frame), "clip": coordinates(clip)])
    }

    static func resolve(_ body: [String: Any], in bounds: CGRect) -> Self {
        guard let mode = body["mode"] as? String else {
            return .invalid
        }
        if mode == "full" {
            return .full(bounds)
        }
        guard mode == "anchor", bounds.width > 0, bounds.height > 0,
              let size = body["viewport"] as? [CGFloat], size.count == 2,
              size[0] > 0, size[1] > 0 else {
            return mode == "hidden" ? .hidden : .invalid
        }
        let sx = bounds.width / size[0]
        let sy = bounds.height / size[1]

        func rect(_ key: String) -> CGRect? {
            guard let values = body[key] as? [CGFloat], values.count == 4,
                  values.allSatisfy(\.isFinite), values[2] > 0, values[3] > 0 else {
                return nil
            }
            return CGRect(x: values[0] * sx, y: values[1] * sy, width: values[2] * sx, height: values[3] * sy)
        }
        guard sx.isFinite, sy.isFinite, abs(sx / sy - 1) <= 0.03,
              let frame = rect("frame"), let clip = rect("clip"),
              frame.width <= 2 * bounds.width, frame.height <= 2 * bounds.height,
              frame.origin.x.isFinite, frame.origin.y.isFinite,
              clip.origin.x.isFinite, clip.origin.y.isFinite, clip.width.isFinite, clip.height.isFinite else {
            return .invalid
        }
        let visible = bounds.intersection(frame).intersection(clip)
        guard !visible.isEmpty else {
            return .hidden
        }

        // 原生绘制面需要整点尺寸。裁剪和命中仍以网页实际可见范围为准。
        let surface = CGRect(origin: frame.origin, size: CGSize(width: ceil(frame.width), height: ceil(frame.height)))
        return Self(mode: .anchor, frame: surface, clip: visible)
    }
}


#if canImport(UIKit)
import UIKit
import BODragScroll

/// Keep the system button's layout and tint. Only its visible content responds to a press.
final class WorkspaceActionButton: UIButton {
    override var isHighlighted: Bool {
        didSet {
            guard isEnabled, oldValue != isHighlighted else {
                return
            }
            let opacity: CGFloat = isHighlighted ? 0.84 : 1
            imageView?.alpha = opacity
            titleLabel?.alpha = opacity
        }
    }
}

/// Only outer geometry belongs here. Each slot lays out its own contents.
@MainActor
final class WorkspaceCanvasLayout {
    typealias Element = WorkspaceLayoutElement
    private weak var canvas: UIView?
    private var views: [String: UIView] = [:]
    private var elements: [Element] = []
    private var sheets: [String: WorkspaceSheetView] = [:]
    private var controls: [String: UIView] = [:]
    private var action: ((Element.Button) -> Void)?
    private var save: ((String, Double) -> Void)?
    private var hidden = Set<String>()
    var onSheetTarget: ((Bool) -> Void)?

    // Scroll frames drive floating controls. Slots receive only the destination, in local coordinates.
    func sheetPosition(over view: UIView) -> AppAgentWorkspaceSheetPosition? {
        guard let canvas, view.superview === canvas, !view.isHidden,
              let layer = canvas.subviews.firstIndex(of: view) else { return nil }
        let frame = view.frame
        let covering = sheets.values.filter { sheet in
            !sheet.drag.isHidden && sheet.drag.frame.height > 0 &&
                (canvas.subviews.firstIndex(of: sheet.drag) ?? -1) > layer && sheet.targetTop < frame.maxY
        }
        guard let sheet = covering.min(by: { $0.targetTop < $1.targetTop }) else { return nil }
        let top = max(0, sheet.targetTop - frame.minY)
        let collapsed = min(frame.height, max(top, sheet.collapsedTop - frame.minY))
        let detent: AppAgentWorkspaceSheetPosition.Detent
        if top < frame.height * 0.12 { detent = .full }
        else if abs(top - collapsed) < 0.5 { detent = .collapsed }
        else if abs(top - frame.height / 2) < 1 { detent = .half }
        else { detent = .custom }
        return .init(detent: detent, top: top, collapsedTop: collapsed,
                     changedByUser: false, allowsFollowing: sheet.allowsFollowing)
    }

    var isConfigured: Bool { !elements.isEmpty }

    func reset() {
        for sheet in sheets.values { sheet.detach() }
        for group in controls.values { group.removeFromSuperview() }
        for view in views.values {
            view.isHidden = false
        }
        views.removeAll()
        elements.removeAll()
        controls.removeAll()
        sheets.removeAll()
        action = nil
        save = nil
    }

    func configure(canvas: UIView, data: SessionWorkspace, views: [String: UIView],
                   save: @escaping (String, Double) -> Void, action: @escaping (Element.Button) -> Void) {
        if data.layout.isEmpty {
            if isConfigured { reset() }
            return
        }
        let changed = elements != data.layout || self.views.mapValues(ObjectIdentifier.init) != views.mapValues(ObjectIdentifier.init)
        if changed { reset() }
        self.save = save
        self.action = action
        self.canvas = canvas
        self.views = views
        elements = data.layout
        hidden = Set(elements.compactMap { item in
            guard let key = item.visibleWhen, data.shared[key] != "true" else { return nil }
            return item.identity
        })
        if changed {
            for (key, view) in views where !elements.contains(where: { $0.slot == key }) {
                canvas.addSubview(view)
            }
            let ordered = elements.enumerated().sorted {
                func level(_ element: Element) -> Int {
                    element.layer ?? (element.type == .sheet ? 10 : element.type == .floating ? 5 : 0)
                }
                return (level($0.element), $0.offset) < (level($1.element), $1.offset)
            }
            for (_, item) in ordered {
                let id = item.identity
                if item.type == .floating {
                    let group = makeControls(item)
                    controls[id] = group
                    canvas.addSubview(group)
                } else if let name = item.slot, let view = views[name] {
                    guard item.type == .sheet else { canvas.addSubview(view); continue }
                    // Layout and its content can have the same ID. Never write into slot state.
                    let stateKey = "sheet:\(id)"
                    let initial = data.local[stateKey]?["detent"].flatMap(Double.init)
                    let sheet = WorkspaceSheetView(item: item, content: view, initial: initial)
                    sheets[id] = sheet
                    sheet.targetChanged = { [weak self] user in self?.onSheetTarget?(user) }
                    sheet.moved = { [weak self] in self?.positionControls() }
                    sheet.persist = { [weak self] ratio in self?.save?(stateKey, ratio) }
                    canvas.addSubview(sheet.drag)
                }
            }
        }
        layout()
    }

    func layout() {
        guard let canvas, !canvas.bounds.isEmpty else { return }
        let bounds = canvas.bounds
        for (name, view) in views where !elements.contains(where: { $0.slot == name }) { view.frame = bounds }
        for element in elements {
            guard let name = element.slot, let view = views[name] else { continue }
            let id = element.identity
            if let sheet = sheets[id] {
                sheet.drag.isHidden = hidden.contains(id)
                sheet.resize(bounds)
                continue
            }
            view.isHidden = hidden.contains(id)
            switch element.type {
            case .stack:
                let siblings = elements.filter { $0.type == .stack && $0.axis == element.axis && !hidden.contains($0.identity) }
                guard let i = siblings.firstIndex(of: element) else { continue }
                var box = bounds
                if element.axis == "horizontal" {
                    box.size.width /= CGFloat(siblings.count)
                    box.origin.x += CGFloat(i) * box.width
                } else {
                    box.size.height /= CGFloat(siblings.count)
                    box.origin.y += CGFloat(i) * box.height
                }
                view.frame = box.integral
            case .overlay, .anchor:
                let rect = element.anchor.flatMap { views[$0]?.frame } ?? bounds.inset(by: canvas.safeAreaInsets)
                view.frame = position(element, size: CGSize(width: element.width ?? rect.width, height: element.height ?? rect.height), in: rect)
            default: view.frame = bounds
            }
        }
        positionControls()
    }

    private func position(_ item: Element, size: CGSize, in rect: CGRect) -> CGRect {
        let pos = (item.position ?? "bottomTrailing").lowercased()
        let x = pos.contains("leading") || pos.contains("left") ? rect.minX :
            pos.contains("trailing") || pos.contains("right") ? rect.maxX - size.width : rect.midX - size.width / 2
        let y = pos.contains("top") ? rect.minY :
            pos.contains("bottom") ? rect.maxY - size.height : rect.midY - size.height / 2
        return CGRect(origin: CGPoint(x: x, y: y), size: size)
    }

    private func positionControls() {
        guard let canvas else { return }
        let safe = canvas.bounds.inset(by: canvas.safeAreaInsets).insetBy(dx: 12, dy: 12)
        for item in elements where item.type == .floating {
            guard let group = controls[item.identity] else { continue }
            group.isHidden = hidden.contains(item.identity)
            let size = group.subviews.last?.systemLayoutSizeFitting(UIView.layoutFittingCompressedSize) ?? .zero
            var rect = safe
            if let anchor = item.anchor, let sheet = sheets[anchor], !sheet.drag.isHidden {
                let edge = item.follow == false ? sheet.initialTop : sheet.top
                let range = item.limits ?? [0, 1]
                let bottom = min(max(edge, range[0] * canvas.bounds.height), range[1] * canvas.bounds.height)
                rect.size.height = min(safe.maxY, bottom - 12) - safe.minY
            } else if let anchor = item.anchor, let view = views[anchor] {
                rect = canvas.convert(view.bounds, from: view).intersection(safe)
            }
            var frame = position(item, size: size, in: rect)
            frame.origin.y = max(frame.minY, safe.minY)
            group.frame = frame
            group.subviews.forEach { $0.frame = group.bounds }
            group.layer.cornerRadius = item.cornerRadius ?? (item.shape == "rounded" ? 12 : min(size.width, size.height) / 2)
        }
    }

    private func makeControls(_ item: Element) -> UIView {
        let group = UIView()
        group.clipsToBounds = true
        group.layer.cornerCurve = .continuous
        let background = WorkspaceSheetView.material(item.material)
        group.addSubview(background)
        var usesGlass = false
        #if compiler(>=6.2)
        if #available(iOS 26.0, *) {
            usesGlass = (background as? UIVisualEffectView)?.effect is UIGlassEffect
        }
        #endif
        let stack = UIStackView()
        stack.axis = item.axis == "horizontal" ? .horizontal : .vertical
        stack.spacing = item.spacing ?? 0
        for (index, spec) in (item.buttons ?? []).enumerated() {
            if index > 0 && item.separator == true {
                let line = UIView()
                line.backgroundColor = .separator
                let length = stack.axis == .horizontal ? line.widthAnchor : line.heightAnchor
                length.constraint(equalToConstant: 1 / UIScreen.main.scale).isActive = true
                stack.addArrangedSubview(line)
            }
            let button = usesGlass ? UIButton(type: .system) : WorkspaceActionButton(type: .system)
            button.setTitle(spec.text, for: .normal)
            if let name = spec.icon { button.setImage(UIImage(systemName: name), for: .normal) }
            button.accessibilityLabel = spec.text ?? spec.icon
            button.widthAnchor.constraint(greaterThanOrEqualToConstant: 46).isActive = true
            button.heightAnchor.constraint(greaterThanOrEqualToConstant: 46).isActive = true
            button.addAction(UIAction { [weak self] _ in self?.action?(spec) }, for: .touchUpInside)
            stack.addArrangedSubview(button)
        }
        group.addSubview(stack)
        return group
    }
}

@MainActor
private final class WorkspaceSheetView: NSObject, BODragScrollBehaviorProvider, BODragScrollEventDelegate {
    let drag = BODragScrollView(frame: .zero)
    let panel: UIView
    let content: UIView
    let stops: [CGFloat]
    let grabber = UIView()
    let header: CGFloat
    var moved: (() -> Void)?
    var persist: ((Double) -> Void)?
    var targetChanged: ((Bool) -> Void)?
    let allowsFollowing: Bool
    private var targetRatio: CGFloat?
    var targetTop: CGFloat { drag.frame.maxY - drag.frame.height * (targetRatio ?? ratio) }
    var collapsedTop: CGFloat { drag.frame.maxY - drag.frame.height * (stops.first ?? 0) }
    private var ratio: CGFloat
    private(set) var initialTop: CGFloat = 0
    var top: CGFloat { drag.frame.maxY - drag.displayHeight }

    static func material(_ style: String?) -> UIView {
        if style == "solid" || UIAccessibility.isReduceTransparencyEnabled {
            let view = UIView()
            view.backgroundColor = .systemBackground
            return view
        }
        #if compiler(>=6.2)
        if #available(iOS 26.0, *), style != "blur" {
            return UIVisualEffectView(effect: UIGlassEffect(style: .regular))
        }
        #endif
        return UIVisualEffectView(effect: UIBlurEffect(style: .systemMaterial))
    }

    init(item: WorkspaceLayoutElement, content: UIView, initial: Double?) {
        let values = Array(Set(item.detents ?? [0.16, 0.48, 0.94])).sorted()
        allowsFollowing = item.follow ?? true
        stops = values.map { CGFloat($0) }
        let index = min(max(item.initialDetent ?? 1, 0), max(values.count - 1, 0))
        let defaultValue = values.isEmpty ? 0.5 : values[index]
        ratio = initial.flatMap { v in
            v > 0 && v <= 1 && (values.isEmpty || values.contains(where: { abs($0 - v) < 0.001 })) ? v : nil
        } ?? defaultValue
        header = item.grabber == false ? 0 : 18
        self.content = content
        panel = UIView()
        super.init()
        panel.clipsToBounds = true
        panel.layer.cornerCurve = .continuous
        panel.layer.cornerRadius = item.cornerRadius ?? 22
        panel.layer.maskedCorners = [.layerMinXMinYCorner, .layerMaxXMinYCorner]
        let background = Self.material(item.material)
        background.frame = panel.bounds
        background.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        panel.addSubview(background)
        panel.addSubview(content)
        grabber.backgroundColor = .tertiaryLabel
        grabber.layer.cornerRadius = 2
        grabber.isHidden = header == 0
        panel.addSubview(grabber)
        drag.behaviorProvider = self
        drag.eventDelegate = self
        var config = drag.configuration
        config.handoff.mode = item.scrollMode == "independent" ? .innerFirst :
            item.scrollMode == "boundary" ? .innerFirstAtBoundary : .coordinated
        config.handoff.innerScrollPlacement = .afterPanelFullyDisplayed
        config.bounce.allowsPanelTopBounce = false
        config.bounce.allowsPanelBottomBounce = false
        drag.configuration = config
    }

    func resize(_ bounds: CGRect) {
        guard drag.frame.size != bounds.size || drag.panelView == nil else { return }
        drag.frame = bounds
        initialTop = bounds.height * (1 - ratio)
        if drag.panelView == nil { drag.panelView = panel }
        else { drag.invalidatePanelLayout() }
        drag.layoutIfNeeded()
        update(drag.displayHeight)
    }

    func detach() {
        targetChanged = nil
        persist = nil
        drag.eventDelegate = nil
        drag.behaviorProvider = nil
        content.removeFromSuperview()
        drag.removeFromSuperview()
    }

    func dragScrollView(_ view: BODragScrollView, sizeFor panelView: UIView, firstLayout: Bool,
                        proposedDisplayHeight: inout CGFloat) -> CGSize? {
        let size = view.bounds.size
        let heights = stops.map { $0 * size.height }
        if view.detentHeights != heights { view.detentHeights = heights }
        proposedDisplayHeight = ratio * size.height
        return CGSize(width: size.width, height: heights.last ?? size.height)
    }

    private func update(_ height: CGFloat) {
        grabber.frame = CGRect(x: (drag.bounds.width - 36) / 2, y: 7, width: 36, height: 4)
        let frame = CGRect(x: 0, y: header, width: drag.bounds.width, height: max(height - header, 0))
        if content.frame != frame { content.frame = frame }
        moved?()
    }

    func dragScrollView(_ view: BODragScrollView, didChangeDisplayHeight height: CGFloat) {
        update(height)
    }

    func dragScrollView(_ view: BODragScrollView, willMoveToDisplayHeight height: CGFloat,
                        reason: BODragScrollMovementReason) {
        guard view.bounds.height > 0 else { return }
        let next = min(1, max(0, height / view.bounds.height))
        let user = reason == .dragRelease || reason == .accessibility
        targetRatio = next
        targetChanged?(user)
        guard user, abs(next - ratio) > 0.001 else { return }
        // A new gesture or unmount may preempt idle. Keep the resolved user intent
        // without re-entering BODragScroll's synchronous release transaction.
        DispatchQueue.main.async { [weak self] in
            guard let self, self.targetRatio == next else { return }
            self.persist?(next)
        }
    }

    func dragScrollView(_ view: BODragScrollView, didBecomeIdleAtDisplayHeight height: CGFloat) {
        guard view.bounds.height > 0 else { return }
        let value = min(1, max(0, height / view.bounds.height))
        let changed = abs(value - ratio) > 0.001
        let correction = abs(value - (targetRatio ?? ratio)) > 0.001
        targetRatio = nil
        ratio = value
        if correction { targetChanged?(false) }
        if changed || correction { persist?(value) }
    }
}
#endif
