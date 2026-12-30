import Foundation
import SwiftUI

// MARK: - Edges

/// 连线几何：起于来源节点右缘中点，止于目标节点左缘中点。
struct TopoEdgeGeometry: Equatable {
    /// 起点 x 坐标（来源节点右缘）。
    let x1: CGFloat
    /// 起点 y 坐标（来源节点垂直中点）。
    let y1: CGFloat
    /// 终点 x 坐标（目标节点左缘）。
    let x2: CGFloat
    /// 终点 y 坐标（目标节点垂直中点）。
    let y2: CGFloat

    /// 由来源与目标节点的 frame 推导连线起止点。
    init(from: CGRect, to: CGRect) {
        x1 = from.maxX
        y1 = from.midY
        x2 = to.minX
        y2 = to.midY
    }

    /// 两个控制点使用的横向中点。
    var midX: CGFloat {
        (x1 + x2) / 2
    }

    /// 调用数标签的 Y 位置（连线中点上方偏移 6pt）。
    var labelY: CGFloat {
        (y1 + y2) / 2 - 6
    }
}

/// 以横向中点作为两个控制点的水平三次贝塞尔连线形状。
struct TopoEdgeShape: Shape {
    /// 连线起止几何。
    let geometry: TopoEdgeGeometry

    /// 在包围盒内生成从左端点到右端点的三次贝塞尔路径。
    func path(in _: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: geometry.x1, y: geometry.y1))
        path.addCurve(
            to: CGPoint(x: geometry.x2, y: geometry.y2),
            control1: CGPoint(x: geometry.midX, y: geometry.y1),
            control2: CGPoint(x: geometry.midX, y: geometry.y2)
        )
        return path
    }
}

/// 单条聚合连线的绘制视图，按色调决定颜色、虚线样式、线宽与流动动画。
struct TopoEdgeView: View {
    /// 被绘制的聚合连线数据。
    let edge: TopologyGraph.Edge
    /// 连线起止几何。
    let geometry: TopoEdgeGeometry

    /// 当前虚线相位；运行/等待时持续递减形成流动效果。
    @State private var dashPhase: CGFloat = 0

    /// 单条连线的视觉样式配置。
    private struct EdgeStyle {
        let color: Color
        let dash: [CGFloat]
        let opacity: Double
        let duration: TimeInterval?
    }

    /// 当前色调对应的视觉样式。
    private var style: EdgeStyle {
        style(for: edge.tone)
    }

    /// 按连线色调选择颜色、虚线、透明度与流动动画时长。
    private func style(for tone: TopologyGraph.Tone) -> EdgeStyle {
        switch tone {
        case .idle:
            return EdgeStyle(color: PGTheme.topoLine, dash: [4, 6], opacity: 0.7, duration: nil)
        case .running:
            return EdgeStyle(color: PGTheme.running, dash: [6, 6], opacity: 1, duration: 1.1)
        case .waiting:
            return EdgeStyle(color: PGTheme.waiting, dash: [6, 6], opacity: 1, duration: 1.6)
        case .failed:
            return EdgeStyle(color: PGTheme.danger, dash: [2, 5], opacity: 1, duration: nil)
        }
    }

    var body: some View {
        let currentStyle = style
        TopoEdgeShape(geometry: geometry)
            .stroke(
                currentStyle.color.opacity(currentStyle.opacity),
                style: StrokeStyle(
                    lineWidth: 2 + min(CGFloat(edge.total), 5) * 0.6,
                    lineCap: .round,
                    lineJoin: .round,
                    dash: currentStyle.dash,
                    dashPhase: dashPhase
                )
            )
            .onAppear {
                updateFlow(duration: currentStyle.duration, dash: currentStyle.dash)
            }
            .onChange(of: edge.tone) { _, newTone in
                let nextStyle = style(for: newTone)
                updateFlow(duration: nextStyle.duration, dash: nextStyle.dash)
            }
    }

    /// 根据时长与虚线样式启动或停止流动动画；无动画或空虚线样式时复位相位。
    private func updateFlow(duration: TimeInterval?, dash: [CGFloat]) {
        guard let duration, !dash.isEmpty else {
            resetFlow()
            return
        }
        let period = dash.reduce(0, +)
        guard period > 0 else {
            resetFlow()
            return
        }
        dashPhase = 0
        withAnimation(.linear(duration: duration).repeatForever(autoreverses: false)) {
            dashPhase = -period
        }
    }

    /// 禁用动画并将虚线相位复位到 0。
    private func resetFlow() {
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            dashPhase = 0
        }
    }
}
