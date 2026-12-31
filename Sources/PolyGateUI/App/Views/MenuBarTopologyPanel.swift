import PolyGateDomain
import SwiftUI

/// macOS 系统菜单栏面板：展示网关状态、当前调用计数摘要、打开完整拓扑入口与紧凑路由拓扑链。
public struct MenuBarTopologyPanel: View {
    /// 面板固定宽度（点）；菜单栏控制器按同一宽度定位面板。
    public static let panelWidth: CGFloat = 460
    /// 驱动摘要、拓扑与导航的应用模型。
    @Bindable var model: AppModel
    /// 打开并激活主窗口，用于从菜单栏面板跳转到完整拓扑。
    private let onOpenMainWindow: () -> Void

    /// 创建菜单栏拓扑面板；`onOpenMainWindow` 在打开完整拓扑前将主窗口置前。
    public init(model: AppModel, onOpenMainWindow: @escaping () -> Void) {
        self.model = model
        self.onOpenMainWindow = onOpenMainWindow
    }

    public var body: some View {
        let graph = model.topologyGraph()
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
                    onOpenMainWindow()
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
                onOpenMainWindow()
                model.openTopology(selecting: invocationID)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .frame(width: Self.panelWidth)
        .background(PGTheme.surface)
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(PGTheme.border, lineWidth: 1)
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

    /// 调用计数摘要：始终展示总调用数，非零时追加运行中与待授权片段，以中点分隔；英文单复数由动态规则处理。
    private var summaryText: String {
        var parts = [PGI18n.t("\(model.snapshots.count) 次调用")]
        if model.runningCount > 0 {
            parts.append(PGI18n.t("\(model.runningCount) 个运行中"))
        }
        if model.waitingCount > 0 {
            parts.append(PGI18n.t("\(model.waitingCount) 个待授权"))
        }
        return parts.joined(separator: " · ")
    }
}
