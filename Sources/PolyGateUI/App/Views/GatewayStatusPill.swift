import PolyGateDomain
import SwiftUI

struct GatewayStatusPill: View {
    /// 提供网关状态与状态文案的共享应用模型。
    let model: AppModel
    /// 系统「减弱动态效果」设置；开启时禁用状态切换动画。
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// 将网关状态映射为前景色与背景色。
    private var style: (fg: Color, bg: Color) {
        switch model.gatewayStatus {
        case .running: return (PGTheme.success, PGTheme.successSoft)
        case .stopped: return (PGTheme.muted, PGTheme.neutralSoft)
        case .failed: return (PGTheme.danger, PGTheme.dangerSoft)
        }
    }

    var body: some View {
        let colors = style
        HStack(spacing: 6) {
            if model.isGatewayRunning {
                PGPulseDot(color: colors.fg, size: 5.5)
            } else {
                Circle()
                    .fill(colors.fg)
                    .frame(width: 7, height: 7)
                    .padding(2.1)
            }
            Text(model.gatewayPillText)
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(colors.fg)
                .lineLimit(1)
                .contentTransition(.opacity)
        }
        .padding(.horizontal, 9)
        .frame(height: 26)
        .background(Capsule().fill(colors.bg))
        .overlay(Capsule().strokeBorder(colors.fg.opacity(0.18), lineWidth: 1))
        .animation(reduceMotion ? nil : PGMotion.standard, value: model.gatewayPillText)
    }
}
