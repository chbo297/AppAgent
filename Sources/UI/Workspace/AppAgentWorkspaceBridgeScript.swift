import Foundation

/// 注入工作区页面的脚本。两个命名空间按能力的提供方分开：
/// - `window.appAgent.workspace`：AppAgent 提供，只管本页（状态、触摸区域、布局事件）；
/// - `window.hostApp.invoke` / `send`：宿主提供的动作（取信息、打开页面、算路…），宿主决定放行哪些。
/// - `window.hostApp.requestChanges`：提交草稿供原生确认，独立于页面动作。
/// 绝不转发到宿主的通用 JS/NA bridge。
enum AppAgentWorkspaceBridgeScript {

    /// 原生收消息的 handler 名。
    static let messageHandlerName = "appAgentWorkspace"

    /// 单条页面状态（key + value）的上限，整份状态另有 `SessionWorkspaceLimits.maximumStateBytes`。
    static let maximumStateBytes = SessionWorkspaceLimits.maximumStateBytes

    static func applyWrite(_ type: String, body: [String: Any], to window: inout SessionWorkspace) throws {
        if type == "setShared" {
            guard let fields = body["fields"] as? [String: Any] else { throw SessionWorkspaceError("Invalid shared fields") }
            for (key, value) in fields {
                guard !key.isEmpty, key.utf8.count <= 256, value is String || value is NSNull else {
                    throw SessionWorkspaceError("Invalid shared field")
                }
                window.shared[key] = value as? String
            }
        } else {
            guard let key = body["key"] as? String, let inputs = body["inputs"] as? [String: String],
                  body["value"] is String || body["value"] is NSNull,
                  window.bindingKeys["aa_h5"]?.contains(key) != false else {
                throw SessionWorkspaceError("Unavailable data binding")
            }
            try window.setCachedData(body["value"] as? String, for: key, matching: inputs)
        }
    }

    static func source(documentID: String, state: [String: String], data: [String: String] = [:], generation: String = "", shared: [String: String] = [:], isolated: Bool = false) throws -> String {
        let initialShared = String(decoding: try JSONEncoder().encode(shared), as: UTF8.self)
        let initialData = String(decoding: try JSONEncoder().encode(data), as: UTF8.self)
        let initialGeneration = String(decoding: try JSONEncoder().encode(generation), as: UTF8.self)
        let initialState = String(decoding: try JSONEncoder().encode(state), as: UTF8.self)
        let document = String(decoding: try JSONEncoder().encode(documentID), as: UTF8.self)
        return """
        (() => {
            "use strict";
            const documentID = \(document);
            let shared = \(initialShared);
            let state = \(initialState);
            let data = \(initialData);
            let generation = \(initialGeneration);
            let layout = null;
            let reportedErrors = 0;
            function post(body) {
                window.webkit.messageHandlers.\(messageHandlerName).postMessage(Object.assign({documentID, generation}, body));
            }
            \(AppAgentWorkspaceTouchBridge.script)
            function announceLayout() {
                if (layout && layout.active) {
                    window.dispatchEvent(new CustomEvent("appagent:layout", {
                        detail: window.appAgent.workspace.layout
                    }));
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
            let stateEventPending = false;
            function setState(key, value) {
                if (typeof key !== "string" || key.length === 0
                    || new TextEncoder().encode(key).length > 256) {
                    throw new TypeError("state key must be a nonempty string up to 256 bytes");
                }
                if (value !== null && typeof value !== "string") {
                    throw new TypeError("state value must be a string or null");
                }
                if (value === null ? !Object.prototype.hasOwnProperty.call(state, key) : state[key] === value) return;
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
                if (!stateEventPending) {
                    stateEventPending = true;
                    queueMicrotask(() => {
                        stateEventPending = false;
                        window.dispatchEvent(new CustomEvent("appagent:state", {detail: {...state}}));
                    });
                }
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
            const pendingRequests = new Map();
            // An opted-in read still occupies the host lane, but leaves synchronous slot commands available.
            let pendingRead = null;
            function request(body, allowSlotCommands = false) {
                const callID = ++invokeSeq;
                return new Promise(resolve => {
                    if (allowSlotCommands) {
                        pendingRead = callID;
                        pendingRequests.set(callID, result => {
                            pendingRead = null;
                            resolve(result);
                        });
                    } else if (["switchView", "setDisplayState", "setCachedData", "setShared"].includes(body.type)) {
                        pendingRequests.set(callID, resolve);
                    } else {
                        pendingInvoke = {
                            callID, resolve, slot: body.type === "slotCommand"
                        };
                    }
                    body.callID = callID;
                    post(body);
                });
            }
            function reportWorkspaceSheet(position, changedByUser) {
                if (layout?.active && layout.binding) {
                    post(Object.assign({
                        type: "sheetPosition", epoch: layout.epoch, binding: layout.binding,
                        detent: null, changedByUser
                    }, position));
                }
            }
            \(AppAgentWorkspaceControls.script)
            \(AppAgentWorkspaceSheet.script(isolated: isolated))
            \(AppAgentWorkspaceFeedback.script)
            function setDisplayState(state) {
                if (state !== "expanded" && state !== "collapsed") {
                    return Promise.resolve({ok: false, code: "invalid_state"});
                }
                return request({type: "setDisplayState", state});
            }
            function switchView(target, options) {
                if (target !== "workspace" && target !== "chatPanel") {
                    return Promise.resolve({
                        ok: false, code: "invalid_target"
                    });
                }
                return request({
                    type: "switchView", target, fullscreen: options?.fullscreen === true
                });
            }
            function invoke(tool, args, options) {
                return callHost("invoke", tool, args, options?.allowSlotCommands === true);
            }
            function requestChanges(tool, args) {
                return callHost("requestChanges", tool, args);
            }
            function callHost(type, tool, args, allowSlotCommands = false) {
                if (pendingRead || (pendingInvoke && !(allowSlotCommands && pendingInvoke.slot))) {
                    return Promise.resolve({ok: false, code: "busy", error: "another invoke is running"});
                }
                const payload = actionPayload(tool, args);
                if (!payload) {
                    return Promise.resolve({ok: false, error: "invoke needs a tool name and a JSON args object"});
                }
                return request({
                    type, tool, args: payload
                }, allowSlotCommands);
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
                    ui: Object.freeze({
                        setDisplayState, toast
                    }),
                    workspace: Object.freeze({
                        slot,
                        switchView,
                        enableSheetSwipe,
                        setSheetSnap,
                        runAction,
                        get layout() {
                            return layout && JSON.parse(JSON.stringify(layout));
                        },
                        get data() {
                            return Object.assign({}, data);
                        },
                        get state() {
                            return Object.assign({}, state);
                        },
                        get shared() { return {...shared}; },
                        setShared(key, value) {
                            const fields = typeof key === "string" ? {[key]: value} : key;
                            if (!fields || typeof fields !== "object" || Array.isArray(fields) ||
                                Object.values(fields).some(v => v !== null && typeof v !== "string")) {
                                throw new TypeError("Expected shared strings or null");
                            }
                            return request({type: "setShared", fields});
                        },
                        setCachedData(key, value, inputs) {
                            if (typeof key !== "string" || (value !== null && typeof value !== "string") || !inputs) {
                                throw new TypeError("Expected a key, string or null, and the shared inputs at request start");
                            }
                            return request({type: "setCachedData", key, value, inputs});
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
                value: Object.freeze({
                    invoke, send, requestChanges
                }),
                writable: false,
                configurable: false
            });
            Object.defineProperty(window, "__appAgentInvokeResult", {
                value: (callID, result) => {
                    const finishSwitch = pendingRequests.get(callID);
                    if (finishSwitch) {
                        pendingRequests.delete(callID);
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
                        || layout.binding !== value.binding || layout.slot !== value.slot
                        || layout.width !== value.width || layout.height !== value.height;
                    layout = value;
                    if (!value.active) {
                        clearToast();
                    }
                    updateSheetLayout(value);
                    measureSlotAnchor();
                    syncTouchMonitoring(geometryChanged);
                    announceLayout();
                },
                writable: false,
                configurable: false
            });
            // 仅在提交独立数值框时应用页面声明的上下限。保留输入中的中间值和表单自己的校验。
            document.addEventListener("change", event => {
                const field = event.target;
                if (!(field instanceof HTMLInputElement) || field.type !== "number" || field.form ||
                    field.readOnly || field.disabled || field.validity.customError ||
                    !Number.isFinite(field.valueAsNumber)) {
                    return;
                }
                const minimum = field.validity.rangeUnderflow;
                const maximum = field.validity.rangeOverflow;
                if (minimum === maximum) {
                    return;
                }
                const original = field.value;
                field.value = minimum ? field.min : field.max;
                if (!Number.isFinite(field.valueAsNumber) || field.validity.rangeOverflow || field.validity.rangeUnderflow) {
                    field.value = original;
                    return;
                }
                field.dispatchEvent(new Event("input", {
                    bubbles:true
                }));
            }, true);

            // 模型经 set_state 改了状态：整份替换，页面收 appagent:state 事件按新数据刷新，不重新加载。
            Object.defineProperty(window, "__appAgentWorkspaceState", {
                value: (next, values, token, fields) => {
                    if (fields !== undefined) shared = fields;
                    state = Object.assign({}, next);
                    if (token !== undefined && token !== generation) {
                        generation = token;
                        const cancelled = {ok: false, code: "stale", error: "Workspace binding changed"};
                        if (pendingInvoke) window.__appAgentInvokeResult(pendingInvoke.callID, cancelled);
                        for (const id of pendingRequests.keys()) window.__appAgentInvokeResult(id, cancelled);
                    }
                    if (values !== undefined) {
                        data = Object.assign({}, values);
                        window.dispatchEvent(new CustomEvent("appagent:data", {detail: Object.assign({}, data)}));
                    }
                    window.dispatchEvent(new CustomEvent("appagent:state", {detail: Object.assign({}, state)}));
                },
                writable: false,
                configurable: false
            });
            // Opt-in bindings. Only explicitly named inputs participate, never credentials.
            function renderBindings() {
                document.querySelectorAll("[data-aa-bind]").forEach(el => {
                    const key = el.dataset.aaBind;
                    const text = shared[key] ?? data[key] ?? "";
                    if (el.textContent !== text) el.textContent = text;
                });
                document.querySelectorAll("[data-aa-state]").forEach(el => {
                    const value = shared[el.dataset.aaState];
                    if (value == null || el.type === "password" || el.type === "file") return;
                    if (el.type === "checkbox") el.checked = value === "true";
                    else if (el.type === "radio") el.checked = el.value === value;
                    else if (el.tagName === "DETAILS") el.open = value === "true";
                    else if (el.value !== value) el.value = value;
                });
            }
            function saveInput(event) {
                const el = event.target, key = el.dataset?.aaState;
                if (!key || el.type === "password" || el.type === "file") return;
                const value = el.tagName === "DETAILS" ? String(el.open) :
                    el.type === "checkbox" ? String(el.checked) : el.value;
                if (typeof value === "string" && shared[key] !== value) window.appAgent.workspace.setShared(key, value);
            }
            document.addEventListener("change", saveInput, true);
            document.addEventListener("toggle", saveInput, true);
            document.addEventListener("DOMContentLoaded", renderBindings);
            window.addEventListener("appagent:state", renderBindings);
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
            document.addEventListener("DOMContentLoaded", () => {
                post({type: "ready"});
                requestAnimationFrame(() => {
                    requestAnimationFrame(() => {
                        post({
                            type: "painted"
                        });
                    });
                });
            }, {once: true});
        })();
        """
    }
}

// Workspace 和宿主保存页共用触摸穿透。渲染器提供 layout、post 和 announceLayout。
public enum AppAgentWorkspaceTouchBridge {
    public static let script = """
            \(AppAgentWorkspaceGlassBridge.script)
            let revision = 0;
            let motions = 0;
            let manual = false;
            let touchRegionsRevoked = false;
            let touchMonitoring = false;
            let touchMeasureFrame = 0;
            let viewportLayoutFrame = 0;
            let scrollTimer = 0;
            let scrollQuietAt = 0;
            const scrollQuietPeriod = 120;
            const draggingSheets = new Set();
            const settlingSheetAnimations = new Set();
            // Shared with saved pages. Only opted-in Workspace bindings report geometry.
            let previousSlotReport = "";
            let slotFrame = 0;
            let slotRevision = 0;
            let observedSlot = null;
            const slotResize = new ResizeObserver(() => touchContentChanged());
            function measureSlotAnchor() {
                const enabled = layout?.active && layout.hasSlot && layout.supportsDOMAnchor;
                const anchors = enabled ? document.querySelectorAll("[data-appagent-slot]") : [];
                const node = anchors.length === 1 ? anchors[0] : null;
                if (node !== observedSlot) {
                    slotResize.disconnect();
                    observedSlot = node;
                    if (node) {
                        slotResize.observe(node);
                    }
                }
                if (!enabled) {
                    previousSlotReport = "";
                    return;
                }
                const width = window.innerWidth;
                const height = window.innerHeight;
                const report = {
                    type: "slotLayout", epoch: layout.epoch, binding: layout.binding,
                    slot: layout.slot, viewport: [width, height], mode: "full"
                };
                if (anchors.length) {
                    report.mode = "invalid";
                    if (node && node.dataset.appagentSlot === layout.slot) {
                        report.mode = "hidden";
                        const box = node.getBoundingClientRect();
                        const shifted = touchViewportShifted();
                        let left = Math.max(0, box.left);
                        let top = Math.max(0, box.top);
                        let right = Math.min(width, box.right);
                        let bottom = Math.min(height, box.bottom);
                        for (let el = node; el; el = el.parentElement) {
                            const css = getComputedStyle(el);
                            if (css.visibility !== "visible" || Number(css.opacity) === 0 || shifted) {
                                right = left;
                                break;
                            }
                            if (el === node || (css.overflowX === "visible" && css.overflowY === "visible")) {
                                continue;
                            }
                            const parent = el.getBoundingClientRect();
                            if (css.overflowX !== "visible") {
                                left = Math.max(left, parent.left + el.clientLeft);
                                right = Math.min(right, parent.left + el.clientLeft + el.clientWidth);
                            }
                            if (css.overflowY !== "visible") {
                                top = Math.max(top, parent.top + el.clientTop);
                                bottom = Math.min(bottom, parent.top + el.clientTop + el.clientHeight);
                            }
                        }
                        if (right > left && bottom > top) {
                            report.mode = "anchor";
                            report.frame = [box.left, box.top, box.width, box.height];
                            report.clip = [left, top, right - left, bottom - top];
                        }
                    }
                }
                const key = JSON.stringify(report);
                if (key !== previousSlotReport) {
                    previousSlotReport = key;
                    report.revision = ++slotRevision;
                    post(report);
                }
            }
            function scheduleSlotAnchor() {
                if (slotFrame || !touchMonitoring || !layout?.supportsDOMAnchor) {
                    return;
                }
                slotFrame = requestAnimationFrame(() => {
                    slotFrame = 0;
                    measureSlotAnchor();
                    if (observedSlot && motions > 0) {
                        scheduleSlotAnchor();
                    }
                });
            }
            function touchViewportShifted() {
                const viewport = window.visualViewport;
                return viewport && (viewport.offsetLeft !== 0 || viewport.offsetTop !== 0
                    || Math.abs(viewport.scale - 1) > 0.01);
            }
            function postRegions(rects, blocks, polygons) {
                if (!layout || !layout.active || !layout.hasSlot) {
                    return false;
                }
                const revoke = touchViewportShifted() || (!manual && motions > 0);
                touchRegionsRevoked = Boolean(revoke || (!rects.length && !polygons?.length));
                post({
                    type: "setTouchRegions",
                    epoch: layout.epoch,
                    revision: ++revision,
                    viewport: {
                        width: window.innerWidth, height: window.innerHeight
                    },
                    mode: manual ? "manual" : "auto",
                    rects: revoke ? [] : rects,
                    polygons: revoke ? [] : (polygons || []),
                    blocks: revoke ? [] : blocks
                });
                return true;
            }
            function revokeTouchRegions() {
                if (!touchRegionsRevoked) {
                    postRegions([], []);
                }
            }
            // 每项是矩形 [x, y, w, h] 或多边形 的 points 数组 [[x, y], ...]；格式不对的整批由原生拒绝。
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
                if (manual) {
                    manual = false;
                    touchRegionsRevoked = false;
                }
                revokeTouchRegions();
                scheduleTouchMeasurement();
                return touchMonitoring;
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
                if ((typeof isWorkspaceSheetTouchTarget === "function" && isWorkspaceSheetTouchTarget(element))
                    || element.hasAttribute("data-appagent-glass") || contentTags.test(element.tagName.toUpperCase())) {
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
                if (!document.body) {
                    return;
                }
                const width = window.innerWidth;
                const height = window.innerHeight;
                const blocks = [];
                let elementStyle;
                const filter = {
                    acceptNode(node) {
                        const style = getComputedStyle(node);
                        if (style.display === "none" || parseFloat(style.opacity) === 0) {
                            return NodeFilter.FILTER_REJECT;
                        }
                        elementStyle = style;
                        return NodeFilter.FILTER_ACCEPT;
                    }
                };
                let count = 0;
                const walkers = [document.createTreeWalker(document.body, NodeFilter.SHOW_ELEMENT, filter)];
                while (walkers.length) {
                    const element = walkers[walkers.length - 1].nextNode();
                    if (!element) {
                        walkers.pop();
                        continue;
                    }
                    if (element.shadowRoot) {
                        walkers.push(document.createTreeWalker(element.shadowRoot, NodeFilter.SHOW_ELEMENT, filter));
                    }
                    count += 1;
                    if (count > 3000) {
                        postRegions([], []);
                        return;
                    }
                    if (!blocksTouch(element, elementStyle)) {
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
            function canMeasureTouch() {
                return touchMonitoring && !manual && !motions && !scrollTimer
                    && !draggingSheets.size && !settlingSheetAnimations.size && !touchViewportShifted();
            }
            function scheduleTouchMeasurement() {
                if (!canMeasureTouch() || touchMeasureFrame) {
                    return;
                }
                touchMeasureFrame = requestAnimationFrame(() => {
                    touchMeasureFrame = 0;
                    if (canMeasureTouch()) {
                        autoReport();
                    }
                });
            }
            function touchContentChanged() {
                scheduleSlotAnchor();
                glassLayout.schedule();
                if (!touchMonitoring || manual) {
                    return;
                }
                // Sheet height writes during a drag cannot change the native hit policy.
                for (const sheet of draggingSheets) {
                    if (!sheet.isConnected) {
                        draggingSheets.delete(sheet);
                    }
                }
                revokeTouchRegions();
                scheduleTouchMeasurement();
            }
            function setSheetTouchDragging(sheet, dragging) {
                if (dragging) {
                    draggingSheets.add(sheet);
                } else {
                    draggingSheets.delete(sheet);
                }
                touchContentChanged();
            }
            function trackSheetTouchAnimation(animation) {
                // Web Animations do not emit the CSS transition/animation events observed below.
                settlingSheetAnimations.add(animation);
                touchContentChanged();
                const settled = () => {
                    settlingSheetAnimations.delete(animation);
                    touchContentChanged();
                };
                animation.finished.then(settled, settled);
            }
            function scrollSettled() {
                const remaining = scrollQuietAt - performance.now();
                if (remaining > 0) {
                    scrollTimer = setTimeout(scrollSettled, remaining);
                } else {
                    scrollTimer = 0;
                    scheduleTouchMeasurement();
                }
            }
            function deferTouchMeasurementForScroll() {
                scrollQuietAt = performance.now() + scrollQuietPeriod;
                if (!scrollTimer) {
                    scrollTimer = setTimeout(scrollSettled, scrollQuietPeriod);
                }
            }
            function touchScrolled() {
                scheduleSlotAnchor();
                glassLayout.schedule();
                if (!manual) {
                    revokeTouchRegions();
                    deferTouchMeasurementForScroll();
                }
            }
            function touchViewportChanged() {
                scheduleSlotAnchor();
                glassLayout.schedule();
                revokeTouchRegions();
                if (manual && !viewportLayoutFrame) {
                    viewportLayoutFrame = requestAnimationFrame(() => {
                        viewportLayoutFrame = 0;
                        announceLayout();
                    });
                } else if (!manual) {
                    deferTouchMeasurementForScroll();
                }
            }
            function touchMotionStarted() {
                motions += 1;
                touchContentChanged();
            }
            function touchMotionEnded() {
                motions = Math.max(0, motions - 1);
                touchContentChanged();
            }
            const touchContentObserver = new MutationObserver(touchContentChanged);
            const touchSizeObserver = new ResizeObserver(touchContentChanged);
            const touchMotionStarts = ["transitionrun", "animationstart"];
            const touchMotionEnds = ["transitionend", "transitioncancel", "animationend", "animationcancel"];
            function syncTouchMonitoring(geometryChanged) {
                const enabled = Boolean(layout?.active && layout.hasSlot);
                if (enabled !== touchMonitoring) {
                    touchMonitoring = enabled;
                    const method = enabled ? "addEventListener" : "removeEventListener";
                    window[method]("scroll", touchScrolled, true);
                    window[method]("resize", touchViewportChanged);
                    window.visualViewport?.[method]("resize", touchViewportChanged);
                    window.visualViewport?.[method]("scroll", touchViewportChanged);
                    for (const name of touchMotionStarts) {
                        document[method](name, touchMotionStarted, true);
                    }
                    for (const name of touchMotionEnds) {
                        document[method](name, touchMotionEnded, true);
                    }
                    document[method]("load", touchContentChanged, true);
                    if (enabled) {
                        touchContentObserver.observe(document.documentElement, {
                            subtree: true, childList: true, attributes: true, characterData: true
                        });
                        touchSizeObserver.observe(document.documentElement);
                    } else {
                        glassLayout.clear();
                        touchContentObserver.disconnect();
                        touchSizeObserver.disconnect();
                        cancelAnimationFrame(slotFrame);
                        slotFrame = 0;
                        cancelAnimationFrame(touchMeasureFrame);
                        cancelAnimationFrame(viewportLayoutFrame);
                        clearTimeout(scrollTimer);
                        touchMeasureFrame = 0;
                        viewportLayoutFrame = 0;
                        scrollTimer = 0;
                        motions = 0;
                    }
                }
                glassLayout.schedule();
                if (geometryChanged && enabled) {
                    touchRegionsRevoked = false;
                    revokeTouchRegions();
                    scheduleTouchMeasurement();
                }
            }
        """
}


/// Shared by Workspace and host-owned renderers of saved pages using the Workspace page bridge.
public enum AppAgentWorkspaceSlotBridge {
    public static let script = """
    const slotEvents = new EventTarget();
    function slot(name) {
        const current = () => layout?.active && (layout.endpoints?.[name] || (layout.slot === name && layout.binding && layout));
        return Object.freeze({
            get capabilities() {
                return current() ? {commands: {...current().commands}, events: {...current().events}} : null;
            },
            invoke(command, args) {
                const payload = actionPayload(command, args);
                if (pendingInvoke) {
                    return Promise.resolve({ok: false, code: "busy", error: "another invoke is running"});
                }
                if (!current() || !payload || !Object.prototype.hasOwnProperty.call(current().commands, command)) {
                    return Promise.resolve({ok: false, error: "slot unavailable or invalid command arguments"});
                }
                return request({type: "slotCommand", slot: name, command, args: payload, binding: current().binding});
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
            if (doc === documentID && layout && layout.active && (layout.endpoints?.[name]?.binding ?? (layout.slot === name && layout.binding)) === binding) {
                slotEvents.dispatchEvent(new CustomEvent(JSON.stringify([name, event]), {detail: payload}));
            }
        }
    });
    """
}

/// Workspace 和宿主独立渲染的保存页共用。反馈只属于当前文档。
public enum AppAgentWorkspaceFeedback {
    public static let script = #"""
            let toastNode, toastTimer;
            function clearToast() {
                clearTimeout(toastTimer);
                toastNode?.remove();
                toastNode = null;
            }
            function toast(text, options = {}) {
                if (!text || !document.body || layout?.active === false) {
                    return;
                }
                if (toastNode?.dataset.message === String(text) && toastNode.isConnected) {
                    return;
                }
                clearToast();
                const node = document.createElement("div");
                node.setAttribute("role", "status");
                node.style.cssText = `position:fixed;z-index:2147483647;pointer-events:none;left:50%;transform:translateX(-50%);
                    bottom:calc(24px + max(var(--appagent-safe-bottom,0px),var(--appagent-input-clearance,0px)));
                    background:rgba(25,30,39,.92);color:white;border-radius:12px;padding:11px 16px;
                    width:max-content;max-width:80%;box-sizing:border-box;overflow-wrap:anywhere;text-align:center;
                    font:500 14px/1.4 system-ui;box-shadow:0 3px 12px #0002`;
                const symbol = options.type === "success" ? "✓" : options.type === "error" ? "!" : "";
                if (symbol) {
                    const icon = document.createElement("span");
                    icon.setAttribute("aria-hidden", "true");
                    icon.style.marginRight = "8px";
                    icon.textContent = symbol;
                    node.append(icon);
                }
                node.dataset.message = text;
                document.body.append(node);
                node.append(String(text));
                toastNode = node;
                toastTimer = setTimeout(clearToast, options.duration > 0 ? options.duration : 2000);
            }
            window.addEventListener("pagehide", clearToast);

            const busyButtons = new WeakSet();
            async function runAction(button, task) {
                if (busyButtons.has(button)) {
                    return;
                }
                const disabled = button.disabled;
                const busy = button.getAttribute("aria-busy");
                busyButtons.add(button);
                button.disabled = true;
                button.setAttribute("aria-busy", "true");
                const spinner = document.createElement("aa-loading");
                const timer = setTimeout(() => button.append(spinner), 300);
                try {
                    return await task();
                } finally {
                    clearTimeout(timer);
                    spinner.remove();
                    button.disabled = disabled;
                    if (busy === null) {
                        button.removeAttribute("aria-busy");
                    } else {
                        button.setAttribute("aria-busy", busy);
                    }
                    busyButtons.delete(button);
                }
            }

            class FeedbackElement extends HTMLElement {
                constructor() {
                    super();
                    this.attachShadow({
                        mode: "open"
                    });
                }
                connectedCallback() {
                    this.render();
                }
                attributeChangedCallback() {
                    if (this.isConnected) {
                        this.render();
                    }
                }
                mount(css, markup) {
                    this.shadowRoot.innerHTML = `<style>:host([hidden]) {
                        display:none
                    }` + css + "</style>" + markup;
                }
            }

            customElements.define("aa-loading", class extends FeedbackElement {
                static observedAttributes = ["size", "label"];
                render() {
                    this.mount(`:host{
                        display:inline-flex;vertical-align:middle;align-items:center;gap:.4em
                    }
                        i{width:1em;aspect-ratio:1;border:.13em solid currentColor;border-right-color:transparent;
                        border-radius:50%;box-sizing:border-box;animation:spin .8s linear infinite}
                        @keyframes spin{
                            to {
                                transform:rotate(1turn)
                            }
                        }
                        @media(prefers-reduced-motion:reduce){
                            i {
                                animation:none
                            }
                        }`,
                        '<i aria-hidden="true"></i><span role="status"></span>');
                    this.shadowRoot.querySelector("i").style.width = (Number(this.getAttribute("size")) || 16) + "px";
                    const label = this.shadowRoot.querySelector("span");
                    label.textContent = this.getAttribute("label") || "";
                    label.setAttribute("aria-label", label.textContent || "加载中");
                }
            });
            customElements.define("aa-empty", class extends FeedbackElement {
                static observedAttributes = ["title", "description"];
                render() {
                    this.mount(`:host{
                        display:grid;text-align:center;justify-items:center;gap:8px;padding:24px 16px
                    }
                        small{
                            opacity:.7
                        }small:empty{
                            display:none
                        }`,
                        '<slot name="icon"></slot><strong></strong><small></small><slot></slot>');
                    this.shadowRoot.querySelector("strong").textContent = this.getAttribute("title") || "暂无内容";
                    this.shadowRoot.querySelector("small").textContent = this.getAttribute("description") || "";
                }
            });
            customElements.define("aa-skeleton", class extends FeedbackElement {
                static observedAttributes = ["rows", "shape", "width", "height", "radius"];
                render() {
                    const circle = this.getAttribute("shape") === "circle";
                    const rows = Math.min(100, Math.max(1, Math.floor(Number(this.getAttribute("rows"))) || 1));
                    this.mount(`:host{
                        display:grid;gap:.65em
                    }i{
                        display:block;background:currentColor;opacity:.12
                    }`,
                        '<i aria-hidden="true"></i>'.repeat(rows));
                    for (const bar of this.shadowRoot.querySelectorAll("i")) {
                        bar.style.width = this.getAttribute("width") || (circle ? "2em" : "100%");
                        bar.style.height = this.getAttribute("height") || (circle ? bar.style.width : "1em");
                        bar.style.borderRadius = circle ? "50%" : this.getAttribute("radius") || "5px";
                    }
                }
            });
    """#
}
