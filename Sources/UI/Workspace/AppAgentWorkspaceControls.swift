#if canImport(WebKit)
import Foundation
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

/// Shared by preview, isolated replay and exported pages. Assets stay local.
public enum AppAgentWorkspaceControls {
    @MainActor static func symbolPNG(_ name: String) -> Data? {
        #if canImport(UIKit)
        let config = UIImage.SymbolConfiguration(pointSize: 64, weight: .medium)
        guard let image = UIImage(systemName: name, withConfiguration: config) else {
            return nil
        }
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let rendered = UIGraphicsImageRenderer(size: image.size, format: format).image { _ in
            image.withTintColor(.black, renderingMode: .alwaysOriginal).draw(at: .zero)
        }
        return rendered.pngData()
        #elseif canImport(AppKit)
        guard let image = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 64, weight: .medium)),
              let data = image.tiffRepresentation else {
            return nil
        }
        return NSBitmapImageRep(data: data)?.representation(using: .png, properties: [:])
        #else
        return nil
        #endif
    }

    // Keep the hit area, the artwork clip and the outer shadow independent.
    static let buttonStyle = """
        /* Density is inherited. Author CSS and the public spacing variables take precedence. */
        :where([data-aa-density="compact"]) { --aa-row-gap:6px; --aa-face:32px; --aa-tile:36px; }
        :where([data-aa-density="regular"]) { --aa-row-gap:10px; --aa-face:38px; --aa-tile:40px; }
        :where([data-aa-density="roomy"]) { --aa-row-gap:14px; --aa-face:44px; --aa-tile:48px; }
        :where([data-aa-actions],[data-aa-grid]) {
            display:grid; align-items:stretch; gap:var(--aa-gap,var(--aa-row-gap,10px));
        }
        :where([data-aa-actions]) { grid-auto-flow:column; grid-auto-columns:minmax(0,1fr); }
        :where([data-aa-grid]) {
            grid-template-columns:repeat(var(--aa-columns,4),minmax(0,1fr));
        }
        /* Inline icons follow the label. Nested artwork keeps its own sizing context. */
        :where(button:is([data-aa-button],[data-aa-default-icon]):not([data-aa-icon-only]) > aa-icon) {
            --aa-default-icon-size:clamp(16px,1.15em,20px);
        }
        :where(button:not([data-aa-button]) > aa-icon[data-aa-generated][data-aa-with-text]) {
            vertical-align:middle; margin-inline-end:var(--aa-gap,.35em);
        }
        button[data-aa-button] {
            -webkit-appearance:none; appearance:none;
            display:inline-flex; flex-direction:row; align-items:center; justify-content:center;
            box-sizing:border-box; vertical-align:middle; touch-action:manipulation;
            min-width:max(44px,var(--aa-button-size,44px)); min-height:max(44px,var(--aa-button-size,44px));
            padding:0 16px; gap:var(--aa-gap,6px); border:0; border-radius:var(--aa-radius,999px);
            font:500 15px/1.25 -apple-system,system-ui,sans-serif; color:#0664ce; cursor:pointer;
            background:transparent; box-shadow:var(--aa-shadow,none);
        }
        button[data-aa-button][data-aa-icon-only] {
            --aa-default-icon-size:22px;
            flex:none; padding:0; overflow:hidden; width:max(44px,var(--aa-button-size,44px)); height:max(44px,var(--aa-button-size,44px));
        }
        button[data-aa-button][data-aa-icon-only] > aa-icon {
            --aa-icon-limit:max(0px,calc(max(44px,var(--aa-button-size,44px)) - 2 * var(--aa-image-inset,0px)));
            max-width:var(--aa-icon-limit); max-height:var(--aa-icon-limit);
        }
        button[data-aa-button][data-aa-icon-only] > aa-icon[data-aa-cover] {
            --aa-icon-limit:max(0px,calc(max(44px,var(--aa-button-size,44px)) - 2 * var(--aa-image-inset,3px)));
            --aa-icon-size:var(--aa-icon-limit);
            --aa-image-radius:var(--aa-radius,999px);
        }
        button[data-aa-button]:disabled { opacity:.45; cursor:default; }
        :where([data-aa-actions],[data-aa-grid]) > button[data-aa-button]:where(:not([data-aa-material],[data-aa-floating])) {
            min-width:0; padding:0 4px; gap:var(--aa-item-gap,4px); color:inherit;
            font-size:var(--aa-font-size,13px); overflow-wrap:anywhere;
        }
        :where([data-aa-grid]) > button[data-aa-button]:where(:not([data-aa-material],[data-aa-floating])) {
            flex-direction:column; justify-content:flex-start; border-radius:var(--aa-radius,0px);
        }
        :where([data-aa-grid]) > button[data-aa-button]:where(:not([data-aa-material],[data-aa-floating])) > aa-icon {
            --aa-default-icon-size:var(--aa-tile,40px);
        }
        /* Center a compact face in a full touch target. Longer labels can still grow the row. */
        :where([data-aa-actions]) > button[data-aa-button]:where(:not([data-aa-material],[data-aa-floating])) {
            isolation:isolate; position:relative; min-height:max(44px,var(--aa-face-height,var(--aa-face,38px)));
        }
        :where([data-aa-actions]) > button[data-aa-button]:where(:not([data-aa-material],[data-aa-floating]))::before {
            content:""; position:absolute; pointer-events:none; z-index:-1; inset-inline:0;
            inset-block:max(0px,calc((44px - var(--aa-face-height,var(--aa-face,38px))) / 2));
            border:1px solid var(--aa-stroke,rgba(118,118,128,.24)); border-radius:inherit;
            background:var(--aa-fill,Canvas);
        }
        """

    public static let styleSheet = """
        /* WebKit paints the hit rectangle, including transparent padding. Fade only painted pixels. */
        :where(button,aa-tab,[role="button"]) {
            -webkit-tap-highlight-color:transparent;
        }
        :where(button,aa-tab,[role="button"]):where(:active:not(
            :disabled,[disabled],[aria-disabled="true"],[aria-busy="true"],
            [data-aa-native-button],[data-aa-native-surface],
            :is([data-aa-floating],aa-tabbar,[data-appagent-glass="interactive"])[data-aa-native-surface] *,
            [data-aa-press="none"],[data-aa-press="none"] *
        )) {
            opacity:.84;
        }
        /* Text-only rows. A constrained stack shrinks each row to one line before scrolling. */
        :where([data-aa-text-stack]) {
            display:flex; flex-direction:column; gap:var(--aa-gap,4px);
            min-inline-size:0; min-block-size:0; overflow-y:auto;
        }
        :where([data-aa-text-stack] > *, [data-aa-lines]) {
            margin:0; min-inline-size:0; overflow:hidden; overflow-wrap:anywhere;
            display:-webkit-box; -webkit-box-orient:vertical; -webkit-line-clamp:2;
        }
        :where([data-aa-text-stack] > *) {
            flex:0 1 auto; min-block-size:1em; min-block-size:1lh;
        }
        :where([data-aa-lines="1"]) { -webkit-line-clamp:1; }
        :where([data-aa-lines="3"]) { -webkit-line-clamp:3; }
        :where([data-aa-text-stack] > *, [data-aa-lines]):empty { display:none; }
        :where(aa-icon) {
            display:inline-block;
            vertical-align:-.125em; flex:none;
        }
        :where(aa-label,aa-tab) {
            display:inline-flex; align-items:center; justify-content:center; gap:var(--aa-gap,5px);
            min-width:0; box-sizing:border-box; line-height:1.15;
        }
        :where(aa-label[vertical],aa-tab) {
            flex-direction:column; gap:var(--aa-gap,2px); --aa-default-icon-size:22px;
        }
        :where(aa-label[vertical],aa-tab,aa-tabbar) {
            font:500 11px/1.15 -apple-system,system-ui,sans-serif;
        }
        :where(aa-selection) {
            display:inline-flex; justify-content:center; align-items:center;
            border-radius:var(--aa-radius,999px); box-sizing:border-box;
        }
        :where(aa-selection,aa-tab[selected]) {
            background:var(--aa-selection,var(--aa-local-selection,#e8f2ff)); color:var(--aa-active,#0969dc);
        }
        :where(body > aa-tabbar:not([variant="full"],[variant="inline"],[material="plain"]) > aa-tab[selected]) {
            --aa-local-selection:rgba(220,237,255,.76);
        }
        :where(aa-tabbar) {
            display:grid; grid-auto-flow:column; grid-auto-columns:minmax(0,1fr); grid-template-rows:minmax(0,1fr);
            box-sizing:border-box; height:var(--aa-height,56px); padding:3px; border-radius:var(--aa-radius,999px);
            background:white; color:#303640; align-items:stretch; justify-items:stretch;
        }
        :where(body > aa-tabbar:not([variant="inline"]),body > [data-aa-dock]) {
            position:fixed;
            z-index:3;
            left:calc(var(--appagent-safe-left,0px) + var(--aa-dock-inset,16px));
            right:calc(var(--appagent-safe-right,0px) + var(--aa-dock-inset,16px));
            bottom:var(--appagent-safe-bottom,env(safe-area-inset-bottom,0px));
            pointer-events:auto;
        }
        :where(aa-tabbar[variant="full"]) {
            border-radius:var(--aa-radius,16px) var(--aa-radius,16px) 0 0;
        }
        :where(body > aa-tabbar[variant="full"]) {
            --aa-fill:var(--appagent-safe-bottom,env(safe-area-inset-bottom,0px));
            left:0; right:0; bottom:0;
            height:calc(var(--aa-height,56px) + var(--aa-fill));
            padding:3px calc(3px + var(--appagent-safe-right,0px)) calc(3px + var(--aa-fill)) calc(3px + var(--appagent-safe-left,0px));
        }
        :where(aa-tabbar[variant="inline"],:not(body) > aa-tabbar:not([variant="floating"],[variant="full"])) {
            --aa-local-radius:0px;
            --aa-local-selection:transparent;
            --aa-local-indicator:inset 0 -2px currentColor;
            --aa-local-axis:row;
            background:transparent; border-radius:var(--aa-radius,0px);
            height:var(--aa-height,44px); padding:0; font-size:15px;
        }
        :where(aa-tab) {
            cursor:pointer; touch-action:manipulation; min-height:0; font:inherit;
            flex-direction:var(--aa-local-axis,column);
            border-radius:var(--aa-radius,var(--aa-local-radius,999px));
        }
        :where(aa-tab[selected]) {
            box-shadow:var(--aa-indicator,var(--aa-local-indicator,none));
        }
        :where(aa-tab[disabled]) {
            opacity:.45; cursor:default;
        }
        """

    public static let script = #"""
        (() => {
            // iOS WebKit needs a touch listener to apply :active while the finger is down.
            // One passive listener covers dynamic controls without intercepting scroll or taps.
            if (navigator.maxTouchPoints > 0) {
                document.addEventListener("touchstart", () => {
                }, {
                    passive:true
                });
            }

            class Icon extends HTMLElement {
                static observedAttributes = ["name","src","size","fit","shape"];
                static avatars = new Set();

                // The host supplies the role, never infer it from the path or image dimensions.
                static registerAvatar(name) {
                    Icon.avatars.add(name);
                    for (const icon of document.querySelectorAll("aa-icon[name]")) {
                        if (icon.getAttribute("name") === name) {
                            icon.updateFit();
                        }
                    }
                }
                constructor() {
                    super();
                    const root = this.attachShadow({
                        mode:"open"
                    });
                    root.innerHTML = `<style>
                        :host {
                            display:inline-block; flex:none;
                            width:var(--aa-size,var(--aa-icon-size,var(--aa-default-icon-size,1em))); height:var(--aa-size,var(--aa-icon-size,var(--aa-default-icon-size,1em)));
                        }
                        img,i {
                            display:block; width:100%; height:100%; object-fit:contain;
                            object-position:var(--aa-image-position,center);
                            border-radius:var(--aa-image-radius,0);
                        }
                        :host([data-aa-cover]) img { object-fit:cover; }
                        :host([data-aa-round]) img { border-radius:50%; }
                        :host([shape="square"]) img { border-radius:0; }
                        :host([shape="rounded"]) img { border-radius:var(--aa-icon-radius,22%); }
                        i {
                            background:currentColor; -webkit-mask:center/contain no-repeat;
                        }
                    </style><slot></slot>`;
                }
                connectedCallback() {
                    this.render();
                    const button = this.parentElement;
                    if (button?.matches("button")) {
                        // :only-child also matches an icon followed by a bare text node.
                        const sync = changes => {
                            if (changes?.some(change => change.type === "attributes")) {
                                this.updateFit();
                            }
                            const single = button.hasAttribute("data-aa-button") && button.childElementCount === 1 &&
                                !Array.from(button.childNodes).some(n => n.nodeType === 3 && n.data.trim());
                            button.toggleAttribute("data-aa-icon-only", single);
                        };
                        this.owner = button;
                        this.observer = new MutationObserver(sync);
                        this.observer.observe(button, {childList:true, characterData:true, subtree:true,
                            attributes:true, attributeFilter:["data-aa-button"]});
                        sync();
                    }
                }
                disconnectedCallback() {
                    this.observer?.disconnect();
                    this.owner?.removeAttribute("data-aa-icon-only");
                    this.owner = null;
                }
                attributeChangedCallback(key) {
                    if (this.isConnected) {
                        if (key === "fit" || key === "shape" || key === "size") {
                            this.updateFit();
                        } else {
                            this.render();
                        }
                    }
                }
                updateFit() {
                    const avatar = !this.getAttribute("src") && Icon.avatars.has(this.getAttribute("name")) &&
                        this.parentElement?.matches("button[data-aa-button]");
                    const fit = this.getAttribute("fit");
                    this.toggleAttribute("data-aa-cover", fit === "cover" || (!fit && avatar));
                    this.toggleAttribute("data-aa-round", this.getAttribute("shape") === "circle" ||
                        (avatar && !this.hasAttribute("shape")));
                    const size = this.getAttribute("size");
                    this.style.setProperty("--aa-size",size && /^\d+(\.\d+)?$/.test(size) ? size+"px" : size || "");
                }
                render() {
                    const name = this.getAttribute("name") || "";
                    const src = this.getAttribute("src");
                    this.updateFit();
                    this.removeAttribute("data-aa-missing");
                    const slot = this.shadowRoot.querySelector("slot");
                    slot.replaceChildren();
                    if (!name && !src) {
                        return;
                    }
                    const host = name.startsWith("host:");
                    const image = new Image();
                    image.alt = "";
                    image.onerror = () => {
                        if (slot.firstChild === image) {
                            this.setAttribute("data-aa-missing","");
                            slot.replaceChildren();
                            if (!src && Icon.avatars.has(name) && !this.hasChildNodes()) {
                                const placeholder = document.createElement("aa-icon");
                                placeholder.setAttribute("name","person.crop.circle");
                                slot.append(placeholder);
                            }
                        }
                    };
                    if (!src && !host) {
                        image.style.visibility = "hidden";
                        image.onload = () => {
                            if (slot.firstChild === image) {
                                const mask = document.createElement("i");
                                mask.style.webkitMaskImage = 'url("' + image.src + '")';
                                slot.replaceChildren(mask);
                            }
                        };
                    }
                    slot.append(image);
                    image.src = src || (host ? "app-host-image://asset/"+encodeURIComponent(name.slice(5))
                                            : "app-host-image://symbol/"+encodeURIComponent(name));
                }
            }
            class Label extends HTMLElement {
                static observedAttributes = ["icon"];
                constructor() {
                    super();
                    const root = this.attachShadow({
                        mode:"open"
                    });
                    root.innerHTML = '<slot name="icon"></slot><slot></slot>';
                }
                attributeChangedCallback(key,oldValue,value) {
                    const slot = this.shadowRoot.querySelector("slot");
                    slot.replaceChildren();
                    if (value) {
                        const icon = document.createElement("aa-icon");
                        icon.setAttribute("name",value);
                        slot.append(icon);
                    }
                }
            }
            class Tab extends Label {
                static observedAttributes = ["icon","selected","disabled"];
                connectedCallback() {
                    if (!this.hasAttribute("role")) {
                        this.setAttribute("role","tab");
                    }
                    this.sync();
                }
                attributeChangedCallback(key,oldValue,value) {
                    if (key === "icon") {
                        super.attributeChangedCallback(key,oldValue,value);
                    } else if (this.isConnected) {
                        this.sync();
                    }
                }
                get disabled() {
                    return this.hasAttribute("disabled");
                }
                set disabled(value) {
                    this.toggleAttribute("disabled",Boolean(value));
                }
                sync() {
                    const disabled = this.disabled;
                    this.tabIndex = disabled ? -1 : 0;
                    this.setAttribute("aria-selected",String(this.hasAttribute("selected")));
                    this.setAttribute("aria-disabled",String(disabled));
                }
            }
            class TabBar extends HTMLElement {
                constructor() {
                    super();
                    this.addEventListener("click",event => {
                        const tab = event.target.closest("aa-tab");
                        if (!tab || tab.parentElement !== this || event.defaultPrevented || this.hasAttribute("manual")
                            || tab.matches("[disabled],[selected]")) {
                            return;
                        }
                        for (const item of this.querySelectorAll(":scope > aa-tab")) {
                            item.toggleAttribute("selected",item === tab);
                        }
                        this.dispatchEvent(new CustomEvent("change",{
                            bubbles:true, detail:{
                                tab
                            }
                        }));
                    });
                    this.addEventListener("keydown",event => {
                        const tab = event.target;
                        if (event.defaultPrevented || tab.parentElement !== this || !tab.matches("aa-tab:not([disabled])")) {
                            return;
                        }
                        const items = Array.from(this.querySelectorAll(":scope > aa-tab:not([disabled])"));
                        if (event.key === "Enter" || event.key === " ") {
                            event.preventDefault();
                            tab.click();
                        } else if (event.key === "ArrowRight" || event.key === "ArrowLeft") {
                            event.preventDefault();
                            const delta = event.key === "ArrowRight" ? 1 : -1;
                            const next = items[(items.indexOf(tab)+delta+items.length)%items.length];
                            next.focus();
                            next.click();
                        }
                    });
                    this.addEventListener("click",event => {
                        if (event.target.closest("aa-tab[disabled]")?.parentElement === this) {
                            event.preventDefault();
                            event.stopImmediatePropagation();
                        }
                    },true);
                }
                connectedCallback() {
                    if (!this.hasAttribute("role")) {
                        this.setAttribute("role","tablist");
                    }
                }
            }
            // Only own the icon created by the shorthand. Authored artwork always wins.
            const generated = new WeakMap();
            const buttonSelector = "button[data-aa-button][icon],button[data-aa-default-icon]";
            function syncButton(button) {
                let icon = generated.get(button);
                if (icon && icon.parentElement !== button) {
                    generated.delete(button);
                    icon = null;
                }
                const name = (button.getAttribute("icon") ?? button.dataset.aaDefaultIcon)?.trim();
                // Custom surfaces inherit just the symbol. Keep authored artwork and labels intact.
                const custom = !button.hasAttribute("data-aa-button");
                const hasContent = custom && !button.hasAttribute("icon") &&
                    (Array.from(button.children).some(child => child !== icon) ||
                        /^[^\p{L}\p{N}]/u.test(button.textContent.trim()));
                if (!button.matches(buttonSelector) || !name || hasContent ||
                    Array.from(button.querySelectorAll("aa-icon,aa-label,img,svg,picture,canvas")).some(el => el !== icon)) {
                    icon?.remove();
                    generated.delete(button);
                    return;
                }
                if (!icon) {
                    icon = document.createElement("aa-icon");
                    icon.setAttribute("aria-hidden","true");
                    icon.toggleAttribute("data-aa-generated",true);
                    generated.set(button,icon);
                }
                icon.toggleAttribute("data-aa-with-text", !!button.textContent.trim());
                if (icon.getAttribute("name") !== name) {
                    icon.setAttribute("name",name);
                }
                if (icon.parentElement !== button) {
                    button.prepend(icon);
                }
            }
            function scanButtons(root) {
                if (root.matches?.(buttonSelector)) {
                    syncButton(root);
                }
                root.querySelectorAll?.(buttonSelector).forEach(syncButton);
            }
            new MutationObserver(records => {
                for (const record of records) {
                    const button = record.target.closest?.("button");
                    if (button && (generated.has(button) || button.matches(buttonSelector))) {
                        syncButton(button);
                    }
                    for (const node of record.addedNodes) {
                        if (node.nodeType === 1) {
                            scanButtons(node);
                        }
                    }
                }
            }).observe(document, {subtree:true, childList:true, attributes:true,
                attributeFilter:["icon","data-aa-button","data-aa-default-icon"]});
            scanButtons(document);
            customElements.define("aa-icon",Icon);
            customElements.define("aa-label",Label);
            customElements.define("aa-tab",Tab);
            customElements.define("aa-tabbar",TabBar);
        })();
        """#
}
#endif
