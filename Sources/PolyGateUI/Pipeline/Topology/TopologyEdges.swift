import Foundation
import SwiftUI

// MARK: - Per-call flow edges

/// 单次调用某一段（调用方 → 枢纽，或枢纽 → 目标 Agent）的贝塞尔连线几何。
struct TopoFlowGeometry: Equatable {
    /// 起点 x（来源节点右缘）。
    let x1: CGFloat
    /// 起点 y（按同节点对轨道偏移后的来源节点侧边位置）。
    let y1: CGFloat
    /// 终点 x（目标节点左缘）。
    let x2: CGFloat
    /// 终点 y（按轨道偏移后的目标节点侧边位置）。
    let y2: CGFloat

    /// 两个控制点共用的横向中点。
    var midX: CGFloat { (x1 + x2) / 2 }
    /// 曲线中点（调用编号徽标位置）。
    var midPoint: CGPoint { CGPoint(x: midX, y: (y1 + y2) / 2) }

    /// 返回参数 t（0...1）处曲线上的点。
    func point(at t: CGFloat) -> CGPoint {
        let u = 1 - t
        let c1 = CGPoint(x: midX, y: y1)
        let c2 = CGPoint(x: midX, y: y2)
        let p0 = CGPoint(x: x1, y: y1)
        let p3 = CGPoint(x: x2, y: y2)
        let x = u * u * u * p0.x + 3 * u * u * t * c1.x + 3 * u * t * t * c2.x + t * t * t * p3.x
        let y = u * u * u * p0.y + 3 * u * u * t * c1.y + 3 * u * t * t * c2.y + t * t * t * p3.y
        return CGPoint(x: x, y: y)
    }

    /// 点到曲线的最近距离（按约每 4pt 一段采样），用于点击命中测试。
    func distance(to point: CGPoint) -> CGFloat {
        let chord = hypot(midX - x1, y1 - y1)
            + hypot(midX - midX, y2 - y1)
            + hypot(x2 - midX, y2 - y2)
        let steps = max(32, min(160, Int(ceil(chord / 4))))
        var minimum = CGFloat.greatestFiniteMagnitude
        for index in 0...steps {
            let sample = self.point(at: CGFloat(index) / CGFloat(steps))
            minimum = min(minimum, hypot(point.x - sample.x, point.y - sample.y))
        }
        return minimum
    }
}

/// 横跨两个控制点的水平三次贝塞尔曲线形状。
struct TopoFlowCurveShape: Shape {
    /// 连线几何。
    let geometry: TopoFlowGeometry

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

/// 一次调用的一段连线：调用者色底轨 + 状态语义流动虚线 + 调用编号徽标。
struct TopoFlowSegmentView: View {
    /// 该段连线所属调用 ID。
    let invocationID: String
    /// 连线几何。
    let geometry: TopoFlowGeometry
    /// 调用者分配色。
    let color: Color
    /// 调用状态分类（运行/等待/失败/其余）。
    let edgeClass: TopologyPipModel.EdgeClass
    /// 调用序号（从 1 开始）。
    let number: Int
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var dashPhase: CGFloat = 0

    var body: some View {
        ZStack(alignment: .topLeading) {
            TopoFlowCurveShape(geometry: geometry)
                .stroke(
                    color.opacity(baseOpacity),
                    style: StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round)
                )
            TopoFlowCurveShape(geometry: geometry)
                .stroke(
                    color.opacity(flowOpacity),
                    style: StrokeStyle(
                        lineWidth: 2.3,
                        lineCap: .round,
                        lineJoin: .round,
                        dash: flowDash,
                        dashPhase: dashPhase
                    )
                )
            badge
                .position(x: geometry.midPoint.x, y: geometry.midPoint.y)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .onAppear { startFlow() }
        .onChange(of: edgeClass) { _, _ in startFlow() }
        .onChange(of: reduceMotion) { _, _ in startFlow() }
    }

    /// 调用编号圆徽：表面色填充、调用者色描边与数字。
    private var badge: some View {
        ZStack {
            Circle()
                .fill(PGTheme.surface)
            Circle()
                .strokeBorder(color, lineWidth: 1.4)
            Text(verbatim: "\(number)")
                .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                .foregroundStyle(color)
                .monospacedDigit()
        }
        .frame(width: 16, height: 16)
        .allowsHitTesting(false)
    }

    private var baseOpacity: Double {
        switch edgeClass {
        case .failed: 0.08
        case .running, .waiting: 0.22
        case .rest: 0.15
        }
    }

    private var flowOpacity: Double {
        switch edgeClass {
        case .running: 1
        case .waiting: 0.88
        case .rest: 0.76
        case .failed: 0.56
        }
    }

    private var flowDash: [CGFloat] {
        if reduceMotion { return [3.2, 6.4] }
        switch edgeClass {
        case .running, .waiting: return [0.1, 8.1]
        case .rest: return [3.2, 6.4]
        case .failed: return [2, 6]
        }
    }

    /// 按状态类启动或停止虚线流动；运行 0.85s、等待 1.7s 线性循环。
    private func startFlow() {
        guard !reduceMotion, edgeClass == .running || edgeClass == .waiting else {
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) { dashPhase = 0 }
            return
        }
        let duration: TimeInterval = edgeClass == .running ? 0.85 : 1.7
        dashPhase = 0
        withAnimation(.linear(duration: duration).repeatForever(autoreverses: false)) {
            dashPhase = -16.2
        }
    }
}
