import SwiftUI

/// 菜单栏“小窗拓扑图”浮层：分区展示缩略拓扑、调用者图例、可定位调用列表与底部操作。
struct TopologyPipPopover: View {
    /// 浮层固定宽度（点）；菜单栏面板按同一宽度定位。
    static let width: CGFloat = 344
    /// 调用列表默认可见的行数；超出后仅在列表内部上下滚动。
    static let listVisibleRowCount = 3
    /// 调用行固定高度，保证列表滚动时面板整体高度与缩略拓扑保持稳定。
    static let listRowHeight: CGFloat = 42
    /// 调用行之间的垂直间距。
    private static let listRowSpacing: CGFloat = 2
    /// 图例流式布局可用宽度：浮层宽度减去主体水平内边距（14×2）与图例水平内边距（2×2）。
    private static let legendLayoutWidth: CGFloat = width - 14 * 2 - 2 * 2
    /// 调用列表固定视口高度：默认展示 3 行。
    private static var listViewportHeight: CGFloat {
        CGFloat(listVisibleRowCount) * listRowHeight
            + CGFloat(max(listVisibleRowCount - 1, 0)) * listRowSpacing
    }
    /// 实时拓扑模型（仅包含未结束的调用），驱动缩略图、图例、汇总与调用列表。
    let model: TopologyPipModel
    /// 是否存在任何调用（含已结束调用），用于区分“暂无调用”与“调用已全部结束”。
    let hasAnyCalls: Bool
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
    /// 是否开启系统的“减弱动态效果”。
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// 浮层主体。
    var body: some View {
        // 订阅语言状态：菜单栏面板由独立 NSHostingController 承载，不随主窗口自动重绘。
        let _ = PGI18n.state.language
        VStack(alignment: .leading, spacing: 0) {
            header
            TopologyPipPanelMap(model: model, isOff: isOff)
                .padding(.top, 8)
                .padding(.bottom, 2)
            if !model.isEmpty {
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
            Text(model.liveSummaryText(hasAnyCalls: hasAnyCalls))
                .font(.system(size: 11))
                .foregroundStyle(PGTheme.muted)
                .monospacedDigit()
                .lineLimit(1)
        }
        .padding(.horizontal, 2)
    }

    /// 调用者颜色图例：最多 4 个，其余以 +N 和悬停提示呈现。
    private var legend: some View {
        TopoFlowLayout(maxWidth: Self.legendLayoutWidth, horizontalSpacing: 10, verticalSpacing: 4) {
            Text(PGI18n.t("callers"))
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(PGTheme.muted)
                .fixedSize()
            ForEach(Array(model.callers.prefix(4))) { caller in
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
            if model.callers.count > 4 {
                Text("+\(model.callers.count - 4)")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(PGTheme.muted)
                    .help(model.callers.dropFirst(4).map(\.name).joined(separator: ", "))
            }
        }
        .padding(.horizontal, 2)
        .padding(.top, 2)
        .padding(.bottom, 8)
    }

    /// 列表区域：顶部固定分隔线，空态显示说明；有实时调用时固定展示 3 行视口，超出部分仅列表内部上下滚动。
    private var listSection: some View {
        VStack(alignment: .leading, spacing: 1) {
            if model.isEmpty {
                Text(PGI18n.t(hasAnyCalls ? "topology_pip_empty_no_active" : "topology_pip_empty"))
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
                ScrollViewReader { proxy in
                    ScrollView(.vertical, showsIndicators: model.rows.count > Self.listVisibleRowCount) {
                        // 活跃调用行数受并发上限约束，使用非惰性 VStack 确保首次滚动时可定位全部行。
                        VStack(spacing: Self.listRowSpacing) {
                            ForEach(model.rows) { item in
                                row(item)
                                    .frame(height: Self.listRowHeight)
                                    .id(item.id)
                            }
                        }
                    }
                    .frame(height: Self.listViewportHeight)
                    .scrollBounceBehavior(.basedOnSize)
                    .task {
                        guard !Task.isCancelled else { return }
                        await Task.yield()
                        guard !Task.isCancelled else { return }
                        scrollToSelected(using: proxy, animated: false)
                    }
                    .onChange(of: selectedInvocationID) { _, _ in
                        scrollToSelected(using: proxy, animated: true)
                    }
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

    /// 将选中的活跃调用行滚入 3 行视口；无选中或选中项已不在实时列表时不滚动。
    private func scrollToSelected(using proxy: ScrollViewProxy, animated: Bool) {
        guard let selectedInvocationID,
              model.rows.contains(where: { $0.id == selectedInvocationID }) else {
            return
        }
        if animated, !reduceMotion {
            withAnimation(PGMotion.quick) {
                proxy.scrollTo(selectedInvocationID, anchor: .center)
            }
        } else {
            proxy.scrollTo(selectedInvocationID, anchor: .center)
        }
    }

    /// 单条调用行：编号圆点、调用方 → Agent、模型/切换徽标与状态。
    private func row(_ item: TopologyPipModel.Item) -> some View {
        let isSelected = item.id == selectedInvocationID
        let tooltip = model.tooltip(for: item)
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
        .help(tooltip)
        .accessibilityLabel(Text("\(tooltip), \(item.phaseLabel)"))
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
