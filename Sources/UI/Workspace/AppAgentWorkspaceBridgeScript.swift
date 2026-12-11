import Foundation

/// 注入工作区页面的脚本。两个命名空间按能力的提供方分开：
/// - `window.appAgent.workspace`：AppAgent 提供，只管本页（状态、触摸区域、布局事件）；
/// - `window.hostApp.invoke` / `send`：宿主提供的动作（取信息、打开页面、算路…），宿主决定放行哪些。
/// 绝不转发到宿主的通用 JS/NA bridge。
enum AppAgentWorkspaceBridgeScript {

    /// 原生收消息的 handler 名。
    static let messageHandlerName = "appAgentWorkspace"

    /// 单条页面状态（key + value）的上限，整份状态另有 `SessionWorkspaceLimits.maximumStateBytes`。
    static let maximumStateBytes = SessionWorkspaceLimits.maximumStateBytes

    static func source(documentID: String, state: [String: String]) throws -> String {
        let initialState = String(decoding: try JSONEncoder().encode(state), as: UTF8.self)
        let document = String(decoding: try JSONEncoder().encode(documentID), as: UTF8.self)
        return """
        (() => {
            "use strict";
            const documentID = \(document);
            let state = \(initialState);
            let layout = null;
            let revision = 0;
            let scheduled = false;
            let motions = 0;
            let reportedErrors = 0;
            // 页面一旦自己调用 setTouchRegions 就接管区域，自动模式停止；useAutoTouchRegions 交还。
            let manual = false;
            function post(body) {
                window.webkit.messageHandlers.\(messageHandlerName).postMessage(Object.assign({documentID}, body));
            }
            function postRegions(rects, blocks, polygons) {
                if (!layout || !layout.active || !layout.hasSlot) {
                    return false;
                }
                const viewport = window.visualViewport;
                const shifted = viewport && (viewport.offsetLeft !== 0 || viewport.offsetTop !== 0
                    || Math.abs(viewport.scale - 1) > 0.01);
                // 手动模式由页面负责：动画中报的区域照常生效，页面自己决定何时更新。
                const revoke = shifted || (!manual && motions > 0);
                post({
                    type: "setTouchRegions",
                    epoch: layout.epoch,
                    revision: ++revision,
                    viewport: {width: window.innerWidth, height: window.innerHeight},
                    mode: manual ? "manual" : "auto",
                    rects: revoke ? [] : rects,
                    polygons: revoke ? [] : (polygons || []),
                    blocks: revoke ? [] : blocks
                });
                return true;
            }
            // 每项是矩形 [x, y, w, h] 或多边形 {points: [[x, y], ...]}；格式不对的整批由原生拒绝。
            function setTouchRegions(regions) {
                manual = true;
                const rects = [];
                const polygons = [];
                for (const region of Array.isArray(regions) ? regions : [regions]) {
                    if (region && !Array.isArray(region) && Array.isArray(region.points)) {
                        polygons.push(region.points);
                    } else {
                        rects.push(region);
                    }
                }
                return postRegions(rects, [], polygons);
            }
            function useAutoTouchRegions() {
                manual = false;
                postRegions([], []);
                announceLayout();
                return Boolean(layout && layout.active && layout.hasSlot);
            }
            function transparentColor(value) {
                if (!value || value === "transparent") {
                    return true;
                }
                const match = /^rgba?\\(([^)]*)\\)$/.exec(value);
                if (!match) {
                    return false;
                }
                const parts = match[1].split(/[\\s,\\/]+/).filter(part => part.length > 0);
                return parts.length === 4 && parseFloat(parts[3]) === 0;
            }
            function paintsBorder(style) {
                for (const side of ["Top", "Right", "Bottom", "Left"]) {
                    if (parseFloat(style["border" + side + "Width"]) > 0
                        && style["border" + side + "Style"] !== "none"
                        && !transparentColor(style["border" + side + "Color"])) {
                        return true;
                    }
                }
                return false;
            }
            function hasOwnText(element) {
                for (const node of element.childNodes) {
                    if (node.nodeType === Node.TEXT_NODE && node.textContent.trim().length > 0) {
                        return true;
                    }
                }
                return false;
            }
            const contentTags = /^(IMG|SVG|CANVAS|VIDEO|INPUT|BUTTON|TEXTAREA|SELECT|IFRAME|A|LABEL|PICTURE)$/;
            function blocksTouch(element, style) {
                if (style.pointerEvents === "none" || style.visibility !== "visible") {
                    return false;
                }
                if (contentTags.test(element.tagName.toUpperCase())) {
                    return true;
                }
                if (!transparentColor(style.backgroundColor) || style.backgroundImage !== "none"
                    || style.boxShadow !== "none" || paintsBorder(style)) {
                    return true;
                }
                const scrolls = /(auto|scroll)/.test(style.overflowX + style.overflowY)
                    && (element.scrollHeight > element.clientHeight || element.scrollWidth > element.clientWidth);
                return scrolls || hasOwnText(element);
            }
            function overlaps(a, b) {
                return a[0] <= b[0] + b[2] + 4 && b[0] <= a[0] + a[2] + 4
                    && a[1] <= b[1] + b[3] + 4 && b[1] <= a[1] + a[3] + 4;
            }
            function union(a, b) {
                const left = Math.min(a[0], b[0]);
                const top = Math.min(a[1], b[1]);
                const right = Math.max(a[0] + a[2], b[0] + b[2]);
                const bottom = Math.max(a[1] + a[3], b[1] + b[3]);
                return [left, top, right - left, bottom - top];
            }
            // 重叠或相距 4px 内的合并；仍超过 64 个就按纵向顺序分组取外框。只会多挡，不会少挡。
            function mergeBlocks(rects) {
                let merged = rects.slice();
                let changedAny = true;
                while (changedAny && merged.length > 1) {
                    changedAny = false;
                    const next = [];
                    for (const rect of merged) {
                        const index = next.findIndex(other => overlaps(rect, other));
                        if (index >= 0) {
                            next[index] = union(next[index], rect);
                            changedAny = true;
                        } else {
                            next.push(rect);
                        }
                    }
                    merged = next;
                }
                if (merged.length <= 64) {
                    return merged;
                }
                merged.sort((a, b) => a[1] - b[1]);
                const size = Math.ceil(merged.length / 64);
                const grouped = [];
                for (let i = 0; i < merged.length; i += size) {
                    grouped.push(merged.slice(i, i + size).reduce(union));
                }
                return grouped;
            }
            // 默认穿透：只把网页的透明处交给底图，画了东西的元素照常可点。
            // 元素太多（超过 3000）时不穿透，宁可插槽视图拖不动也不误把点击送下去。
            function autoReport() {
                if (manual || !layout || !layout.active || !layout.hasSlot || !document.body) {
                    return;
                }
                const width = window.innerWidth;
                const height = window.innerHeight;
                const blocks = [];
                const walker = document.createTreeWalker(document.body, NodeFilter.SHOW_ELEMENT, {
                    acceptNode(node) {
                        const style = getComputedStyle(node);
                        if (style.display === "none" || parseFloat(style.opacity) === 0) {
                            return NodeFilter.FILTER_REJECT;
                        }
                        return NodeFilter.FILTER_ACCEPT;
                    }
                });
                let count = 0;
                for (let element = walker.nextNode(); element; element = walker.nextNode()) {
                    count += 1;
                    if (count > 3000) {
                        postRegions([], []);
                        return;
                    }
                    if (!blocksTouch(element, getComputedStyle(element))) {
                        continue;
                    }
                    const box = element.getBoundingClientRect();
                    const left = Math.max(0, box.left);
                    const top = Math.max(0, box.top);
                    const right = Math.min(width, box.right);
                    const bottom = Math.min(height, box.bottom);
                    if (right > left && bottom > top) {
                        blocks.push([left, top, right - left, bottom - top]);
                    }
                }
                postRegions([[0, 0, width, height]], mergeBlocks(blocks));
            }
            function announceLayout(measureTouch = true) {
                if (layout && layout.active) {
                    window.dispatchEvent(new CustomEvent("appagent:layout", {
                        detail: window.appAgent.workspace.layout
                    }));
                    if (measureTouch) {
                        autoReport();
                    }
                }
            }
            function stateBytes(object) {
                let total = 0;
                for (const key of Object.keys(object)) {
                    total += new TextEncoder().encode(key + object[key]).length;
                }
                return total;
            }
            // value 为 null 表示删掉这个 key；其余必须是字符串，对象请先 JSON.stringify。
            function setState(key, value) {
                if (typeof key !== "string" || key.length === 0
                    || new TextEncoder().encode(key).length > 256) {
                    throw new TypeError("state key must be a nonempty string up to 256 bytes");
                }
                if (value !== null && typeof value !== "string") {
                    throw new TypeError("state value must be a string or null");
                }
                const next = Object.assign({}, state);
                if (value === null) {
                    delete next[key];
                } else {
                    next[key] = value;
                }
                if (stateBytes(next) > \(maximumStateBytes)) {
                    throw new RangeError("workspace state exceeds 128 KiB");
                }
                state = next;
                // 数据写回与页面是否显示无关；不在桥里积攒另一份业务状态。
                post({type: "setState", key, value});
            }
            function reportError(message) {
                if (reportedErrors >= 20) {
                    return;
                }
                reportedErrors += 1;
                post({type: "error", message: String(message).slice(0, 500)});
            }
            window.addEventListener("error", event => {
                reportError(event.message || "script error");
            });
            window.addEventListener("unhandledrejection", event => {
                reportError("unhandled rejection: " + (event.reason && event.reason.message || event.reason));
            });
            function scheduleLayout() {
                if (!scheduled) {
                    scheduled = true;
                    requestAnimationFrame(() => {
                        scheduled = false;
                        announceLayout();
                    });
                }
            }
            // 视口变了，坐标全部失效：两种模式都撤销，下一帧重新上报。
            function geometryChanged() {
                postRegions([], []);
                scheduleLayout();
            }
            // 页面内容变了：自动模式撤销后重新测量；手动模式保留页面报的区域，只发布局事件让页面按需更新。
            function contentChanged() {
                if (!manual) {
                    postRegions([], []);
                }
                scheduleLayout();
            }
            // 页面调宿主动作，两种：invoke 等宿主返回（同一时间一个，结果由原生回填，12 秒超时）；
            // send 单向发出，不等结果，返回是否已发出。参数不合法时 invoke 回失败、send 返回 false。
            function actionPayload(tool, args) {
                if (typeof tool !== "string" || tool.length === 0) {
                    return null;
                }
                let payload;
                try {
                    payload = JSON.parse(JSON.stringify(args === undefined ? {} : args));
                } catch (error) {
                    return null;
                }
                return payload && typeof payload === "object" && !Array.isArray(payload) ? payload : null;
            }
            let invokeSeq = 0;
            let pendingInvoke = null;
            const pendingSwitches = new Map();
            function request(body) {
                const callID = ++invokeSeq;
                return new Promise(resolve => {
                    if (body.type === "switchView" || body.type === "setDisplayState") {
                        pendingSwitches.set(callID, resolve);
                    } else {
                        pendingInvoke = {
                            callID, resolve
                        };
                    }
                    body.callID = callID;
                    post(body);
                });
            }
            \(AppAgentWorkspaceSheet.script)
            function setDisplayState(state) {
                if (state !== "expanded" && state !== "collapsed") {
                    return Promise.resolve({ok: false, code: "invalid_state"});
                }
                return request({type: "setDisplayState", state});
            }
            function switchView(target) {
                if (target !== "workspace" && target !== "chatPanel") {
                    return Promise.resolve({
                        ok: false, code: "invalid_target"
                    });
                }
                return request({
                    type: "switchView", target
                });
            }
            function invoke(tool, args) {
                if (pendingInvoke) {
                    return Promise.resolve({ok: false, error: "another invoke is running"});
                }
                const payload = actionPayload(tool, args);
                if (!payload) {
                    return Promise.resolve({ok: false, error: "invoke needs a tool name and a JSON args object"});
                }
                return request({
                    type: "invoke", tool, args: payload
                });
            }
            function send(tool, args) {
                const payload = actionPayload(tool, args);
                if (!payload) {
                    return false;
                }
                post({type: "send", tool, args: payload});
                return true;
            }
            \(AppAgentWorkspaceSlotBridge.script)
            Object.defineProperty(window, "appAgent", {
                value: Object.freeze({
                    ui: Object.freeze({setDisplayState}),
                    workspace: Object.freeze({
                        slot,
                        switchView,
                        enableSheetSwipe,
                        get layout() {
                            return layout && JSON.parse(JSON.stringify(layout));
                        },
                        get state() {
                            return Object.assign({}, state);
                        },
                        setState,
                        setTouchRegions,
                        useAutoTouchRegions
                    })
                }),
                writable: false,
                configurable: false
            });
            Object.defineProperty(window, "hostApp", {
                value: Object.freeze({invoke, send}),
                writable: false,
                configurable: false
            });
            Object.defineProperty(window, "__appAgentInvokeResult", {
                value: (callID, result) => {
                    const finishSwitch = pendingSwitches.get(callID);
                    if (finishSwitch) {
                        pendingSwitches.delete(callID);
                        finishSwitch(result);
                        return;
                    }
                    if (!pendingInvoke || pendingInvoke.callID !== callID) {
                        return;
                    }
                    const resolve = pendingInvoke.resolve;
                    pendingInvoke = null;
                    resolve(result);
                },
                writable: false,
                configurable: false
            });
            Object.defineProperty(window, "__appAgentWorkspaceLayout", {
                value: value => {
                    const geometryChanged = !layout || layout.epoch !== value.epoch
                        || layout.active !== value.active || layout.hasSlot !== value.hasSlot
                        || layout.width !== value.width || layout.height !== value.height;
                    layout = value;
                    updateSheetLayout(value);
                    if (geometryChanged) {
                        postRegions([], []);
                    }
                    // 遮挡变化仍通知页面；实际引起的 DOM 改动由 observer 更新自动区域。
                    announceLayout(geometryChanged);
                },
                writable: false,
                configurable: false
            });
            // 模型经 set_state 改了状态：整份替换，页面收 appagent:state 事件按新数据刷新，不重新加载。
            Object.defineProperty(window, "__appAgentWorkspaceState", {
                value: next => {
                    state = Object.assign({}, next);
                    window.dispatchEvent(new CustomEvent("appagent:state", {detail: Object.assign({}, state)}));
                },
                writable: false,
                configurable: false
            });
            // A generated full HTML document can supply another viewport meta after the SDK's.
            // Use one edge-to-edge viewport so CSS pixels and native hit-test coordinates agree.
            document.addEventListener("DOMContentLoaded", () => {
                const metas = Array.from(document.querySelectorAll('meta[name="viewport" i]'));
                if (metas.length > 1) {
                    const canonical = metas[0].cloneNode();
                    for (const meta of metas) {
                        meta.remove();
                    }
                    document.head.appendChild(canonical);
                }
            });
            window.addEventListener("resize", geometryChanged);
            window.addEventListener("scroll", contentChanged, true);
            if (window.visualViewport) {
                window.visualViewport.addEventListener("resize", geometryChanged);
                window.visualViewport.addEventListener("scroll", geometryChanged);
            }
            for (const name of ["transitionrun", "animationstart"]) {
                document.addEventListener(name, () => {
                    motions += 1;
                    contentChanged();
                }, true);
            }
            for (const name of ["transitionend", "transitioncancel", "animationend", "animationcancel"]) {
                document.addEventListener(name, () => {
                    motions = Math.max(0, motions - 1);
                    contentChanged();
                }, true);
            }
            document.addEventListener("DOMContentLoaded", () => {
                const observer = new MutationObserver(contentChanged);
                observer.observe(document.documentElement, {
                    subtree: true, childList: true, attributes: true, characterData: true
                });
                new ResizeObserver(contentChanged).observe(document.documentElement);
                post({type: "ready"});
            }, {once: true});
        })();
        """
    }
}

/// Shared by Workspace and host-owned renderers of saved pages using bridge v4.
public enum AppAgentWorkspaceSlotBridge {
    public static let script = """
    const slotEvents = new EventTarget();
    function slot(name) {
        const current = () => layout && layout.active && layout.slot === name && layout.binding;
        return Object.freeze({
            get capabilities() {
                return current() ? {commands: {...layout.commands}, events: {...layout.events}} : null;
            },
            invoke(command, args) {
                const payload = actionPayload(command, args);
                if (!current() || !payload || pendingInvoke || !Object.prototype.hasOwnProperty.call(layout.commands, command)) {
                    return Promise.resolve({ok: false, error: "slot unavailable, busy or invalid command"});
                }
                return request({type: "slotCommand", slot: name, command, args: payload, binding: layout.binding});
            },
            on(event, listener) {
                const key = JSON.stringify([name, event]);
                const handle = message => listener(message.detail);
                slotEvents.addEventListener(key, handle);
                return () => slotEvents.removeEventListener(key, handle);
            }
        });
    }
    Object.defineProperty(window, "__appAgentSlotEvent", {
        value: (doc, binding, name, event, payload) => {
            if (doc === documentID && layout && layout.active && layout.slot === name && layout.binding === binding) {
                slotEvents.dispatchEvent(new CustomEvent(JSON.stringify([name, event]), {detail: payload}));
            }
        }
    });
    """
}
