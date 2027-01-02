import AppKit
import SwiftUI

// MARK: - 毛玻璃与动效辅助

/// 原生 NSVisualEffectView 桥接：侧栏与顶栏的毛玻璃材质。
struct PGVisualEffect: NSViewRepresentable {
    /// 毛玻璃材质，默认 `.sidebar`。
    var material: NSVisualEffectView.Material = .sidebar
    /// 混合模式，默认 `.behindWindow`。
    var blending: NSVisualEffectView.BlendingMode = .behindWindow
    /// 窗口激活状态跟随方式，默认 `.followsWindowActiveState`。
    var state: NSVisualEffectView.State = .followsWindowActiveState

    /// 创建 `NSVisualEffectView`，应用当前材质、混合模式与状态；`isEmphasized` 固定为 `false`。
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = material
        view.blendingMode = blending
        view.state = state
        view.isEmphasized = false
        return view
    }

    /// 将材质、混合模式与状态同步到已有视图。
    func updateNSView(_ view: NSVisualEffectView, context: Context) {
        if view.material != material { view.material = material }
        if view.blendingMode != blending { view.blendingMode = blending }
        if view.state != state { view.state = state }
    }
}

extension View {
    /// 卡片悬停轻抬：轻微放大 + 阴影加深，带平滑过渡。
    func pgHoverLift(radius: CGFloat = 12, scale: CGFloat = 1.006, lift: CGFloat = 3) -> some View {
        modifier(PGHoverLiftModifier(radius: radius, scale: scale, lift: lift))
    }
}

private struct PGHoverLiftModifier: ViewModifier {
    let radius: CGFloat
    let scale: CGFloat
    let lift: CGFloat
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovering = false

    func body(content: Content) -> some View {
        content
            .scaleEffect(hovering && !reduceMotion ? scale : 1)
            .shadow(color: Color.black.opacity(hovering ? 0.10 : 0), radius: hovering ? radius : 0, x: 0, y: lift)
            .animation(reduceMotion ? nil : PGMotion.quick, value: hovering)
            .onHover { hovering = $0 }
    }
}

/// 胶囊呼吸圆点（运行中状态 / 网关在线）。
struct PGPulseDot: View {
    /// 实心圆点与呼吸光晕的颜色。
    var color: Color
    /// 实心圆点直径（pt）；外圈光晕容器为其 2.4 倍。默认 6。
    var size: CGFloat = 6
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var pulsing = false

    var body: some View {
        ZStack {
            Circle()
                .fill(color.opacity(0.35))
                .frame(width: size * 2.4, height: size * 2.4)
                .scaleEffect(pulsing ? 1 : (reduceMotion ? 0.75 : 0.55))
                .opacity(pulsing ? 0 : (reduceMotion ? 0.55 : 0.9))
            Circle()
                .fill(color)
                .frame(width: size, height: size)
        }
        .frame(width: size * 2.4, height: size * 2.4)
        .onAppear {
            syncPulseAnimation(reduceMotion: reduceMotion)
        }
        .onChange(of: reduceMotion) { _, newValue in
            syncPulseAnimation(reduceMotion: newValue)
        }
        .onDisappear {
            pulsing = false
        }
    }

    /// 按当前“减少动态效果”设置启动或停止呼吸动画。
    private func syncPulseAnimation(reduceMotion: Bool) {
        if reduceMotion {
            withAnimation(nil) { pulsing = false }
        } else {
            withAnimation(.easeOut(duration: 1.4).repeatForever(autoreverses: false)) {
                pulsing = true
            }
        }
    }
}

extension View {
    /// 为视图添加卡片外观：内边距、圆角填充、发丝描边与柔和投影。
    /// - Parameters:
    ///   - padding: 内容内边距，默认 14。
    ///   - radius: 圆角半径，默认 12。
    ///   - fill: 卡片填充色，默认 `PGTheme.card`。
    ///   - border: 描边颜色，默认 `PGTheme.border`。
    ///   - shadow: 是否显示投影；为 `false` 时阴影透明，默认 `true`。
    /// - Returns: 应用卡片外观后的视图。
    func pgCard(
        padding: CGFloat = 14,
        radius: CGFloat = 12,
        fill: Color = PGTheme.card,
        border: Color = PGTheme.border,
        shadow: Bool = true
    ) -> some View {
        self
            .padding(padding)
            .background(
                RoundedRectangle(cornerRadius: radius, style: .continuous)
                    .fill(fill)
                    .shadow(color: Color.black.opacity(shadow ? 0.05 : 0), radius: shadow ? 8 : 0, x: 0, y: 2)
            )
            .overlay(
                RoundedRectangle(cornerRadius: radius, style: .continuous)
                    .strokeBorder(border, lineWidth: 1)
            )
    }
}
