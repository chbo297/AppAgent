/// Workspace 预览与宿主保存页共用的 H5 底部面板。页面声明标记以启用样式和手势。
public enum AppAgentWorkspaceSheet {
    /// 放在页面自有样式之前，以便业务页面覆盖。
    public static func styleSheet(reservingTopControl: Bool) -> String {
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
            left: calc(var(--appagent-safe-left) + 8px);
            right: calc(var(--appagent-safe-right) + 8px);
            max-width: 640px;
            margin-inline: auto;
            pointer-events: auto;
        }
        [data-appagent-top] {
            top: calc(var(--appagent-safe-top) + var(--appagent-top-controls, 0px) + 8px);
            width: fit-content;
        }
        details[data-appagent-sheet] {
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
            box-shadow: 0 2px 10px rgba(0,0,0,.16);
            font: 15px/1.45 -apple-system, sans-serif;
        }
        details[data-appagent-sheet="attached"] {
            --sheet-inner-bottom: max(var(--appagent-safe-bottom), var(--appagent-input-clearance, 0px));
            --sheet-bottom: 0px;
            bottom: 0;
            padding-bottom: var(--sheet-inner-bottom);
        }
        :where(details[data-appagent-sheet="attached"]) {
            border-end-start-radius: 0;
            border-end-end-radius: 0;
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
        details[data-appagent-sheet] > summary {
            box-sizing: border-box;
            display: block;
            min-height: var(--appagent-sheet-summary-height, 48px);
            padding: 6px 16px;
            user-select: none;
            -webkit-user-select: none;
            cursor: pointer;
            touch-action: none;
        }
        details[data-appagent-sheet] > summary::-webkit-details-marker {
            display: none;
        }
        details[data-appagent-sheet] > summary::before {
            content: "";
            display: block;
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
        details[data-appagent-sheet] > :nth-child(2) {
            box-sizing: border-box;
            max-height: max(0px, calc(var(--sheet-height) - var(--appagent-measured-summary, var(--appagent-sheet-summary-height, 48px)) - var(--sheet-inner-bottom, 0px)));
            overflow-y: auto;
            overscroll-behavior: contain;
            padding-inline: 16px;
        }
        """
    }

    /// 渲染器将此脚本嵌入页面闭包，传入布局并向自定义页面提供 enableSheetSwipe。
    /// 标记为 data-appagent-sheet 的面板自动绑定，触摸处理只更新 DOM。
    public static let script = """
            const boundSheets = new WeakSet();
            const observedSummaries = new WeakSet();
            const summarySizeObserver = new ResizeObserver(entries => {
                for (const {target} of entries) {
                    const sheet = target.parentElement;
                    if (!target.isConnected || !sheet?.matches("details[data-appagent-sheet]") || target !== sheet.firstElementChild) {
                        summarySizeObserver.unobserve(target);
                        observedSummaries.delete(target);
                        continue;
                    }
                    const height = target.offsetHeight + "px";
                    if (sheet.style.getPropertyValue("--appagent-measured-summary") !== height) {
                        sheet.style.setProperty("--appagent-measured-summary", height);
                    }
                }
            });
            function sheetOwnsTouch(sheet, target) {
                for (let node = target; node && node !== sheet; node = node.parentElement) {
                    if (boundSheets.has(node) || node.matches("input,select,textarea,[contenteditable]:not([contenteditable=false])")) {
                        return false;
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
            function enableSheetSwipe(sheet) {
                const summary = sheet && sheet.firstElementChild;
                if (!summary || sheet.tagName !== "DETAILS" || summary.tagName !== "SUMMARY") {
                    return false;
                }
                summary.style.touchAction = "none";
                if (sheet.hasAttribute("data-appagent-sheet") && !observedSummaries.has(summary)) {
                    observedSummaries.add(summary);
                    summarySizeObserver.observe(summary);
                }
                if (boundSheets.has(sheet)) {
                    return true;
                }
                boundSheets.add(sheet);
                let start = null;
                let bounds = null;
                function finish(direction = 0) {
                    if (bounds) {
                        sheet.removeAttribute("data-appagent-sheet-dragging");
                        sheet.style.removeProperty("--appagent-sheet-drag-height");
                    }
                    if (start && direction) {
                        stepSheet(sheet, start.open, start.size, direction < 0);
                    } else if (bounds && start) {
                        if (start.size !== null) {
                            sheet.dataset.appagentSheetSize = start.size;
                        }
                        sheet.open = start.open;
                    }
                    start = null;
                    bounds = null;
                }
                sheet.addEventListener("touchstart", event => {
                    finish();
                    if (event.touches.length === 1
                        && sheetOwnsTouch(sheet, event.target)) {
                        const point = event.touches[0];
                        start = {
                            id: point.identifier, x: point.clientX, y: point.clientY, open: sheet.open,
                            size: sheetSize(sheet), height: sheet.getBoundingClientRect().height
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
                        if (Math.abs(dx) >= Math.abs(dy)) {
                            finish();
                            return;
                        }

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
                        sheet.setAttribute("data-appagent-sheet-dragging", "");
                    }
                    event.preventDefault();
                    const height = start.height - dy;
                    sheet.style.setProperty("--appagent-sheet-drag-height",
                        Math.max(bounds.closed, Math.min(bounds.expanded, height)) + "px");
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
            bindSheetsIn(document);
            new MutationObserver(records => {
                for (const record of records) {
                    if (record.target.matches?.(sheetSelector)) {
                        enableSheetSwipe(record.target);
                    }
                    record.addedNodes.forEach(bindSheetsIn);
                }
            }).observe(document, {subtree: true, childList: true, attributes: true, attributeFilter: ["data-appagent-sheet"]});
            document.addEventListener("keydown", event => {
                const summary = event.target;
                const sheet = summary.parentElement;
                if (summary.tagName === "SUMMARY" && sheet?.matches("details[data-appagent-sheet]") &&
                    summary === sheet.firstElementChild && sheetSize(sheet) !== null &&
                    (event.key === "ArrowUp" || event.key === "ArrowDown")) {
                    event.preventDefault();
                    stepSheet(sheet, sheet.open, sheetSize(sheet), event.key === "ArrowUp");
                }
            });
            function updateSheetLayout(layout) {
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
                const clearance = bar ? Math.max(0, layout.height - bar.rect.y) : 0;
                setPixels("--appagent-input-clearance", clearance);
            }
        """
}
