import UIKit

/// Run with -verify-workspace-live-metric. The app writes JSON to its Documents.
@MainActor
enum DemoMetricVerification {
    static func run(ui: AgentUI, session: AISession, slot: AppAgentWorkspaceMetricSlot, demo: DemoWorkspaceLiveMetric) async {
        var checks: [String] = []
        var runs: [[String: Any]] = []
        let restoreIdleTimer = UIApplication.shared.isIdleTimerDisabled
        UIApplication.shared.isIdleTimerDisabled = true
        defer {
            UIApplication.shared.isIdleTimerDisabled = restoreIdleTimer
        }
        do {
            let arguments = ProcessInfo.processInfo.arguments
            if arguments.contains("-workspace-metric-wait-for-trace") {
                try await sleep(10_000)
            }
            let source = demo.source
            let view = slot.view
            let maxDeviceHz = view.window?.windowScene?.screen.maximumFramesPerSecond ?? 0
            guard let scroll = views("workspace-metric-scroll", in: view).first as? UIScrollView else {
                throw SessionWorkspaceError("metric scroll view is missing")
            }
            let starts = source.starts
            try require(source.listeners.isEmpty, "zero subscriptions before pin")
            try tap("workspace-metric-pin", in: view)
            try tap("workspace-metric-pin", in: view)
            try await wait("initial value in two independent rows") {
                values(in: view).map(\.text) == ["40%", "40%"]
            }
            try require(source.starts == starts + 1 && source.listeners.count == 1, "two copies share one subscription")
            checks.append("pin_two_share_one")

            let labels = values(in: view)
            source.publish(91)
            source.emit(.init(value: 22, sampledAt: source.latest.sampledAt.addingTimeInterval(-1)))
            source.emit(.init(value: .nan, sampledAt: source.latest.sampledAt))
            try await wait("new reading wins over later arrival of an older reading") {
                values(in: view).map(\.text) == ["91%", "91%"]
            }
            try require(zip(labels, values(in: view)).allSatisfy {
                $0.0 === $0.1
            }, "sample keeps existing UIKit views")
            try tap("workspace-metric-trace", in: view)
            let trace = views("workspace-metric-origin", in: view).first as? UILabel
            let origin = session.messages.first {
                $0.messageType == .toolResult
            }
            try require(origin.map {
                trace?.text?.contains($0.id) == true
            } == true &&
                        trace?.text?.contains("模拟服务负载：40%") == true, "source opens exact original message")
            try tap("workspace-metric-trace", in: view)
            checks.append("incremental_out_of_order_trace")

            try await wait("expiry without an incoming sample", attempts: 150) {
                let labels = views("workspace-metric-freshness", in: view).compactMap {
                    $0 as? UILabel
                }
                return labels.count == 2 && labels.allSatisfy {
                    $0.text?.contains("已过期") == true
                }
            }
            try require(values(in: view).map(\.text) == ["91%", "91%"], "expiry retains last sample")
            source.publish(37)
            try await wait("new sample clears expiry") {
                values(in: view).map(\.text) == ["37%", "37%"] &&
                (views("workspace-metric-freshness", in: view).first as? UILabel)?.text?.contains("最新") == true
            }
            checks.append("expires_retains_last_and_recovers")

            try tap("workspace-metric-remove", in: view)
            try require(values(in: view).count == 1 && source.listeners.count == 1, "remove only one copy")
            try tap("workspace-metric-undo", in: view)
            try require(values(in: view).count == 2 && source.starts == starts + 1, "undo does not resubscribe when a copy remains")
            try tap("workspace-metric-remove", in: view)
            try tap("workspace-metric-remove", in: view)
            try require(source.listeners.isEmpty, "last removal releases listener")
            source.publish(62)
            try tap("workspace-metric-undo", in: view)
            try await wait("undo reads new value without restoring the old sample") {
                values(in: view).map(\.text) == ["62%"]
            }
            checks.append("remove_and_undo_keep_latest")

            let oldReceive = source.listeners.values.first
            ui.hide()
            try await wait("exit cancels subscription") {
                source.listeners.isEmpty
            }
            source.publish(68)
            ui.show()
            try await demo.openWorkspace(ui, session: session)
            try await wait("reentry restores the pin and replays the latest sample") {
                values(in: view).map(\.text) == ["68%"] && source.listeners.count == 1
            }
            oldReceive?(.init(value: 99, sampledAt: Date()))
            try await sleep(70)
            try require(values(in: view).map(\.text) == ["68%"], "stale listener callback is ignored")
            checks.append("hide_reopen_ignores_retired_listener")

            let probe = DemoMetricFrameProbe()
            probe.start()
            defer {
                probe.stop()
            }
            var forcedLayoutControl: [String: Any]?
            for count in [1, 10, 30] {
                let additionalCopies = count - values(in: view).count
                for _ in 0..<additionalCopies {
                    try tap("workspace-metric-pin", in: view)
                }
                try require(values(in: view).count == count, "pin reaches the requested instance count")
                try await sleep(650) // Let the existing structural save and view layout settle.
                let initialSaveCount = await demo.storage.saves
                let persisted = try await demo.storage.load(id: session.id)?.workspace
                let persistedIDs = persisted?.slots[DemoWorkspaceLiveMetric.slotName]?.state["metricPins"]
                try require(persistedIDs?.split(separator: ",").count == count, "pin configuration survives a disk round trip")
                let before = session.workspace
                let identities = values(in: view)
                let expected = "\(419 + count)%"
                let startsBeforeBenchmark = source.starts
                let idle = try await measureIdle(count: count, probe: probe)
                var replay = try await measureReplay(count: count, source: source, slot: slot, probe: probe)
                try await sleep(450) // Count any wrongly queued save after the debounce window.
                let saves = await demo.storage.saves - initialSaveCount
                let diskAfter = try await demo.storage.load(id: session.id)?.workspace
                try require(saves == 0 && before == session.workspace && persisted == diskAfter, "samples never save or change workspace data")
                try require(source.listeners.count == 1 && source.starts == startsBeforeBenchmark, "updates reuse the live subscription")
                let visible = identities.filter {
                    $0.convert($0.bounds, to: scroll).intersects(scroll.bounds)
                }
                try require(!visible.isEmpty && visible.allSatisfy {
                    $0.text == expected
                },
                            "visible cards show the last sample")
                if count == 30 {
                    try require(identities.contains {
                        $0.text != expected
                    },
                                "offscreen labels do not refresh on each sample (viewport \(scroll.bounds), content \(scroll.contentSize))")
                }
                for label in identities {
                    let rect = label.convert(label.bounds, to: scroll).insetBy(dx: 0, dy: -4)
                    scroll.scrollRectToVisible(rect, animated: false)
                    view.layoutIfNeeded()
                    try require(label.text == expected, "a card takes the newest sample when scrolled into view")
                }
                scroll.setContentOffset(CGPoint(x: -scroll.adjustedContentInset.left, y: -scroll.adjustedContentInset.top),
                                        animated: false)
                try require(zip(identities, values(in: view)).allSatisfy {
                    $0.0 === $0.1
                }, "performance run reuses every label")
                replay["idleFrames"] = idle
                replay["activeSubscriptions"] = source.listeners.count
                replay["sampleWrites"] = saves
                runs.append(replay)
                if count == 30, arguments.contains("-workspace-metric-compare-layout") {
                    forcedLayoutControl = try await measureReplay(count: count, source: source, slot: slot, probe: probe,
                                                                 forceLayout: true)
                }
            }
            checks.append("disk_round_trip_and_visible_update_at_1_10_30")
            ui.hide()
            try await wait("all listeners released at exit") {
                source.listeners.isEmpty
            }
            checks.append("exit_releases_all")
            var report: [String: Any] = [
                "passed": true, "checks": checks, "runs": runs, "peakSubscriptions": source.highWaterMark,
                "subscriptionsAfterExit": source.listeners.count, "requestedHz": DemoMetricFrameProbe.requestedHz,
                "os": UIDevice.current.systemVersion, "device": ProcessInfo.processInfo.environment["SIMULATOR_DEVICE_NAME"] ?? UIDevice.current.model,
                "maxDeviceHz": maxDeviceHz
            ]
            report["forcedLayoutControl"] = forcedLayoutControl
            writeReport(report)
        } catch {
            slot.onMetricRefresh = nil
            writeReport(["passed": false, "checks": checks, "runs": runs, "error": error.localizedDescription])
        }
    }

    private static func measureIdle(count: Int, probe: DemoMetricFrameProbe) async throws -> [String: Any] {
        // Let the two-second stale badge settle before counting the idle frames.
        try await sleep(1_500)
        let signposts = DemoMetricFrameProbe.signposts
        let state = signposts.beginInterval("MetricIdle", id: signposts.makeSignpostID(), "copies=\(count)")
        defer {
            signposts.endInterval("MetricIdle", state)
        }
        let started = CACurrentMediaTime()
        try await sleep(2_200)
        return probe.frameSummary(in: started...CACurrentMediaTime())
    }

    private static func measureReplay(
        count: Int, source: DemoWorkspaceMetricSource, slot: AppAgentWorkspaceMetricSlot, probe: DemoMetricFrameProbe,
        forceLayout: Bool = false
    ) async throws -> [String: Any] {
        let signposts = DemoMetricFrameProbe.signposts
        let name: StaticString = forceLayout ? "MetricForcedLayout" : "MetricReplay"
        let state = signposts.beginInterval(name, id: signposts.makeSignpostID(), "copies=\(count)")
        let thermalStart = ProcessInfo.processInfo.thermalState.rawValue
        var updates: [DemoMetricFrameProbe.Update] = []
        var input: CFTimeInterval = 0
        slot.onMetricRefresh = { _, timing in
            var layout: TimeInterval = 0
            if forceLayout {
                let layoutStart = CACurrentMediaTime()
                slot.view.layoutIfNeeded()
                layout = CACurrentMediaTime() - layoutStart
            }
            updates.append(.init(input: input, timing: timing, layout: layout))
        }
        defer {
            slot.onMetricRefresh = nil
            signposts.endInterval(name, state)
        }
        let started = CACurrentMediaTime()
        for batch in 0..<40 {
            let batchTime = Date()
            input = CACurrentMediaTime()
            for item in 0..<8 {
                source.emit(.init(value: Double(100 + count + batch * 8 + item),
                                  sampledAt: batchTime.addingTimeInterval(Double(item - 7) * 0.00025)))
            }
            try await sleep(55)
            try await wait("refresh for batch \(batch + 1) at \(count) copies") {
                updates.count > batch
            }
        }
        let window = started...CACurrentMediaTime()
        try await sleep(40)
        try require(updates.count == 40, "expected 40 refreshes at \(count) copies, found \(updates.count)")
        var report = DemoMetricFrameProbe.workSummary(updates)
        report["copies"] = count
        report["inputSamples"] = 320
        report["frames"] = probe.frameSummary(in: window, updates: updates)
        report["thermalStateStart"] = thermalStart
        report["thermalStateEnd"] = ProcessInfo.processInfo.thermalState.rawValue
        return report
    }

    static func writeReport(_ report: [String: Any]) {
        var report = report
        report["runID"] = ProcessInfo.processInfo.environment["METRIC_RUN_ID"]
        #if DEBUG
        report["configuration"] = "Debug"
        #else
        report["configuration"] = "Release"
        #endif
        guard let data = try? JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]),
              let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else {
            return
        }
        do {
            try FileManager.default.createDirectory(at: documents, withIntermediateDirectories: true)
            try data.write(to: documents.appendingPathComponent("workspace-live-metric-report.json"), options: .atomic)
        } catch {
            print("Workspace metric report write failed: \(error)")
        }
    }

    private static func views(_ id: String, in root: UIView) -> [UIView] {
        if root.accessibilityIdentifier == id {
            return [root]
        }
        return root.subviews.flatMap {
            views(id, in: $0)
        }
    }

    private static func values(in root: UIView) -> [UILabel] {
        views("workspace-metric-value", in: root).compactMap {
            $0 as? UILabel
        }
    }

    private static func tap(_ id: String, in root: UIView) throws {
        guard let button = views(id, in: root).first as? UIButton, button.isEnabled else {
            throw SessionWorkspaceError("Enabled button unavailable: " + id)
        }
        button.sendActions(for: .touchUpInside)
    }

    private static func wait(_ description: String, attempts: Int = 45, until: () -> Bool) async throws {
        for _ in 0..<attempts {
            if until() {
                return
            }
            try await sleep(20)
        }
        throw SessionWorkspaceError(description)
    }

    private static func require(_ condition: Bool, _ description: String) throws {
        guard condition else {
            throw SessionWorkspaceError(description)
        }
    }

    private static func sleep(_ milliseconds: UInt64) async throws {
        try await Task.sleep(nanoseconds: milliseconds * 1_000_000)
    }

}
