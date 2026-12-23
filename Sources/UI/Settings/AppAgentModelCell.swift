#if canImport(UIKit)
import UIKit

/// 模型列表的两种展示样式共用勾选状态、优先级和辅助朗读。
@MainActor
enum AppAgentModelCell {
    static func addModel(noMatches: Bool) -> UITableViewCell {
        let cell = UITableViewCell(style: .subtitle, reuseIdentifier: nil)
        cell.detailTextLabel?.text = noMatches ? "没有匹配的模型，试试其他关键词" : nil
        cell.backgroundColor = AppAgentAppearance.inputBarBackground
        cell.imageView?.image = UIImage(systemName: "plus.circle")
        cell.imageView?.tintColor = AppAgentAppearance.accent
        cell.textLabel?.text = "手动添加模型"
        cell.textLabel?.textColor = AppAgentAppearance.accent
        return cell
    }

    static func make(row: AppAgentModelList.Row, rank: Int?, live: Bool, compactStatus: Bool, movable: Bool) -> UITableViewCell {
        let cell = UITableViewCell(style: .subtitle, reuseIdentifier: nil)
        cell.backgroundColor = AppAgentAppearance.inputBarBackground
        cell.imageView?.image = UIImage(systemName: row.enabled ? "checkmark.circle.fill" : "circle")
        cell.imageView?.tintColor = row.enabled ? AppAgentAppearance.accent : AppAgentAppearance.placeholderText
        cell.textLabel?.text = row.candidate.modelId
        cell.textLabel?.textColor = AppAgentAppearance.primaryText
        cell.textLabel?.numberOfLines = 1
        cell.textLabel?.lineBreakMode = .byTruncatingMiddle
        let priority = rank.map {
            $0 == 0 ? "默认" : "备选"
        }
        if live {
            cell.textLabel?.font = .preferredFont(forTextStyle: .headline)
            let proto = AppAgentModelList.protocolDisplayName(row.candidate.apiProtocol)
            var details = [priority, proto].compactMap {
                $0
            }
            var timing: String?
            switch row.probe {
            case .untested: details.append("待测速")
            case .testing: details.append("测速中…")
            case .unavailable(let reason): details.append("不可用（\(reason)）")
            case .available(let result):
                switch result.toolCheck {
                case .verified: details.append("工具可用")
                case .unconfirmed(let reason): details.append("工具未验证（\(reason)）")
                case .untested: break
                }
                if let latency = result.firstTokenLatency, latency.isFinite, latency >= 0 {
                    timing = String(format: "%.0f ms", latency * 1000)
                }
            }
            if let timing {
                let speed = UILabel()
                speed.font = .monospacedDigitSystemFont(ofSize: 13, weight: .medium)
                speed.textColor = AppAgentAppearance.secondaryText
                speed.text = timing
                speed.sizeToFit()
                cell.editingAccessoryView = speed
            }
            cell.detailTextLabel?.textColor = row.failed ? AppAgentAppearance.errorText : AppAgentAppearance.secondaryText
            cell.detailTextLabel?.text = details.joined(separator: " · ")
        } else {
            cell.detailTextLabel?.attributedText = Self.statusLine(for: row, priority: priority)
        }

        // Keep the capability visible even while an in-flight batch freezes the row height.
        let detail = cell.detailTextLabel
        let line = NSMutableAttributedString(attributedString: detail?.attributedText ?? NSAttributedString(string: ""))
        let capability = NSMutableAttributedString(string: "")
        if row.supportsImages, let icon = UIImage(systemName: "photo") {
            let attachment = NSTextAttachment()
            attachment.image = icon.withTintColor(AppAgentModelServicePicker.blue, renderingMode: .alwaysOriginal)
            attachment.bounds = CGRect(x: 0, y: -2, width: 16, height: 14)
            capability.append(NSAttributedString(attachment: attachment))
            capability.append(NSAttributedString(string: " "))
        }
        capability.append(NSAttributedString(string: row.imageLabel, attributes: [
            .foregroundColor: row.supportsImages ? AppAgentModelServicePicker.blue : AppAgentAppearance.secondaryText
        ]))
        if compactStatus {
            capability.append(NSAttributedString(string: " · "))
            line.insert(capability, at: 0)
        } else {
            line.append(NSAttributedString(string: "\n"))
            line.append(capability)
        }
        detail?.attributedText = line
        detail?.adjustsFontForContentSizeCategory = true
        cell.detailTextLabel?.numberOfLines = compactStatus ? 1 : 0
        cell.detailTextLabel?.lineBreakMode = .byTruncatingTail
        cell.accessibilityLabel = [row.candidate.modelId, priority, Self.statusText(for: row), row.imageLabel,
                                   row.enabled ? "已启用" : "未启用"].compactMap {
            $0
        }.joined(separator: "，")
        cell.showsReorderControl = movable
        if live, let rank {
            cell.imageView?.image = UIImage(systemName: "\(rank + 1).circle.fill") ?? UIImage(systemName: "checkmark.circle.fill")
            cell.imageView?.tintColor = AppAgentModelServicePicker.blue
        }
        return cell
    }

    /// 「● 协议 · 状态」一行：圆点用颜色表达实测结果。
    private static func statusLine(for row: AppAgentModelList.Row, priority: String?) -> NSAttributedString {
        let line = NSMutableAttributedString(
            string: "● ", attributes: [.foregroundColor: statusColor(for: row.probe)]
        )
        line.append(NSAttributedString(
            string: [priority, statusText(for: row)].compactMap {
                $0
            }.joined(separator: " · "), attributes: [.foregroundColor: AppAgentAppearance.secondaryText]
        ))
        return line
    }

    private static func statusColor(for state: AppAgentModelList.ProbeState) -> UIColor {
        switch state {
        case .untested: return .systemGray
        case .testing: return .systemOrange
        case .available: return .systemGreen
        case .unavailable: return .systemRed
        }
    }

    private static func statusText(for row: AppAgentModelList.Row) -> String {
        let proto = AppAgentModelList.protocolDisplayName(row.candidate.apiProtocol)
        switch row.probe {
        case .untested: return "\(proto) · 未实测"
        case .testing: return "\(proto) · 实测中…"
        case .available(let result):
            let toolStatus: String
            switch result.toolCheck {
            case .untested:
                toolStatus = "工具未测"
            case .verified:
                toolStatus = "工具已验证"
            case .unconfirmed(let reason):
                toolStatus = "工具未验证（\(reason)）"
            }
            let timing = result.firstTokenLatency.map { seconds in
                " · 首 token \(String(format: "%.2f", seconds))s"
            } ?? ""
            return "\(proto) · 文本可用 · \(toolStatus)\(timing)"
        case .unavailable(let reason): return "\(proto) · 不可用（\(reason)）"
        }
    }
}
#endif
