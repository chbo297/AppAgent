/// Workspace 预览与宿主保存页共用的 H5 底部面板。页面声明标记以启用样式和手势。
public enum AppAgentWorkspaceSheet {
    // 原生材质拥有底色和边缘。独立级联层隔离页面主题，内容、图标和布局仍由页面提供。
    private static func nativeMaterial(hasSlot: Bool) -> String {
        let surfaces = hasSlot ? AppAgentWorkspaceGlassBridge.sheetSelector + "," + AppAgentWorkspaceGlassBridge.groups + "," : ""
        let reset = """
        \(surfaces)
        [data-aa-native-surface], [data-aa-native-button],
        [data-aa-field]:not([data-aa-field="plain"],[data-aa-material="plain"]) > :is(input,button):not([data-aa-material]),
        [data-aa-floating]:not([data-aa-floating="plain"]) > button:not([data-aa-material]),
        [data-appagent-glass="interactive"] button:not([data-aa-material]) {
            background:transparent !important;
            -webkit-backdrop-filter:none !important; backdrop-filter:none !important;
            border:none !important; box-shadow:none !important;
        }
        """
        // Earlier WebKit versions ignore the entire cascade layer.
        if #available(iOS 15.4, macCatalyst 15.4, macOS 12.3, *) {
            return "@layer appagent-material { \(reset) }"
        }
        return reset
    }

    // A browser backdrop is a substitute for UIKit, never an overlay on it.
    private static let webSelector = ":is(" + [
        AppAgentWorkspaceGlassBridge.groups, AppAgentWorkspaceGlassBridge.floatingTabs,
        AppAgentWorkspaceGlassBridge.field, AppAgentWorkspaceGlassBridge.button
    ].joined(separator: ",") + ")"
    private static let webMaterial = """
        \(webSelector) {
            background:Canvas; box-shadow:none; border:0;
        }
        @supports ((-webkit-backdrop-filter:blur(1px)) or (backdrop-filter:blur(1px))) {
            \(webSelector) {
                background:transparent; -webkit-backdrop-filter:blur(18px); backdrop-filter:blur(18px);
            }
        }
        @media (prefers-reduced-transparency: reduce) {
            \(webSelector) {
                background:Canvas; -webkit-backdrop-filter:none; backdrop-filter:none;
            }
        }
        """

    /// 放在页面自有样式之前，以便业务页面覆盖。
    public static func styleSheet(reservingTopControl: Bool, hasSlot: Bool = true) -> String {
        """
        :root {
            --appagent-top-controls: \(reservingTopControl ? 56 : 0)px;
            --appagent-safe-top: env(safe-area-inset-top, 0px);
            --appagent-safe-right: env(safe-area-inset-right, 0px);
            --appagent-safe-bottom: env(safe-area-inset-bottom, 0px);
            --appagent-safe-left: env(safe-area-inset-left, 0px);
        }
        [data-appagent-top], details[data-appagent-sheet] {
            position: fixed;
            box-sizing: border-box;
            left: calc(var(--appagent-safe-left) + var(--aa-edge,8px));
            right: calc(var(--appagent-safe-right) + var(--aa-edge,8px));
            margin-inline: auto;
            pointer-events: auto;
        }
        [data-appagent-top] {
            top: calc(var(--appagent-safe-top) + 8px + var(--appagent-top-label-offset, 0px));
            translate: var(--appagent-top-label-translate, none);
            width: fit-content;
            max-width: 640px;
        }
        [data-appagent-avoid-toggle] {
            box-sizing: border-box;
            padding-left: var(--appagent-toggle-clearance-left, 0px);
        }
        details[data-appagent-sheet] {
            --aa-edge: max(0px,var(--aa-sheet-inset,var(--aa-default-edge,0px)));
            --aa-floor: max(0px,var(--aa-sheet-bottom,var(--aa-default-edge,0px)));
            --sheet-bottom: max(var(--appagent-safe-bottom), var(--appagent-input-clearance, 0px));
            --sheet-limit: var(--appagent-sheet-max-height, 60vh);
            --sheet-height: min(var(--sheet-limit),
                calc(100vh - var(--appagent-safe-top) - var(--appagent-top-controls, 0px) - var(--sheet-bottom) - 16px));
            bottom: calc(var(--sheet-bottom) + 8px);
        }
        :where(details[data-appagent-sheet]) {
            background: Canvas;
            color: CanvasText;
            border-radius: 14px;
            box-shadow:none;
            font: 15px/1.45 -apple-system, sans-serif;
        }
        \(nativeMaterial(hasSlot: hasSlot))
        \(webMaterial)
        details[data-appagent-sheet]:is([data-appagent-sheet="attached"],[data-aa-fading]) {
            --sheet-inner-bottom: max(var(--appagent-safe-bottom), var(--appagent-input-clearance, 0px));
            --sheet-bottom: 0px;
            bottom: 0;
            padding-bottom: var(--sheet-inner-bottom);
        }
        :where(details[data-appagent-sheet="attached"],details[data-appagent-sheet-layout="viewport"]) {
            border-end-start-radius: 0;
            border-end-end-radius: 0;
        }
        :where(details[data-appagent-sheet="floating"]) {
            --aa-default-edge:8px;
            --aa-default-header:16px;
            border-radius:36px;
        }
        /* Fade the backing only. The header, its material and its hit area stay intact. */
        :where(details[data-appagent-sheet][data-aa-fading]) {
            background:linear-gradient(transparent,var(--aa-sheet-color,Canvas) var(--aa-fade,var(--appagent-measured-summary,64px)));
            box-shadow:none;
        }
        @layer appagent-material {
            details[data-appagent-sheet][data-aa-fading] {
                border-top-left-radius:0 !important;
                border-top-right-radius:0 !important;
            }
        }
        details[data-appagent-sheet]:not([open]) {
            height: auto;
            min-height: 0;
        }
        details[data-appagent-sheet][data-appagent-sheet-size="medium"] {
            --sheet-limit: min(var(--appagent-sheet-mid-height, 40vh), var(--appagent-sheet-max-height, 60vh));
        }
        details[data-appagent-sheet][open]:is([data-appagent-sheet-size="medium"], [data-appagent-sheet-size="large"]) {
            height: var(--sheet-height);
            min-height: 0;
        }
        details[data-appagent-sheet][data-appagent-sheet-layout="viewport"] {
            bottom: var(--aa-floor);
            box-sizing: border-box;
            --sheet-obstruction: max(0px, calc(max(var(--appagent-input-clearance, 0px), var(--aa-page-bottom, 0px)) - var(--aa-floor)));
            --sheet-inner-bottom: max(calc(var(--appagent-safe-bottom) - var(--aa-floor)), var(--sheet-obstruction));
            --sheet-available: max(0px, calc(var(--appagent-sheet-viewport-height, 100vh)
                - var(--appagent-safe-top) - var(--aa-floor) - var(--sheet-inner-bottom)));
            --sheet-summary: var(--appagent-measured-summary, var(--appagent-sheet-summary-height, 48px));
            --sheet-body: var(--sheet-available);
            --sheet-height: calc(max(var(--sheet-summary), var(--sheet-body)) + var(--sheet-inner-bottom));
            padding-bottom: var(--sheet-inner-bottom);
            overflow: hidden;
        }
        details[data-appagent-sheet][data-appagent-sheet-layout="viewport"][data-appagent-sheet-size="medium"] {
            --sheet-body: calc(var(--sheet-available) / 2);
        }
        details[data-appagent-sheet] > summary {
            box-sizing: border-box;
            display: block;
            min-height: var(--appagent-sheet-summary-height, 48px);
            padding:var(--aa-header-inset,var(--aa-default-header,8px));
            padding-block:6px;
            user-select: none;
            -webkit-user-select: none;
            cursor: pointer;
            touch-action: none;
        }
        details[data-appagent-sheet][data-aa-fading] > summary {
            padding-block:0 12px;
        }
        /* A direct accessory shares the row. Arbitrary wrapped headers keep their own layout. */
        details[data-appagent-sheet] > summary:where(:has(> [data-aa-field] + button)) {
            display:grid;
            grid-template-columns:minmax(0,1fr) auto;
            align-items:center;
            column-gap:var(--aa-header-gap,8px);
        }
        :where(details[data-appagent-sheet] > summary > [data-aa-field] + button[data-appagent-glass]) {
            width:var(--aa-height,var(--aa-field-height,52px));
            height:var(--aa-height,var(--aa-field-height,52px));
            padding:4px;
        }
        :where(details[data-appagent-sheet] > summary > [data-aa-field] + button[data-appagent-glass] > img) {
            display:block;
            width:100%;
            height:100%;
            object-fit:cover;
            border-radius:inherit;
        }
        :where(details[data-aa-fading] > summary > [data-aa-field]:not([data-aa-field="plain"],[data-aa-material="plain"])) {
            --aa-field-radius:999px;
        }
        :where(details[data-appagent-sheet="floating"] > summary) {
            --aa-field-height:44px;
            --aa-field-radius:999px;
        }
        details[data-appagent-sheet-layout="viewport"] > summary {
            margin-left:var(--aa-header-clearance,0px);
        }
        details[data-appagent-sheet] > summary::-webkit-details-marker {
            display: none;
        }
        :where([data-aa-above]) {
            position:fixed;
            right:calc(var(--appagent-safe-right,0px) + 16px);
            pointer-events:auto;
        }
        /* Opting into tracking gives the anchor the vertical axis, even over a fallback bottom. */
        [data-aa-above] {
            top:auto !important;
            bottom:calc(var(--aa-sheet-edge,var(--appagent-safe-bottom,0px)) + var(--aa-gap,12px)) !important;
        }
        /* A page layer is an explicit opt-in. Keep slot tools below the sheet even with author z-index. */
        @layer appagent-stack {
            [data-aa-floating]:not([data-aa-layer="page"],details[data-appagent-sheet] *) {
                z-index:1 !important;
            }
            details[data-appagent-sheet-layout="viewport"] {
                z-index:2 !important;
            }
            [data-aa-floating][data-aa-layer="page"], body > aa-tabbar:not([variant="inline"]), body > [data-aa-dock] {
                z-index:3 !important;
            }
        }
        :where(details[data-aa-page-glass]) {
            mask:var(--aa-page-glass);
            mask-composite:exclude;
        }
        [data-aa-floating][data-aa-clipped] {
            clip-path:inset(0 0 var(--aa-tool-cut) 0);
        }
        :where([data-aa-floating][data-aa-above]) {
            opacity:var(--aa-tool-opacity,1);
        }
        [data-aa-above][data-aa-crowded] {
            visibility:hidden;
            pointer-events:none;
        }
        [data-aa-floating] {
            display:inline-flex;
            flex-direction:column;
            align-items:center;
            justify-content:center;
            border-radius:var(--aa-radius,999px);
            --aa-icon-size:22px;
        }
        button[data-aa-floating], [data-aa-floating] > button {
            display:inline-flex;
            align-items:center;
            justify-content:center;
            min-width:var(--aa-button-size,44px);
            min-height:var(--aa-button-size,44px);
            font:inherit;
            color:inherit;
            touch-action:manipulation;
        }
        :where([data-aa-floating]), :where([data-aa-floating]) > button {
            box-sizing:border-box;
            padding:0;
            border:0;
            background:transparent;
            box-shadow:none;
        }
        :where([data-aa-floating]) > button:disabled, button[data-aa-floating]:disabled {
            opacity:.45;
        }
        :where([data-aa-floating="plain"]) {
            background:Canvas;
            color:CanvasText;
        }
        :where([data-aa-field]) {
            display:flex;
            align-items:center;
            box-sizing:border-box;
            min-width:0;
            min-height:var(--aa-height,var(--aa-field-height,52px));
            padding:0 6px;
            gap:var(--aa-gap,0px);
            border-radius:var(--aa-radius,var(--aa-field-radius,12px));
            color:CanvasText;
            font:400 17px/1.25 -apple-system,system-ui,sans-serif;
            --aa-default-icon-size:20px;
        }
        /* A leading symbol has no button padding of its own. Keep icon-only hit targets centered. */
        :where([data-aa-field]:not([data-aa-field="plain"]):has(> aa-icon:first-child)) {
            padding-inline-start:16px;
        }
        :where([data-aa-field]:not([data-aa-field="plain"]):has(> button:first-child:not([data-aa-icon-only]) > aa-icon:first-child)) {
            padding-inline-start:10px;
        }
        :where([data-aa-field] > :is(input,button)) {
            display:flex;
            align-items:center;
            justify-content:center;
            font:inherit;
            color:inherit;
            min-width:44px;
            min-height:44px;
            background:transparent;
            border:none;
            padding:0 6px;
            gap:8px;
        }
        :where([data-aa-field] > input,[data-aa-field] > button:first-child:not(:has(~ input)),
               [data-aa-field]:not([data-aa-field="plain"]) > aa-icon:first-child + button:not([data-aa-icon-only],:has(~ input))) {
            flex:1;
            min-width:0;
            justify-content:flex-start;
            text-align:start;
        }
        :where([data-aa-field] > input) {
            -webkit-appearance:none;
            appearance:none;
            user-select:text;
            -webkit-user-select:text;
            touch-action:auto;
        }
        :where([data-appagent-top] [data-aa-field],[data-appagent-top][data-aa-field]) {
            --aa-field-radius:999px;
        }
        :where(button[data-appagent-glass], [data-appagent-glass="interactive"]) {
            border-radius: 999px;
        }
        \(AppAgentWorkspaceControls.buttonStyle)
        :where([data-aa-field]) > button[data-aa-button]:not([data-aa-material]) {
            color:inherit; font:inherit; padding:0 6px; gap:var(--aa-gap,8px);
        }
        :where([data-aa-field]) > button[data-aa-button]:first-child:not([data-aa-icon-only],:has(~ input)) {
            min-width:0; justify-content:flex-start; text-align:start;
            white-space:nowrap; overflow:hidden; text-overflow:ellipsis;
        }
        :where([data-aa-field]) > button[data-aa-button][data-aa-icon-only] {
            --aa-default-icon-size:20px;
        }
        :where(details[data-appagent-sheet-material="solid"]:not([data-aa-fading])) {
            background:var(--aa-sheet-color,Canvas);
        }
        :is([data-aa-field],button[data-aa-button])[data-aa-material="solid"] {
            background:var(--aa-fill,Canvas);
        }
        :is([data-aa-field],button[data-aa-button])[data-aa-material="outline"] {
            background:transparent; border:1px solid var(--aa-stroke,GrayText);
        }
        :is([data-aa-field],button[data-aa-button])[data-aa-material="inset"],
        details:is([data-appagent-sheet-material="solid"],[data-appagent-sheet-material="plain"]):not([data-aa-fading])
            [data-aa-field]:not([data-aa-field="plain"],[data-aa-material]) {
            background:var(--aa-fill,rgba(118,118,128,.12));
            -webkit-backdrop-filter:none; backdrop-filter:none;
        }
        /* On an opaque sheet WebKit can only blur a flat color. Keep the field distinguishable. */
        details[data-appagent-sheet-material="solid"]:not([data-aa-fading]) [data-aa-field]:not([data-aa-field="plain"],[data-aa-native-surface]):is([data-aa-material="glass"],[data-aa-material="blur"]) {
            background-color:var(--aa-fill,rgba(118,118,128,.12));
        }
        details[data-appagent-sheet]:where(:not([data-aa-fading])) > summary::before {
            content: "";
            display: block;
            grid-column:1 / -1;
            width: 32px;
            height: 4px;
            margin: 0 auto 4px;
            border-radius: 2px;
            background: currentColor;
            opacity: .35;
        }
        details[data-appagent-sheet-dragging] {
            box-sizing: border-box !important;
            height: var(--appagent-sheet-drag-height) !important;
            min-height: 0 !important;
            overflow: hidden !important;
            transition: none !important;
        }
        details[data-appagent-sheet-continuous] > :nth-child(2) {
            touch-action: pan-x pinch-zoom;
            scroll-behavior: auto;
            overflow-anchor: none;
        }
        details[data-appagent-sheet-continuous][data-appagent-sheet-dragging] {
            --sheet-height: var(--appagent-sheet-drag-height) !important;
        }
        details[data-appagent-sheet-layout="viewport"][data-aa-has-footer] > :nth-child(3) {
            position:absolute;
            bottom:var(--sheet-inner-bottom);
            left:var(--aa-footer-inset,0px);
            right:var(--aa-footer-inset,0px);
            margin:0;
        }
        /* Keep the detents and collapsed header above the bar. Only the scrollable body extends under it. */
        details[data-appagent-sheet][data-appagent-sheet-layout="viewport"][open]:not([data-aa-has-footer]) {
            --sheet-body-inset: var(--sheet-obstruction);
            padding-bottom: var(--sheet-body-inset);
        }
        :where(details[data-appagent-sheet-layout="viewport"]:not([data-aa-has-footer]) > :nth-child(2)) {
            padding-bottom: max(0px, calc(var(--sheet-inner-bottom) - var(--sheet-body-inset, 0px)));
        }
        details[data-appagent-sheet][data-appagent-sheet-layout="viewport"][open][data-aa-scroll-under]:not([data-aa-has-footer]) {
            --sheet-body-inset:0px;
        }
        details[data-aa-scroll-under][open] > :nth-child(2) {
            /* A page's inline padding shorthand must not hide the last row behind the bar. */
            padding-bottom:var(--sheet-inner-bottom) !important;
            scroll-padding-bottom:var(--sheet-inner-bottom);
        }
        details[data-appagent-sheet][data-aa-collapsed]:not([data-appagent-sheet-dragging]) > :nth-child(2) {
            visibility:hidden;
        }
        details[data-appagent-sheet] > :nth-child(2) {
            box-sizing: border-box;
            max-height: max(0px, calc(var(--sheet-height) - var(--appagent-measured-summary, var(--appagent-sheet-summary-height, 48px)) - var(--sheet-body-inset, var(--sheet-inner-bottom, 0px)) - var(--aa-footer-height, 0px)));
            overflow-y: auto;
            overscroll-behavior: contain;
            padding-inline: 16px;
        }
        """
    }

    /// 渲染器将此脚本嵌入页面闭包，传入布局并向自定义页面提供 enableSheetSwipe。
    /// 标记为 data-appagent-sheet 的面板自动绑定，触摸处理只更新 DOM。
    public static let script = script(isolated: false)

    // 离屏 WebKit 不保证动画帧。验证时在微任务中完成相同测量，直接提交吸附终点。
    static func script(isolated: Bool) -> String {
        """
            const isolatedSheet = \(isolated);
            const boundSheets = new WeakSet();
            const reportSheetDrag = typeof setSheetTouchDragging === "function"
                ? setSheetTouchDragging : () => {};
            const reportSheetAnimation = typeof trackSheetTouchAnimation === "function"
                ? trackSheetTouchAnimation : () => {};
            const observedChrome = new WeakSet();
            const viewportSelector = 'details[data-appagent-sheet][data-appagent-sheet-layout="viewport"]';
            const pageBarSelector = 'body > aa-tabbar:not([variant="inline"]),body > [data-aa-dock]';
            let pageBar = null;
            const viewportAnimations = new WeakMap();
            let sheetLayout = null;
            let sheetLayoutPending = false;
            const scheduleSheetLayout = isolatedSheet ? queueMicrotask : requestAnimationFrame;
            let lastSheetPosition = null;
            const reportSheetPosition = typeof reportWorkspaceSheet === "function"
                ? reportWorkspaceSheet : () => {};

            const sheetStops = new WeakMap();
            let stopSheetMotion = null;

            function validStop(value) {
                return value === "collapsed" || (/^\\d+(?:\\.\\d+)?(%|px)$/.test(value) &&
                    parseFloat(value) > 0 && (!value.endsWith("%") || parseFloat(value) <= 100));
            }

            function sheetFooter(sheet) {
                const footer = sheet.children[2];
                return footer && !footer.matches("script,style,template,link") ? footer : null;
            }

            let lastLift = "";
            function measurePageBottom() {
                // The dock is independent of the overlay. A sheet is optional.
                const bar = document.querySelector(pageBarSelector);
                if (bar !== pageBar) {
                    if (pageBar) {
                        chromeSizeObserver.unobserve(pageBar);
                        observedChrome.delete(pageBar);
                    }
                    pageBar = bar;
                    if (bar) {
                        observeChrome(bar);
                    }
                }
                // WebKit can still have its pre-resize viewport when the host reports new insets.
                // Read the bar's own bottom edge and size together, never mix the two viewports.
                const barStyle = bar && getComputedStyle(bar);
                // A page bar can also be anchored to the bottom of an absolute, full-screen layout.
                const pinned = barStyle?.position === "fixed" || (barStyle?.position === "absolute" &&
                    bar.matches("aa-tabbar") && bar.getBoundingClientRect().top >= innerHeight / 2);
                const reserved = bar?.offsetHeight && pinned
                    ? Math.max(0, bar.offsetHeight + (parseFloat(barStyle.bottom) || 0) + (parseFloat(barStyle.marginBottom) || 0)) : 0;
                const override = document.body?.dataset.aaInputLift;
                const custom = override?.trim() && Number.isFinite(Number(override)) && Number(override) >= 0;
                const extra = Math.max(0, reserved - (sheetLayout.insets?.bottom || 0));
                const lift = custom ? Number(override) : extra ? Math.ceil(extra) + 4 : 0;
                const key = [sheetLayout.epoch, sheetLayout.width, lift].join(":");
                if (!isolatedSheet && key !== lastLift) {
                    lastLift = key;
                    post({
                        type:"pageBottom", epoch:sheetLayout.epoch, width:sheetLayout.width, lift
                    });
                }
                pageHandlesInput = Boolean(reserved || custom);
                const clearance = pageHandlesInput ? 0 : inputClearance;
                const root = document.documentElement.style;
                if (root.getPropertyValue("--appagent-input-clearance") !== clearance + "px") {
                    root.setProperty("--appagent-input-clearance",clearance + "px");
                }
                if (!sheetLayout.hasSlot && typeof glassLayout !== "undefined") {
                    glassLayout.schedule();
                }
                // Keep the page bar anchored. Only the sheet body needs room for the expanded input.
                return reserved && !custom ? Math.max(reserved,inputClearance) : reserved;
            }

            function measureStops(sheet, reserved) {
                sheet.style.setProperty("--aa-page-bottom", reserved + "px");
                const style = getComputedStyle(sheet);
                // The gap already clears part of the safe area, input or page bar.
                const gap = Math.max(0, parseFloat(style.bottom) || 0);
                const bottom = Math.max(gap, reserved, parseFloat(style.getPropertyValue("--appagent-safe-bottom")) || 0,
                    parseFloat(style.getPropertyValue("--appagent-input-clearance")) || 0);
                const available = Math.max(0, sheetLayout.height - (sheetLayout.insets?.top || 0) - bottom);
                const header = sheet.firstElementChild.offsetHeight;
                // Native details hides all siblings of summary when closed. Keep the footer mounted
                // and collapse only the body for the three-part layout.
                const footer = sheetFooter(sheet);
                sheet.toggleAttribute("data-aa-scroll-under", !footer && !inputClearance && reserved > 0 &&
                    !!pageBar?.matches('\(AppAgentWorkspaceGlassBridge.floatingTabs)'));
                if (footer) {
                    sheet.open = true;
                    observeChrome(footer);
                }
                const footerHeight = footer?.offsetHeight || 0;
                sheet.style.setProperty("--aa-footer-height", footerHeight + "px");
                const summary = Math.min(available, header + footerHeight);
                function stopHeight(value) {
                    if (value === "collapsed") {
                        return summary;
                    }
                    const size = value.endsWith("%") ? available * (parseFloat(value) / 100) : parseFloat(value);
                    return Math.max(summary, Math.min(size, available));
                }
                sheet.style.setProperty("--appagent-measured-summary", header + "px");
                const requested = (sheet.dataset.appagentSnaps || "").split(/\\s+/).filter(validStop);
                let initial = sheet.dataset.appagentInitial;
                if (!requested.length) {
                    const height = validStop(initial) ? stopHeight(initial) : null;
                    if (height !== null && (height === summary || height === available)) {
                        initial = height === summary ? "collapsed" : "100%";
                    }
                    requested.push("collapsed", height > summary && height < available ? initial : "50%", "100%");
                }
                const stops = new Map();
                for (const value of requested) {
                    const body = stopHeight(value);
                    if (!stops.has(body)) {
                        const detent = body >= available ? "full" : body <= summary ? "collapsed"
                            : body === available / 2 ? "half" : "custom";
                        stops.set(body, {
                            value, body, detent, gap, height: body + bottom - gap
                        });
                    }
                }
                return {
                    stops: Array.from(stops.values()).sort((a, b) => a.height - b.height), initial, bottom, available
                };
            }

            function viewportDetent(sheet) {
                const stops = sheetStops.get(sheet);
                return stops ? stops.index : 0;
            }

            function applyStop(sheet, metrics, index) {
                const {stops} = metrics;
                const stop = stops[index];
                sheetStops.set(sheet, { ...metrics, index });
                sheet.dataset.appagentSheetSize = stop.detent === "full" ? "large" : "medium";
                sheet.style.setProperty("--sheet-body", stop.body + "px");
                const collapsed = stop.detent === "collapsed";
                const footer = sheetFooter(sheet);
                sheet.open = !collapsed || !!footer;
                sheet.toggleAttribute("data-aa-collapsed", collapsed && !!footer);
                if (footer) {
                    sheet.firstElementChild.setAttribute("aria-expanded", String(!collapsed));
                } else if (sheet.hasAttribute("data-aa-has-footer")) {
                    sheet.firstElementChild.removeAttribute("aria-expanded");
                }
                sheet.toggleAttribute("data-aa-has-footer", !!footer);
                sheet.toggleAttribute("data-appagent-sheet-continuous", stops.length > 1);
                if (index < stops.length - 1 && sheet.children[1]?.scrollTop) {
                    sheet.children[1].scrollTop = 0;
                }
            }

            function publishSheetPosition(sheet, changedByUser) {
                positionAnchors();
                let position = null;
                if (sheet) {
                    const {
                        stops, index
                    } = sheetStops.get(sheet);
                    const {
                        value, height, detent, gap
                    } = stops[index];
                    position = {
                        index, snap: value, height, detent,
                        allowsFollowing: sheet.getAttribute("data-aa-sheet-follow") !== "false",
                        top: Math.max(0, sheetLayout.height - gap - height),
                        collapsedTop: Math.max(0, sheetLayout.height - gap - stops[0].height)
                    };
                }
                const signature = JSON.stringify([sheetLayout.epoch, sheetLayout.binding, position]);
                if (signature !== lastSheetPosition || changedByUser) {
                    lastSheetPosition = signature;
                    reportSheetPosition(position, changedByUser);
                    sheet?.dispatchEvent(new CustomEvent("appagent:sheetchange", {
                        bubbles: true, detail: {
                            ...position, changedByUser
                        }
                    }));
                }
            }

            function refreshViewportSheet() {
                if (!sheetLayout?.active || sheetLayoutPending) {
                    return;
                }
                sheetLayoutPending = true;
                scheduleSheetLayout(() => {
                    sheetLayoutPending = false;
                    if (!sheetLayout?.active) {
                        return;
                    }
                    const reserved = measurePageBottom();
                    let sheet = document.querySelector(viewportSelector);
                    if (!sheet) {
                        sheet = document.querySelector(sheetSelector + ':is([data-appagent-snaps],[data-appagent-initial],[data-appagent-sheet="floating"]):not([data-appagent-sheet-layout])')
                            || (sheetLayout.prefersViewportSheet || !sheetLayout.hasSlot ? document.querySelector(sheetSelector) : null);
                        if (sheet?.hasAttribute("data-appagent-sheet-layout")) {
                            sheet = null;
                        }
                        if (sheet) {
                            sheet.dataset.appagentSheetLayout = "viewport";
                        }
                    }
                    if (!sheet?.firstElementChild) {
                        publishSheetPosition(null, false);
                        return;
                    }
                    if (sheet.hasAttribute("data-appagent-sheet-dragging")) {
                        return;
                    }
                    const metrics = measureStops(sheet, reserved);
                    const {stops, initial} = metrics;
                    const previous = sheetStops.get(sheet);
                    const target = previous ? previous.stops[previous.index].value : initial;
                    let index = stops.findIndex(stop => stop.value === target);
                    if (index < 0) {
                        const size = sheetSize(sheet);
                        index = previous ? Math.min(previous.index, stops.length - 1)
                            : size && !sheet.open ? 0 : size === "large" ? stops.length - 1
                            : Math.min(1, stops.length - 1);
                    }
                    applyStop(sheet, metrics, index);
                    publishSheetPosition(sheet, false);
                });
            }

            function setSheetSnap(sheet, snap) {
                const current = sheetStops.get(sheet);
                if (!current || !sheetLayout?.active || !sheet.isConnected || sheet.hasAttribute("data-appagent-sheet-dragging")) {
                    return false;
                }
                const index = current.stops.findIndex(item => item.value === snap);
                if (index < 0) {
                    return false;
                }
                commitViewportSheet(sheet, index, sheet.getBoundingClientRect().height, current.index, false);
                return true;
            }

            function commitViewportSheet(sheet, index, fromHeight, previousIndex, changedByUser = true) {
                const metrics = sheetStops.get(sheet);
                const height = metrics.stops[index].height;
                applyStop(sheet, metrics, index);
                viewportAnimations.get(sheet)?.cancel();
                if (!isolatedSheet && !matchMedia("(prefers-reduced-motion: reduce)").matches && Math.abs(height - fromHeight) > 1) {
                    const animation = sheet.animate([{
                        height: fromHeight + "px"
                    }, {
                        height: height + "px"
                    }],
                        {
                            duration: 220, easing: "ease-out"
                        });
                    viewportAnimations.set(sheet, animation);
                    reportSheetAnimation(animation);
                }
                if (index !== previousIndex) {
                    publishSheetPosition(sheet, changedByUser);
                }
            }
            // Safe-area padding can change without resizing the content box.
            function observeChrome(element) {
                if (!observedChrome.has(element)) {
                    observedChrome.add(element);
                    chromeSizeObserver.observe(element, {
                        box: "border-box"
                    });
                }
            }

            // Header and footer measurements constrain the parent, itself observed by anchors.
            // Commit once outside ResizeObserver delivery. Detached WebKit may not run animation frames.
            const resizedChrome = new Set();
            const chromeSizeObserver = new ResizeObserver(entries => {
                if (!resizedChrome.size) {
                    if (isolatedSheet) {
                        setTimeout(commitChromeSizes, 0);
                    } else {
                        requestAnimationFrame(commitChromeSizes);
                    }
                }
                for (const {target} of entries) {
                    resizedChrome.add(target);
                }
            });
            function commitChromeSizes() {
                for (const target of resizedChrome) {
                    if (target === pageBar) {
                        refreshViewportSheet();
                        continue;
                    }
                    const sheet = target.parentElement;
                    const isFooter = sheet && target === sheetFooter(sheet);
                    if (!target.isConnected || !sheet?.matches("details[data-appagent-sheet]") ||
                        (!isFooter && target !== sheet.firstElementChild)) {
                        chromeSizeObserver.unobserve(target);
                        observedChrome.delete(target);
                        continue;
                    }
                    const height = target.offsetHeight + "px";
                    const key = isFooter ? "--aa-footer-height" : "--appagent-measured-summary";
                    if (sheet.style.getPropertyValue(key) !== height) {
                        sheet.style.setProperty(key, height);
                        if (sheet.matches(viewportSelector)) {
                            refreshViewportSheet();
                        }
                    }
                }
                resizedChrome.clear();
            }
            function isWorkspaceSheetTouchTarget(element) {
                return boundSheets.has(element) || (element.tagName === "SUMMARY"
                    && boundSheets.has(element.parentElement) && element.parentElement.firstElementChild === element);
            }

            function sheetOwnsTouch(sheet, target) {
                if (sheet.matches(viewportSelector) && sheetFooter(sheet)?.contains(target)) {
                    return false;
                }
                for (let node = target; node && node !== sheet; node = node.parentElement) {
                    if (boundSheets.has(node) || node.matches("input,select,textarea,[contenteditable]:not([contenteditable=false])")) {
                        return false;
                    }
                    if (node === sheet.children[1] && sheetStops.get(sheet)?.stops.length > 1) {
                        continue;
                    }
                    const overflow = getComputedStyle(node).overflowY;
                    if (["auto", "scroll", "overlay"].includes(overflow) && node.scrollHeight > node.clientHeight + 1) {
                        return false;
                    }
                }
                return true;
            }
            function sheetSize(sheet) {
                const size = sheet.dataset.appagentSheetSize;
                return size === "medium" || size === "large" ? size : null;
            }
            function stepSheet(sheet, open, size, up) {
                if (size === null) {
                    sheet.open = up;
                    return;
                }
                sheet.dataset.appagentSheetSize = up && open ? "large" : "medium";
                sheet.open = up || (open && size === "large");
            }
            // CSS and native glass share one decision, including after a header is replaced.
            function updateSheetBacking(sheet, summary) {
                const style = sheet.dataset.appagentSheet;
                const embedded = summary.querySelector(
                    "[data-aa-field],:scope > [data-appagent-glass]:not(button),input:not([type]),input[type=text],input[type=search]"
                );
                const inside = style === "floating" || style === "rounded" || !!sheet.dataset.appagentSheetMaterial;
                sheet.toggleAttribute("data-aa-fading", style === "fade" || (!inside && !!embedded));
            }
            function enableSheetSwipe(sheet) {
                const summary = sheet && sheet.firstElementChild;
                if (!summary || sheet.tagName !== "DETAILS" || summary.tagName !== "SUMMARY") {
                    return false;
                }
                summary.style.touchAction = "none";
                if (sheet.hasAttribute("data-appagent-sheet")) {
                    updateSheetBacking(sheet, summary);
                    observeChrome(summary);
                }
                if (boundSheets.has(sheet)) {
                    return true;
                }
                boundSheets.add(sheet);
                let start = null;
                let bounds = null;
                let momentumFrame = 0;

                // Position follows one axis: panel height, then content offset beyond the last stop.
                function moveBy(delta) {
                    const previous = start.position;
                    const next = Math.max(bounds.closed, previous + delta);
                    const height = Math.min(bounds.expanded, next);
                    if (height !== Math.min(bounds.expanded, previous) || !start.moved) {
                        sheet.style.setProperty("--appagent-sheet-drag-height", height + "px");
                        positionAnchors();
                        start.moved = true;
                    }
                    let offset = 0;
                    if (start.body && (next > bounds.expanded || previous > bounds.expanded)) {
                        offset = Math.min(next - height, Math.max(0, start.body.scrollHeight - start.body.clientHeight));
                        start.body.scrollTop = offset;
                    }
                    start.position = height + offset;
                    return start.position - previous;
                }

                function settle(projected) {
                    const index = start.detents.reduce((nearest, height, index) =>
                        Math.abs(height - projected) < Math.abs(start.detents[nearest] - projected)
                            ? index : nearest, start.previousIndex);
                    finish(0, {
                        index, previousIndex: start.previousIndex
                    });
                }

                function release(velocity) {
                    const decay = 220;
                    const projected = start.position + velocity * decay;
                    if (isolatedSheet || !start.body || Math.abs(velocity) < 0.08 ||
                        Math.max(start.position, projected) <= bounds.expanded ||
                        matchMedia("(prefers-reduced-motion: reduce)").matches) {
                        settle(projected);
                        return;
                    }
                    let last = performance.now();
                    function coast(now) {
                        if (!sheet.isConnected || !sheetLayout?.active) {
                            finish();
                            return;
                        }
                        const elapsed = Math.max(0, now - last);
                        last = now;
                        const factor = Math.exp(-elapsed / decay);
                        const moved = moveBy(velocity * decay * (1 - factor));
                        velocity *= factor;
                        if ((velocity < 0 && start.position < bounds.expanded) || Math.abs(velocity) < 0.04 || (!moved && elapsed)) {
                            settle(projected);
                            return;
                        }
                        momentumFrame = requestAnimationFrame(coast);
                    }
                    momentumFrame = requestAnimationFrame(coast);
                }

                function interrupt() {
                    if (momentumFrame) {
                        settle(start.position);
                    } else {
                        finish();
                    }
                }

                function finish(direction = 0, viewport = null) {
                    cancelAnimationFrame(momentumFrame);
                    momentumFrame = 0;
                    if (stopSheetMotion === interrupt) {
                        stopSheetMotion = null;
                    }
                    const fromHeight = viewport ? sheet.getBoundingClientRect().height : 0;
                    if (bounds) {
                        sheet.removeAttribute("data-appagent-sheet-dragging");
                        sheet.style.removeProperty("--appagent-sheet-drag-height");
                        reportSheetDrag(sheet, false);
                    }
                    if (viewport) {
                        commitViewportSheet(sheet, viewport.index, fromHeight, viewport.previousIndex);
                    } else if (start && direction) {
                        stepSheet(sheet, start.open, start.size, direction < 0);
                    } else if (bounds && start) {
                        if (start.size !== null) {
                            sheet.dataset.appagentSheetSize = start.size;
                        }
                        sheet.open = start.open;
                        if (start.body) {
                            start.body.scrollTop = start.offset;
                        }
                    }
                    if (bounds && start?.detents) {
                        refreshViewportSheet();
                    }
                    start = null;
                    bounds = null;
                }
                sheet.addEventListener("touchstart", event => {
                    interrupt();
                    if (event.touches.length === 1
                        && sheetOwnsTouch(sheet, event.target)) {
                        const point = event.touches[0];
                        const height = sheet.getBoundingClientRect().height;
                        const isViewport = sheetStops.has(sheet) && sheetLayout?.active;
                        const body = isViewport && sheetStops.get(sheet).stops.length > 1 ? sheet.children[1] : null;
                        const offset = Math.max(0, body?.scrollTop || 0);
                        start = {
                            body, offset, position: height + offset,
                            id: point.identifier, x: point.clientX, y: point.clientY, open: sheet.open,
                            size: sheetSize(sheet), height,
                            detents: isViewport ? sheetStops.get(sheet).stops.map(stop => stop.height) : null,
                            previousIndex: isViewport ? viewportDetent(sheet) : null,
                            lastY: point.clientY, lastTime: event.timeStamp, velocity: 0
                        };
                    }
                }, {
                    passive: true
                });
                sheet.addEventListener("touchmove", event => {
                    if (!start) {
                        return;
                    }
                    const point = event.touches[0];
                    if (event.touches.length !== 1 || point.identifier !== start.id) {
                        finish();
                        return;
                    }
                    const dy = point.clientY - start.y;
                    if (!bounds) {
                        const dx = point.clientX - start.x;
                        if (Math.max(Math.abs(dx), Math.abs(dy)) < 6) {
                            return;
                        }
                        if (Math.abs(dx) >= Math.abs(dy) || !sheetOwnsTouch(sheet, event.target)) {
                            finish();
                            return;
                        }

                        if (start.detents) {
                            stopSheetMotion = interrupt;
                            viewportAnimations.get(sheet)?.cancel();
                            bounds = {
                                closed: start.detents[0], expanded: start.detents[start.detents.length - 1]
                            };
                            sheet.dataset.appagentSheetSize = "large";
                            sheet.open = true;
                        } else {
                            // 拖动开始时测量收起与最大高度，手指从当前档的位置起步。
                            sheet.open = false;
                            const closed = sheet.getBoundingClientRect().height;
                            if (start.size !== null) {
                                sheet.dataset.appagentSheetSize = "large";
                            }
                            sheet.open = true;
                            bounds = {
                                closed, expanded: sheet.getBoundingClientRect().height
                            };
                        }
                        sheet.setAttribute("data-appagent-sheet-dragging", "");
                        reportSheetDrag(sheet, true);
                    }
                    event.preventDefault();
                    if (start.detents) {
                        const moved = moveBy(start.lastY - point.clientY);
                        const elapsed = event.timeStamp - start.lastTime;
                        if (elapsed > 0) {
                            const speed = moved / elapsed;
                            start.velocity = speed * start.velocity > 0 && elapsed < 80
                                ? start.velocity * 0.4 + speed * 0.6 : speed;
                        }
                        start.lastY = point.clientY;
                        start.lastTime = event.timeStamp;
                    } else {
                        sheet.style.setProperty("--appagent-sheet-drag-height",
                            Math.max(bounds.closed, Math.min(bounds.expanded, start.height - dy)) + "px");
                    }
                }, {
                    passive: false
                });
                sheet.addEventListener("touchcancel", () => {
                    finish();
                });
                sheet.addEventListener("touchend", event => {
                    if (!start) {
                        return;
                    }
                    const point = event.changedTouches[0];
                    if (!point || point.identifier !== start.id) {
                        finish();
                        return;
                    }
                    const dy = point.clientY - start.y;
                    const vertical = bounds !== null || Math.abs(dy) > Math.abs(point.clientX - start.x);
                    const swipe = vertical && Math.abs(dy) >= 24;
                    if (bounds || swipe) {
                        event.preventDefault();
                    }
                    if (start.detents && bounds) {
                        moveBy(start.lastY - point.clientY);
                        const velocity = event.timeStamp - start.lastTime < 80 ? start.velocity : 0;
                        release(Math.max(-3, Math.min(3, velocity)));
                        return;
                    }
                    finish(swipe ? dy : 0);
                }, {
                    passive: false
                });
                return true;
            }
            // 在首个触点到达前绑定；WebKit 在手势开始时决定是否让原生滚动接管。
            const sheetSelector = "details[data-appagent-sheet]";
            function bindSheetsIn(node) {
                if (node.matches?.(sheetSelector)) {
                    enableSheetSwipe(node);
                }
                node.querySelectorAll?.(sheetSelector).forEach(enableSheetSwipe);
            }
            // Independent controls track the actual panel edge, including drag, inertia and animation.
            const anchors = new Set();
            const anchorSizes = new ResizeObserver(positionAnchors);
            const mapTools = new Set();

            function clipMapTools() {
                const sheet = document.querySelector(viewportSelector)?.getBoundingClientRect();
                for (const node of mapTools) {
                    const r = node.getBoundingClientRect();
                    const cut = sheet && r.left < sheet.right && r.right > sheet.left
                        ? Math.ceil(Math.min(r.height, r.bottom - sheet.top)) : 0;
                    if (cut > 0) {
                        if (node.style.getPropertyValue("--aa-tool-cut") !== cut + "px") {
                            node.style.setProperty("--aa-tool-cut",cut + "px");
                            node.toggleAttribute("data-aa-clipped",true);
                        }
                    } else if (node.hasAttribute("data-aa-clipped")) {
                        node.removeAttribute("data-aa-clipped");
                        node.style.removeProperty("--aa-tool-cut");
                    }
                }
            }
            function positionAnchors() {
                if (!sheetLayout?.active) {
                    return;
                }
                const panel = document.querySelector(viewportSelector);
                const toggle = sheetLayout.overlays?.find(area => area.kind === "workspaceToggle")?.rect;
                if (panel && (toggle || panel.style.getPropertyValue("--aa-header-clearance"))) {
                    const rect = panel.getBoundingClientRect();
                    const inset = toggle && rect.top < toggle.y + toggle.height && rect.right > toggle.x
                        ? Math.max(0, Math.ceil(toggle.x + toggle.width - rect.left)) : 0;
                    if (inset !== (parseFloat(panel.style.getPropertyValue("--aa-header-clearance")) || 0)) {
                        panel.style.setProperty("--aa-header-clearance",inset + "px");
                    }
                }
                if (mapTools.size) {
                    clipMapTools();
                }
                if (!anchors.size) {
                    return;
                }
                const safe = sheetLayout.insets || {};
                const top = safe.top || 0;
                const height = innerHeight;
                const fixed = Array.from(document.querySelectorAll("[data-aa-floating]:not([data-aa-above])"))
                    .filter(node => !node.closest(sheetSelector) && getComputedStyle(node).visibility === "visible")
                    .map(node => node.getBoundingClientRect());
                for (const node of anchors) {
                    const target = node.dataset.aaAbove;
                    const sheet = target ? document.getElementById(target) :
                        document.querySelector(viewportSelector) || document.querySelector(sheetSelector);
                    const rect = sheet?.getBoundingClientRect();
                    const panel = rect?.height ? getComputedStyle(sheet) : null;
                    // Host and WebKit can resize a frame apart. Measure the bottom inset and
                    // height in one coordinate space, including for sheets with a nonzero inset.
                    const floor = parseFloat(panel?.bottom);
                    const attached = panel?.position === "fixed" && Number.isFinite(floor) && panel.transform === "none";
                    const distance = attached ? rect.height + floor + (parseFloat(panel.marginBottom) || 0)
                        : panel ? height - rect.top : 0;
                    const parent = node.offsetParent;
                    let offset = 0;
                    if (parent && (parent !== document.body || getComputedStyle(parent).position !== "static") &&
                        getComputedStyle(node).position === "absolute") {
                        offset = parent.getBoundingClientRect().top + parent.clientTop + parent.clientHeight - parent.scrollTop - height;
                    }
                    const bottom = Math.round(Math.max(safe.bottom || 0, distance) + offset) + "px";
                    if (node.style.getPropertyValue("--aa-sheet-edge") !== bottom) {
                        node.style.setProperty("--aa-sheet-edge",bottom);
                    }
                    // Only floating tools following a sheet fade. Page actions keep their own visibility.
                    const metrics = panel && node.matches('[data-aa-floating]:not([data-aa-layer="page"])') && sheetStops.get(sheet);
                    const progress = metrics?.available && metrics.stops.length > 1
                        ? (distance - metrics.bottom) / metrics.available : 0;
                    const opacity = Math.min(1, Math.max(0, (0.62 - progress) / 0.12));
                    const fade = opacity < 1 ? opacity.toFixed(3) : "";
                    if (node.style.getPropertyValue("--aa-tool-opacity") !== fade) {
                        node.style.setProperty("--aa-tool-opacity",fade);
                    }
                    const r = node.getBoundingClientRect();
                    const crowded = fade === "0.000" || r.top < top || fixed.some(other => other.width > 0 && other.height > 0 &&
                        other.left < r.right && other.right > r.left && other.bottom > r.top && other.top < r.bottom);
                    if (node.hasAttribute("data-aa-crowded") !== crowded) {
                        node.toggleAttribute("data-aa-crowded",crowded);
                    }
                }
            }

            function bindAnchors() {
                anchorSizes.disconnect();
                for (const node of anchors) {
                    if (!node.hasAttribute("data-aa-above") || node.closest(sheetSelector)) {
                        node.style.removeProperty("--aa-sheet-edge");
                        node.style.removeProperty("--aa-tool-opacity");
                        node.removeAttribute("data-aa-crowded");
                    }
                }
                anchors.clear();
                for (const node of document.querySelectorAll("[data-aa-above]")) {
                    if (node.closest(sheetSelector)) {
                        continue;
                    }
                    anchors.add(node);
                    anchorSizes.observe(node);
                    const target = node.dataset.aaAbove && document.getElementById(node.dataset.aaAbove);
                    if (target) {
                        anchorSizes.observe(target);
                    }
                }
                const tools = '[data-aa-floating]:not([data-aa-above],[data-aa-layer="page"],details[data-appagent-sheet] *)';
                for (const node of mapTools) {
                    if (!node.matches(tools)) {
                        node.removeAttribute("data-aa-clipped");
                        node.style.removeProperty("--aa-tool-cut");
                    }
                }
                mapTools.clear();
                document.querySelectorAll(tools).forEach(node => mapTools.add(node));
                if (anchors.size || mapTools.size || document.querySelector(sheetSelector)) {
                    document.querySelectorAll("details[data-appagent-sheet],[data-aa-floating]").forEach(node => {
                        anchorSizes.observe(node);
                    });
                    positionAnchors();
                }
            }

            let initialTopClearanceScheduled = false;
            function applyInitialTopClearance() {
                const rootStyle = getComputedStyle(document.documentElement);
                const pixels = key => parseFloat(rootStyle.getPropertyValue(key)) || 0;
                const clearance = pixels("--appagent-top-controls");
                if (clearance <= 0) {
                    return;
                }
                const safeLeft = pixels("--appagent-safe-left");
                const safeTop = pixels("--appagent-safe-top");
                const safeRight = pixels("--appagent-safe-right");
                // The default 44px tap area starts 6px from the safe-area edges.
                const tapInset = 6;
                const tapEnd = tapInset + 44;
                const overlapsCorner = rect => rect.width > 0 && rect.height > 0
                    && rect.left < safeLeft + tapEnd && rect.right > safeLeft + tapInset
                    && rect.top < safeTop + tapEnd && rect.bottom > safeTop + tapInset;
                const clearanceRight = safeLeft + clearance;
                const rightEdge = innerWidth - safeRight - 8;
                const updates = [];
                for (const label of document.querySelectorAll("[data-appagent-top]")) {
                    const bounds = label.getBoundingClientRect();
                    if (!overlapsCorner(bounds)) {
                        continue;
                    }
                    const shift = clearanceRight - bounds.left;
                    if (bounds.right + shift <= rightEdge) {
                        updates.push([label, "--appagent-top-label-translate", shift]);
                    } else {
                        updates.push([label, "--appagent-top-label-offset", safeTop + clearance - bounds.top]);
                    }
                }
                for (const row of document.querySelectorAll("[data-appagent-avoid-toggle]")) {
                    const bounds = row.getBoundingClientRect();
                    if (!overlapsCorner(bounds) || bounds.right <= clearanceRight) {
                        continue;
                    }
                    const content = document.createRange();
                    content.selectNodeContents(row);
                    if (Array.from(content.getClientRects()).some(overlapsCorner)) {
                        updates.push([row, "--appagent-toggle-clearance-left", Math.ceil(clearanceRight - bounds.left)]);
                    }
                }
                for (const [element, key, value] of updates) {
                    element.style.setProperty(key, value + "px");
                }
            }
            bindSheetsIn(document);
            bindAnchors();
            new MutationObserver(records => {
                let rebind = false;
                for (const record of records) {
                    const header = record.target.closest?.("details[data-appagent-sheet] > summary");
                    if (header) {
                        updateSheetBacking(header.parentElement, header);
                    } else if (record.target.matches?.(sheetSelector)) {
                        enableSheetSwipe(record.target);
                    }
                    record.addedNodes.forEach(bindSheetsIn);
                    const candidates = "[data-aa-above],[data-appagent-sheet],[data-aa-floating]";
                    rebind ||= record.type === "attributes" || [...record.addedNodes, ...record.removedNodes].some(node =>
                        node.matches?.(candidates) || node.querySelector?.(candidates));
                    const includesSheet = node => node.matches?.(sheetSelector) || node.querySelector?.(sheetSelector);
                    const pageBarChanged = record.attributeName === "data-aa-input-lift" || (record.type === "attributes" && record.target.parentElement === document.body &&
                        (record.attributeName === "data-aa-dock" || record.target.matches("aa-tabbar"))) ||
                        (record.target === document.body &&
                        [...record.addedNodes, ...record.removedNodes].some(node => node === pageBar || node.matches?.(pageBarSelector)));
                    if (pageBarChanged || record.target.matches?.(sheetSelector) ||
                        [...record.addedNodes, ...record.removedNodes].some(includesSheet)) {
                        refreshViewportSheet();
                    }
                }
                if (!sheetLayout?.hasSlot && typeof glassLayout !== "undefined") {
                    glassLayout.schedule();
                }
                if (rebind) {
                    bindAnchors();
                }
            }).observe(document, {
                subtree: true, childList: true, attributes: true,
                attributeFilter: ["data-appagent-sheet", "data-appagent-initial", "data-appagent-snaps", "data-aa-above",
                    "data-appagent-glass", "data-appagent-sheet-material", "data-aa-material", "data-aa-field",
                    "type", "data-aa-floating", "data-aa-dock", "data-aa-layer",
                    "variant", "material", "data-aa-input-lift"]
            });
            document.addEventListener("keydown", event => {
                const summary = event.target;
                const sheet = summary.parentElement;
                if (summary.tagName === "SUMMARY" && sheet?.matches("details[data-appagent-sheet]") &&
                    summary === sheet.firstElementChild && sheetSize(sheet) !== null &&
                    (event.key === "ArrowUp" || event.key === "ArrowDown")) {
                    event.preventDefault();
                    if (sheetStops.has(sheet) && sheetLayout?.active) {
                        const prior = viewportDetent(sheet);
                        const index = Math.min(sheetStops.get(sheet).stops.length - 1, Math.max(0, prior + (event.key === "ArrowUp" ? 1 : -1)));
                        commitViewportSheet(sheet, index, sheet.getBoundingClientRect().height, prior);
                    } else {
                        stepSheet(sheet, sheet.open, sheetSize(sheet), event.key === "ArrowUp");
                    }
                }
            });
            document.addEventListener("click", event => {
                const summary = event.target.closest?.("summary");
                const sheet = summary?.parentElement;
                if (sheetStops.has(sheet) && summary === sheet.firstElementChild && sheetLayout?.active
                    && !event.defaultPrevented && !event.target.closest("a,button,input,select,textarea,label,[role=button],[contenteditable=true]")) {
                    event.preventDefault();
                    const prior = viewportDetent(sheet);
                    commitViewportSheet(sheet, (prior + 1) % sheetStops.get(sheet).stops.length, sheet.getBoundingClientRect().height, prior);
                }
            });

            let pageHandlesInput = false;
            let inputClearance = 0;
            function updateSheetLayout(layout) {
                if (!layout.active || layout.epoch !== sheetLayout?.epoch) {
                    stopSheetMotion?.();
                }
                sheetLayout = layout;
                if (!layout.active) {
                    lastSheetPosition = null;
                    lastLift = "";
                }
                const style = document.documentElement.style;
                function setPixels(key, pixels) {
                    const value = pixels + "px";
                    if (style.getPropertyValue(key) !== value) {
                        style.setProperty(key, value);
                    }
                }
                for (const edge of ["top", "right", "bottom", "left"]) {
                    const inset = layout.insets?.[edge];
                    if (Number.isFinite(inset)) {
                        setPixels("--appagent-safe-" + edge, inset);
                    }
                }
                const bar = layout.overlays?.find(area => area.kind === "inputBar");
                inputClearance = bar ? Math.max(0, layout.height - bar.rect.y) : 0;
                setPixels("--appagent-input-clearance", pageHandlesInput ? 0 : inputClearance);
                setPixels("--appagent-sheet-viewport-height", layout.height);
                refreshViewportSheet();
                positionAnchors();
                if (layout.active && !initialTopClearanceScheduled) {
                    initialTopClearanceScheduled = true;
                    const schedule = () => scheduleSheetLayout(applyInitialTopClearance);
                    if (document.readyState === "loading") {
                        document.addEventListener("DOMContentLoaded", schedule, {
                            once: true
                        });
                    } else {
                        schedule();
                    }
                }
            }
        """
    }
}
