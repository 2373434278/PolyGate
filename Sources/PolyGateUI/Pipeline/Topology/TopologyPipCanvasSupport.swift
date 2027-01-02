import SwiftUI

/// 拓扑大图的 Canvas 绘制原语与动画参数。
enum TopologyPipCanvasSupport {
    /// 浮层大图的连线宽度。
    private static let panelLineWidth: CGFloat = 2.1
    /// 进行中路由的流动周期（与原型 `tpp-water 0.9s` 对齐）。
    private static let runningFlowDuration: Double = 0.9
    /// 等待路由的流动周期（与原型 `tpp-water 1.7s` 对齐）。
    private static let waitingFlowDuration: Double = 1.7
    /// 进行中 Agent 状态点的呼吸周期（与原型 `tpp-breathe 1.6s` 对齐）。
    private static let breatheDuration: Double = 1.6

    /// 将三次贝塞尔数据转换为 SwiftUI 路径。
    static func cubicPath(_ curve: TopologyPipCubic) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: curve.start.x, y: curve.start.y))
        path.addCurve(
            to: CGPoint(x: curve.end.x, y: curve.end.y),
            control1: CGPoint(x: curve.control1.x, y: curve.control1.y),
            control2: CGPoint(x: curve.control2.x, y: curve.control2.y)
        )
        return path
    }

    /// 判断浮层大图是否存在需要持续重绘的活动路由动画。
    static func isAnimated(edges: [TopologyPipEdgeDrawing]) -> Bool {
        edges.contains { isAnimated(edgeClass: $0.edgeClass) }
    }

    /// 路由状态是否驱动连续动画：仅运行中与等待授权。
    private static func isAnimated(edgeClass: TopologyPipModel.EdgeClass) -> Bool {
        edgeClass == .running || edgeClass == .waiting
    }

    /// 绘制空态骨架连线。
    static func drawGhostEdges(
        _ edges: [TopologyPipGhostEdge],
        context: inout GraphicsContext
    ) {
        let style = StrokeStyle(
            lineWidth: panelLineWidth,
            lineCap: .round,
            lineJoin: .round,
            dash: TopologyPipPalette.ghostDash()
        )
        let color = PGTheme.faint.opacity(0.32)
        for edge in edges {
            context.stroke(cubicPath(edge.left), with: .color(color), style: style)
            context.stroke(cubicPath(edge.right), with: .color(color), style: style)
        }
    }

    /// 绘制实数据路由连线，按路由状态应用虚实线、透明度与流动动画。
    static func drawEdges(
        _ edges: [TopologyPipEdgeDrawing],
        date: Date,
        reduceMotion: Bool,
        context: inout GraphicsContext
    ) {
        for edge in edges {
            let color = color(for: edge.color)
            let opacity = TopologyPipPalette.edgeOpacity(edge.edgeClass)
            let dash = TopologyPipPalette.edgeDash(edge.edgeClass)
            let phase = dashPhase(edgeClass: edge.edgeClass, date: date, reduceMotion: reduceMotion)
            let style = StrokeStyle(
                lineWidth: panelLineWidth,
                lineCap: .round,
                lineJoin: .round,
                dash: dash,
                dashPhase: phase
            )
            context.stroke(cubicPath(edge.curve), with: .color(color.opacity(opacity)), style: style)
        }
    }

    /// 绘制沿活动路由连线滑动的圆形粒子；减弱动态效果时固定显示在各段中点。
    static func drawParticles(
        _ edges: [TopologyPipEdgeDrawing],
        date: Date,
        reduceMotion: Bool,
        context: inout GraphicsContext
    ) {
        let phase = TopoFlowMotion.phase(at: date)
        for edge in edges where isAnimated(edgeClass: edge.edgeClass) {
            let point: TopologyPipPoint?
            if reduceMotion {
                point = edge.curve.point(at: 0.5)
            } else {
                point = TopoFlowMotion.point(
                    on: edge.curve,
                    direction: edge.direction,
                    phase: phase
                )
            }
            guard let point else { continue }
            drawParticle(at: point, color: color(for: edge.color), context: &context)
        }
    }

    /// 在画布坐标绘制表面色填充、连线色描边的流转圆形。
    static func drawParticle(
        at point: TopologyPipPoint,
        color: Color,
        context: inout GraphicsContext
    ) {
        let diameter = TopoFlowMotion.particleDiameter
        let rect = CGRect(
            x: point.x - diameter / 2,
            y: point.y - diameter / 2,
            width: diameter,
            height: diameter
        )
        let circle = Path(ellipseIn: rect)
        context.fill(circle, with: .color(PGTheme.surface))
        context.stroke(
            circle,
            with: .color(color),
            style: StrokeStyle(lineWidth: TopoFlowMotion.particleLineWidth)
        )
    }

    /// 绘制空态骨架圆点。
    static func drawGhostDots(_ dots: [TopologyPipDot], context: inout GraphicsContext) {
        let color = PGTheme.faint.opacity(0.34)
        for dot in dots {
            fillCircle(center: dot.center, radius: dot.radius, color: color, context: &context)
        }
    }

    /// 绘制调用者圆点（按调色板着色）。
    static func drawCallerDots(_ dots: [TopologyPipDot], context: inout GraphicsContext) {
        for dot in dots {
            let color = TopologyPipPalette.callerColor(dot.callerColorIndex ?? 0)
            fillCircle(center: dot.center, radius: dot.radius, color: color, context: &context)
        }
    }

    /// 绘制 Agent 状态圆点：运行中带呼吸动画；等待/失败按状态着色，其余使用 Agent 分配色。
    static func drawAgentDots(
        _ dots: [TopologyPipDot],
        date: Date,
        reduceMotion: Bool,
        context: inout GraphicsContext
    ) {
        let breathe = breatheOpacity(date: date, reduceMotion: reduceMotion)
        for dot in dots {
            let edgeClass = dot.statusClass ?? .rest
            let color: Color
            switch edgeClass {
            case .failed, .waiting:
                color = TopologyPipPalette.statusColor(edgeClass)
            case .running, .rest:
                if let agentColorIndex = dot.agentColorIndex {
                    color = TopologyPipPalette.agentColor(agentColorIndex)
                } else {
                    color = TopologyPipPalette.statusColor(edgeClass)
                }
            }
            let opacity = edgeClass == .running ? breathe : 1
            fillCircle(
                center: dot.center,
                radius: dot.radius,
                color: color.opacity(opacity),
                context: &context
            )
        }
    }

    /// 绘制浮层大图的强调色软底枢纽与服务器图标。
    static func drawPanelHub(_ rect: CGRect, context: inout GraphicsContext) {
        let rounded = Path(roundedRect: rect, cornerRadius: 10)
        context.fill(rounded, with: .color(PGTheme.topoAccentSoft))
        context.stroke(
            rounded,
            with: .color(PGTheme.accent),
            style: StrokeStyle(lineWidth: 1.2, lineCap: .round, lineJoin: .round)
        )
        let iconRect = CGRect(
            x: rect.minX + (rect.width - 18) / 2,
            y: rect.minY + (rect.height - 18) / 2,
            width: 18,
            height: 18
        )
        let iconPath = TopologyPipIconPath.path(.server, in: iconRect)
        let iconScale = min(iconRect.width, iconRect.height) / 24
        context.stroke(
            iconPath,
            with: .color(PGTheme.accent),
            style: StrokeStyle(lineWidth: 2 * iconScale, lineCap: .round, lineJoin: .round)
        )
    }

    /// 在指定中心填充圆点。
    static func fillCircle(
        center: TopologyPipPoint,
        radius: CGFloat,
        color: Color,
        context: inout GraphicsContext
    ) {
        let rect = CGRect(
            x: center.x - radius,
            y: center.y - radius,
            width: radius * 2,
            height: radius * 2
        )
        context.fill(Path(ellipseIn: rect), with: .color(color))
    }

    /// 计算连线流动的虚线相位；静态路由返回 0。
    static func dashPhase(
        edgeClass: TopologyPipModel.EdgeClass,
        date: Date,
        reduceMotion: Bool
    ) -> CGFloat {
        guard !reduceMotion else { return 0 }
        let duration: Double
        switch edgeClass {
        case .running: duration = runningFlowDuration
        case .waiting: duration = waitingFlowDuration
        case .failed, .rest: return 0
        }
        let progress = date.timeIntervalSinceReferenceDate
            .truncatingRemainder(dividingBy: duration) / duration
        // 一个动画周期恰好前进两个虚线周期（原型偏移 -12 对应虚线周期 6），
        // 由虚线样式推导偏移，确保任意虚线周期下循环都无缝衔接。
        let dashPeriod = TopologyPipPalette.edgeDash(edgeClass).reduce(0, +)
        return CGFloat(-2 * dashPeriod * progress)
    }

    /// 将连线颜色来源解析为实际颜色。
    private static func color(for edgeColor: TopologyPipEdgeColor) -> Color {
        switch edgeColor {
        case .caller(let index):
            return TopologyPipPalette.callerColor(index)
        case .agent(let index):
            return TopologyPipPalette.agentColor(index)
        }
    }

    /// 计算运行中状态点的呼吸透明度（1 → 0.35 → 1）。
    static func breatheOpacity(date: Date, reduceMotion: Bool) -> Double {
        guard !reduceMotion else { return 1 }
        let progress = date.timeIntervalSinceReferenceDate
            .truncatingRemainder(dividingBy: breatheDuration) / breatheDuration
        return 0.675 + 0.325 * cos(progress * 2 * .pi)
    }
}
