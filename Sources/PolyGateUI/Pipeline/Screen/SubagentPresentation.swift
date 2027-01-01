import Foundation
import PolyGateDomain

/// 子代理树展示行：记录与相对顶层缩进深度。
struct SubagentRow: Identifiable {
    let record: SubagentSessionRecord
    let depth: Int
    var id: String { record.id }
}

/// 子代理面板的纯展示逻辑：父子排序、状态文案与取消可用性。
enum SubagentPresentation {
    /// 按 `parentSessionID` 在给定集合内是否存在构建父子关系；不存在者为顶层，按输入顺序 DFS。
    /// 使用 visited 防止异常环导致死循环或丢项。
    static func rows(from records: [SubagentSessionRecord]) -> [SubagentRow] {
        let ids = Set(records.map(\.id))
        var childrenByParent: [String: [SubagentSessionRecord]] = [:]
        var roots: [SubagentSessionRecord] = []
        for record in records {
            if ids.contains(record.parentSessionID) {
                childrenByParent[record.parentSessionID, default: []].append(record)
            } else {
                roots.append(record)
            }
        }
        var visited = Set<String>()
        var rows: [SubagentRow] = []
        func visit(_ record: SubagentSessionRecord, depth: Int) {
            guard visited.insert(record.id).inserted else { return }
            rows.append(SubagentRow(record: record, depth: depth))
            for child in childrenByParent[record.id] ?? [] {
                visit(child, depth: depth + 1)
            }
        }
        for root in roots {
            visit(root, depth: 0)
        }
        for record in records where !visited.contains(record.id) {
            visit(record, depth: 0)
        }
        return rows
    }

    /// 状态标签文案；终态调用不再显示仍在运行/需要操作，仅 idle 保留最后状态。
    static func stateText(for record: SubagentSessionRecord, invocationIsTerminal: Bool) -> String {
        if invocationIsTerminal {
            if case .idle(let stopReason, let error)? = record.state {
                let lastStateLabel = PGI18n.t("subagent_last_state")
                // 英文标签以 ASCII 冒号结尾时补空格；中文全角冒号后按中文排版不补空格。
                let separator = lastStateLabel.hasSuffix(":") ? " " : ""
                return "\(PGI18n.t("subagent_disconnected")) · \(lastStateLabel)\(separator)\(PGI18n.t("subagent_state_idle"))\(idleText(stopReason: stopReason, error: error))"
            }
            return "\(PGI18n.t("subagent_disconnected")) · \(PGI18n.t("subagent_state_unconfirmed"))"
        }
        guard let state = record.state else { return PGI18n.t("subagent_state_unconfirmed") }
        switch state {
        case .running:
            return PGI18n.t("subagent_state_running")
        case .requiresAction:
            return PGI18n.t("subagent_state_requires_action")
        case .unobservable:
            return PGI18n.t("subagent_state_unobservable")
        case .other(let stateName, _):
            return "\(PGI18n.t("subagent_state_other")) (\(stateName))"
        case .idle(let stopReason, let error):
            return PGI18n.t("subagent_state_idle") + idleText(stopReason: stopReason, error: error)
        }
    }

    /// 仅在调用仍活动且子代理声明支持取消时可取消。
    static func canCancel(_ record: SubagentSessionRecord, invocationIsTerminal: Bool) -> Bool {
        !invocationIsTerminal && record.capabilities?.canCancel == true
    }

    private static func idleText(stopReason: String?, error: SubagentError?) -> String {
        var text = ""
        if let stopReason { text += " (\(stopReason))" }
        if let error { text += " [\(error.code): \(PGI18n.t(error.message))]" }
        return text
    }
}
