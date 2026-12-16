import OSLog
import UIKit

/// Frame callbacks and app-side presentation opportunities for the workspace replay.
/// The Animation Hitches trace is the independent Core Animation presentation check.
@MainActor
final class DemoMetricFrameProbe: NSObject {
    static let signposts = OSSignposter(subsystem: "com.appagent.demo.metric", category: .pointsOfInterest)
    static let requestedHz = 60

    private struct Frame {
        let timestamp: CFTimeInterval
        let target: CFTimeInterval
    }

    struct Update {
        let input: CFTimeInterval
        let timing: AppAgentWorkspaceMetricSlot.RefreshTiming
        let layout: TimeInterval

        var end: CFTimeInterval {
            timing.end + layout
        }
    }

    private var link: CADisplayLink?
    private var frames: [Frame] = []

    func start() {
        let link = CADisplayLink(target: self, selector: #selector(frame(_:)))
        let hz = Float(Self.requestedHz)
        link.preferredFrameRateRange = CAFrameRateRange(minimum: hz, maximum: hz, preferred: hz)
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    func stop() {
        link?.invalidate()
        link = nil
    }

    @objc private func frame(_ link: CADisplayLink) {
        frames.append(Frame(timestamp: link.timestamp, target: link.targetTimestamp))
    }

    func frameSummary(in window: ClosedRange<CFTimeInterval>, updates: [Update] = []) -> [String: Any] {
        let ticks = frames.filter {
            window.contains($0.timestamp)
        }
        let expectedInterval = 1.0 / Double(Self.requestedHz)
        var missed = 0
        var missedDuringUpdate = 0
        var gaps: [Double] = []
        for (previous, frame) in zip(ticks, ticks.dropFirst()) {
            let span = frame.timestamp - previous.timestamp
            guard span > 0 else {
                continue
            }
            gaps.append(span * 1_000)
            let skips = max(0, Int((span / expectedInterval).rounded()) - 1)
            missed += skips
            if skips > 0, updates.contains(where: {
                $0.timing.start < frame.timestamp && $0.end > previous.timestamp
            }) {
                missedDuringUpdate += skips
            }
        }
        let latency = updates.compactMap { update in
            frames.first {
                $0.target > update.end
            }.map {
                ($0.target - update.input) * 1_000
            }
        }
        return [
            "callbackCount": ticks.count, "gapP95Ms": Self.percentile(gaps, 0.95),
            "gapMaxMs": gaps.max() ?? 0, "missedCallbacksEstimate": missed,
            "missedCallbacksOverlappingMetricWork": missedDuringUpdate,
            "observedTargetIntervalP50Ms": Self.percentile(ticks.map {
                ($0.target - $0.timestamp) * 1_000
            }, 0.5),
            "sampleToNextFrameOpportunityP95Ms": Self.percentile(latency, 0.95),
            "latencySamples": latency.count, "durationMs": (window.upperBound - window.lowerBound) * 1_000
        ]
    }

    static func workSummary(_ updates: [Update]) -> [String: Any] {
        let apply = updates.map {
            ($0.timing.end - $0.timing.start) * 1_000
        }
        let cpu = updates.map {
            Double($0.timing.cpuNanoseconds) / 1_000_000
        }
        let format = updates.map {
            $0.timing.formatDuration * 1_000
        }
        let forcedLayout = updates.map {
            $0.layout * 1_000
        }
        let total = zip(apply, forcedLayout).map {
            $0.0 + $0.1
        }
        let latency = updates.map {
            ($0.end - $0.input) * 1_000
        }
        return [
            "refreshes": updates.count, "labelUpdatesP95Ms": percentile(total, 0.95),
            "sampleToLabelsAndLayoutP95Ms": percentile(latency, 0.95), "metricApplyP95Ms": percentile(apply, 0.95),
            "metricApplyMaxMs": apply.max() ?? 0, "metricCPUTimeP95Ms": percentile(cpu, 0.95),
            "metricFormatP95Ms": percentile(format, 0.95), "forcedLayoutP95Ms": percentile(forcedLayout, 0.95),
            "forcedLayoutMaxMs": forcedLayout.max() ?? 0,
            "overBudgetUpdates": total.count {
                $0 > 1_000 / Double(requestedHz)
            }
        ]
    }

    private static func percentile(_ measurements: [Double], _ fraction: Double) -> Double {
        let sorted = measurements.sorted()
        guard !sorted.isEmpty else {
            return 0
        }
        return sorted[max(0, Int(ceil(Double(sorted.count) * fraction)) - 1)]
    }
}
