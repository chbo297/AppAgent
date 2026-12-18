#if canImport(UIKit)
import UIKit

/// 准备阶段校验所有属性，不写界面。执行后只恢复仍保持本次写入值的属性。
@MainActor
public struct NativeViewEdit {
    struct Failure: LocalizedError {
        let message: String

        init(_ message: String) {
            self.message = message
        }

        var errorDescription: String? {
            message
        }
    }

    private typealias Undo = @MainActor () -> Void
    private var steps: [() -> Undo] = []

    public init(view: UIView, changes: [String: JSONValue], context: HostInspectionContext = .init()) throws {
        guard !changes.isEmpty, !DefaultRuntimeInspectProvider.containsExcludedView(view, context: context) else {
            throw Failure("Empty edit or view outside inspection scope.")
        }
        for (key, value) in changes {
            switch (key, value) {
            case ("alpha", .number(let alpha)) where (0...1).contains(alpha):
                change(view, \.alpha, CGFloat(alpha))
            case ("hidden", .bool(let hidden)):
                change(view, \.isHidden, hidden)
            case ("backgroundColor", .string(let color)), ("textColor", .string(let color)):
                guard let color = DefaultRuntimeInspectProvider.parseColor(color) else {
                    throw Failure("Invalid color. Use #RRGGBB or #RRGGBBAA.")
                }
                if key == "backgroundColor" {
                    change(view, \.backgroundColor, color)
                } else if let label = view as? UILabel {
                    change(label, \.textColor, color)
                } else {
                    throw Failure("textColor needs a label.")
                }
            case ("fontSize", .number(let size)) where size.isFinite && size > 0:
                guard let label = view as? UILabel else {
                    throw Failure("fontSize needs a label.")
                }
                change(label, \.font, label.font.withSize(CGFloat(size)))
            case ("text", .string(let text)):
                if let button = view as? UIButton {
                    change(button, text, read: {
                        $0.title(for: .normal)
                    }, write: {
                        $0.setTitle($1, for: .normal)
                    })
                } else if let label = view as? UILabel {
                    change(label, \.text, text)
                } else if let field = view as? UITextField {
                    change(field, \.text, text)
                } else {
                    throw Failure("No writable text on this view.")
                }
            default:
                throw Failure("Unsupported value for \(key). Use text, alpha, hidden, backgroundColor or label textColor/fontSize.")
            }
        }
    }

    private mutating func change<V: UIView, T: Equatable>(_ view: V, _ path: ReferenceWritableKeyPath<V, T>, _ value: T) {
        change(view, value, read: {
            $0[keyPath: path]
        }, write: {
            $0[keyPath: path] = $1
        })
    }

    private mutating func change<V: UIView, T: Equatable>(_ view: V, _ value: T, read: @escaping (V) -> T,
                                                          write: @escaping (V, T) -> Void) {
        steps.append { [view] in
            let previous = read(view)
            write(view, value)
            return { [weak view] in
                if let view, read(view) == value {
                    write(view, previous)
                }
            }
        }
    }

    /// 立即写入当前实例。调用返回的函数可撤销，跨实例重放由宿主负责。
    public func apply() -> @MainActor () -> Void {
        let undo = steps.map {
            $0()
        }
        return {
            for restore in undo.reversed() {
                restore()
            }
        }
    }
}
#endif
