/// Native material and geometry. Buttons, accessibility labels and actions stay in the original document.
enum AppAgentWorkspaceGlassBridge {
    static let sheetSelector = #"details[data-appagent-sheet][data-appagent-sheet-layout="viewport"]:not([data-appagent-sheet-material="plain"])"#
    static let selector = #"[data-appagent-glass],[data-aa-floating]:not([data-aa-floating="plain"]),"# + sheetSelector

    static let script = #"""
        const glassLayout = (() => {
            const selector = '\#(selector)';
            const ids = new WeakMap();
            let nextID = 0, frame = 0, last = "", targets = new Map();
            const watched = new Set();
            const sizes = new ResizeObserver(schedule);

            function schedule() {
                if (layout?.active && layout.hasSlot && !frame) {
                    frame = requestAnimationFrame(measure);
                }
            }

            function id(node) {
                if (!ids.has(node)) {
                    ids.set(node, ++nextID);
                }
                return ids.get(node);
            }

            function box(node) {
                const r = node.getBoundingClientRect();
                return [r.left, r.top, r.width, r.height];
            }

            // Let WebKit parse CSS colors, including Display P3 and alpha. Cache only live surfaces.
            const tints = new WeakMap();
            let swatch;
            function tint(node, style) {
                let color = style.getPropertyValue("--aa-tint").trim();
                if (!color) {
                    return null;
                }
                if (color.toLowerCase() === "currentcolor") {
                    color = style.color;
                }
                const cached = tints.get(node);
                if (cached?.color === color) {
                    return cached.rgba;
                }
                if (!CSS.supports("color",color)) {
                    return null;
                }
                if (!swatch) {
                    const canvas = document.createElement("canvas");
                    canvas.width = canvas.height = 1;
                    swatch = canvas.getContext("2d");
                }
                if (!swatch) {
                    return null;
                }
                swatch.clearRect(0,0,1,1);
                swatch.fillStyle = "transparent";
                swatch.fillStyle = color;
                swatch.fillRect(0,0,1,1);
                const rgba = Array.from(swatch.getImageData(0,0,1,1).data);
                tints.set(node,{
                    color, rgba
                });
                return rgba;
            }

            function buttonAt(x, y) {
                return document.elementFromPoint(x, y)?.closest("button:not(:disabled),aa-tab:not([disabled])");
            }

            function measure() {
                frame = 0;
                if (!watched.size && !last && !document.querySelector(selector)) {
                    return;
                }
                const items = [];
                targets = new Map();
                const visible = !touchViewportShifted();
                const nodes = visible ? document.querySelectorAll(selector) : [];
                const current = new Set(Array.from(nodes).slice(0, 8));
                for (const node of watched) {
                    if (!current.has(node)) {
                        sizes.unobserve(node);
                        watched.delete(node);
                    }
                }
                for (const node of current) {
                    if (!watched.has(node)) {
                        sizes.observe(node);
                        watched.add(node);
                    }
                    const style = getComputedStyle(node);
                    const [x, y, w, h] = box(node);
                    if (style.visibility !== "visible" || Number(style.opacity) === 0 ||
                        w <= 0 || h <= 0 || x >= innerWidth || y >= innerHeight || x + w <= 0 || y + h <= 0) {
                        continue;
                    }
                    const buttons = [];
                    if (node.dataset.aaPress !== "none" && (node.matches("button,aa-tab") || node.dataset.appagentGlass === "interactive" || node.hasAttribute("data-aa-floating")) &&
                        Math.min(w, h) <= 100) {
                        const candidates = node.matches("button,aa-tab") ? [node] : node.querySelectorAll("button,aa-tab");
                        for (const button of candidates) {
                            const [bx, by, bw, bh] = box(button);
                            if (button.dataset.aaPress !== "none" && bw > 0 && bh > 0 && buttonAt(bx + bw / 2, by + bh / 2) === button &&
                                button.closest(selector) === node) {
                                targets.set(id(button), button);
                                buttons.push([id(button), bx, by, bw, bh]);
                                if (buttons.length === 8) {
                                    break;
                                }
                            }
                        }
                    }
                    const corner = style.borderTopLeftRadius;
                    const radius = (parseFloat(corner) || 0) * (corner.endsWith("%") ? Math.min(w, h) / 100 : 1);
                    const topOnly = radius > 0 && style.borderBottomLeftRadius === "0px" && style.borderBottomRightRadius === "0px";
                    items.push({
                        id: id(node), rect: [x, y, w, h], radius, topOnly, buttons, tint: tint(node,style)
                    });
                }
                const payload = {
                    type: "glass", epoch: layout.epoch, width: innerWidth, height: innerHeight, items
                };
                const key = JSON.stringify(payload);
                if (last !== key && (last || items.length)) {
                    last = key;
                    post(payload);
                }
                if (nodes.length && document.getAnimations().some(a => a.playState === "running" &&
                    a.effect?.getComputedTiming().endTime < Infinity)) {
                    schedule();
                }
            }

            Object.defineProperty(window, "__appAgentGlassClick", {
                value: (epoch, key, x, y) => {
                    const button = targets.get(key);
                    if (layout?.active && layout.epoch === epoch && button?.isConnected && buttonAt(x, y) === button) {
                        button.click();
                    }
                }
            });

            function clear() {
                sizes.disconnect();
                watched.clear();
                cancelAnimationFrame(frame);
                frame = 0;
                last = "";
                targets.clear();
            }
            return {
                schedule, clear
            };
        })();
        """#
}

#if canImport(UIKit)
import UIKit
import WebKit

/// Native backdrops below the transparent document. The host still decides which touches go to a slot.
@MainActor
open class AppAgentWorkspaceGlassWebView: WKWebView {
    /// 插槽页只滚动网页内的面板。两种渲染器都保留 WebKit 安全区，关闭外层滚动边缘。
    public var hasSlot = false {
        didSet {
            scrollView.isScrollEnabled = !hasSlot
            scrollView.bounces = false
            if #available(iOS 26.0, *) {
                scrollView.topEdgeEffect.isHidden = hasSlot
            }
        }
    }

    private var surfaces: [Int: GlassSurface] = [:]
    private var glassEpoch = -1
    private var cssScale: CGFloat = 1

    public func resetGlass() {
        for surface in surfaces.values {
            surface.removeFromSuperview()
        }
        surfaces.removeAll()
        glassEpoch = -1
    }

    /// Call after the page bridge has checked document identity and activation.
    public func updateGlass(_ body: [String: Any], epoch: Int) {
        guard body["epoch"] as? Int == epoch,
              let width = body["width"] as? CGFloat, let height = body["height"] as? CGFloat,
              width > 0, height > 0, width.isFinite, height.isFinite,
              bounds.width > 0, bounds.height > 0,
              abs(bounds.width / width - bounds.height / height) < 0.03,
              let items = body["items"] as? [[String: Any]], items.count <= 8 else {
            return
        }
        glassEpoch = epoch
        cssScale = bounds.width / width
        var previous = surfaces
        surfaces.removeAll(keepingCapacity: true)
        for item in items {
            guard let key = item["id"] as? Int, surfaces[key] == nil,
                  let values = item["rect"] as? [CGFloat], let rect = frameForGlass(values),
                  let radius = item["radius"] as? CGFloat, radius.isFinite, radius >= 0,
                  let buttons = item["buttons"] as? [[CGFloat]], buttons.count <= 8 else {
                continue
            }
            let interactive = !buttons.isEmpty && min(rect.width, rect.height) <= 100
            let surface = previous.removeValue(forKey: key) ?? GlassSurface()
            if surface.superview == nil {
                insertSubview(surface, at: 0)
            }
            surfaces[key] = surface
            var tint: UIColor?
            if let rgba = item["tint"] as? [UInt8], rgba.count == 4 {
                tint = UIColor(red: CGFloat(rgba[0]) / 255, green: CGFloat(rgba[1]) / 255,
                               blue: CGFloat(rgba[2]) / 255, alpha: CGFloat(rgba[3]) / 255)
            }
            surface.configure(rect, radius: radius * cssScale, topOnly: item["topOnly"] as? Bool == true,
                              interactive: interactive, tint: tint)
            var active = Set<Int>()
            if surface.acceptsPresses {
                for row in buttons {
                    guard row.count == 5, let id = Int(exactly: row[0]),
                          let frame = frameForGlass(Array(row.dropFirst())),
                          rect.insetBy(dx: -1, dy: -1).contains(frame) else {
                        continue
                    }
                    active.insert(id)
                    let control = surface.controls[id] ?? UIControl()
                    if control.superview == nil {
                        control.tag = id
                        control.isAccessibilityElement = false
                        control.addTarget(self, action: #selector(activateGlassButton), for: .touchUpInside)
                        surface.contentView.addSubview(control)
                        surface.controls[id] = control
                    }
                    control.frame = frame.offsetBy(dx: -rect.minX, dy: -rect.minY)
                }
            }
            for (id, control) in surface.controls where !active.contains(id) {
                control.removeFromSuperview()
                surface.controls[id] = nil
            }
        }
        for surface in previous.values {
            surface.removeFromSuperview()
        }
    }

    private func frameForGlass(_ values: [CGFloat]) -> CGRect? {
        guard values.count == 4, values.allSatisfy(\.isFinite), values[2] > 0, values[3] > 0 else {
            return nil
        }
        let rect = CGRect(x: values[0] * cssScale, y: values[1] * cssScale,
                          width: values[2] * cssScale, height: values[3] * cssScale)
        guard rect.intersects(bounds), rect.width <= bounds.width * 2, rect.height <= bounds.height * 2 else {
            return nil
        }
        return rect
    }

    open override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        guard isUserInteractionEnabled, !isHidden, alpha > 0.01, bounds.contains(point) else {
            return nil
        }
        for surface in surfaces.values where surface.acceptsPresses {
            if let control = surface.hitTest(surface.convert(point, from: self), with: event) as? UIControl {
                return control
            }
        }
        return super.hitTest(point, with: event)
    }

    @objc private func activateGlassButton(_ control: UIControl, event: UIEvent) {
        guard let touch = event.allTouches?.first(where: { touch in
            touch.view === control
        }), control.isDescendant(of: self) else {
            return
        }
        let point = touch.location(in: self)
        callAsyncJavaScript("window.__appAgentGlassClick(epoch, key, x, y)", arguments: [
            "epoch": glassEpoch, "key": control.tag, "x": point.x / cssScale, "y": point.y / cssScale
        ], in: nil, in: .page, completionHandler: nil)
    }

    /// Offscreen WebKit snapshots have no UIKit backdrop to sample.
    func drawGlassFallback(in frame: CGRect) {
        for surface in surfaces.values {
            let rect = surface.frame.offsetBy(dx: frame.minX, dy: frame.minY)
            UIColor.secondarySystemBackground.withAlphaComponent(0.85).setFill()
            let corners: UIRectCorner = surface.topOnly ? [.topLeft, .topRight] : .allCorners
            UIBezierPath(roundedRect: rect, byRoundingCorners: corners,
                         cornerRadii: CGSize(width: surface.radius, height: surface.radius)).fill()
        }
    }
}

private final class GlassSurface: UIVisualEffectView {
    var controls: [Int: UIControl] = [:]
    private(set) var acceptsPresses = false
    private(set) var radius: CGFloat = 0
    private(set) var topOnly = false

    private var materialTint: UIColor?

    func configure(_ rect: CGRect, radius: CGFloat, topOnly: Bool, interactive: Bool, tint: UIColor?) {
        frame = rect
        self.topOnly = topOnly
        self.radius = min(radius, min(rect.width, rect.height) / 2)
        accessibilityElementsHidden = true
        #if compiler(>=6.2)
        if #available(iOS 26.0, *) {
            if effect == nil || acceptsPresses != interactive || materialTint != tint {
                let glass = UIGlassEffect(style: .regular)
                materialTint = tint
                glass.tintColor = tint
                glass.isInteractive = interactive
                effect = glass
                acceptsPresses = interactive
            }
            cornerConfiguration = .uniformEdges(topRadius: .fixed(Double(self.radius)),
                                                 bottomRadius: .fixed(topOnly ? 0 : Double(self.radius)))
            return
        }
        #endif
        if effect == nil {
            effect = UIBlurEffect(style: .systemMaterial)
            clipsToBounds = true
        }
        contentView.backgroundColor = tint
        layer.maskedCorners = topOnly ? [.layerMinXMinYCorner, .layerMaxXMinYCorner]
            : [.layerMinXMinYCorner, .layerMaxXMinYCorner, .layerMinXMaxYCorner, .layerMaxXMaxYCorner]
        layer.cornerRadius = self.radius
    }
}
#endif
