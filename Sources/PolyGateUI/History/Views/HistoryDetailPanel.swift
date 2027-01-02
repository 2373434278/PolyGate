import SwiftUI
import PolyGateDomain

/// 调用历史右侧详情面板：元数据、用量、提示词与输出全文。
struct HistoryDetailPanel: View {
    /// 正文区块单次排版的最大字符数；超出时截断展示并提示。
    private static let textDisplayLimit = 6000
    /// 待展示的调用记录。
    let record: CallHistoryRecord
    /// 目标 Agent 当前显示名。
    let targetName: String
    /// 调用方显示名。
    let callerName: String
    /// 关闭详情面板的回调。
    let onClose: () -> Void

    /// 详情面板主体：标题栏、元数据、用量与提示词/输出全文。
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Text(PGI18n.t("history_detail_title"))
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(PGTheme.ink)
                Spacer(minLength: 4)
                Button(PGI18n.t("close"), action: onClose)
                    .buttonStyle(PGSoftButtonStyle(compact: true))
            }
            metadata
            if let usage = record.usage {
                usageSection(usage)
            }
            textSection(title: PGI18n.t("prompt"), text: record.prompt)
            textSection(title: PGI18n.t("output"), text: record.output)
        }
        .padding(14)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(PGTheme.card)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(PGTheme.border, lineWidth: 1)
        )
    }

    /// 元数据行：Agent、调用方、状态、模型、开始时间、耗时、停止原因与错误。
    private var metadata: some View {
        VStack(alignment: .leading, spacing: 6) {
            metaRow(title: PGI18n.t("history_column_agent"), value: targetName)
            metaRow(title: PGI18n.t("history_caller"), value: callerName)
            HStack(alignment: .center, spacing: 8) {
                metaLabel(PGI18n.t("status"))
                StatusBadge(state: record.state, compact: true)
                Spacer(minLength: 0)
            }
            metaRow(title: PGI18n.t("model"), value: record.model ?? "—")
            metaRow(
                title: PGI18n.t("history_column_started"),
                value: shortDateTime(record.createdAt)
            )
            metaRow(
                title: PGI18n.t("history_column_duration"),
                value: durationLabel(Double(record.durationMilliseconds) / 1000)
            )
            if let stopReason = record.stopReason, !stopReason.isEmpty {
                metaRow(title: PGI18n.t("stopReason"), value: stopReason)
            }
            if let error = record.error {
                metaRow(
                    title: PGI18n.t("error"),
                    value: "\(error.code.rawValue): \(SensitiveText.singleLineRedacted(error.message))"
                )
            }
        }
    }

    /// Token 用量与费用区块。
    private func usageSection(_ usage: ContextUsageSnapshot) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            metaRow(
                title: PGI18n.t("history_token_usage"),
                value: usage.size > 0
                    ? "\(formatTokenCount(usage.used)) / \(formatTokenCount(usage.size))"
                    : formatTokenCount(usage.used)
            )
            if let cost = usage.costAmount {
                let currency = usage.currency ?? ""
                let amount = String(format: "%.4f", cost)
                metaRow(
                    title: PGI18n.t("history_cost"),
                    value: currency.isEmpty ? amount : "\(amount) \(currency)"
                )
            }
        }
    }

    /// 正文区块：可选择复制；超大文本截断展示并附提示，空文本显示占位符。
    ///
    /// 详情面板外层已由页面提供竖向滚动，这里不再嵌套同轴 `ScrollView`；同时限制单次排版字符数，避免超大输出阻塞主线程。
    private func textSection(title: String, text: String) -> some View {
        let displayEnd = text.index(text.startIndex, offsetBy: Self.textDisplayLimit, limitedBy: text.endIndex) ?? text.endIndex
        let isTruncated = displayEnd != text.endIndex
        let displayed = isTruncated ? String(text[..<displayEnd]) : text
        return VStack(alignment: .leading, spacing: 5) {
            Text(title)
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(PGTheme.muted)
            VStack(alignment: .leading, spacing: 4) {
                Text(text.isEmpty ? "—" : displayed)
                    .font(.system(size: 12))
                    .foregroundStyle(text.isEmpty ? PGTheme.faint : PGTheme.ink)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(9)
                if isTruncated {
                    Text(PGI18n.pick(
                        "内容过长，仅显示前 \(Self.textDisplayLimit) 个字符。",
                        "Content too long; showing the first \(Self.textDisplayLimit) characters."
                    ))
                    .font(.system(size: 10.5))
                    .foregroundStyle(PGTheme.muted)
                    .padding(.horizontal, 9)
                    .padding(.bottom, 7)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(PGTheme.codeBackground)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(PGTheme.border, lineWidth: 1)
            )
        }
    }

    /// 固定宽度的元数据标签。
    private func metaLabel(_ title: String) -> some View {
        Text(title)
            .font(.system(size: 11.5))
            .foregroundStyle(PGTheme.muted)
            .frame(width: 74, alignment: .leading)
    }

    /// 标签 + 可选复制值的元数据行。
    private func metaRow(title: String, value: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            metaLabel(title)
            Text(value)
                .font(.system(size: 12))
                .foregroundStyle(PGTheme.ink)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
    }
}
