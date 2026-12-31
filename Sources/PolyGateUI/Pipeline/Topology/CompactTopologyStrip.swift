import SwiftUI

/// 顶部状态栏中的紧凑拓扑链：每条路由以“调用方 → PolyGate → 目标 Agent”呈现，点击进入完整拓扑与检查器。
struct CompactTopologyStrip: View {
    /// 由当前调用快照聚合得到的拓扑图。
    let graph: TopologyGraph
    /// 点击某条路由时回调其可选中调用 ID。
    let onSelectInvocation: (String) -> Void

    var body: some View {
        Group {
            if graph.routes.isEmpty {
                HStack(spacing: 6) {
                    Image(systemName: "point.3.connected.trianglepath.dotted")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(PGTheme.faint)
                    Text(PGI18n.t("status_bar_empty"))
                        .font(.system(size: 12))
                        .foregroundStyle(PGTheme.faint)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 10)
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(spacing: 12) {
                        ForEach(graph.routes) { route in
                            routeButton(route)
                        }
                    }
                    .padding(.horizontal, 10)
                }
            }
        }
        .frame(height: 38)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(PGTheme.metaBackground)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(PGTheme.border, lineWidth: 1)
        )
        .accessibilityElement(children: .contain)
        .accessibilityLabel(PGI18n.t("status_bar_topology_accessibility"))
    }

    /// 渲染单条路由：调用方胶囊 → 连接线 → hub 徽标 → 目标 Agent 胶囊，整体作为一个可点击按钮。
    @ViewBuilder
    private func routeButton(_ route: TopologyGraph.Route) -> some View {
        let tone = toneColor(route.tone)
        Button {
            if let invocationID = route.invocationID {
                onSelectInvocation(invocationID)
            }
        } label: {
            HStack(spacing: 6) {
                HStack(spacing: 5) {
                    Image(systemName: route.callerIsAgent ? "cpu" : "person.fill")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(PGTheme.muted)
                    Text(route.callerName)
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(PGTheme.ink)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .frame(maxWidth: 140, alignment: .leading)
                }
                .padding(.horizontal, 8)
                .frame(height: 28)
                .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(PGTheme.card))
                .overlay(
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .strokeBorder(PGTheme.border, lineWidth: 1)
                )

                Capsule()
                    .fill(tone.opacity(0.55))
                    .frame(width: 16, height: 1.5)

                Image(systemName: "server.rack")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(Color.white)
                    .frame(width: 24, height: 24)
                    .background(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .fill(PGTheme.accent)
                    )

                HStack(spacing: 5) {
                    Circle()
                        .fill(tone)
                        .frame(width: 6, height: 6)
                    Text(route.agentName)
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(PGTheme.ink)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .frame(maxWidth: 140, alignment: .leading)
                    if route.total > 1 {
                        Text("×\(route.total)")
                            .font(.system(size: 10).monospacedDigit())
                            .foregroundStyle(PGTheme.muted)
                            .fixedSize()
                    }
                }
                .padding(.horizontal, 8)
                .frame(height: 28)
                .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(PGTheme.card))
                .overlay(
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .strokeBorder(PGTheme.border, lineWidth: 1)
                )
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(route.invocationID == nil)
        .help(PGI18n.t("status_bar_route_help"))
        .accessibilityLabel(accessibilityLabel(for: route))
    }

    /// 组装按钮的无障碍标签：包含调用端链路、多调用计数与当前状态语义。
    private func accessibilityLabel(for route: TopologyGraph.Route) -> String {
        var parts = ["\(route.callerName) → PolyGate → \(route.agentName)"]
        if route.total > 1 {
            parts.append("×\(route.total)")
        }
        switch route.tone {
        case .running: parts.append(PGI18n.t("running_2"))
        case .waiting: parts.append(PGI18n.t("waiting"))
        case .failed: parts.append(PGI18n.t("failed"))
        case .idle: break
        }
        return parts.joined(separator: " · ")
    }

    /// 将路由色调映射为界面语义色。
    private func toneColor(_ tone: TopologyGraph.Tone) -> Color {
        switch tone {
        case .running: return PGTheme.running
        case .waiting: return PGTheme.waiting
        case .failed: return PGTheme.danger
        case .idle: return PGTheme.faint
        }
    }
}
