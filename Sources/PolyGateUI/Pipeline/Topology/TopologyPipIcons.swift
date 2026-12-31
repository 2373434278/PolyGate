import SwiftUI

/// 与原型 Lucide sprite 对齐的线框图标类型。
enum TopologyPipIconKind {
    /// 枢纽与浮层标题旁的服务器图标（Lucide `server`）。
    case server
    /// “在实时管道中查看”后的箭头（Lucide `arrow-right`）。
    case arrowRight
}

/// 在 24×24 视口内构造 Lucide 图标路径，供 SwiftUI 图标与 Canvas 拓扑图共用。
enum TopologyPipIconPath {
    /// 构造指定图标在目标矩形内的路径（24×24 视口等比缩放并居中）。
    static func path(_ kind: TopologyPipIconKind, in rect: CGRect) -> Path {
        let viewport: CGFloat = 24
        let scale = min(rect.width, rect.height) / viewport
        let originX = rect.minX + (rect.width - viewport * scale) / 2
        let originY = rect.minY + (rect.height - viewport * scale) / 2

        func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            CGPoint(x: originX + x * scale, y: originY + y * scale)
        }

        func rectPath(_ x: CGFloat, _ y: CGFloat, _ width: CGFloat, _ height: CGFloat, radius: CGFloat) -> Path {
            Path(
                roundedRect: CGRect(
                    x: originX + x * scale,
                    y: originY + y * scale,
                    width: width * scale,
                    height: height * scale
                ),
                cornerRadius: radius * scale
            )
        }

        var path = Path()
        switch kind {
        case .server:
            path.addPath(rectPath(2, 2, 20, 8, radius: 2))
            path.addPath(rectPath(2, 14, 20, 8, radius: 2))
            path.move(to: point(6, 6))
            path.addLine(to: point(6.01, 6))
            path.move(to: point(6, 18))
            path.addLine(to: point(6.01, 18))
        case .arrowRight:
            path.move(to: point(5, 12))
            path.addLine(to: point(19, 12))
            path.move(to: point(12, 5))
            path.addLine(to: point(19, 12))
            path.addLine(to: point(12, 19))
        }
        return path
    }
}

/// 原生 SwiftUI 线框图标，按原型 viewBox 等比缩放描边宽度。
struct TopologyPipIcon: View {
    /// 图标类型。
    let kind: TopologyPipIconKind
    /// 图标颜色（对应原型 `currentColor`）。
    let color: Color
    /// 视口内的描边宽度（与 Lucide 的 24 视口 stroke-width 一致）。
    var viewportLineWidth: CGFloat = 2

    var body: some View {
        Canvas { context, size in
            let scale = min(size.width, size.height) / 24
            let path = TopologyPipIconPath.path(kind, in: CGRect(origin: .zero, size: size))
            context.stroke(
                path,
                with: .color(color),
                style: StrokeStyle(
                    lineWidth: viewportLineWidth * scale,
                    lineCap: .round,
                    lineJoin: .round
                )
            )
        }
    }
}
