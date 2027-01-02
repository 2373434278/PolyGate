import SwiftUI

/// macOS 系统菜单栏面板：承载实时调用拓扑小窗，展示实时缩略拓扑、实时调用列表与完整拓扑入口。
public struct MenuBarTopologyPanel: View {
    /// 面板固定宽度（点）；菜单栏控制器按同一宽度定位面板。
    public static let panelWidth: CGFloat = TopologyPipPopover.width
    /// 驱动拓扑小窗与导航的应用模型。
    @Bindable var model: AppModel
    /// 打开并激活主窗口，用于从菜单栏面板跳转到完整拓扑。
    private let onOpenMainWindow: () -> Void
    /// 浮层悬停状态变化回调，供菜单栏控制器实现悬停预览的延时关闭。
    private let onHoverChanged: (Bool) -> Void

    /// 创建菜单栏拓扑面板；`onOpenMainWindow` 在打开完整拓扑前将主窗口置前。
    public init(
        model: AppModel,
        onOpenMainWindow: @escaping () -> Void,
        onHoverChanged: @escaping (Bool) -> Void = { _ in }
    ) {
        self.model = model
        self.onOpenMainWindow = onOpenMainWindow
        self.onHoverChanged = onHoverChanged
    }

    public var body: some View {
        TopologyPipPopover(
            model: model.topologyPipModel(activeOnly: true),
            hasAnyCalls: !model.rows.isEmpty,
            isOff: !model.isGatewayRunning,
            selectedInvocationID: model.selectedInvocationID,
            onSelectInvocation: { invocationID in
                onOpenMainWindow()
                model.openTopology(selecting: invocationID)
            },
            onOpenTopology: {
                onOpenMainWindow()
                model.openTopology()
            }
        )
        .onHover { hovering in
            onHoverChanged(hovering)
        }
    }
}
