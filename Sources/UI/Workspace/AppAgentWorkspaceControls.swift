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

    public static let styleSheet = """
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
        :where(aa-tabbar) {
            display:grid; grid-auto-flow:column; grid-auto-columns:minmax(0,1fr); grid-template-rows:minmax(0,1fr);
            box-sizing:border-box; height:var(--aa-height,56px); padding:3px; border-radius:var(--aa-radius,999px);
            background:white; color:#303640; align-items:stretch; justify-items:stretch;
        }
        :where(body > aa-tabbar:not([variant="inline"]),body > [data-aa-dock]) {
            position:fixed;
            z-index:1;
            left:calc(var(--appagent-safe-left,0px) + var(--aa-dock-inset,16px));
            right:calc(var(--appagent-safe-right,0px) + var(--aa-dock-inset,16px));
            bottom:max(var(--appagent-safe-bottom,env(safe-area-inset-bottom,0px)),var(--appagent-input-clearance,0px));
            pointer-events:auto;
        }
        :where(body > aa-tabbar:not([variant="inline"],[variant="full"]),aa-tabbar[variant="floating"]) {
            box-shadow:0 1px 8px rgba(0,0,0,.10);
        }
        :where(aa-tabbar[variant="full"]) {
            border-radius:var(--aa-radius,16px) var(--aa-radius,16px) 0 0;
        }
        :where(body > aa-tabbar[variant="full"]) {
            --aa-fill:max(0px,calc(var(--appagent-safe-bottom,env(safe-area-inset-bottom,0px)) - var(--appagent-input-clearance,0px)));
            left:0; right:0; bottom:var(--appagent-input-clearance,0px);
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
            class Icon extends HTMLElement {
                static observedAttributes = ["name","src","size"];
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
                        }
                        i {
                            background:currentColor; -webkit-mask:center/contain no-repeat;
                        }
                    </style><slot></slot>`;
                }
                connectedCallback() {
                    this.render();
                }
                attributeChangedCallback() {
                    if (this.isConnected) {
                        this.render();
                    }
                }
                render() {
                    const name = this.getAttribute("name") || "";
                    const src = this.getAttribute("src");
                    const size = this.getAttribute("size");
                    this.style.setProperty("--aa-size",size && /^\d+(\.\d+)?$/.test(size) ? size+"px" : size || "");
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
            customElements.define("aa-icon",Icon);
            customElements.define("aa-label",Label);
            customElements.define("aa-tab",Tab);
            customElements.define("aa-tabbar",TabBar);
        })();
        """#
}
#endif
