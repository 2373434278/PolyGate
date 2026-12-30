import SwiftUI

// MARK: - 按钮

/// 主操作按钮：macOS 实心蓝按钮（7–8pt 圆角、顶部微高光、按下回弹）。
struct PGPrimaryButtonStyle: ButtonStyle {
    /// 是否使用紧凑尺寸（更小字号/内边距与 25pt 最小高度）；默认 `false`。
    var compact: Bool = false

    /// 返回主按钮的渲染主体，将 `compact` 传入内部 `ButtonBody`。
    func makeBody(configuration: Configuration) -> some View {
        ButtonBody(configuration: configuration, compact: compact)
    }

    /// 主按钮的实际渲染视图：根据按下状态做缩放、透明度与阴影变化，禁用时整体降低透明度。
    struct ButtonBody: View {
        /// SwiftUI 提供的按钮配置，用于读取 `isPressed` 与标签。
        let configuration: PGPrimaryButtonStyle.Configuration
        /// 是否紧凑模式。
        let compact: Bool
        @Environment(\.isEnabled) private var isEnabled
        @Environment(\.accessibilityReduceMotion) private var reduceMotion

        var body: some View {
            configuration.label
                .font(.system(size: compact ? 12 : 13, weight: .semibold))
                .lineLimit(1)
                .padding(.horizontal, compact ? 10.5 : 14)
                .frame(minHeight: compact ? 25 : 29)
                .foregroundStyle(Color.white)
                .background(
                    RoundedRectangle(cornerRadius: 7.5, style: .continuous)
                        .fill(PGTheme.accentGradient)
                        .overlay(
                            RoundedRectangle(cornerRadius: 7.5, style: .continuous)
                                .strokeBorder(Color.white.opacity(0.18), lineWidth: 0.8)
                        )
                )
                .shadow(color: PGTheme.accent.opacity(configuration.isPressed ? 0.10 : 0.26), radius: 3, x: 0, y: 1.5)
                .scaleEffect(configuration.isPressed && !reduceMotion ? 0.965 : 1)
                .opacity(isEnabled ? (configuration.isPressed ? 0.92 : 1) : 0.42)
                .animation(reduceMotion ? nil : PGMotion.quick, value: configuration.isPressed)
                .contentShape(RoundedRectangle(cornerRadius: 7.5, style: .continuous))
        }
    }
}

/// 次要按钮：白底/深灰底 + 发丝描边，类似 macOS 推 Button。
struct PGSoftButtonStyle: ButtonStyle {
    /// 是否使用紧凑尺寸（更小字号/内边距与 25pt 最小高度）；默认 `false`。
    var compact: Bool = false
    /// 可选前景色；为 `nil` 时使用 `PGTheme.ink`。
    var tint: Color? = nil

    /// 返回次要按钮的渲染主体，将 `compact` 与 `tint` 传入内部 `ButtonBody`。
    func makeBody(configuration: Configuration) -> some View {
        ButtonBody(configuration: configuration, compact: compact, tint: tint)
    }

    /// 次要按钮的实际渲染视图：卡片表面 + 发丝描边，按下时背景变为 `PGTheme.neutralSoft` 并轻微缩放。
    struct ButtonBody: View {
        /// SwiftUI 提供的按钮配置，用于读取 `isPressed` 与标签。
        let configuration: PGSoftButtonStyle.Configuration
        /// 是否紧凑模式。
        let compact: Bool
        /// 可选前景色；为 `nil` 时使用 `PGTheme.ink`。
        let tint: Color?
        @Environment(\.isEnabled) private var isEnabled
        @Environment(\.accessibilityReduceMotion) private var reduceMotion

        var body: some View {
            let foreground = tint ?? PGTheme.ink
            configuration.label
                .font(.system(size: compact ? 12 : 13, weight: .medium))
                .lineLimit(1)
                .padding(.horizontal, compact ? 9.5 : 12)
                .frame(minHeight: compact ? 25 : 29)
                .foregroundStyle(foreground)
                .background(
                    RoundedRectangle(cornerRadius: 7.5, style: .continuous)
                        .fill(configuration.isPressed ? PGTheme.neutralSoft : PGTheme.card)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 7.5, style: .continuous)
                        .strokeBorder(PGTheme.border, lineWidth: 1)
                )
                .shadow(color: Color.black.opacity(configuration.isPressed ? 0 : 0.05), radius: 1.5, x: 0, y: 1)
                .scaleEffect(configuration.isPressed && !reduceMotion ? 0.965 : 1)
                .opacity(isEnabled ? 1 : 0.42)
                .animation(reduceMotion ? nil : PGMotion.quick, value: configuration.isPressed)
                .contentShape(RoundedRectangle(cornerRadius: 7.5, style: .continuous))
        }
    }
}

/// 破坏性操作按钮：轻描边 + 红色文字。
struct PGDangerButtonStyle: ButtonStyle {
    /// 是否使用紧凑尺寸（更小字号/内边距与 25pt 最小高度）；默认 `false`。
    var compact: Bool = false

    /// 返回危险操作按钮的渲染主体，将 `compact` 传入内部 `ButtonBody`。
    func makeBody(configuration: Configuration) -> some View {
        ButtonBody(configuration: configuration, compact: compact)
    }

    /// 危险操作按钮的实际渲染视图：红色文字与轻描边，按下时填充 `PGTheme.dangerSoft` 并轻微缩放。
    struct ButtonBody: View {
        /// SwiftUI 提供的按钮配置，用于读取 `isPressed` 与标签。
        let configuration: PGDangerButtonStyle.Configuration
        /// 是否紧凑模式。
        let compact: Bool
        @Environment(\.isEnabled) private var isEnabled
        @Environment(\.accessibilityReduceMotion) private var reduceMotion

        var body: some View {
            configuration.label
                .font(.system(size: compact ? 12 : 13, weight: .medium))
                .lineLimit(1)
                .padding(.horizontal, compact ? 9.5 : 12)
                .frame(minHeight: compact ? 25 : 29)
                .foregroundStyle(PGTheme.danger)
                .background(
                    RoundedRectangle(cornerRadius: 7.5, style: .continuous)
                        .fill(configuration.isPressed ? PGTheme.dangerSoft : PGTheme.card)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 7.5, style: .continuous)
                        .strokeBorder(PGTheme.danger.opacity(configuration.isPressed ? 0.55 : 0.32), lineWidth: 1)
                )
                .scaleEffect(configuration.isPressed && !reduceMotion ? 0.965 : 1)
                .opacity(isEnabled ? 1 : 0.42)
                .animation(reduceMotion ? nil : PGMotion.quick, value: configuration.isPressed)
                .contentShape(RoundedRectangle(cornerRadius: 7.5, style: .continuous))
        }
    }
}

/// 图标按钮：26×26 方形点击区，按下高亮。
struct PGIconButtonStyle: ButtonStyle {
    /// 图标前景色，默认 `PGTheme.muted`。
    var tint: Color = PGTheme.muted

    /// 返回图标按钮的渲染主体，将 `tint` 传入内部 `ButtonBody`。
    func makeBody(configuration: Configuration) -> some View {
        ButtonBody(configuration: configuration, tint: tint)
    }

    /// 图标按钮的实际渲染视图：26×26 点击区，按下时高亮背景并缩小；禁用时降低透明度。
    struct ButtonBody: View {
        /// SwiftUI 提供的按钮配置，用于读取 `isPressed` 与标签。
        let configuration: PGIconButtonStyle.Configuration
        /// 图标前景色。
        let tint: Color
        @Environment(\.isEnabled) private var isEnabled
        @Environment(\.accessibilityReduceMotion) private var reduceMotion

        var body: some View {
            configuration.label
                .font(.system(size: 12, weight: .semibold))
                .frame(width: 26, height: 26)
                .foregroundStyle(tint)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(configuration.isPressed ? PGTheme.neutralSoft : Color.clear)
                )
                .scaleEffect(configuration.isPressed && !reduceMotion ? 0.92 : 1)
                .opacity(isEnabled ? 1 : 0.4)
                .animation(reduceMotion ? nil : PGMotion.quick, value: configuration.isPressed)
                .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
        }
    }
}

/// 可在主按钮、次要按钮与危险按钮之间切换的有限集合按钮样式。
/// 内部用枚举保存具体样式并返回统一的 `ButtonBody`，避免闭包 + `AnyView` 擦除导致分支切换时按钮子树被整体替换。
struct AnyButtonStyle: ButtonStyle {
    private enum Variant {
        case primary(PGPrimaryButtonStyle)
        case soft(PGSoftButtonStyle)
        case danger(PGDangerButtonStyle)
    }

    private let variant: Variant

    /// 包装主操作按钮样式。
    init(_ style: PGPrimaryButtonStyle) { variant = .primary(style) }
    /// 包装次要按钮样式。
    init(_ style: PGSoftButtonStyle) { variant = .soft(style) }
    /// 包装危险操作按钮样式。
    init(_ style: PGDangerButtonStyle) { variant = .danger(style) }

    /// 返回统一渲染主体，由 `ButtonBody` 根据内部枚举选择视觉参数。
    func makeBody(configuration: Configuration) -> some View {
        ButtonBody(configuration: configuration, variant: variant)
    }

    /// 三种按钮样式的共享渲染视图：保持同一具体视图类型，使 SwiftUI 在样式分支切换时保留节点身份。
    private struct ButtonBody: View {
        let configuration: ButtonStyleConfiguration
        let variant: Variant
        @Environment(\.isEnabled) private var isEnabled
        @Environment(\.accessibilityReduceMotion) private var reduceMotion

        private var compact: Bool {
            switch variant {
            case .primary(let style): return style.compact
            case .soft(let style): return style.compact
            case .danger(let style): return style.compact
            }
        }

        private var isPrimary: Bool {
            if case .primary = variant { return true }
            return false
        }

        private var foreground: Color {
            switch variant {
            case .primary: return .white
            case .soft(let style): return style.tint ?? PGTheme.ink
            case .danger: return PGTheme.danger
            }
        }

        private var fillStyle: AnyShapeStyle {
            switch variant {
            case .primary:
                return AnyShapeStyle(PGTheme.accentGradient)
            case .soft:
                return AnyShapeStyle(configuration.isPressed ? PGTheme.neutralSoft : PGTheme.card)
            case .danger:
                return AnyShapeStyle(configuration.isPressed ? PGTheme.dangerSoft : PGTheme.card)
            }
        }

        private var borderColor: Color {
            switch variant {
            case .primary:
                return Color.white.opacity(0.18)
            case .soft:
                return PGTheme.border
            case .danger:
                return PGTheme.danger.opacity(configuration.isPressed ? 0.55 : 0.32)
            }
        }

        private var borderWidth: CGFloat {
            isPrimary ? 0.8 : 1
        }

        private var shadowColor: Color {
            switch variant {
            case .primary:
                return PGTheme.accent.opacity(configuration.isPressed ? 0.10 : 0.26)
            case .soft:
                return Color.black.opacity(configuration.isPressed ? 0 : 0.05)
            case .danger:
                return .clear
            }
        }

        private var shadowRadius: CGFloat {
            switch variant {
            case .primary: return 3
            case .soft: return 1.5
            case .danger: return 0
            }
        }

        private var shadowY: CGFloat {
            switch variant {
            case .primary: return 1.5
            case .soft: return 1
            case .danger: return 0
            }
        }

        private var pressedOpacity: Double {
            isPrimary ? (configuration.isPressed ? 0.92 : 1) : 1
        }

        var body: some View {
            configuration.label
                .font(.system(size: compact ? 12 : 13, weight: isPrimary ? .semibold : .medium))
                .lineLimit(1)
                .padding(.horizontal, isPrimary ? (compact ? 10.5 : 14) : (compact ? 9.5 : 12))
                .frame(minHeight: compact ? 25 : 29)
                .foregroundStyle(foreground)
                .background(
                    RoundedRectangle(cornerRadius: 7.5, style: .continuous)
                        .fill(fillStyle)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 7.5, style: .continuous)
                        .strokeBorder(borderColor, lineWidth: borderWidth)
                )
                .shadow(color: shadowColor, radius: shadowRadius, x: 0, y: shadowY)
                .scaleEffect(configuration.isPressed && !reduceMotion ? 0.965 : 1)
                .opacity(isEnabled ? pressedOpacity : 0.42)
                .animation(reduceMotion ? nil : PGMotion.quick, value: configuration.isPressed)
                .contentShape(RoundedRectangle(cornerRadius: 7.5, style: .continuous))
        }
    }
}
