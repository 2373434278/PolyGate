import SwiftUI

/// 浮层内的 316pt 宽拓扑大图：Canvas 绘制连线与节点，SwiftUI 渲染可截断标签。
struct TopologyPipPanelMap: View {
    /// 节点标签固定宽度（点），超出尾部截断。
    private static let labelFrameWidth: CGFloat = 64
    /// 拓扑小窗模型。
    let model: TopologyPipModel
    /// 网关非运行时的置灰状态。
    let isOff: Bool

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let drawing = TopologyPipGeometryBuilder.panel(model: model)
        let animated = TopologyPipCanvasSupport.isAnimated(edges: drawing.edges)
        ZStack(alignment: .topLeading) {
            TimelineView(
                .animation(
                    minimumInterval: TopoFlowMotion.frameInterval,
                    paused: reduceMotion || !animated || isOff
                )
            ) { timeline in
                Canvas { context, _ in
                    draw(drawing, date: timeline.date, context: &context)
                }
            }
            .frame(width: drawing.size.width, height: drawing.size.height)

            ForEach(drawing.callerNodes) { node in
                label(node)
            }
            ForEach(drawing.agentNodes) { node in
                label(node)
            }
        }
        .frame(width: drawing.size.width, height: drawing.size.height, alignment: .topLeading)
        .grayscale(isOff ? 1 : 0)
        .opacity(isOff ? 0.55 : 1)
        .accessibilityHidden(true)
    }

    /// 绘制连线、枢纽与圆点；文字由 SwiftUI 叠加渲染以支持截断。
    private func draw(
        _ drawing: TopologyPipPanelDrawing,
        date: Date,
        context: inout GraphicsContext
    ) {
        if drawing.isEmpty {
            TopologyPipCanvasSupport.drawGhostEdges(
                drawing.ghostEdges,
                context: &context
            )
            TopologyPipCanvasSupport.drawGhostDots(drawing.ghostDots, context: &context)
            TopologyPipCanvasSupport.drawPanelHub(drawing.hubRect, context: &context)
        } else {
            TopologyPipCanvasSupport.drawEdges(
                drawing.edges,
                date: date,
                reduceMotion: reduceMotion,
                context: &context
            )
            TopologyPipCanvasSupport.drawParticles(
                drawing.edges,
                date: date,
                reduceMotion: reduceMotion,
                context: &context
            )
            TopologyPipCanvasSupport.drawPanelHub(drawing.hubRect, context: &context)
            let callerDots = drawing.callerNodes.map { node in
                TopologyPipDot(
                    id: node.id,
                    center: node.dotCenter,
                    radius: node.dotRadius,
                    callerColorIndex: node.callerColorIndex,
                    agentColorIndex: nil,
                    statusClass: nil
                )
            }
            let agentDots = drawing.agentNodes.map { node in
                TopologyPipDot(
                    id: node.id,
                    center: node.dotCenter,
                    radius: node.dotRadius,
                    callerColorIndex: nil,
                    agentColorIndex: node.agentColorIndex,
                    statusClass: node.statusClass
                )
            }
            TopologyPipCanvasSupport.drawCallerDots(callerDots, context: &context)
            TopologyPipCanvasSupport.drawAgentDots(
                agentDots,
                date: date,
                reduceMotion: reduceMotion,
                context: &context
            )
        }
    }

    /// 节点标签使用固定宽度，超出尾部截断；左侧右对齐、右侧左对齐。
    private func label(_ node: TopologyPipLabeledNode) -> some View {
        let frameWidth = Self.labelFrameWidth
        let centerX = node.labelIsTrailing
            ? node.labelPoint.x - frameWidth / 2
            : node.labelPoint.x + frameWidth / 2
        return Text(node.name)
            .font(.system(size: 10, weight: .medium))
            .foregroundStyle(PGTheme.ink)
            .lineLimit(1)
            .truncationMode(.tail)
            .frame(width: frameWidth, alignment: node.labelIsTrailing ? .trailing : .leading)
            .position(x: centerX, y: node.labelPoint.y)
    }
}
