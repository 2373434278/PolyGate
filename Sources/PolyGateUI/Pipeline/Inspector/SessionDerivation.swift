import Foundation
import PolyGateDomain

/// 会话流展示所需的纯推导：MCP 子调用匹配与 token 分类估算（不依赖 SwiftUI/AppModel）。
enum SessionDerivation {
    /// MCP 工具调用按参数中的 agent/prompt 与直接子调用精确匹配，无法确认时不建立链接。
    static func mcpChildMap(
        items: [SessionItem],
        children: [InvocationSnapshot],
        agentName: (String) -> String
    ) -> [String: String] {
        guard !children.isEmpty else { return [:] }
        var buckets: [String: [Int]] = [:]
        for (index, child) in children.enumerated() {
            buckets[child.prompt, default: []].append(index)
        }
        let childNames = children.map { agentName($0.targetAgentID) }
        var consumed = Array(repeating: false, count: children.count)
        var map: [String: String] = [:]
        for item in items {
            guard item.sessionID == nil, item.kind == .tool, let tool = item.tool else { continue }
            let name = tool.name ?? ""
            guard name.hasPrefix("polygate_") || tool.kind == "mcp" else { continue }
            guard let rawInput = tool.rawInput,
                  let data = rawInput.data(using: .utf8),
                  let arguments = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let prompt = arguments["prompt"] as? String else { continue }
            let agent = arguments["agent"] as? String
            guard let indices = buckets[prompt],
                  let index = indices.first(where: { candidateIndex in
                      !consumed[candidateIndex]
                          && (agent == nil
                              || children[candidateIndex].targetAgentID == agent
                              || childNames[candidateIndex] == agent)
                  }) else { continue }
            consumed[index] = true
            map[item.id] = children[index].id
        }
        return map
    }

    /// 计算行级 diff 序列；新旧总行数超过 `maxLines` 时直接返回全删加全增。
    static func diffLines(old: String, new: String, maxLines: Int = 600) -> [SessionDiffLine] {
        let oldLines = old.isEmpty ? [] : old.components(separatedBy: "\n")
        let newLines = new.isEmpty ? [] : new.components(separatedBy: "\n")
        guard oldLines.count + newLines.count <= maxLines else {
            return oldLines.map { SessionDiffLine(kind: "-", text: $0) }
                + newLines.map { SessionDiffLine(kind: "+", text: $0) }
        }
        let diff = newLines.difference(from: oldLines)
        var removed = Set<Int>()
        var inserted = Set<Int>()
        for change in diff {
            switch change {
            case .remove(let offset, _, _): removed.insert(offset)
            case .insert(let offset, _, _): inserted.insert(offset)
            }
        }
        var result: [SessionDiffLine] = []
        var i = 0
        var j = 0
        while i < oldLines.count || j < newLines.count {
            if i < oldLines.count, removed.contains(i) {
                result.append(SessionDiffLine(kind: "-", text: oldLines[i]))
                i += 1
            } else if j < newLines.count, inserted.contains(j) {
                result.append(SessionDiffLine(kind: "+", text: newLines[j]))
                j += 1
            } else if i < oldLines.count, j < newLines.count {
                result.append(SessionDiffLine(kind: " ", text: oldLines[i]))
                i += 1
                j += 1
            } else if i < oldLines.count {
                result.append(SessionDiffLine(kind: "-", text: oldLines[i]))
                i += 1
            } else if j < newLines.count {
                result.append(SessionDiffLine(kind: "+", text: newLines[j]))
                j += 1
            }
        }
        return result
    }

    /// 按会话条目字符数估算的 token 分类（约每 4 字符 1 token）；不丢弃零值，由调用方决定展示。
    static func estimatedTokensByKind(items: [SessionItem]) -> [SessionTokenKind: Int] {
        var chars: [SessionTokenKind: Int] = [:]
        for item in items {
            switch item.kind {
            case .userPrompt:
                chars[.userPrompt, default: 0] += item.text.count
            case .thought:
                chars[.thought, default: 0] += item.text.count
            case .message:
                chars[.message, default: 0] += item.text.count
            case .tool:
                let output: String
                if let raw = item.tool?.rawOutput, !raw.isEmpty, raw != "null" {
                    output = raw
                } else {
                    output = item.tool?.contentText ?? ""
                }
                chars[.tool, default: 0] += (item.tool?.rawInput?.count ?? 0) + output.count
            case .plan:
                let steps = item.planSteps?.reduce(0) { $0 + $1.content.count } ?? 0
                chars[.other, default: 0] += item.text.count + steps
            case .permission:
                chars[.other, default: 0] += item.text.count
            case .notice:
                chars[.other, default: 0] += item.text.count + (item.noticeDetail?.count ?? 0)
            case .sessionMessage:
                chars[.other, default: 0] += item.text.count
            }
        }
        return chars.mapValues { $0 / 4 }
    }
}

/// 行级 diff 记录：kind 为 "-"、 "+" 或 " "，text 为行内容。
struct SessionDiffLine: Equatable {
    let kind: Character
    let text: String
}

/// 会话 token 估算分类。
enum SessionTokenKind: Hashable {
    case userPrompt
    case thought
    case message
    case tool
    case other
}
