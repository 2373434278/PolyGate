import AppKit
import PolyGateDomain
import SwiftUI

// MARK: - 徽标

/// 调用状态胶囊徽标：状态圆点 + 本地化状态文案，前景/背景色由 `pipelineStatusColor` 与 `pipelineStatusSoftColor` 决定。
struct StatusBadge: View {
    /// 要展示的调用状态，决定文案与配色。
    let state: InvocationState
    /// 紧凑模式使用更小字号与内边距；默认 `false`。
    var compact: Bool = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 4) {
            Circle()
                .fill(pipelineStatusColor(state))
                .frame(width: 5.5, height: 5.5)
            Text(pipelineStatusLabel(state))
                .font(.system(size: compact ? 10 : 10.5, weight: .semibold))
                .lineLimit(1)
        }
        .foregroundStyle(pipelineStatusColor(state))
        .padding(.horizontal, compact ? 6.5 : 8)
        .padding(.vertical, compact ? 2.5 : 3)
        .background(Capsule().fill(pipelineStatusSoftColor(state)))
        .animation(reduceMotion ? nil : PGMotion.fade, value: state)
    }
}

/// 胶囊标签：可选 SF Symbol 图标 + 短文本，按 `Tone` 选择前景色与柔和背景色。
struct PGBadge: View {
    /// 标签配色语义：`.accent` 强调色、`.violet` 紫、`.cyan` 青、`.amber` 等待/警告、
    /// `.gray` 中性灰、`.success` 成功绿、`.danger` 危险红。
    enum Tone {
        case accent, violet, cyan, amber, gray, success, danger

        /// 返回该语义对应的前景色与柔和背景色。
        var colors: (fg: Color, bg: Color) {
            switch self {
            case .accent: return (PGTheme.accent, PGTheme.runningSoft)
            case .violet: return (PGTheme.violet, PGTheme.violetSoft)
            case .cyan: return (PGTheme.cyan, PGTheme.cyanSoft)
            case .amber: return (PGTheme.waiting, PGTheme.waitingSoft)
            case .gray: return (PGTheme.muted, PGTheme.neutralSoft)
            case .success: return (PGTheme.success, PGTheme.successSoft)
            case .danger: return (PGTheme.danger, PGTheme.dangerSoft)
            }
        }
    }

    /// 标签文本。
    let text: String
    /// 标签配色语义，默认 `.gray`。
    var tone: Tone = .gray
    /// 可选的 SF Symbol 名称；为 `nil` 时不显示图标。
    var icon: String? = nil

    var body: some View {
        let style = tone.colors
        HStack(spacing: 4) {
            if let icon {
                Image(systemName: icon).font(.system(size: 9, weight: .semibold))
            }
            Text(text).font(.system(size: 10.5, weight: .semibold)).lineLimit(1)
        }
        .foregroundStyle(style.fg)
        .padding(.horizontal, 7.5)
        .padding(.vertical, 2.8)
        .background(Capsule().fill(style.bg))
    }
}

/// 等宽字体的键值胶囊，用于展示 cwd、模型等短键值对。
struct PGKeyValuePill: View {
    /// 胶囊内显示的文本。
    let text: String

    var body: some View {
        Text(text)
            .font(.system(size: 11, weight: .medium, design: .monospaced))
            .foregroundStyle(PGTheme.softCaption)
            .lineLimit(1)
            .padding(.horizontal, 7)
            .frame(minHeight: 20)
            .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(PGTheme.metaBackground))
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(PGTheme.hairline, lineWidth: 1)
            )
    }
}

// MARK: - 通用小部件

/// 圆角搜索输入框：左侧放大镜、聚焦时强调色边框与光晕、有内容时显示清除按钮。
struct PGSearchField: View {
    /// `TextField` 的占位文案。
    let placeholder: String
    /// 输入文本的双向绑定。
    @Binding var text: String
    /// 是否使用工具栏紧凑样式（26pt 高、无边框、浅填充）。
    let compact: Bool
    @FocusState private var focused: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// 创建搜索框；默认使用常规 29pt 样式，工具栏可开启紧凑样式。
    init(placeholder: String, text: Binding<String>, compact: Bool = false) {
        self.placeholder = placeholder
        self._text = text
        self.compact = compact
    }

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(focused ? PGTheme.accent : PGTheme.faint)
                .animation(PGMotion.quick, value: focused)
            TextField(placeholder, text: $text)
                .textFieldStyle(.plain)
                .font(.system(size: compact ? 12 : 12.5))
                .focused($focused)
            if !text.isEmpty {
                Button {
                    text = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(PGTheme.faint)
                }
                .buttonStyle(.plain)
                .frame(width: 18, height: 18)
                .contentShape(Rectangle())
                .accessibilityLabel(PGI18n.t("clear_search"))
                .transition(reduceMotion ? .identity : .scale.combined(with: .opacity))
            }
        }
        .padding(.horizontal, compact ? 8 : 9)
        .frame(height: compact ? 26 : 29)
        .background(
            RoundedRectangle(cornerRadius: compact ? 7 : 8, style: .continuous)
                .fill(compact ? PGTheme.topoFill2 : PGTheme.card)
        )
        .overlay(
            RoundedRectangle(cornerRadius: compact ? 7 : 8, style: .continuous)
                .strokeBorder(
                    focused ? PGTheme.accent : (compact ? Color.clear : PGTheme.border),
                    lineWidth: 1
                )
        )
        .overlay(
            RoundedRectangle(cornerRadius: compact ? 10 : 11, style: .continuous)
                .strokeBorder(PGTheme.accent.opacity(focused ? 0.20 : 0), lineWidth: compact ? 2 : 3)
                .padding(-2.5)
                .allowsHitTesting(false)
        )
        .animation(reduceMotion ? nil : PGMotion.quick, value: focused)
        .animation(reduceMotion ? nil : PGMotion.quick, value: text.isEmpty)
    }
}

/// macOS 分段控件：中性轨道 + 滑动的高亮分段。
struct PGFilterChips<Value: Hashable>: View {
    /// 可选项列表，每项为 `(值, 标题)`；`id` 使用值本身。
    let options: [(Value, String)]
    /// 当前选中值的双向绑定；点击选项时带动画更新。
    @Binding var selection: Value
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 1) {
            ForEach(options, id: \.0) { value, title in
                let active = selection == value
                Button {
                    withAnimation(reduceMotion ? nil : PGMotion.quick) {
                        selection = value
                    }
                } label: {
                    Text(title)
                        .font(.system(size: 11.5, weight: active ? .semibold : .medium))
                        .foregroundStyle(active ? PGTheme.ink : PGTheme.muted)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .background {
                            if active {
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .fill(PGTheme.card)
                                    .shadow(color: Color.black.opacity(0.10), radius: 1.5, x: 0, y: 0.8)
                            }
                        }
                        .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                }
                .buttonStyle(.plain)
            }
        }
        .padding(2.5)
        .background(
            RoundedRectangle(cornerRadius: 8.5, style: .continuous)
                .fill(PGTheme.neutralSoft)
        )
    }
}

/// 统计卡片：图标 + 标题在上，数值与说明在下（对应原型 stat-card）。
struct PGStatTile: View {
    /// 卡片标题。
    let title: String
    /// 主数值文本；数值变化时使用数字过渡动画，非数字按 0 处理。
    let value: String
    /// 数值下方的说明文字，末尾超长时截断。
    let subtitle: String
    /// 左上角图标的 SF Symbol 名称。
    let icon: String
    /// 图标与图标底色的强调色。
    let tint: Color
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// 从展示文本中提取首个合法数值（支持正负号、千分位与小数，忽略单位等非数值字符），用于数字过渡动画。
    private var numericValue: Double {
        guard let range = value.range(of: #"[+-]?(?:[0-9]{1,3}(?:,[0-9]{3})+|[0-9]+)(?:\.[0-9]+)?"#, options: .regularExpression) else {
            return 0
        }
        let normalized = value[range].replacingOccurrences(of: ",", with: "")
        return Double(normalized) ?? 0
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .center, spacing: 8) {
                Text(title)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(PGTheme.muted)
                    .lineLimit(1)
                Spacer(minLength: 0)
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(tint.opacity(0.07))
                    .frame(width: 26, height: 26)
                    .overlay(
                        Image(systemName: icon)
                            .font(.system(size: 13.5, weight: .semibold))
                            .foregroundStyle(tint)
                    )
            }
            Text(value)
                .font(.system(size: 22, weight: .bold))
                .tracking(-0.4)
                .foregroundStyle(PGTheme.ink)
                .monospacedDigit()
                .contentTransition(.numericText(value: numericValue))
                .animation(reduceMotion ? nil : PGMotion.quick, value: numericValue)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
            Text(subtitle)
                .font(.system(size: 11.5))
                .foregroundStyle(PGTheme.faint)
                .lineLimit(1)
                .truncationMode(.tail)
        }
        .padding(.horizontal, 14)
        .padding(.top, 12)
        .padding(.bottom, 11)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(PGTheme.card)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(PGTheme.border, lineWidth: 1)
        )
        .shadow(color: PGTheme.topoShadowXS, radius: 1.5, x: 0, y: 1)
    }
}

/// 内联横幅：语义图标 + 标题/说明，可选操作按钮与关闭按钮，底部带分隔线。
struct PGInlineBanner: View {
    /// 横幅语义配色：`.info` 强调色、`.warning` 等待色、`.danger` 危险色、`.success` 成功色。
    enum Tone { case info, warning, danger, success }

    /// 粗体标题。
    let title: String
    /// 正文说明（可换行）。
    let message: String
    /// 语义配色。
    let tone: Tone
    /// 操作按钮标题；仅在同时提供 `action` 时显示。
    var actionTitle: String? = nil
    /// 操作按钮回调。
    var action: (() -> Void)? = nil
    /// 关闭按钮回调；为 `nil` 时不显示关闭按钮。
    var dismiss: (() -> Void)? = nil

    private var colors: (fg: Color, bg: Color, icon: String) {
        switch tone {
        case .info: return (PGTheme.accent, PGTheme.runningSoft, "info.circle.fill")
        case .warning: return (PGTheme.waiting, PGTheme.waitingSoft, "exclamationmark.triangle.fill")
        case .danger: return (PGTheme.danger, PGTheme.dangerSoft, "xmark.octagon.fill")
        case .success: return (PGTheme.success, PGTheme.successSoft, "checkmark.circle.fill")
        }
    }

    var body: some View {
        let style = colors
        HStack(spacing: 10) {
            Image(systemName: style.icon)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(style.fg)
            VStack(alignment: .leading, spacing: 1.5) {
                Text(title).font(.system(size: 12.5, weight: .semibold)).foregroundStyle(PGTheme.ink)
                Text(message)
                    .font(.system(size: 12))
                    .foregroundStyle(PGTheme.softCaption)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            if let actionTitle, let action {
                Button(actionTitle, action: action)
                    .buttonStyle(PGSoftButtonStyle(compact: true))
            }
            if let dismiss {
                Button(action: dismiss) {
                    Image(systemName: "xmark")
                }
                .buttonStyle(PGIconButtonStyle())
                .accessibilityLabel(PGI18n.t("dismiss"))
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(style.bg)
        .overlay(alignment: .bottom) {
            Rectangle().fill(style.fg.opacity(0.18)).frame(height: 1)
        }
    }
}

/// macOS 风格悬浮通知条：深色磨砂 + 圆角 + 柔和投影。
struct PGToastView: View {
    /// 要展示的 toast 状态（含类型与文案）；文案由调用方本地化或动态生成，直接原样显示。
    let toast: ToastState

    private var colors: (fg: Color, bg: Color, icon: String) {
        switch toast.kind {
        case .info: return (PGTheme.accent, PGTheme.runningSoft, "info.circle.fill")
        case .success: return (PGTheme.success, PGTheme.successSoft, "checkmark.circle.fill")
        case .waiting: return (PGTheme.waiting, PGTheme.waitingSoft, "exclamationmark.triangle.fill")
        case .warning: return (PGTheme.waiting, PGTheme.waitingSoft, "exclamationmark.triangle.fill")
        case .error: return (PGTheme.danger, PGTheme.dangerSoft, "xmark.octagon.fill")
        }
    }

    var body: some View {
        let style = colors
        HStack(spacing: 8) {
            Image(systemName: style.icon)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(toast.kind == .info ? Color.white : style.fg)
            Text(toast.text)
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(Color.white)
                .lineLimit(2)
        }
        .padding(.horizontal, 15)
        .padding(.vertical, 10)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color(nsColor: NSColor(srgbRed: 0.118, green: 0.118, blue: 0.125, alpha: 0.94)))
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.10), lineWidth: 0.8)
                )
        )
        .shadow(color: Color.black.opacity(0.24), radius: 18, x: 0, y: 8)
    }
}
