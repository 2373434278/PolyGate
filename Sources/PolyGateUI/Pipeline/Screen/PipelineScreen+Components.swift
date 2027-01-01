import PolyGateDomain
import SwiftUI

// MARK: - Stats

/// 顶部四张紧凑统计卡：运行中、等待授权、已完成、失败/取消（原型 `.pipe-stats`）。
struct PipelineStatsRow: View {
    @Bindable var model: AppModel

    var body: some View {
        let active = model.runningCount + model.waitingCount
        let concurrencyText = PGI18n.t("并发 \(active)/\(model.limits.maxConcurrent) · token \(model.activeTokenCount)")
        let pendingCount = model.pendingPermissionCount
        HStack(spacing: 8) {
            PipelineStatCard(
                title: PGI18n.t("running_2"),
                value: "\(active)",
                subtitle: concurrencyText,
                icon: "bolt.fill",
                tint: PGTheme.indigo,
                isHot: active > 0
            )
            PipelineStatCard(
                title: PGI18n.t("waiting_approval"),
                value: "\(model.waitingCount)",
                subtitle: pendingCount > 0
                    ? PGI18n.t("\(pendingCount) 个待处理请求")
                    : PGI18n.t("pipeline_stat_no_pending_requests"),
                icon: "clock.fill",
                tint: PGTheme.waiting,
                isHot: model.waitingCount > 0
            )
            PipelineStatCard(
                title: PGI18n.t("completed"),
                value: "\(model.completedCount)",
                subtitle: PGI18n.t("pipeline_stat_completed_subtitle"),
                icon: "checkmark.circle.fill",
                tint: PGTheme.success,
                isHot: false
            )
            PipelineStatCard(
                title: PGI18n.t("failed_cancelled"),
                value: "\(model.failedCount)",
                subtitle: PGI18n.t("pipeline_stat_failed_subtitle"),
                icon: "xmark.octagon.fill",
                tint: PGTheme.danger,
                isHot: model.failedCount > 0
            )
        }
        .padding(.horizontal, 18)
        .padding(.bottom, 8)
    }
}

/// 单张横向统计卡：左侧色块图标、标题、数值，右侧单行说明。
private struct PipelineStatCard: View {
    let title: String
    let value: String
    let subtitle: String
    let icon: String
    let tint: Color
    let isHot: Bool

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: icon)
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(tint)
                .frame(width: 22, height: 22)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(tint.opacity(isHot ? 0.2 : 0.13))
                )
            Text(title)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(PGTheme.muted)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
            Text(value)
                .font(.system(size: 15, weight: .bold))
                .monospacedDigit()
                .foregroundStyle(PGTheme.ink)
                .contentTransition(.numericText())
            Spacer(minLength: 4)
            Text(subtitle)
                .font(.system(size: 10.5))
                .foregroundStyle(PGTheme.faint)
                .lineLimit(1)
                .truncationMode(.tail)
                .layoutPriority(-1)
        }
        .padding(.leading, 7)
        .padding(.trailing, 10)
        .frame(maxWidth: .infinity, minHeight: 34, maxHeight: 34)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(PGTheme.surface)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(PGTheme.border, lineWidth: 1)
        )
        .shadow(color: PGTheme.topoShadowXS, radius: 1.5, x: 0, y: 1)
        .animation(PGMotion.quick, value: isHot)
    }
}

// MARK: - List

/// 调用列表：带筛选结果的纵向滚动列表，行间 8pt 间距。
struct PipelineListView: View {
    @Bindable var model: AppModel
    let rows: [PipelineRow]

    var body: some View {
        ScrollView {
            LazyVStack(spacing: 8) {
                ForEach(Array(rows.enumerated()), id: \.element.id) { _, row in
                    PipelineListRow(model: model, row: row)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
        }
        .background(PGTheme.canvas)
    }
}

/// 单条调用行：状态点、调用路径与输出摘要，右侧为耗时与链路路径；
/// 点击选中对应调用，选中行带 accent 边框与柔光外环。
private struct PipelineListRow: View {
    @Bindable var model: AppModel
    let row: PipelineRow
    @State private var hovering = false

    private var snapshot: InvocationSnapshot { row.snapshot }
    private var isSelected: Bool { model.selectedInvocationID == snapshot.id }

    var body: some View {
        Button {
            model.selectInvocation(snapshot.id)
        } label: {
            HStack(alignment: .center, spacing: 11) {
                statusDot
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(model.agentName(snapshot.callerAgentID ?? snapshot.path.first ?? ""))
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(PGTheme.ink)
                            .lineLimit(1)
                        Image(systemName: "arrow.right")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(PGTheme.faint)
                        Text(model.agentName(snapshot.targetAgentID))
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(PGTheme.ink)
                            .lineLimit(1)
                        StatusBadge(state: snapshot.state, compact: true)
                        PGKeyValuePill(text: PGI18n.t("深度 \(row.depth)"))
                    }
                    Text(snapshot.prompt)
                        .font(.system(size: 12))
                        .foregroundStyle(PGTheme.muted)
                        .lineLimit(1)
                    Text(previewText)
                        .font(.system(size: 11.5, design: .monospaced))
                        .foregroundStyle(PGTheme.inkSoft)
                        .lineLimit(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                VStack(alignment: .trailing, spacing: 3) {
                    durationView
                        .font(.system(size: 11, weight: .medium, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(PGTheme.muted)
                    Text(pathText)
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(PGTheme.faint)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .frame(maxWidth: 220, alignment: .trailing)
                }
                .fixedSize(horizontal: true, vertical: false)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(isSelected ? PGTheme.runningSoft : PGTheme.card)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(borderColor, lineWidth: isSelected ? 1.5 : 1)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 15, style: .continuous)
                    .strokeBorder(isSelected ? PGTheme.accent.opacity(0.22) : .clear, lineWidth: 3)
                    .padding(-3)
            )
            .shadow(color: hovering || isSelected ? PGTheme.topoShadowHover : PGTheme.topoShadowXS, radius: hovering ? 6 : 1.5, x: 0, y: hovering ? 2 : 1)
            .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .animation(PGMotion.quick, value: hovering)
        .animation(PGMotion.quick, value: isSelected)
    }

    private var borderColor: Color {
        if isSelected { return PGTheme.accent }
        if hovering { return PGTheme.borderStrong }
        return PGTheme.border
    }

    /// 状态色点与柔环（9pt 点 + 16pt 柔环）。
    private var statusDot: some View {
        ZStack {
            Circle()
                .fill(pipelineStatusColor(snapshot.state).opacity(0.18))
                .frame(width: 16, height: 16)
            Circle()
                .fill(pipelineStatusColor(snapshot.state))
                .frame(width: 9, height: 9)
        }
        .frame(width: 16, height: 16)
    }

    /// 运行中耗时按秒刷新，终态使用 finishedAt - createdAt。
    @ViewBuilder
    private var durationView: some View {
        if snapshot.isTerminal {
            Text(durationLabel((snapshot.finishedAt ?? snapshot.updatedAt).timeIntervalSince(snapshot.createdAt)))
        } else {
            TimelineView(.periodic(from: .now, by: 1)) { context in
                Text(durationLabel(context.date.timeIntervalSince(snapshot.createdAt)))
            }
        }
    }

    private var pathText: String {
        snapshot.path.map { model.agentName($0) }.joined(separator: " → ")
    }

    /// 输出摘要：取输出尾部 80 字；等待授权、失败、取消与无文本完成给出对应占位说明。
    private var previewText: String {
        if !snapshot.output.isEmpty {
            return String(snapshot.output.suffix(80))
        }
        switch snapshot.state {
        case .waitingForPermission:
            return PGI18n.t("waiting_for_approval")
        case .failed:
            if let error = snapshot.error {
                return "\(error.code.rawValue): \(error.message)"
            }
            return PGI18n.t("failed")
        case .cancelled:
            return PGI18n.t("cancelled")
        case .completed:
            return PGI18n.t("(no text output; stopReason: \(snapshot.stopReason ?? "none"))")
        default:
            return PGI18n.t("waiting_for_first_text_chunk")
        }
    }

    /// 格式化耗时：小于 1 秒用毫秒，小于 60 秒保留一位小数，否则分秒。
    private func durationLabel(_ seconds: TimeInterval) -> String {
        let clamped = max(0, seconds)
        if clamped < 1 {
            return "\(Int((clamped * 1000).rounded()))ms"
        }
        if clamped < 60 {
            return String(format: "%.1fs", clamped)
        }
        let totalSeconds = Int(clamped.rounded())
        return "\(totalSeconds / 60)m \(totalSeconds % 60)s"
    }
}

// MARK: - Empty states

/// 列表空态：居中虚线卡片（原型 `.empty-card`）。
struct EmptyPipelineView: View {
    @Bindable var model: AppModel

    var body: some View {
        PipelineEmptyCard(
            title: PGI18n.t("no_calls_yet"),
            message: PGI18n.t("pipeline_empty_call_hint")
        )
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(PGTheme.canvas)
    }
}

/// 列表无匹配筛选结果空态：虚线卡片 + 重置筛选按钮。
struct PipelineFilteredEmptyView: View {
    let isGraph: Bool
    let onReset: () -> Void

    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: "line.3.horizontal.decrease.circle")
                .font(.system(size: 22, weight: .medium))
                .foregroundStyle(PGTheme.faint)
            Text(PGI18n.t("no_matching_calls"))
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(PGTheme.inkSoft)
            Text(isGraph
                ? PGI18n.t("adjust_the_search_keyword_status_or_target_agent_filter")
                : PGI18n.t("adjust_the_search_keyword_or_filters"))
                .font(.system(size: 11.5))
                .foregroundStyle(PGTheme.muted)
                .multilineTextAlignment(.center)
            Button(PGI18n.t("reset_filters"), action: onReset)
                .buttonStyle(PGSoftButtonStyle(compact: true))
        }
        .padding(.horizontal, 28)
        .padding(.vertical, 24)
        .frame(maxWidth: 360)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(PGTheme.surface)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(PGTheme.borderStrong, style: StrokeStyle(lineWidth: 1, dash: [5, 4]))
        )
    }
}

/// 通用虚线空态卡片：可选标题与说明文本。
struct PipelineEmptyCard: View {
    let title: String
    let message: String

    var body: some View {
        VStack(spacing: 5) {
            Text(title)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(PGTheme.inkSoft)
            Text(message)
                .font(.system(size: 12))
                .foregroundStyle(PGTheme.muted)
                .multilineTextAlignment(.center)
                .lineLimit(2)
                .frame(maxWidth: 360)
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 30)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(PGTheme.surface.opacity(0.85))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(PGTheme.borderStrong, style: StrokeStyle(lineWidth: 1, dash: [5, 4]))
        )
    }
}
