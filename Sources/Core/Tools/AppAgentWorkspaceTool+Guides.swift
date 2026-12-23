// 首层索引和工具可读的详情来自同一组条目。带点的名称与宿主插槽名互斥。
extension AppAgentWorkspaceTool {
    private struct Topic {
        let key: String
        let summary: String
        let detail: String

        init(_ name: String, _ title: String, _ usage: String = "", detail: String) {
            key = "h5." + name
            summary = "- " + title + " [" + key + "]" + (usage.isEmpty ? "" : " " + usage)
            self.detail = detail
        }
    }

    static let h5Guides: [String: String] = {
        let components = [
            Topic("sheet", "Bottom Sheet", """
                Drag with continuous scrolling. Keep page tabs outside.
                  <details data-appagent-sheet><summary>…</summary><div>…</div></details>
                """, detail: """
                Summary remains visible when collapsed.
                Match the visible panel boundary:
                - data-appagent-sheet="fade": header straddles the panel edge.
                - data-appagent-sheet="rounded": full-width panel encloses the header.
                - data-appagent-sheet="floating": inset, four-corner rounded panel encloses the header.
                A field or glass header defaults to fade unless enclosed.
                Optional --aa-sheet-inset, --aa-sheet-bottom, --aa-header-inset, --aa-header-gap,
                border-radius, --aa-fade (length), --aa-sheet-color (fade fill).
                Second child scrolls (may be empty). Optional third child pins sheet-local actions.
                Page tabs (h5.tabbar) are siblings. "attached" sits flush at the bottom.
                First sheet defaults to viewport without a slot or when preferred by the slot.
                data-appagent-sheet-layout="viewport" chooses it explicitly. Drag and scroll share inertia.
                To match a starting height set only data-appagent-initial="40%" or "300px". This replaces
                the 50% stop and keeps collapsed and full (top safe edge). Percent uses height after top and
                bottom reservations. Check the actual top edge with the page bar and input present.
                Non-fading sheets over slots use glass. Optional data-appagent-sheet-material="blur|solid|plain" (plain for custom CSS).
                Only for custom stops set data-appagent-snaps="collapsed 50% 100%" (% of available height
                or px). One fixes height. Initial must then match a stop (default second or only).
                appAgent.workspace.setSheetSnap(sheet, snap)
                selects a stop. appagent:sheetchange reports detail.snap and detail.top on commit.
                For CSS-managed height instead use data-appagent-sheet-layout="custom", open and
                --appagent-sheet-max-height. This opts out of viewport stops and continuous scrolling.
                """),
            Topic("button", "Button", """
                <button data-aa-button icon="star">Save</button> Parent: data-aa-actions for pills, data-aa-grid for icons above labels.
                """, detail: """
                <div data-aa-actions data-aa-density="compact"><button data-aa-button>…</button>…</div>
                Equal pills, ≥44px tap height. Inherit data-aa-density="compact|regular|roomy" (32/38/44px faces).
                <div data-aa-grid style="--aa-columns:3"><button data-aa-button icon="star">Save</button>…</div>
                Direct children keep custom artwork and actions. Override --aa-gap, --aa-face-height, --aa-stroke.
                Single: 44px circle or pill. Overlay: add data-aa-floating [h5.floating].
                Icons 22px alone, 16–20px inline. Set --aa-button-size, --aa-icon-size, --aa-radius.
                aa-icon overrides icon. Empty icon="" hides host default.
                Field/group actions share a surface. Optional data-aa-material="glass|clear|blur|inset|outline|solid|plain", --aa-fill, --aa-shadow.
                Images fit. Lone cover image: --aa-image-inset:3px (0 for full bleed).
                """),
            Topic("floating", "Floating Buttons · Liquid Glass", """
                <button data-aa-floating>…</button> or <div data-aa-floating>…</div> for a group. Add data-aa-above to follow a sheet. No divider by default.
                """, detail: """
                Place over a transparent area of the native slot. Use CSS for position, --aa-button-size
                (44px), --aa-radius (pill), --aa-icon-size (22px) and flex-direction (column).
                Set data-aa-above to the sheet ID for multiple sheets (--aa-gap:12px). Check clearance at the highest stop. For page-wide tools above sheets use data-aa-layer="page".
                Use color for content, --aa-tint for glass color, data-aa-press="none" for ordinary clicks.
                Shared glass has no divider. iOS 26 adds press feedback, older systems blur.
                Customize shape, size or tint directly. Only data-aa-floating="plain" replaces glass.
                For data-aa-button use h5.button material options.
                """),
            Topic("field", "Search / Input Bar", """
                <div data-aa-field>…</div> for input or search. For sheet header placement, see h5.sheet.
                """, detail: """
                Place input or search button and trailing actions side by side on one surface.
                Auto: regular over content, clear on glass, inset on solid sheets.
                System materials provide their own background, border and shadow.
                Keep the default header fade length to preserve glass transparency
                unless the reference requires otherwise.
                Optional data-aa-material="glass|clear|blur|inset|outline|solid|plain", --aa-height, --aa-radius, --aa-gap, --aa-icon-size.
                Standalone number inputs enforce min/max on change.
                """),
            Topic("glass", "Glass", """
                data-appagent-glass on a surface, data-appagent-glass="interactive" on a button group.
                """, detail: """
                Set border-radius and content only. Glass and blur supply their own edges and background.
                Mark groups once. Keep ordinary button or aa-tab actions inside.
                iOS 26 adds press feedback (short side up to 100 pt, up to 8 buttons). Panels keep web gestures.
                Fallbacks are blur, then solid. Offline captures approximate the material.
                """),
            Topic("icon", "Icon", "Use SF Symbols, even beside text. <aa-icon name=\"house\"></aa-icon>", detail: """
                Symbols follow CSS color. Default size is 1em. Use size (number in px or CSS length)
                or --aa-icon-size. Use src for local artwork or name="host:assetName" for an available
                host image. Images keep their colors. Missing images set data-aa-missing.
                Images accept fit="contain" or "cover", shape="circle", "square" or "rounded",
                --aa-icon-radius and --aa-image-position. Host avatars default to circle and cover in buttons.
                """),
            Topic("label", "Icon + Text", "<aa-label icon=\"house\">…</aa-label>", detail: """
                Use alone or inside a button. Inline by default. Add vertical to stack. Use --aa-gap and --aa-icon-size or supply
                artwork as a child with slot="icon".
                """)
        ]
        let moreComponents = [
            Topic("tabbar", "Tab Bar", detail: """
                <aa-tabbar><aa-tab icon="house" selected>…</aa-tab><aa-tab>…</aa-tab></aa-tabbar>
                Direct body child: floating regular glass pill. Nested: inline.
                Custom body child: data-aa-dock reserves space only.
                Override with variant="full" (edge-to-edge), "floating" or "inline".
                Direct aa-tab children share the row equally. Mark one selected. Use disabled to exclude a tab.
                Selection is automatic. Update content on change using event.detail.tab.
                To cancel selection call preventDefault() on click. With manual on aa-tabbar the page sets
                selected itself. Use slot="icon" for custom artwork. Style with --aa-gap, --aa-icon-size,
                --aa-height, --aa-radius, --aa-selection (background) and --aa-active (selected text).
                Tint with --aa-tint. Override material="clear|blur|plain" (plain for CSS).
                """),
            Topic("selection", "Selection Highlight", detail: """
                <aa-selection>…</aa-selection> highlights any content. Manage selection in the page.
                Style with --aa-selection (background), --aa-active (text) and --aa-radius.
                For tabs use Tab Bar instead.
                """),
            Topic("feedback", "Toast, Loading, Empty State, Skeleton, Async Button", detail: """
                - Toast: appAgent.ui.toast(text). Optional second argument with type (success or error) and duration in ms.
                - Loading: <aa-loading></aa-loading> accepts label and size in px.
                - Empty State: <aa-empty></aa-empty> accepts title, description and slot="icon".
                - Skeleton: <aa-skeleton></aa-skeleton> accepts rows, width, height, radius and shape="circle".
                - Async Button: await appAgent.workspace.runAction(button, asyncTask) blocks repeat taps,
                  shows a delayed spinner and restores the button. Pass a function and handle errors in the page.
                """)
        ]
        let topics = [
            Topic("workspace", "Files & views", """
                Write index.html and local assets together. No network. Use edit for files or set_data for business values. Label partial results.
                """, detail: """
                Relative files only. index.html up to 1 MiB, css/js/json/svg up to 512 KiB each, 128 files
                and 4 MiB total. write merges within the current result unless replace_all. clear_h5 only
                resets H5 and title. Batch edits with unique old strings in order.
                H5 starts visible over at most one native slot. Use write target to select a slot.
                show_layer and hide_layer without target preserve layer settings. Showing a layer keeps
                chat in place unless triggered. Files reload asynchronously. previewError preserves saved data.
                Background sessions appear when selected. onScreen is a snapshot. focused means chat yielded.
                Read without path for live diagnostics when visible.
                Completed displays are saved per answer. switch_view target=workspace trigger=button attaches
                existing content. now or preview collapses chat. fullscreen=true turns the input into a ball.
                Restore chat with target=chatPanel trigger=now. In H5 await appAgent.workspace.switchView(target)
                and check ok or code. For workspace the second argument can set fullscreen to true.
                """),
            Topic("layout", "Layout & touch", """
                Respect safe areas. Use data-appagent-avoid-toggle on overlapping top-left rows.
                  Allow scrolling without a slot. Leave transparent, non-scrolling space for slot gestures.
                  Check live.touch.passesToSlot before claiming drag support.
                """, detail: """
                For short text rows, data-aa-text-stack caps each child at two lines and skips empty rows.
                data-aa-lines="1|2|3" sets a text block's line limit. Keep full text accessible via details.
                Use fluid widths, wrapping and usable touch targets. Without a reference, prefer system type and restrained colors.
                Page bars lift the input automatically. Override on body with data-aa-input-lift (px above safe area).
                Use CSS env(safe-area-inset-*) or appAgent.workspace.layout.insets. layout is null until the
                first native update. Listen for appagent:layout. layout.overlays gives kind and rect in viewport
                CSS px for input, ball and chat. data-appagent-top positions a floating label. Put
                data-appagent-avoid-toggle on the inner row with padding and decoration on its container.
                Over a slot, painted or scrolling elements keep touches unless pointer-events:none. Scroll
                and sheet drags temporarily capture touches. For explicit pass-through areas call
                appAgent.workspace.setTouchRegions(regions) with up to 64 viewport CSS px rectangles [x,y,w,h]
                or polygons with a points array of 3–256 [x,y] pairs. [] passes nothing. Resize clears
                manual regions and emits appagent:layout. appAgent.workspace.useAutoTouchRegions() restores auto.
                """),
            Topic("state", "State", "Read appAgent.workspace.state[key] as text on load and on window’s appagent:state event.", detail: """
                Read appAgent.workspace.data on load and appagent:data (event.detail). Use write(data) or set_data
                for business values, separate from page selections and view state.
                For linked controls use one shared selection. On load and appagent:state, render all views
                from workspace.shared. Only user actions call workspace.setShared(key,value) or setShared({a,b}).
                write(cacheKeys:{result:["a","b"]}) indexes data.result by both shared inputs within this Item.
                On a miss capture const inputs=workspace.shared before computing. Publish via
                workspace.setCachedData("result",text,inputs). Changed inputs reject stale writes. Null evicts.
                Supply verified state with write. set_state updates without reloading and sends
                appagent:state on window with the new state in event.detail. In H5 use
                appAgent.workspace.setState(key, value) with a string or null to delete. JSON.stringify
                objects. Use nonempty keys up to 256 bytes and at most 128 KiB total.
                """),
            Topic("actions", "App actions", """
                For initial host reads and slot commands wait for the first active appagent:layout. DOM ready is too early.
                Keep heavy calls out of frame, input and layout loops. Coalesce updates. Stop frame loops when idle and resume on input.
                Keep local actions in the DOM. For registered reads or navigation await hostApp.invoke(name, args).
                  For data changes use only hostApp.requestChanges(name, args) on explicit submit.
                  Check ok and per-item receipts. Show errors inline. Keep drafts on cancel or failure.
                """, detail: """
                For initial reads: if (appAgent.workspace.layout?.active) init(); else window.addEventListener("appagent:layout", init, {once:true});
                Do not use a timer or replay user actions on layout changes.
                Reuse recent results. For changing inputs use a minimum interval plus a maximum wait during
                continuous changes. Keep one request in flight and only the latest pending input. Drop stale
                replies. Avoid feedback loops and unbounded retries. Pause when hidden. Test sustained input and idle.
                Pass a JSON object. slot.invoke, hostApp.invoke and requestChanges share one in-flight call by default. For independent reads hostApp.invoke(name,args,{allowSlotCommands:true}) lets one slot command run during the read. Await ok and result
                or error. After changes reload verified data. The default invoke timeout is 12 s.
                Accepted page opens reveal the App and minimize chat. hostApp.send(name, args) returns only
                whether the request was sent. Use it only when no result is needed. Never use send or invoke
                to bypass native confirmation of data changes.
                """),
            Topic("verify", "Checks", """
                Isolated steps on write/edit. Verify can measure live layout. Confirm native actions with receipts.
                """, detail: """
                Live verify only: {action:"measure",target:"selector"} → rect [x,y,w,h], material, coverage. First and last rect per selector. Do not mix with actions.
                For isolated actions scroll offscreen targets into view first.
                Actions need one target: tap, dragUp, dragDown, scroll, input (commit) or type (before commit).
                Observe the target or set observe to another selector. Use property text, value, valid, checked,
                open, visible, height, top, aria-current, aria-selected or aria-expanded.
                Expect equals (array in DOM order for multiple matches) or change (increase, decrease, different).
                Use assert with equals for static checks. Test the intended effect.
                Example: action=tap, target="#more", observe="#panel", property=visible, equals=true.
                requiresDevice needs a native receipt. Checks never roll back content.
                """),
            Topic("demo", "Demos", "Only use samples for requested demos. Label each 示例 and keep sample actions local.", detail: """
                Keep samples out of real recommendations. Keep general App actions and local interactions
                working. Show 演示中暂未接入 inline for unfinished controls. Mention the demo in the reply.
                """)
        ]
        let entries = components + moreComponents + topics
        var guides = Dictionary(uniqueKeysWithValues: entries.map {
            ($0.key, $0.detail)
        })
        guides["h5"] = """
            For designs or requirements load design-to-page directly.
            Read missing details together with guides=[…] using bracketed keys.

            PAGE
            Use responsive layouts, clear hierarchy, native controls and legible colors.
            Align repeated elements. Anchor icon rows independently of label height.
            \(topics.map(\.summary).joined(separator: "\n"))

            COMPONENTS
            Reuse matching components; override as needed.
            \(components.map(\.summary).joined(separator: "\n"))

            MORE COMPONENTS
            \(moreComponents.map(\.summary).joined(separator: "\n"))
            """
        return guides
    }()
}
