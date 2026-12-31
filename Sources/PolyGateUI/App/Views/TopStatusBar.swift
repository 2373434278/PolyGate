import PolyGateDomain
import SwiftUI

/// 跨页常驻的顶部状态栏：上行展示网关状态与当前调用计数摘要及“打开拓扑”，下行展示紧凑路由拓扑链。
struct TopStatusBar: View {
    /// 驱动摘要、拓扑缓存与导航的应用模型。
    @Bindable var model: AppModel
    /// 缓存拓扑聚合结果，避免状态栏重绘时重复构建。
    @State private var graphCache = TopologyGraphCache()

    var body: some View {
        let graph = graphCache.graph(rows: model.rows, model: model)
        VStack(spacing: 8) {
            HStack(spacing: 6) {
                Circle()
                    .fill(gatewayDotColor)
                    .frame(width: 7, height: 7)
                Text(summaryText)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(PGTheme.softCaption)
                    .monospacedDigit()
                    .lineLimit(1)
                Spacer(minLength: 8)
                Button {
                    model.openTopology()
                } label: {
                    HStack(spacing: 4) {
                        Text(PGI18n.t("status_bar_open_topology"))
                            .font(.system(size: 12, weight: .semibold))
                        Image(systemName: "arrow.up.right")
                            .font(.system(size: 10, weight: .semibold))
                    }
                    .foregroundStyle(PGTheme.accent)
                    .padding(4)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(PGI18n.t("status_bar_open_topology"))
            }
            CompactTopologyStrip(graph: graph) { invocationID in
                model.openTopology(selecting: invocationID)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 9)
        .background(
            PGTheme.surface.opacity(0.86)
                .overlay(alignment: .bottom) {
                    Rectangle().fill(PGTheme.border).frame(height: 1)
                }
        )
    }

    /// 网关状态点颜色：运行中成功色、失败危险色、已停止弱化色。
    private var gatewayDotColor: Color {
        switch model.gatewayStatus {
        case .running: return PGTheme.success
        case .failed: return PGTheme.danger
        case .stopped: return PGTheme.faint
        }
    }

    /// 调用计数摘要：始终展示总调用数，非零时追加运行中与待授权片段，以中点分隔。
    private var summaryText: String {
        var parts = ["\(model.snapshots.count) \(PGI18n.t("status_bar_calls_unit"))"]
        if model.runningCount > 0 {
            parts.append("\(model.runningCount) \(PGI18n.t("status_bar_running_unit"))")
        }
        if model.waitingCount > 0 {
            parts.append("\(model.waitingCount) \(PGI18n.t("status_bar_waiting_unit"))")
        }
        return parts.joined(separator: " · ")
    }
}
