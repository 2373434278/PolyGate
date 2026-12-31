import SwiftUI

/// 菜单栏“小窗拓扑图”浮层：分区展示缩略拓扑、调用者图例、可定位调用列表与底部操作。
struct TopologyPipPopover: View {
    /// 浮层固定宽度（点）；菜单栏面板按同一宽度定位。
    static let width: CGFloat = 344
    /// 当前拓扑小窗模型。
    let pipModel: TopologyPipModel
    /// 网关是否不可用；不可用时缩略图置灰。
    let isOff: Bool
    /// 当前选中的调用 id，用于列表选中态。
    let selectedInvocationID: String?
    /// 点击调用行时定位调用（展开拓扑与检查器）。
    let onSelectInvocation: (String) -> Void
    /// 点击“在实时管道中查看”时打开完整拓扑。
    let onOpenTopology: () -> Void

    /// 当前悬停的调用行。
    @State private var hoveredInvocationID: String?
    /// 底部查看入口是否悬停。
    @State private var isGoHovered = false

    /// 浮层主体。
    var body: some View {
        // 订阅语言状态：菜单栏面板由独立 NSHostingController 承载，不随主窗口自动重绘。
        let _ = PGI18n.state.language
        VStack(alignment: .leading, spacing: 0) {
            header
            TopologyPipPanelMap(model: pipModel, isOff: isOff)
                .padding(.top, 8)
                .padding(.bottom, 2)
            if !pipModel.isEmpty {
                legend
            }
            listSection
            footer
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .frame(width: Self.width)
        .background(PGTheme.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(PGTheme.borderStrong, lineWidth: 1)
        }
        .overlay(alignment: .top) {
            LinearGradient(
                colors: [PGTheme.ink.opacity(0.05), Color.clear],
                startPoint: .top,
                endPoint: .bottom
            )
            .frame(height: 1)
            .padding(.horizontal, 14)
        }
        .shadow(color: PGTheme.topoShadowHover, radius: 22, x: 0, y: 10)
        .shadow(color: PGTheme.topoShadowXS, radius: 3, x: 0, y: 1)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text(PGI18n.t("topology_pip_mini_title")))
    }

    /// 头部：左侧小标题、右侧汇总计数。
    private var header: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(PGI18n.t("topology_pip_mini_title"))
                .font(.system(size: 11, weight: .semibold))
                .tracking(0.33)
                .foregroundStyle(PGTheme.muted)
            Spacer(minLength: 8)
            Text(pipModel.summaryText)
                .font(.system(size: 11))
                .foregroundStyle(PGTheme.muted)
                .monospacedDigit()
                .lineLimit(1)
        }
        .padding(.horizontal, 2)
    }

    /// 调用者颜色图例：最多 4 个，其余以 +N 和悬停提示呈现。
    private var legend: some View {
        TopoFlowLayout(maxWidth: 312, horizontalSpacing: 10, verticalSpacing: 4) {
            Text(PGI18n.t("callers"))
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(PGTheme.muted)
                .fixedSize()
            ForEach(Array(pipModel.callers.prefix(4))) { caller in
                HStack(spacing: 4) {
                    Circle()
                        .fill(TopologyPipPalette.callerColor(caller.colorIndex))
                        .frame(width: 7, height: 7)
                    Text(caller.name)
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(PGTheme.ink)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                .frame(maxWidth: 150, alignment: .leading)
                .help(caller.name)
            }
            if pipModel.callers.count > 4 {
                Text("+\(pipModel.callers.count - 4)")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(PGTheme.muted)
                    .help(pipModel.callers.dropFirst(4).map(\.name).joined(separator: ", "))
            }
        }
        .padding(.horizontal, 2)
        .padding(.top, 2)
        .padding(.bottom, 8)
    }

    /// 列表区域：顶部固定分隔线，空态显示说明，有调用时最多展示 6 行并提示剩余数量。
    private var listSection: some View {
        VStack(alignment: .leading, spacing: 1) {
            if pipModel.isEmpty {
                Text(PGI18n.t("topology_pip_empty"))
                    .font(.system(size: 11.5))
                    .foregroundStyle(PGTheme.muted)
                    .lineSpacing(3)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 8)
                    .padding(.leading, 11)
                    .padding(.trailing, 4)
                    .padding(.bottom, 6)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                ForEach(Array(pipModel.rows.prefix(6))) { item in
                    row(item)
                }
                let remaining = pipModel.rows.count - min(6, pipModel.rows.count)
                if remaining > 0 {
                    Text(PGI18n.t("还有 \(remaining) 次调用，在实时管道中查看全部"))
                        .font(.system(size: 10.5))
                        .foregroundStyle(PGTheme.faint)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, 6)
                        .padding(.top, 4)
                        .padding(.bottom, 2)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .padding(.top, 6)
        .overlay(alignment: .top) {
            Rectangle()
                .fill(PGTheme.border)
                .frame(height: 1)
        }
    }

    /// 单条调用行：编号圆点、调用方 → Agent、模型/切换徽标与状态。
    private func row(_ item: TopologyPipModel.Item) -> some View {
        let isSelected = item.id == selectedInvocationID
        let rowBackground: Color = isSelected
            ? PGTheme.topoAccentSoft2
            : (hoveredInvocationID == item.id ? PGTheme.topoFill2 : Color.clear)

        return Button {
            onSelectInvocation(item.id)
        } label: {
            HStack(alignment: .center, spacing: 8) {
                Text("\(item.number)")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(.white)
                    .monospacedDigit()
                    .frame(width: 20, height: 20)
                    .background(
                        TopologyPipPalette.callerColor(item.callerColorIndex),
                        in: Circle()
                    )
                    .fixedSize()

                VStack(alignment: .leading, spacing: 2) {
                    routeLine(item)
                    subLine(item)
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                HStack(spacing: 4) {
                    Circle()
                        .fill(TopologyPipPalette.statusColor(item.statusClass))
                        .frame(width: 6, height: 6)
                    Text(item.phaseLabel)
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(TopologyPipPalette.statusInk(item.statusClass))
                        .lineLimit(1)
                }
                .fixedSize()
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 5)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(rowBackground, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            if hovering {
                hoveredInvocationID = item.id
            } else if hoveredInvocationID == item.id {
                hoveredInvocationID = nil
            }
        }
        .help(pipModel.tooltip(for: item))
        .accessibilityLabel(Text("\(pipModel.tooltip(for: item)), \(item.phaseLabel)"))
    }

    /// 调用路线：调用方名称 → 目标 Agent 名称，超长尾部截断。
    private func routeLine(_ item: TopologyPipModel.Item) -> some View {
        HStack(spacing: 0) {
            Text(item.callerName)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(PGTheme.ink)
                .lineLimit(1)
                .truncationMode(.tail)
            TopologyPipIcon(kind: .arrowRight, color: PGTheme.faint)
                .frame(width: 11, height: 11)
                .padding(.horizontal, 4)
            Text(item.agentName)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(PGTheme.ink)
                .lineLimit(1)
                .truncationMode(.tail)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// 模型与调用方切换徽标。
    private func subLine(_ item: TopologyPipModel.Item) -> some View {
        HStack(spacing: 10) {
            Text(item.model ?? PGI18n.t("not_reported"))
                .font(.system(size: 10.5, design: .monospaced))
                .foregroundStyle(item.model == nil ? PGTheme.faint : PGTheme.muted)
                .lineLimit(1)
                .truncationMode(.tail)
            if item.modelExplicit {
                Text(PGI18n.t("switched_by_caller"))
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(PGTheme.accent)
                    .lineLimit(1)
                    .padding(.horizontal, 4)
                    .padding(.vertical, 1)
                    .background(
                        PGTheme.topoAccentSoft,
                        in: RoundedRectangle(cornerRadius: 4, style: .continuous)
                    )
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// 底部固定分隔线、短说明与右侧查看入口。
    private var footer: some View {
        HStack(spacing: 8) {
            Text(PGI18n.t("topology_pip_hint"))
                .font(.system(size: 10.5))
                .foregroundStyle(PGTheme.faint)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 0)
            Button(action: onOpenTopology) {
                HStack(spacing: 3) {
                    Text(PGI18n.t("topology_pip_open_live_pipeline"))
                        .font(.system(size: 11.5, weight: .semibold))
                        .lineLimit(1)
                    TopologyPipIcon(kind: .arrowRight, color: PGTheme.accent)
                        .frame(width: 13, height: 13)
                }
                .foregroundStyle(PGTheme.accent)
                .padding(.horizontal, 7)
                .padding(.vertical, 4)
                .background(
                    isGoHovered ? PGTheme.topoAccentSoft : Color.clear,
                    in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                )
                .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
            }
            .buttonStyle(.plain)
            .onHover { hovering in
                isGoHovered = hovering
            }
            .help(PGI18n.t("topology_pip_open_live_pipeline"))
        }
        .padding(.top, 8)
        .overlay(alignment: .top) {
            Rectangle()
                .fill(PGTheme.border)
                .frame(height: 1)
        }
    }
}
