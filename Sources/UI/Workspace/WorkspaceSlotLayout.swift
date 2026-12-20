import Foundation
import CoreGraphics

/// 画布坐标中的原生绘制面与可见区域。滚动只改变裁剪，不压缩宿主视图。
struct WorkspaceSlotLayout: Equatable {
    enum Mode: String {
        case full, anchor, pending, hidden, invalid
    }

    let mode: Mode
    let frame: CGRect
    let clip: CGRect

    static func full(_ bounds: CGRect) -> Self {
        Self(mode: .full, frame: bounds, clip: bounds)
    }

    static let pending = Self(mode: .pending, frame: .zero, clip: .zero)
    static let hidden = Self(mode: .hidden, frame: .zero, clip: .zero)
    static let invalid = Self(mode: .invalid, frame: .zero, clip: .zero)

    var status: JSONValue {
        func coordinates(_ rect: CGRect) -> JSONValue {
            .array([rect.minX, rect.minY, rect.width, rect.height].map { value in
                .number(Double(value))
            })
        }
        return .object(["mode": .string(mode.rawValue), "frame": coordinates(frame), "clip": coordinates(clip)])
    }

    static func resolve(_ body: [String: Any], in bounds: CGRect) -> Self {
        guard let mode = body["mode"] as? String else {
            return .invalid
        }
        if mode == "full" {
            return .full(bounds)
        }
        guard mode == "anchor", bounds.width > 0, bounds.height > 0,
              let size = body["viewport"] as? [CGFloat], size.count == 2,
              size[0] > 0, size[1] > 0 else {
            return mode == "hidden" ? .hidden : .invalid
        }
        let sx = bounds.width / size[0]
        let sy = bounds.height / size[1]

        func rect(_ key: String) -> CGRect? {
            guard let values = body[key] as? [CGFloat], values.count == 4,
                  values.allSatisfy(\.isFinite), values[2] > 0, values[3] > 0 else {
                return nil
            }
            return CGRect(x: values[0] * sx, y: values[1] * sy, width: values[2] * sx, height: values[3] * sy)
        }
        guard sx.isFinite, sy.isFinite, abs(sx / sy - 1) <= 0.03,
              let frame = rect("frame"), let clip = rect("clip"),
              frame.width <= 2 * bounds.width, frame.height <= 2 * bounds.height,
              frame.origin.x.isFinite, frame.origin.y.isFinite,
              clip.origin.x.isFinite, clip.origin.y.isFinite, clip.width.isFinite, clip.height.isFinite else {
            return .invalid
        }
        let visible = bounds.intersection(frame).intersection(clip)
        guard !visible.isEmpty else {
            return .hidden
        }

        // 原生绘制面需要整点尺寸。裁剪和命中仍以网页实际可见范围为准。
        let surface = CGRect(origin: frame.origin, size: CGSize(width: ceil(frame.width), height: ceil(frame.height)))
        return Self(mode: .anchor, frame: surface, clip: visible)
    }
}
