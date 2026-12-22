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
                Summary stays when collapsed. Put attached fields, titles or filters here.
                Full width by default. A field or glass header fades the top. Use "fade" or "rounded" (field inside).
                data-appagent-sheet="floating" gives an inset glass panel with controls inside:
                <summary><div data-aa-field>…</div><button data-appagent-glass>…</button></summary>
                Optional --aa-sheet-inset, --aa-sheet-bottom, --aa-header-inset, --aa-header-gap,
                border-radius, --aa-fade (length), --aa-sheet-color (fade fill).
                Second child scrolls (may be empty). Optional third child pins sheet-local actions.
                Put page navigation (h5.tabbar) beside the sheet. No manual heights or drag handlers.
                data-appagent-sheet="attached" sits flush at the bottom.
                The first sheet uses viewport layout without a slot or when the slot prefers it. To choose the
                main sheet explicitly set data-appagent-sheet-layout="viewport". Dragging expands it before
                scrolling and scrolls to the top before collapsing. Inertia continues across the boundary.
                To match a starting height set only data-appagent-initial="40%" or "300px". This replaces
                the 50% stop and keeps collapsed and full (top safe edge). Percent uses height after top and
                bottom reservations. Check the actual top edge with the page bar and input present.
                Over a native slot the non-fading panel
                uses glass. Keep it transparent, or use data-appagent-sheet-material="plain" for custom CSS.
                Only for custom stops set data-appagent-snaps="collapsed 50% 100%" (% of available height
                or px). One fixes height. Initial must then match a stop (default second or only).
                appAgent.workspace.setSheetSnap(sheet, snap)
                selects a stop. appagent:sheetchange reports detail.snap and detail.top on commit.
                For CSS-managed height instead use data-appagent-sheet-layout="custom", open and
                --appagent-sheet-max-height. This opts out of viewport stops and continuous scrolling.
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
                The material owns fill, blur, border and shadow. Keep ordinary button actions.
                """),
            Topic("field", "Search / Input Bar", """
                <div data-aa-field>…</div> wraps an input or search button with actions.
                """, detail: """
                Add trailing buttons as siblings. Use alone or in summary. Glass adapts to its container.
                Style with --aa-height (52px), --aa-radius, --aa-tint, --aa-gap or data-aa-field="plain".
                """),
            Topic("glass", "Glass", """
                data-appagent-glass on a surface, data-appagent-glass="interactive" on a button group.
                """, detail: """
                Over native slots keep button and panel backgrounds transparent. The SDK supplies the material. Set border-radius on the surface. Keep shared glass on the
                group alone, with ordinary button or aa-tab children and their own click handlers.
                Inside glass, controls share its backdrop. Set --aa-fill or force data-aa-material="glass".
                Native glass owns fill, blur and edges. For custom material omit the glass marker.
                iOS 26 Liquid Glass supports press feedback on compact controls (short side up to 100 pt,
                up to 8 buttons). Panels keep web gestures. Older systems use blur. Without a native slot
                use CSS backdrop-filter. Offline captures approximate the material.
                """),
            Topic("icon", "Icon", "SF Symbol <aa-icon name=\"house\"></aa-icon>.", detail: """
                Symbols follow CSS color. Default size is 1em. Use size (number in px or CSS length)
                or --aa-icon-size. Use src for local artwork or name="host:assetName" for an available
                host image. Images keep their colors. Missing images set data-aa-missing.
                """),
            Topic("label", "Icon + Text", "<aa-label icon=\"house\">…</aa-label>", detail: """
                Use alone or inside a button. Inline by default. Add vertical to stack. Use --aa-gap and --aa-icon-size or supply
                artwork as a child with slot="icon".
                """)
        ]
        let moreComponents = [
            Topic("tabbar", "Tab Bar", detail: """
                <aa-tabbar><aa-tab icon="house" selected>…</aa-tab><aa-tab>…</aa-tab></aa-tabbar>
                Directly in body: floating page bar outside sheets. Nested: inline tabs.
                Override with variant="full" (edge-to-edge), "floating" or "inline".
                Direct aa-tab children share the row equally. Mark one selected. Use disabled to exclude a tab.
                Selection is automatic. Update content on change using event.detail.tab.
                To cancel selection call preventDefault() on click. With manual on aa-tabbar the page sets
                selected itself. Use slot="icon" for custom artwork. Style with --aa-gap, --aa-icon-size,
                --aa-height, --aa-radius, --aa-selection (background) and --aa-active (selected text).
                Floating tabs use glass. Tint with --aa-tint. Only material="plain" replaces glass.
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
                Use fluid widths (center long text up to about 640px). With no reference use system type
                and one accent. Allow wrapping and usable touch targets. Standalone number inputs enforce min/max on change.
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
                Pass a JSON object. slot.invoke, hostApp.invoke and requestChanges share one in-flight call. Await ok and result
                or error. After changes reload verified data. The default invoke timeout is 12 s.
                Accepted page opens reveal the App and minimize chat. hostApp.send(name, args) returns only
                whether the request was sent. Use it only when no result is needed. Never use send or invoke
                to bypass native confirmation of data changes.
                """),
            Topic("verify", "Checks", """
                Test key outcomes with steps on write/edit or verify. DOM checks are isolated. Confirm native effects with receipts.
                """, detail: """
                Use visible H5. Each step needs an action, unique CSS target and an expected result.
                Example step: action=tap, target="#more", observe="#panel", property=visible, equals=true.
                Actions: tap, dragUp, dragDown, scroll (bring target into view), input (commit string value),
                type (before commit), assert. Scroll offscreen targets into view first.
                Observe target or set observe to another selector. property is text, value, valid, checked,
                open, visible, height, top, aria-current, aria-selected or aria-expanded. Set equals to the final
                value (array in DOM order for multiple matches) or change to increase, decrease or different.
                Use assert with equals for unchanged conditions. Exercise the final action, not just its menu.
                requiresDevice needs a native receipt. Fix failed DOM steps. Checks never roll back content.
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
            For design references or requirements documents load design-to-page.
            Read only needed topics with workspace read guide=<bracketed key>.

            PAGE
            Use responsive layouts, clear hierarchy, native controls and legible colors suited to the task.
            \(topics.map(\.summary).joined(separator: "\n"))

            COMPONENTS
            Reuse matching components before hand-building controls. Floating controls, fields and floating tabs use glass by default.
            \(components.map(\.summary).joined(separator: "\n"))

            MORE COMPONENTS
            \(moreComponents.map(\.summary).joined(separator: "\n"))
            """
        return guides
    }()
}
