import PolyGateDomain
import SwiftUI

// MARK: - 上下文

/// 上下文用量面板：展示 ACP 上报的已用/窗口 token、占比、剩余量，以及按会话字符数估算的内容构成。
struct ContextPane: View {
    /// 应用模型，提供上下文用量与会话条目。
    @Bindable var model: AppModel
    /// 当前展示的调用快照。
    let snapshot: InvocationSnapshot

    /// 用户临时切换的窗口大小；nil 表示采用 usage 上报的 size。
    @State private var windowOverride: Int? = nil
    /// 按当前调用条目签名缓存 token 分类估算，避免无关调用的流式更新使缓存失效。
    @State private var estimateCache = SessionEstimateCache()

    /// 当前调用的上下文用量快照；未上报时为 nil。
    private var usage: ContextUsageSnapshot? {
        model.contextUsage(for: snapshot.id)
    }

    /// 按会话条目字符数估算的 token 分类（约每 4 字符 1 token），仅保留非零类别。
    private var estimatedCategories: [(label: String, tokens: Int, color: Color)] {
        let contributions = estimateCache.estimate(
            invocationID: snapshot.id,
            items: model.rootSessionItems(for: snapshot.id)
        )
        let entries: [(String, Int, Color)] = [
            (PGI18n.t("prompts"), contributions[.userPrompt] ?? 0, PGTheme.accent),
            (PGI18n.t("thinking"), contributions[.thought] ?? 0, PGTheme.violet),
            (PGI18n.t("assistant_message"), contributions[.message] ?? 0, PGTheme.cyan),
            (PGI18n.t("tool_input_output"), contributions[.tool] ?? 0, PGTheme.waiting),
            (PGI18n.t("plan_permission_notice"), contributions[.other] ?? 0, PGTheme.muted)
        ]
        return entries.filter { $0.1 > 0 }
    }

    var body: some View {
        if let usage {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    usageHeader(usage)
                    kpiGrid(usage)
                    contextBar(usage)
                    estimatedBreakdown
                    noteBox
                }
                .padding(13)
                .animation(PGMotion.standard, value: windowOverride)
            }
        } else {
            VStack(spacing: 9) {
                ZStack {
                    Circle().fill(PGTheme.neutralSoft).frame(width: 44, height: 44)
                    Image(systemName: "chart.pie")
                        .font(.system(size: 18, weight: .medium))
                        .foregroundStyle(PGTheme.faint)
                }
                Text(PGI18n.t("this_agent_has_not_reported_usage_update_yet"))
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(PGTheme.softCaption)
                Text(PGI18n.t("if_the_acp_session_sends_usage_update_context_used_window"))
                    .font(.system(size: 11.5))
                    .foregroundStyle(PGTheme.muted)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: 250)
            }
            .padding(24)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    /// 用量头部：显示 usage_update 徽标、模型名、更新时间与窗口大小切换按钮。
    private func usageHeader(_ usage: ContextUsageSnapshot) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                PGBadge(text: "usage_update", tone: .accent)
                if let modelName = usage.model, !modelName.isEmpty {
                    Text(modelName)
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(PGTheme.softCaption)
                        .lineLimit(1)
                }
                Spacer(minLength: 4)
                Text(shortTime(usage.updatedAt))
                    .font(.system(size: 9.5, design: .monospaced))
                    .foregroundStyle(PGTheme.faint)
            }
            HStack(spacing: 5) {
                Text(PGI18n.t("window_limit"))
                    .font(.system(size: 10))
                    .foregroundStyle(PGTheme.muted)
                ForEach(overrideOptions(usage: usage), id: \.1) { label, value in
                    let active = (windowOverride ?? usage.size) == value
                    Button {
                        withAnimation(PGMotion.quick) {
                            windowOverride = value == usage.size ? nil : value
                        }
                    } label: {
                        Text(label)
                            .font(.system(size: 10, weight: active ? .semibold : .medium, design: .monospaced))
                            .foregroundStyle(active ? PGTheme.accent : PGTheme.muted)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .fill(active ? PGTheme.runningSoft : PGTheme.neutralSoft)
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .strokeBorder(active ? PGTheme.accent.opacity(0.28) : Color.clear, lineWidth: 1)
                            )
                    }
                    .buttonStyle(.plain)
                }
                Spacer(minLength: 0)
            }
        }
    }

    /// 窗口大小可选项：上报 size 优先，再补充 128k/200k/1M 常见档位，最多 4 项。
    private func overrideOptions(usage: ContextUsageSnapshot) -> [(String, Int)] {
        var values: [(String, Int)] = [(formatTokenCount(usage.size), usage.size)]
        for candidate in [128_000, 200_000, 1_000_000] where candidate != usage.size {
            values.append((formatTokenCount(candidate), candidate))
        }
        return Array(values.prefix(4))
    }

    /// 四格 KPI 网格：已用、窗口上限、占用百分比与剩余 token；占比超过 85% 时转为警示色。
    private func kpiGrid(_ usage: ContextUsageSnapshot) -> some View {
        let size = windowOverride ?? usage.size
        let fraction = size > 0 ? Double(usage.used) / Double(size) : 0
        let remaining = max(0, size - usage.used)
        return LazyVGrid(columns: [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)], spacing: 8) {
            kpiCell(PGI18n.t("context_used"), formatTokenCount(usage.used), PGI18n.t("tokens_reported"), tint: fraction > 0.85 ? PGTheme.danger : PGTheme.accent)
            kpiCell(PGI18n.t("window_limit"), formatTokenCount(size), PGI18n.t("acp_reported_window_size"), tint: PGTheme.violet)
            kpiCell(PGI18n.t("window_share"), String(format: "%.1f%%", fraction * 100), fraction > 0.85 ? PGI18n.t("near_limit") : PGI18n.t("healthy_range"), tint: fraction > 0.85 ? PGTheme.danger : PGTheme.success)
            kpiCell(PGI18n.t("remaining"), formatTokenCount(remaining), PGI18n.t("estimate_with_current_window"), tint: PGTheme.cyan)
        }
    }

    /// 单个 KPI 单元格，展示标签、数值与说明。
    private func kpiCell(_ label: String, _ value: String, _ sub: String, tint: Color) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label)
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(PGTheme.muted)
            Text(value)
                .font(.system(size: 19, weight: .semibold))
                .foregroundStyle(tint)
                .monospacedDigit()
                .contentTransition(.numericText())
            Text(sub)
                .font(.system(size: 10))
                .foregroundStyle(PGTheme.faint)
                .lineLimit(1)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(PGTheme.metaBackground))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(PGTheme.border, lineWidth: 1))
    }

    /// 上下文占用进度条及 0/已用/窗口刻度，可选显示成本金额。
    private func contextBar(_ usage: ContextUsageSnapshot) -> some View {
        let size = windowOverride ?? usage.size
        let fraction = min(1, max(0, size > 0 ? Double(usage.used) / Double(size) : 0))
        let color: Color = fraction > 0.85 ? PGTheme.danger : (fraction > 0.65 ? PGTheme.waiting : PGTheme.accent)
        return VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text(PGI18n.t("context_window_usage"))
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(PGTheme.softCaption)
                Spacer()
                if let cost = usage.costAmount {
                    Text(usage.currency.map { String(format: "%.4f %@", cost, $0) } ?? String(format: "%.4f", cost))
                        .font(.system(size: 9.5, design: .monospaced))
                        .foregroundStyle(PGTheme.faint)
                }
            }
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(PGTheme.neutralSoft)
                    Capsule()
                        .fill(LinearGradient(colors: [color.opacity(0.78), color], startPoint: .leading, endPoint: .trailing))
                        .frame(width: fraction <= 0 ? 0 : min(geo.size.width, max(4, geo.size.width * fraction)))
                        .animation(PGMotion.standard, value: fraction)
                }
            }
            .frame(height: 7)
            HStack {
                Text("0")
                Spacer()
                Text("\(formatTokenCount(usage.used)) / \(formatTokenCount(size))")
                    .contentTransition(.numericText())
                Spacer()
                Text(formatTokenCount(size))
            }
            .font(.system(size: 9.5, design: .monospaced))
            .foregroundStyle(PGTheme.faint)
        }
        .padding(11)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(PGTheme.card))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(PGTheme.border, lineWidth: 1))
    }

    /// 估算构成区：堆叠占比条及各分类的进度条、token 数与百分比。
    @ViewBuilder
    private var estimatedBreakdown: some View {
        let categories = estimatedCategories
        let total = max(1, categories.reduce(0) { $0 + $1.tokens })
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 5) {
                Text(PGI18n.t("estimated_breakdown_of_session_content"))
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(PGTheme.ink)
                PGBadge(text: PGI18n.t("estimated"), tone: .gray)
                Spacer()
            }
            Text(PGI18n.t("estimated_from_session_item_characters_4_only_to_locate_la"))
                .font(.system(size: 10))
                .foregroundStyle(PGTheme.faint)
                .fixedSize(horizontal: false, vertical: true)
            if categories.isEmpty {
                Text(PGI18n.t("no_session_content_to_estimate_yet"))
                    .font(.system(size: 11))
                    .foregroundStyle(PGTheme.muted)
            } else {
                GeometryReader { geo in
                    let spacing: CGFloat = 2
                    let available = max(0, geo.size.width - spacing * CGFloat(max(0, categories.count - 1)))
                    let minWidth = categories.isEmpty ? 0 : min(4, available / CGFloat(categories.count))
                    let rawWidths = categories.map { item in
                        minWidth == 0 ? 0 : max(minWidth, available * CGFloat(item.tokens) / CGFloat(total))
                    }
                    let rawTotal = rawWidths.reduce(0, +)
                    let scale = rawTotal > available && rawTotal > 0 ? available / rawTotal : 1
                    HStack(spacing: spacing) {
                        ForEach(categories.indices, id: \.self) { index in
                            Capsule()
                                .fill(categories[index].color.opacity(0.85))
                                .frame(width: rawWidths[index] * scale)
                        }
                    }
                }
                .frame(height: 9)
                ForEach(categories, id: \.label) { item in
                    HStack(spacing: 7) {
                        Circle().fill(item.color).frame(width: 7, height: 7)
                        Text(item.label)
                            .font(.system(size: 11))
                            .foregroundStyle(PGTheme.softCaption)
                            .frame(width: 92, alignment: .leading)
                        GeometryReader { geo in
                            ZStack(alignment: .leading) {
                                Capsule().fill(PGTheme.neutralSoft)
                                Capsule()
                                    .fill(item.color.opacity(0.85))
                                    .frame(width: min(geo.size.width, max(3, geo.size.width * CGFloat(item.tokens) / CGFloat(total))))
                            }
                        }
                        .frame(height: 6)
                        Text("~\(formatTokenCount(item.tokens))")
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(PGTheme.muted)
                            .frame(width: 46, alignment: .trailing)
                        Text(String(format: "%.0f%%", Double(item.tokens) / Double(total) * 100))
                            .font(.system(size: 9.5, design: .monospaced))
                            .foregroundStyle(PGTheme.faint)
                            .frame(width: 34, alignment: .trailing)
                    }
                }
            }
        }
        .padding(11)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(PGTheme.card))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(PGTheme.border, lineWidth: 1))
    }

    /// 底部说明框，提示已用/窗口数据来自 ACP usage_update 且构成仅为估算。
    private var noteBox: some View {
        VStack(alignment: .leading, spacing: 4) {
            Label(PGI18n.t("description"), systemImage: "info.circle")
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(PGTheme.muted)
            Text(PGI18n.t("used_context_and_window_size_come_from_acp_usage_update_ch"))
                .font(.system(size: 11))
                .foregroundStyle(PGTheme.faint)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(11)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(PGTheme.metaBackground))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(PGTheme.border, lineWidth: 1))
    }
}

/// 按调用 id 与条目内容摘要缓存估算结果；影响估算的字段变化时才重算。
private final class SessionEstimateCache {
    private struct Signature: Equatable {
        let invocationID: String
        let count: Int
        let digest: Int

        init(invocationID: String, items: [SessionItem]) {
            self.invocationID = invocationID
            self.count = items.count
            var hasher = Hasher()
            for item in items {
                hasher.combine(item.kind.rawValue)
                hasher.combine(item.text)
                hasher.combine(item.tool?.rawInput)
                hasher.combine(item.tool?.rawOutput)
                hasher.combine(item.tool?.contentText)
                hasher.combine(item.planSteps?.map(\.content))
                hasher.combine(item.noticeDetail)
            }
            self.digest = hasher.finalize()
        }
    }

    private var cachedSignature: Signature?
    private var result: [SessionTokenKind: Int] = [:]

    /// 返回该调用在当前条目状态下的 token 分类估算；仅当条目签名变化时重算。
    func estimate(invocationID: String, items: [SessionItem]) -> [SessionTokenKind: Int] {
        let signature = Signature(invocationID: invocationID, items: items)
        if cachedSignature == signature {
            return result
        }
        let computed = SessionDerivation.estimatedTokensByKind(items: items)
        cachedSignature = signature
        result = computed
        return computed
    }
}
