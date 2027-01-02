import Foundation
import SwiftUI

// MARK: - Per-call flow edges

/// 拓扑中一段（调用方 → 枢纽，或枢纽 → 目标 Agent）的贝塞尔连线几何。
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
    /// 返回参数 t（0...1）处曲线上的点；与 `TopologyPipCubic.point(at:)` 共享同一求值公式。
    func point(at t: CGFloat) -> CGPoint {
        let point = cubic.point(at: t)
        return CGPoint(x: point.x, y: point.y)
    }

    /// 点到曲线的最近距离（按约每 4pt 一段采样），用于点击命中测试。
    func distance(to point: CGPoint) -> CGFloat {
        // 控制多边形三边长度：|midX - x1| + |y2 - y1| + |x2 - midX|，用作采样密度依据。
        let chord = abs(midX - x1) + abs(y2 - y1) + abs(x2 - midX)
        let steps = max(32, min(160, Int(ceil(chord / 4))))
        var minimum = CGFloat.greatestFiniteMagnitude
        for index in 0...steps {
            let sample = self.point(at: CGFloat(index) / CGFloat(steps))
            minimum = min(minimum, hypot(point.x - sample.x, point.y - sample.y))
        }
        return minimum
    }
}

extension TopoFlowGeometry {
    /// 转换为拓扑共享粒子路径使用的三次贝塞尔曲线，控制点位于横向中点。
    var cubic: TopologyPipCubic {
        TopologyPipCubic(
            start: TopologyPipPoint(x1, y1),
            control1: TopologyPipPoint(midX, y1),
            control2: TopologyPipPoint(midX, y2),
            end: TopologyPipPoint(x2, y2)
        )
    }
}

/// 连线在调用路径中的方向。
enum TopoFlowDirection: Equatable {
    /// 调用方 → 网关枢纽。
    case inbound
    /// 网关枢纽 → 目标 Agent。
    case outbound
}

/// 拓扑连线上滑动圆点的相位、尺寸与位置计算。
enum TopoFlowMotion {
    /// 完整调用路径（入口段 + 出口段）的流转周期，单位秒。
    static let cycleDuration: TimeInterval = 4
    /// 拓扑粒子动画的统一帧间隔（30 fps）。
    static let frameInterval: TimeInterval = 1.0 / 30.0
    /// 流转圆形直径。
    static let particleDiameter: CGFloat = 11
    /// 流转圆形描边宽度。
    static let particleLineWidth: CGFloat = 1.5

    /// 返回 0..<2 的循环相位：0..<1 位于入口段，1..<2 位于出口段。
    static func phase(at date: Date) -> CGFloat {
        let seconds = date.timeIntervalSinceReferenceDate
        let remainder = seconds.truncatingRemainder(dividingBy: cycleDuration)
        let normalized = remainder >= 0 ? remainder : remainder + cycleDuration
        return CGFloat(normalized / cycleDuration) * 2
    }

    /// 计算连线在当前相位下的圆点位置；不在该段显示区间时返回 nil。
    static func point(
        on cubic: TopologyPipCubic,
        direction: TopoFlowDirection,
        phase: CGFloat
    ) -> TopologyPipPoint? {
        switch direction {
        case .inbound:
            guard phase >= 0, phase < 1 else { return nil }
            return cubic.point(at: phase)
        case .outbound:
            guard phase >= 1, phase < 2 else { return nil }
            return cubic.point(at: phase - 1)
        }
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

/// 拓扑中的一段连线：分配色底轨 + 状态语义流动虚线。
struct TopoFlowSegmentView: View {
    /// 连线几何。
    let geometry: TopoFlowGeometry
    /// 连线分配色。
    let color: Color
    /// 调用状态分类（运行/等待/失败/其余）。
    let edgeClass: TopologyPipModel.EdgeClass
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
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .task(id: flowTaskID) { await startFlow() }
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

    /// 驱动动画重启的任务标识：状态类或减弱动态效果变化时重新执行。
    private var flowTaskID: String {
        "\(edgeClass)-\(reduceMotion)"
    }

    /// 按状态类启动或停止虚线流动；运行 0.85s、等待 1.7s 线性循环。
    /// 先以禁用动画的事务把相位复位到 0，待下一主线程 tick 再提交循环动画，
    /// 避免运行↔等待（虚线周期相同）时同步净变化为零导致新时长不生效。
    private func startFlow() async {
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) { dashPhase = 0 }
        guard !reduceMotion, edgeClass == .running || edgeClass == .waiting else { return }
        await Task.yield()
        guard !Task.isCancelled else { return }
        let duration: TimeInterval = edgeClass == .running ? 0.85 : 1.7
        withAnimation(.linear(duration: duration).repeatForever(autoreverses: false)) {
            dashPhase = -(flowDash.reduce(0, +))
        }
    }
}
