/// Native material and geometry. Buttons, accessibility labels and actions stay in the original document.
enum AppAgentWorkspaceGlassBridge {
    static let sheetSelector = #"details[data-appagent-sheet][data-appagent-sheet-layout="viewport"]:not([data-appagent-sheet-material="plain"],[data-appagent-sheet-material="solid"],[data-aa-fading])"#
    static let floatingTabs = #"aa-tabbar:is(body > aa-tabbar:not([variant="full"],[variant="inline"]),[variant="floating"]):not([material="plain"],[data-aa-material="plain"])"#
    private static let native = #":not([data-aa-material="plain"],[data-aa-material="solid"],[data-aa-material="inset"],[data-aa-material="outline"])"#
    static let field = #"[data-aa-field]:not([data-aa-field="plain"])"# + native
    static let button = #"button[data-aa-button]:not([data-aa-floating="plain"]):where(:not(:is([data-aa-actions],[data-aa-grid]) > button:not([data-aa-material],[data-aa-floating])))"# + native
    static let groups = #"[data-appagent-glass]:not([data-aa-button]),[data-aa-floating]:not([data-aa-floating="plain"],[data-aa-button])"#
    static let selector = [groups, field, sheetSelector, floatingTabs].joined(separator: ",")

    static let script = #"""
        const glassLayout = (() => {
            const selector = '\#(selector)';
            const buttonSelector = '\#(button)';
            const field = '\#(field)';
            const panels = '\#(sheetSelector),[data-appagent-glass]:not(button,[data-appagent-glass="interactive"])';
            const groups = '[data-aa-floating],[data-aa-field],[data-appagent-glass="interactive"]';
            const tabs = '\#(floatingTabs)';
            const standalone = tabs + ',\#(field)';
            const ids = new WeakMap();
            let nextID = 0, frame = 0, last = "", targets = new Map();
            const watched = new Set();
            const sizes = new ResizeObserver(schedule);
            // Refresh UIKit even when changing accessibility settings leaves every frame unchanged.
            const transparency = matchMedia("(prefers-reduced-transparency: reduce)");
            transparency.addEventListener("change", () => {
                last = "refresh";
                schedule();
            });

            function schedule() {
                if (layout?.active && !frame && (layout.hasSlot || last || document.querySelector(standalone))) {
                    // Offscreen verification can finish before WebKit produces its first animation frame.
                    if (isolatedSheet) {
                        frame = -1;
                        queueMicrotask(measure);
                    } else {
                        frame = requestAnimationFrame(measure);
                    }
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

            // The native surface lives under the document. Expose its footprint through a
            // painted sheet without moving the page controls or duplicating their actions.
            let maskedSheet = null;
            let maskKey = "";
            function exposePageGlass(items) {
                const sheet = document.querySelector('details[data-appagent-sheet][data-appagent-sheet-layout="viewport"]');
                if (sheet !== maskedSheet) {
                    maskedSheet?.style.removeProperty("--aa-page-glass");
                    maskedSheet?.removeAttribute("data-aa-page-glass");
                    maskedSheet = sheet;
                    maskKey = "";
                }
                if (!sheet) {
                    return;
                }
                const panel = sheet.getBoundingClientRect();
                const layers = [];
                for (const item of items) {
                    const [x,y,w,h] = item.rect;
                    if (item.level !== 2 || y+h <= panel.top || y >= panel.bottom || x+w <= panel.left || x >= panel.right) {
                        continue;
                    }
                    const r = Math.min(item.radius,w/2,h/2);
                    // Expose the entire native backdrop. A partial cutout mixes unblurred HTML into the glass.
                    const svg = '<svg xmlns="http://www.w3.org/2000/svg" width="'+w+'" height="'+h+'"><rect width="100%" height="100%" rx="'+r+'"/></svg>';
                    const offset = 'left '+(x-panel.left)+'px bottom '+(panel.bottom-y-h)+'px';
                    layers.push('url("data:image/svg+xml,'+encodeURIComponent(svg)+'") '+offset+' no-repeat');
                }
                const mask = layers.length ? 'linear-gradient(black,black),'+layers.join(',') : '';
                if (maskKey !== mask) {
                    maskKey = mask;
                    sheet.style.setProperty("--aa-page-glass",mask);
                    sheet.toggleAttribute("data-aa-page-glass",!!mask);
                }
            }

            // A native layer sits below WebKit. Use the CSS material when a painted or
            // clipping ancestor would obscure it or let it spill outside a scrolling row.
            function canExpose(node, rect) {
                for (let p = node.parentElement; p; p = p.parentElement) {
                    if (p.matches(groups) && !node.dataset.aaMaterial) {
                        return false;
                    }
                    const style = getComputedStyle(p);
                    // A fading header is intentionally transparent at the field.
                    if ((style.backgroundImage !== "none" && !p.matches("details[data-aa-fading]")) ||
                        style.backgroundColor.startsWith("rgb(") ||
                        style.visibility !== "visible" || Number(style.opacity) === 0) {
                        return false;
                    }
                    if (style.overflow !== "visible" && p !== document.body && p !== document.documentElement) {
                        const r = p.getBoundingClientRect();
                        if (rect.left < r.left || rect.right > r.right || rect.top < r.top || rect.bottom > r.bottom) {
                            return false;
                        }
                    }
                }
                return true;
            }

            function measure() {
                frame = 0;
                if (!layout?.active || (!watched.size && !last && !document.querySelector(selector + "," + buttonSelector))) {
                    return;
                }
                const items = [];
                targets = new Map();
                const visible = !touchViewportShifted();
                // Reserve native surfaces for existing panels, fields and groups first.
                // Buttons that do not get a surface keep their CSS fallback.
                const nodes = visible ? Array.from(document.querySelectorAll(layout.hasSlot ? selector : standalone)) : [];
                if (nodes.length > 8) {
                    // Reserve space for page navigation and header fields before optional glass groups.
                    const primary = node => node.matches(tabs) || (node.matches(field) && node.closest("summary"));
                    nodes.sort((a,b) => Number(!!primary(b)) - Number(!!primary(a)));
                }
                if (visible && layout.hasSlot) {
                    for (const button of document.querySelectorAll(buttonSelector)) {
                        nodes.push(button);
                    }
                }
                const current = new Set();
                for (const node of nodes) {
                    if (items.length === 8) {
                        break;
                    }
                    const rect = node.getBoundingClientRect();
                    const {left:x, top:y, width:w, height:h} = rect;
                    if (w <= 0 || h <= 0 || x >= innerWidth || y >= innerHeight || x + w <= 0 || y + h <= 0) {
                        continue;
                    }
                    const style = getComputedStyle(node);
                    const isButton = node.matches(buttonSelector);
                    const isField = node.matches(field);
                    const control = isButton || isField || node.matches("button[data-appagent-glass]");
                    if (style.visibility !== "visible" || Number(style.opacity) === 0 ||
                        (control && !canExpose(node, rect))) {
                        continue;
                    }
                    const cut = node.hasAttribute("data-aa-clipped") ? parseFloat(style.getPropertyValue("--aa-tool-cut")) || 0 : 0;
                    if (cut >= h) {
                        continue;
                    }
                    current.add(node);
                    if (!watched.has(node)) {
                        sizes.observe(node);
                        node.setAttribute(isButton ? "data-aa-native-button" : "data-aa-native-surface", "");
                    }
                    const buttons = [];
                    const interactive = node.matches("button,aa-tab,[data-aa-floating]") || node.matches(tabs)
                        || node.dataset.appagentGlass === "interactive";
                    if (node.dataset.aaPress !== "none" && interactive && Math.min(w, h) <= 100) {
                        const candidates = node.matches("button,aa-tab") ? [node] : node.querySelectorAll("button,aa-tab");
                        for (const button of candidates) {
                            const [bx, by, bw, bh] = box(button);
                            if (button.dataset.aaPress !== "none" && bw > 0 && bh > 0 && buttonAt(bx + bw / 2, by + bh / 2) === button &&
                                (isButton || button.closest(selector) === node)) {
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
                    const level = node.matches('body > aa-tabbar,[data-aa-layer="page"]') ? 2 :
                        node.closest("details[data-appagent-sheet]") ? 1 : 0;
                    const requested = node.dataset.appagentSheetMaterial || node.dataset.aaMaterial ||
                        (node.matches(tabs) ? node.getAttribute("material") : null);
                    // A fading header sits over the map, not inside another glass surface.
                    const overMap = isField && node.closest("details[data-aa-fading] > summary");
                    const nested = control && !overMap && node.parentElement?.closest(panels);
                    const material = requested || (nested ? "clear" : "glass");
                    // Keep map labels from competing with navigation text. Explicit tints and clear glass win.
                    const lightGlass = material === "glass" && (overMap || node.matches(tabs));
                    const color = material === "blur" ? null : tint(node,style) ?? (lightGlass ? [255,255,255,56] : null);
                    items.push({
                        id: id(node), rect: [x, y, w, h], radius, topOnly, buttons, cut, level,
                        material, tint: color,
                        opacity: node.style.getPropertyValue("--aa-tool-opacity") ? Number(style.opacity) : undefined
                    });
                }
                for (const node of watched) {
                    if (!current.has(node)) {
                        sizes.unobserve(node);
                        node.removeAttribute("data-aa-native-button");
                        node.removeAttribute("data-aa-native-surface");
                        watched.delete(node);
                    }
                }
                for (const node of current) {
                    watched.add(node);
                }
                exposePageGlass(items);
                const payload = {
                    type: "glass", epoch: layout.epoch, width: innerWidth, height: innerHeight,
                    items: items.sort((a,b) => a.level - b.level)
                };
                const key = JSON.stringify(payload);
                if (last !== key && (last || items.length)) {
                    last = key;
                    post(payload);
                }
                if (!isolatedSheet && nodes.length && document.getAnimations().some(a => a.playState === "running" &&
                    a.effect?.getComputedTiming().endTime < Infinity)) {
                    schedule();
                }
            }

            // Explicit reads only. No page text, source, image addresses or internal IDs leave this call.
            Object.defineProperty(window, "__appAgentMeasure", {value(selectors, materials, epoch) {
                if (!layout?.active || epoch !== layout.epoch) return null;
                const rect = r => [r.x,r.y,r.width,r.height].map(Math.round);
                const rows = selectors.map(query => {
                    let matches;
                    try { matches = document.querySelectorAll(query); }
                    catch { return {error:"invalid selector"}; }
                    const node = matches[0];
                    if (!node) return {count:0};
                    const r = node.getBoundingClientRect(), style = getComputedStyle(node);
                    const row = {rect:rect(r)};
                    if (matches.length > 1) {
                        row.count = matches.length;
                        row.last = rect(matches[matches.length-1].getBoundingClientRect());
                    }
                    const x = r.x+r.width/2, y = r.y+r.height/2;
                    if (!r.width || !r.height || style.visibility === "hidden" || Number(style.opacity) === 0) {
                        row.hidden = true;
                    } else if (r.bottom<=0 || r.top>=innerHeight || r.right<=0 || r.left>=innerWidth) {
                        row.offscreen = true;
                    } else {
                        const overlays = (layout.overlays || []).filter(({rect:b}) =>
                            b && r.left<b.x+b.width && r.right>b.x && r.top<b.y+b.height && r.bottom>b.y);
                        if (overlays.length) row.overlays = overlays.slice(0,3).map(o => o.kind);
                        if (x>=0 && y>=0 && x<innerWidth && y<innerHeight &&
                            !node.contains(document.elementFromPoint(x,y))) row.centerCovered = true;
                    }
                    if (node.matches("details[data-appagent-sheet]"))
                        row.header = node.hasAttribute("data-aa-fading") ? "fade" : "inside";
                    const native = node.matches("[data-aa-native-surface],[data-aa-native-button]");
                    const blur = (style.backdropFilter || style.webkitBackdropFilter || "").includes("blur");
                    row.material = native ? materials[ids.get(node)] || "pending" : blur ? "css-blur" : "css";
                    if (!native && node.matches(field) && node.closest('[data-appagent-sheet-material="solid"]:not([data-aa-fading])'))
                        row.backing = "solid";
                    if (node.matches("[data-aa-actions] > button[data-aa-button]")) {
                        const face = getComputedStyle(node,"::before");
                        if (face.content !== "none") row.faceHeight = Math.round(r.height-(parseFloat(face.top)||0)-(parseFloat(face.bottom)||0));
                    }
                    return row;
                });
                return {scope:"live_workspace",viewport:[innerWidth,innerHeight],rows};
            }});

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
                for (const node of watched) {
                    node.removeAttribute("data-aa-native-button");
                    node.removeAttribute("data-aa-native-surface");
                }
                watched.clear();
                if (frame > 0) cancelAnimationFrame(frame);
                frame = 0;
                // Keep the previous payload so resume also reports an empty layout
                // when the last glass element disappeared during suspension.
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

    /// 页面只声明安全区以上的额外占位。过期文档和无效尺寸不能改变输入栏。
    public func inputBarLift(from body: [String: Any], epoch: Int) -> CGFloat? {
        guard body["epoch"] as? Int == epoch, let lift = body["lift"] as? CGFloat,
              lift.isFinite, lift >= 0, let width = body["width"] as? CGFloat,
              width.isFinite, width > 0, bounds.width > 0, bounds.height > 0 else {
            return nil
        }
        return min(bounds.height / 2, lift * bounds.width / width)
    }

    /// Keep the last painted material until the document reports its new geometry.
    public func invalidateGlassInteraction() {
        glassEpoch = -1
        for surface in surfaces.values {
            surface.isUserInteractionEnabled = false
        }
    }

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
        let reduceTransparency = UIAccessibility.isReduceTransparencyEnabled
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
            let material = WorkspaceGlassMaterial.resolve(item["material"] as? String,
                                                          reduceTransparency: reduceTransparency)
            // Never carry clipping, tint or a solid fallback across material changes.
            let surface: GlassSurface
            if let existing = previous[key], existing.material == material {
                surface = existing
                previous[key] = nil
            } else {
                surface = GlassSurface(material: material)
            }
            // Keep UIKit backdrops in the same back-to-front order as the document.
            if subviews.indices.contains(surfaces.count) == false || subviews[surfaces.count] !== surface {
                insertSubview(surface, at: surfaces.count)
            }
            surfaces[key] = surface
            surface.isUserInteractionEnabled = true
            var tint: UIColor?
            if let rgba = item["tint"] as? [UInt8], rgba.count == 4 {
                tint = UIColor(red: CGFloat(rgba[0]) / 255, green: CGFloat(rgba[1]) / 255,
                               blue: CGFloat(rgba[2]) / 255, alpha: CGFloat(rgba[3]) / 255)
            }
            surface.configure(rect, radius: radius * cssScale, topOnly: item["topOnly"] as? Bool == true,
                              interactive: interactive, tint: tint)
            let cut = item["cut"] as? CGFloat ?? 0
            let opacity = item["opacity"] as? CGFloat ?? 1
            surface.applyMask(cut: cut.isFinite ? max(0, cut * cssScale) : 0,
                              opacity: opacity.isFinite ? min(1, max(0, opacity)) : 1)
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
        for case let surface as GlassSurface in subviews.reversed() where surface.acceptsPresses {
            let local = surface.convert(point, from: self)
            if let mask = surface.mask, !mask.frame.contains(local) {
                continue
            }
            if let control = surface.hitTest(local, with: event) as? UIControl {
                return control
            }
        }
        return super.hitTest(point, with: event)
    }

    @objc private func activateGlassButton(_ control: UIControl, event: UIEvent) {
        guard glassEpoch >= 0, let touch = event.allTouches?.first(where: { touch in
            touch.view === control
        }), control.isDescendant(of: self) else {
            return
        }
        let point = touch.location(in: self)
        callAsyncJavaScript("window.__appAgentGlassClick(epoch, key, x, y)", arguments: [
            "epoch": glassEpoch, "key": control.tag, "x": point.x / cssScale, "y": point.y / cssScale
        ], in: nil, in: .page, completionHandler: nil)
    }

    func measureLayout(_ selectors: [String], epoch: Int) async throws -> JSONValue {
        let materials = glassEpoch == epoch ? Dictionary(uniqueKeysWithValues: surfaces.map {
            (String($0.key), String(describing: $0.value.material))
        }) : [:]
        return try await withCheckedThrowingContinuation { continuation in
            callAsyncJavaScript("return window.__appAgentMeasure(selectors, materials, epoch)",
                                arguments: ["selectors": selectors, "materials": materials, "epoch": epoch],
                                in: nil, in: .page) { result in
                continuation.resume(with: Result {
                    guard let raw = try result.get() as? [String: Any] else {
                        throw AppAgentWorkspaceH5Error.invalid("Layout changed. Retry measure.")
                    }
                    let data = try JSONSerialization.data(withJSONObject: raw)
                    return try JSONDecoder().decode(JSONValue.self, from: data)
                })
            }
        }
    }

    /// WKWebView.takeSnapshot also captures our native subviews against an empty backdrop.
    /// Render just the document so its transparent pixels expose the separately drawn material.
    func glassDocumentImage(_ configuration: WKSnapshotConfiguration) -> UIImage? {
        guard !surfaces.isEmpty, let window, bounds.width > 0, bounds.height > 0 else {
            return nil
        }
        let format = UIGraphicsImageRendererFormat()
        let ratio = (configuration.snapshotWidth.map { CGFloat(truncating: $0) } ?? bounds.width) / bounds.width
        format.scale = window.screen.scale * ratio
        var complete = false
        let image = UIGraphicsImageRenderer(size: bounds.size, format: format).image { _ in
            complete = scrollView.drawHierarchy(in: scrollView.frame, afterScreenUpdates: configuration.afterScreenUpdates)
        }
        return complete ? image : nil
    }

    /// Capture the visible composition only within native glass. Keep engine snapshots elsewhere.
    func drawLiveGlass(from page: UIView, in frame: CGRect) -> Bool {
        guard !surfaces.isEmpty, let window, page.window === window, isDescendant(of: page),
              glassEpoch >= 0, !page.isHidden, page.alpha == 1 else {
                  return false
              }
        let clip = UIBezierPath()
        for surface in surfaces.values where surface.mask == nil && !surface.isHidden {
            let rect = page.convert(surface.bounds, from: surface).intersection(frame)
            guard !rect.isEmpty else {
                continue
            }
            let corners: UIRectCorner = surface.topOnly ? [.topLeft, .topRight] : .allCorners
            clip.append(UIBezierPath(roundedRect: rect, byRoundingCorners: corners,
                                     cornerRadii: CGSize(width: surface.radius, height: surface.radius)))
        }
        guard !clip.isEmpty, let context = UIGraphicsGetCurrentContext() else {
            return false
        }
        context.saveGState()
        defer {
            context.restoreGState()
        }
        clip.addClip()
        return page.drawHierarchy(in: page.bounds, afterScreenUpdates: false)
    }

    /// Offscreen WebKit snapshots have no UIKit backdrop to sample.
    func drawGlassFallback(in frame: CGRect) {
        for case let surface as GlassSurface in subviews {
            let rect = surface.frame.offsetBy(dx: frame.minX, dy: frame.minY)
            guard let context = UIGraphicsGetCurrentContext() else { return }
            context.saveGState()
            defer { context.restoreGState() }
            if let mask = surface.mask {
                context.clip(to: mask.frame.offsetBy(dx: rect.minX, dy: rect.minY))
                context.setAlpha(mask.alpha)
            }
            surface.captureFill.setFill()
            let corners: UIRectCorner = surface.topOnly ? [.topLeft, .topRight] : .allCorners
            UIBezierPath(roundedRect: rect, byRoundingCorners: corners,
                         cornerRadii: CGSize(width: surface.radius, height: surface.radius)).fill()
        }
    }
}

enum WorkspaceGlassMaterial {
    case regular, clear, blur, solid, inset

    static func resolve(_ requested: String?, reduceTransparency: Bool) -> Self {
        if reduceTransparency { return requested == "clear" ? .inset : .solid }
        #if compiler(>=6.2)
        if #available(iOS 26.0, *) {
            switch requested {
            case "clear": return .clear
            case "blur": return .blur
            default: return .regular
            }
        }
        #endif
        return .blur
    }
}

private final class GlassSurface: UIVisualEffectView {
    let material: WorkspaceGlassMaterial
    var controls: [Int: UIControl] = [:]
    private(set) var acceptsPresses = false
    private(set) var radius: CGFloat = 0
    private(set) var topOnly = false

    init(material: WorkspaceGlassMaterial) {
        self.material = material
        super.init(effect: material == .blur ? UIBlurEffect(style: .systemMaterial) : nil)
        accessibilityElementsHidden = true
        overrideUserInterfaceStyle = .light
        switch material {
        case .solid, .inset:
            contentView.backgroundColor = material == .solid ? .systemBackground : .secondarySystemBackground
            clipsToBounds = true
        case .blur:
            clipsToBounds = true
        case .regular, .clear:
            break
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    private var materialTint: UIColor?

    var captureFill: UIColor {
        materialTint ?? contentView.backgroundColor ?? UIColor.white.withAlphaComponent(0.90)
    }

    // Keep the effect view itself at full alpha so UIKit can sample its backdrop.
    func applyMask(cut: CGFloat, opacity: CGFloat) {
        guard cut > 0 || opacity < 1 else {
            mask = nil
            return
        }
        let visible = mask ?? UIView()
        visible.backgroundColor = .black
        visible.alpha = opacity
        visible.frame = CGRect(x: 0, y: 0, width: bounds.width, height: max(0, bounds.height - cut))
        mask = visible
    }

    func configure(_ rect: CGRect, radius: CGFloat, topOnly: Bool, interactive: Bool, tint: UIColor?) {
        frame = rect
        let clampedRadius = min(radius, min(rect.width, rect.height) / 2)
        let cornersChanged = self.topOnly != topOnly || self.radius != clampedRadius
        self.topOnly = topOnly
        self.radius = clampedRadius
        #if compiler(>=6.2)
        if #available(iOS 26.0, *), material == .regular || material == .clear {
            if effect == nil || acceptsPresses != interactive || materialTint != tint {
                let glass = UIGlassEffect(style: material == .clear ? .clear : .regular)
                overrideUserInterfaceStyle = tint == nil ? .light : .unspecified
                materialTint = tint
                if let tint { glass.tintColor = tint }
                if interactive { glass.isInteractive = true }
                effect = glass
                acceptsPresses = interactive
            }
            if cornersChanged {
                cornerConfiguration = .uniformEdges(topRadius: .fixed(Double(clampedRadius)),
                                                     bottomRadius: .fixed(topOnly ? 0 : Double(clampedRadius)))
            }
            return
        }
        #endif
        guard cornersChanged else { return }
        layer.maskedCorners = topOnly ? [.layerMinXMinYCorner, .layerMaxXMinYCorner]
            : [.layerMinXMinYCorner, .layerMaxXMinYCorner, .layerMinXMaxYCorner, .layerMaxXMaxYCorner]
        layer.cornerRadius = self.radius
    }
}
#endif
