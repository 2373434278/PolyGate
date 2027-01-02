import SwiftUI
import PolyGateDomain

/// 调用历史列表中的单条记录：状态、Agent、调用方、模型、时间、耗时与首行摘要。
struct HistoryRecordRow: View {
    /// 记录的快照数据。
    let record: CallHistoryRecord
    /// 目标 Agent 当前显示名（已按注册表覆盖）。
    let targetName: String
    /// 调用方显示名（外部调用为「你的 Agent」）。
    let callerName: String
    /// 是否处于选中状态，选中时高亮背景与边框。
    let isSelected: Bool
    /// 点击该行时执行的选择回调。
    let onSelect: () -> Void

    /// 列表摘要截断的字符数。
    private static let previewCharacterLimit = 120
    /// 提示词/输出前缀标签的固定宽度。
    private static let previewPrefixWidth: CGFloat = 44

    @State private var isHovered = false

    /// 单条记录卡片：元数据行、提示词摘要与输出摘要。
    var body: some View {
        Button(action: onSelect) {
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 8) {
                    Circle()
                        .fill(pipelineStatusColor(record.state))
                        .frame(width: 7, height: 7)
                    Text(targetName)
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(PGTheme.ink)
                        .lineLimit(1)
                    Text(callerName)
                        .font(.system(size: 11.5))
                        .foregroundStyle(PGTheme.muted)
                        .lineLimit(1)
                    StatusBadge(state: record.state, compact: true)
                    if let model = record.model, !model.isEmpty {
                        Text(model)
                            .font(.system(size: 11, weight: .medium, design: .monospaced))
                            .foregroundStyle(PGTheme.softCaption)
                            .lineLimit(1)
                    } else {
                        Text("—")
                            .font(.system(size: 11))
                            .foregroundStyle(PGTheme.faint)
                    }
                    Spacer(minLength: 4)
                    Text(shortDateTime(record.createdAt))
                        .font(.system(size: 11))
                        .foregroundStyle(PGTheme.faint)
                        .monospacedDigit()
                    Text(durationLabel(Double(record.durationMilliseconds) / 1000))
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(PGTheme.muted)
                        .monospacedDigit()
                }
                previewLine(
                    prefix: PGI18n.t("prompt"),
                    value: record.prompt,
                    limit: Self.previewCharacterLimit
                )
                previewLine(
                    prefix: PGI18n.t("output"),
                    value: outputText,
                    limit: Self.previewCharacterLimit
                )
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(rowBackground)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(isSelected ? PGTheme.accent.opacity(0.45) : PGTheme.border, lineWidth: 1)
            )
            .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { inside in
            isHovered = inside
        }
        .accessibilityLabel(
            "\(targetName) \(pipelineStatusLabel(record.state)) \(shortDateTime(record.createdAt))"
        )
    }

    /// 行背景：选中优先、其次悬停、默认卡片底色。
    private var rowBackground: Color {
        if isSelected { return PGTheme.runningSoft }
        if isHovered { return PGTheme.neutralSoft }
        return PGTheme.card
    }

    /// 输出摘要文本；失败或取消且存在错误消息时优先展示错误消息。
    private var outputText: String {
        if record.state == .failed || record.state == .cancelled,
           let message = record.error?.message,
            !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return SensitiveText.singleLineRedacted(message)
        }
        return record.output
    }

    /// 渲染前缀标签与文本首个非空行的截断摘要。
    private func previewLine(prefix: String, value: String, limit: Int) -> some View {
        HStack(spacing: 6) {
            Text(prefix)
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(PGTheme.faint)
                .frame(width: Self.previewPrefixWidth, alignment: .leading)
            Text(Self.firstNonEmptyLine(value, limit: limit) ?? "—")
                .font(.system(size: 11.5))
                .foregroundStyle(PGTheme.softCaption)
                .lineLimit(1)
                .truncationMode(.tail)
        }
    }

    /// 取文本首个非空行并截断到指定字符数；无内容返回 nil。
    ///
    /// 按字符顺序扫描并在首个非空行结束处立即返回，不物化全部行，避免超大输出在每次视图求值时被整段切分。
    private static func firstNonEmptyLine(_ text: String, limit: Int) -> String? {
        var lineStart: String.Index?
        var lineEnd: String.Index?
        var index = text.startIndex
        while index < text.endIndex {
            let character = text[index]
            if character.isNewline {
                if let start = lineStart, let end = lineEnd {
                    return String(text[start..<end].prefix(limit))
                }
                lineStart = nil
                lineEnd = nil
            } else if !character.isWhitespace {
                if lineStart == nil { lineStart = index }
                lineEnd = text.index(after: index)
            }
            index = text.index(after: index)
        }
        if let start = lineStart, let end = lineEnd {
            return String(text[start..<end].prefix(limit))
        }
        return nil
    }
}
