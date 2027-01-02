import Foundation
import SwiftUI

// MARK: - Node cards

/// 节点卡片共享尺寸，保证画布布局与卡片内部内容宽度一致。
enum TopoNodeMetrics {
    /// 卡片固定宽度。
    static let cardWidth: CGFloat = 216
    /// 调用方卡片水平内边距。
    static let callerHorizontalPadding: CGFloat = 11
    /// 中枢与 Agent 卡片水平内边距。
    static let horizontalPadding: CGFloat = 13
    /// Agent 统计徽标流式布局的最大宽度。
    static let statsMaxWidth: CGFloat = cardWidth - horizontalPadding * 2
}

/// 左侧调用方节点卡片：Agent 调用方显示名称与调用次数，外部 MCP 客户端显示客户端名称；仅悬停高亮、不可点击。
struct TopoCallerNode: View {
    /// 调用方聚合数据。
    let caller: TopologyGraph.Caller
    /// 调用方分配色：用于左侧色条与图标前景。
    let color: Color
    /// 悬停高亮状态。
    @State private var hovering = false

    var body: some View {
        ZStack {
            cardContent
                .offset(y: hovering ? -1 : 0)
        }
        .animation(PGMotion.quick, value: hovering)
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
    }

    /// 卡片视觉内容；悬停位移只作用于视觉层，外层命中区域保持固定。
    private var cardContent: some View {
        HStack(spacing: 8) {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(PGTheme.topoFill2)
                .frame(width: 28, height: 28)
                .overlay(
                    Image(systemName: caller.isAgent ? "cpu" : "person")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(color)
                )
            VStack(alignment: .leading, spacing: 1) {
                Text(caller.name)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(PGTheme.ink)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Text(caller.isAgent ? PGI18n.t("Agent 调用方 · \(caller.count)") : PGI18n.t("external_mcp_client"))
                    .font(.system(size: 10.5))
                    .foregroundStyle(PGTheme.faint)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, TopoNodeMetrics.callerHorizontalPadding)
        .padding(.vertical, 9)
        .frame(width: TopoNodeMetrics.cardWidth, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(PGTheme.surface)
        )
        .overlay(alignment: .leading) {
            Rectangle()
                .fill(color)
                .frame(width: 3)
        }
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(hovering ? PGTheme.topoLine : PGTheme.topoBorderStrong, lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .shadow(color: hovering ? PGTheme.topoShadowHover : PGTheme.topoShadowXS, radius: hovering ? 6 : 1, x: 0, y: hovering ? 3 : 0.5)
    }
}

/// 中央 PolyGate 中枢节点卡片：显示监听端口与 hub 标记。
struct TopoHubNode: View {
    /// 本机 MCP 网关监听端口。
    let port: Int
    /// 悬停高亮状态。
    @State private var hovering = false

    var body: some View {
        ZStack {
            cardContent
                .offset(y: hovering ? -1 : 0)
        }
        .animation(PGMotion.quick, value: hovering)
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .help(PGI18n.t("single_gateway_all_inter_agent_calls_route_through_polygat"))
    }

    /// 卡片视觉内容；悬停位移只作用于视觉层，外层命中区域保持固定。
    private var cardContent: some View {
        VStack(alignment: .leading, spacing: 2) {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(PGTheme.accent)
                .frame(width: 26, height: 26)
                .overlay(
                    Image(systemName: "server.rack")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.white)
                )
            Text("PolyGate")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(PGTheme.ink)
                .padding(.top, 2)
            Text(verbatim: "127.0.0.1:\(port)")
                .font(.system(size: 10.5, design: .monospaced))
                .foregroundStyle(PGTheme.topoAccentInk)
                .lineLimit(1)
        }
        .padding(.horizontal, TopoNodeMetrics.horizontalPadding)
        .padding(.vertical, 10)
        .frame(width: TopoNodeMetrics.cardWidth, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(
                    LinearGradient(
                        colors: [PGTheme.surface, PGTheme.topoAccentSoft2],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )
        )
        .overlay(alignment: .topTrailing) {
            Text(PGI18n.t("hub"))
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(PGTheme.topoAccentInk)
                .padding(.horizontal, 6)
                .padding(.vertical, 1)
                .background(Capsule().fill(PGTheme.topoAccentSoft))
                .padding(.top, 9)
                .padding(.trailing, 10)
        }
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(hovering ? PGTheme.topoLine : PGTheme.topoAccentLine, lineWidth: 1)
        )
        .background(
            RoundedRectangle(cornerRadius: 15, style: .continuous)
                .fill(PGTheme.topoAccentSoft2)
                .padding(-3)
        )
        .shadow(color: hovering ? PGTheme.topoShadowHover : PGTheme.topoShadowXS, radius: hovering ? 6 : 1, x: 0, y: hovering ? 3 : 0.5)
    }
}

/// 右侧目标 Agent 节点卡片：展示模型、MCP 能力、状态统计、深度与上下文占用，点击触发导航。
struct TopoAgentNode: View {
    /// Agent 聚合数据。
    let agent: TopologyGraph.Agent
    /// 允许的最大调用深度，用于显示 "深度 n/maxDepth"。
    let maxDepth: Int
    /// 模型是否由调用方显式切换；为真时在模型行展示切换徽标。
    var modelExplicit: Bool = false
    /// 点击卡片时执行的选择回调。
    let onSelect: () -> Void

    /// 悬停高亮状态。
    @State private var hovering = false
    /// 运行中边框呼吸动画的当前阶段。
    @State private var breathing = false

    var body: some View {
        Button(action: onSelect) {
            cardContent
                .offset(y: hovering ? -1 : 0)
                .animation(PGMotion.quick, value: hovering)
        }
        .buttonStyle(.plain)
        .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .onHover { hovering = $0 }
        .help(agent.name)
        .onAppear { updateBreathing(running: agent.running > 0) }
        .onChange(of: agent.running > 0) { _, isRunning in updateBreathing(running: isRunning) }
    }

    /// 卡片视觉内容；悬停位移只作用于视觉层，外层命中区域保持固定。
    private var cardContent: some View {
        VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(agent.name)
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(PGTheme.ink)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Text(PGI18n.t("深度 \(agent.depth)/\(maxDepth)"))
                        .font(.system(size: 10, weight: .medium, design: .monospaced))
                        .foregroundStyle(PGTheme.faint)
                        .fixedSize(horizontal: true, vertical: true)
                }
                .padding(.trailing, 14)

                HStack(spacing: 6) {
                    Text(agent.model)
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(PGTheme.muted)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if modelExplicit {
                        Text(PGI18n.t("switched_by_caller"))
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(PGTheme.violetInk)
                            .lineLimit(1)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Capsule().fill(PGTheme.violetSoft))
                            .fixedSize(horizontal: true, vertical: true)
                    }
                    Text(agent.supportsHTTPMCP ? "MCP" : "ACP stdio")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(PGTheme.muted)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1)
                        .background(Capsule().fill(PGTheme.topoFill2))
                        .fixedSize(horizontal: true, vertical: true)
                }

                statsView

                if let rawPercent = agent.contextRawPercent {
                    let fillPercent = min(max(rawPercent, 0), 100)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(verbatim: PGI18n.t("上下文 \(rawPercent)% · 剩余 \(100 - fillPercent)%"))
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(PGTheme.faint)
                            .fixedSize(horizontal: true, vertical: true)
                        GeometryReader { geo in
                            ZStack(alignment: .leading) {
                                Capsule().fill(PGTheme.topoFill)
                                Capsule()
                                    .fill(PGTheme.accent)
                                    .frame(width: geo.size.width * CGFloat(fillPercent) / 100)
                            }
                        }
                        .frame(height: 4)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding(.horizontal, TopoNodeMetrics.horizontalPadding)
            .padding(.top, 11)
            .padding(.bottom, 10)
            .frame(width: TopoNodeMetrics.cardWidth, alignment: .leading)
            .background(cardBackground)
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(borderColor, lineWidth: 1)
            )
            .overlay(alignment: .topTrailing) {
                statusDot
                    .padding(.top, 12)
                    .padding(.trailing, 12)
            }
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .shadow(color: hovering ? PGTheme.topoShadowHover : PGTheme.topoShadowXS, radius: hovering ? 6 : 1, x: 0, y: hovering ? 3 : 0.5)
    }

    // MARK: Styling

    /// 卡片底色：等待授权时叠加底部渐变，其余状态为纯表面色。
    @ViewBuilder
    private var cardBackground: some View {
        if agent.dominantStatus == .waiting {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(PGTheme.surface)
                .overlay(
                    LinearGradient(
                        stops: [
                            .init(color: .clear, location: 0.4),
                            .init(color: PGTheme.topoWaitingSoft.opacity(0.4), location: 1)
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )
        } else {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(PGTheme.surface)
        }
    }

    /// 卡片边框色，优先级：运行中呼吸色 > 主导状态色。
    private var borderColor: Color {
        if agent.running > 0 {
            return breathing ? PGTheme.running : PGTheme.topoRunningLine
        }
        switch agent.dominantStatus {
        case .waiting:
            return PGTheme.topoWaitingLine
        case .failed:
            return PGTheme.topoDangerLine
        case .idle:
            return hovering ? PGTheme.topoLine : PGTheme.topoBorderStrong
        case .running:
            return PGTheme.topoRunningLine
        }
    }

    /// 状态统计徽标列表，按运行中、等待、完成、失败顺序；全为零时显示空闲。
    private var statsChips: [(text: String, foreground: Color, background: Color)] {
        var chips: [(text: String, foreground: Color, background: Color)] = []
        if agent.running > 0 {
            chips.append((PGI18n.t("调用中 \(agent.running)"), PGTheme.topoRunningInk, PGTheme.topoRunningSoft))
        }
        if agent.waiting > 0 {
            chips.append((PGI18n.t("等待 \(agent.waiting)"), PGTheme.topoWaitingInk, PGTheme.topoWaitingSoft))
        }
        if agent.completed > 0 {
            chips.append((PGI18n.t("完成 \(agent.completed)"), PGTheme.topoSuccessInk, PGTheme.topoSuccessSoft))
        }
        if agent.failed > 0 {
            chips.append((PGI18n.t("失败 \(agent.failed)"), PGTheme.topoDangerInk, PGTheme.topoDangerSoft))
        }
        if chips.isEmpty {
            chips.append((PGI18n.t("idle"), PGTheme.muted, PGTheme.topoFill))
        }
        return chips
    }

    /// 以流式布局展示状态统计徽标。
    private var statsView: some View {
        let chips = statsChips
        return TopoFlowLayout(maxWidth: TopoNodeMetrics.statsMaxWidth, horizontalSpacing: 4, verticalSpacing: 4) {
            ForEach(chips.indices, id: \.self) { index in
                let chip = chips[index]
                Text(chip.text)
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(chip.foreground)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 1)
                    .background(Capsule().fill(chip.background))
                    .fixedSize(horizontal: true, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// 右上角状态点，运行中脉冲、等待时带外圈。
    private var statusDot: some View {
        TopoStatusDot(
            color: dotColor,
            pulsing: agent.dotStatus == .running,
            hasRing: agent.dotStatus == .waiting,
            duration: 1.5
        )
    }

    /// 状态点颜色。
    private var dotColor: Color {
        switch agent.dotStatus {
        case .running: return PGTheme.running
        case .waiting: return PGTheme.waiting
        case .failed: return PGTheme.danger
        case .idle: return PGTheme.faint
        }
    }

    /// 存在运行中调用时启动边框呼吸动画，全部结束后停止并复位。
    private func updateBreathing(running isRunning: Bool) {
        if isRunning {
            breathing = false
            withAnimation(.easeInOut(duration: 1.1).repeatForever(autoreverses: true)) {
                breathing = true
            }
        } else {
            withAnimation(.easeOut(duration: 0.15)) {
                breathing = false
            }
        }
    }
}

/// 状态点：运行中脉冲缩放，等待时带外圈，失败/空闲为静态圆点。
private struct TopoStatusDot: View {
    /// 圆点颜色。
    let color: Color
    /// 是否启用脉冲动画。
    let pulsing: Bool
    /// 是否绘制等待外圈。
    let hasRing: Bool
    /// 脉冲动画单程时长（秒）。
    let duration: Double

    /// 脉冲动画的当前缩放阶段。
    @State private var pulse = false

    var body: some View {
        ZStack {
            if hasRing {
                Circle()
                    .fill(PGTheme.topoWaitingSoft)
                    .frame(width: 14, height: 14)
            }
            Circle()
                .fill(color)
                .frame(width: 8, height: 8)
                .scaleEffect(pulsing && pulse ? 0.86 : 1)
                .opacity(pulsing && pulse ? 0.45 : 1)
        }
        .frame(width: 8, height: 8)
        .onAppear { updatePulse(pulsing) }
        .onChange(of: pulsing) { _, isPulsing in updatePulse(isPulsing) }
        .onChange(of: duration) { _, _ in updatePulse(pulsing) }
    }

    /// 按需启动或停止脉冲动画；停止时以短动画复位。
    private func updatePulse(_ isPulsing: Bool) {
        if isPulsing {
            pulse = false
            withAnimation(.easeInOut(duration: duration).repeatForever(autoreverses: true)) {
                pulse = true
            }
        } else {
            withAnimation(.easeOut(duration: 0.15)) {
                pulse = false
            }
        }
    }
}
