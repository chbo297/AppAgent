import Foundation
import JavaScriptCore

enum WebScript {
    /// Syntax check only. Never execute a second time to recover a missing result.
    static func wrap(_ source: String) -> String {
        var expression = source.trimmingCharacters(in: .whitespacesAndNewlines)
        if expression.last == ";" {
            expression.removeLast()
        }
        let value = "(\n\(expression)\n)"
        let body = isExpression(value) ? "return \(value);" : source
        return """
            (function () {
                const result = (function () {
                    \(body)
                })();
                if (typeof result === 'string') return result;
                if (result === undefined) return 'JS result: undefined (no return value)';
                if (result && typeof result.then === 'function') return 'JS result: promise (outcome unknown)';
                try {
                    return JSON.stringify(result) ?? String(result);
                } catch (error) {
                    return String(result);
                }
            })()
            """
    }

    private static func isExpression(_ candidate: String) -> Bool {
        let context = JSGlobalContextCreate(nil)
        let script = JSStringCreateWithCFString(candidate as CFString)
        defer {
            JSStringRelease(script)
            JSGlobalContextRelease(context)
        }
        return JSCheckScriptSyntax(context, script, nil, 1, nil)
    }
}
