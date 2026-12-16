import Foundation

/// An index over the session's original screenshot tool results. Projected results
/// and rereads never become sources. A merged result gets a fresh message ID.
struct SessionScreenshots {
    struct Capture {
        let id: String
        let turnID: Int?
        let date: Date
        let image: AIAgentMessage.ImageAttachment

        var readArguments: [String: JSONValue] {
            ["op": .string("read_image"), "screenshot_id": .string(id)]
        }
    }

    private(set) var ordered: [Capture] = []
    private(set) var byID: [String: Capture] = [:]

    init(_ messages: [AIAgentMessage]) {
        var screenshotCalls: Set<String> = []
        for message in messages {
            if message.opensTurn || message.role == .assistant {
                screenshotCalls.removeAll(keepingCapacity: true)
            }
            for (index, part) in message.content.enumerated() {
                switch part {
                case .toolUse(let call) where call.name == "screenshot":
                    screenshotCalls.insert(call.id)
                case .toolUse(let call):
                    screenshotCalls.remove(call.id)
                case .toolResult(let result):
                    guard screenshotCalls.remove(result.toolCallId) != nil,
                          !result.isError, result.images.count == 1, let image = result.images.first else {
                              continue
                          }
                    let id = Self.id(messageID: message.id, index: index)
                    let capture = Capture(id: id, turnID: message.turnID, date: message.createdAt, image: image)
                    // A repeated message identity cannot designate a unique image.
                    ordered.append(capture)
                    byID[id] = capture
                default:
                    break
                }
            }
        }
        if byID.count != ordered.count {
            var known: Set<String> = []
            for capture in ordered where !known.insert(capture.id).inserted {
                byID.removeValue(forKey: capture.id)
            }
            ordered.removeAll {
                byID[$0.id] == nil
            }
        }
    }

    static func id(messageID: String, index: Int) -> String {
        let key = Data(messageID.utf8).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        return "ss_\(key)_\(index)"
    }

    /// Only an exact ID or an explicit reference at the start of the request is
    /// resolved locally. Free-form or ambiguous requests can use the listing tool.
    static func explicitlySelected(
        in text: String, before turnID: Int, history: @autoclosure () -> SessionScreenshots
    ) -> Capture? {
        let request = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let command = request.lowercased()
        if ["上一张截图", "看上一张截图", "查看上一张截图", "previous screenshot", "show the previous screenshot"]
            .contains(where: command.hasPrefix) {
            return history().ordered.last {
                $0.turnID != turnID
            }
        }
        let idPrefixes = ["screenshot_id=", "look at screenshot ", "look at ", "show screenshot ",
                          "show ", "read ", "inspect ", "请查看", "查看", "看", "分析"]
        guard let prefix = idPrefixes.first(where: command.hasPrefix) else {
            return nil
        }
        let arguments = request.dropFirst(prefix.count).trimmingCharacters(in: .whitespacesAndNewlines)
        guard arguments.hasPrefix("ss_") else {
            return nil
        }
        let tokens = arguments.split { character in
            !character.isASCII || !(character.isLetter || character.isNumber || character == "_" || character == "-")
        }
        let ids = Set(tokens.filter {
            $0.hasPrefix("ss_")
        })
        guard ids.count == 1, let id = ids.first, let capture = history().byID[String(id)],
              capture.turnID != turnID else {
                  return nil
              }
        return capture
    }
}
