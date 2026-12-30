import AppKit
import SwiftUI
import PolyGateCore
import PolyGateDomain

// MARK: - 系统安装状态徽标

/// 卡片 / 详情头部共用：显示本机是否检测到 ACP 适配器。
struct LibrarySystemBadge: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// 本机安装探测结果；nil 表示尚未探测完成。
    let installation: SystemAgentInstallation?
    /// 是否正在探测；`installation` 为 nil 且探测中时显示「检测中」徽标。
    let detecting: Bool

    var body: some View {
        Group {
            if installation == nil && detecting {
                badge(
                    icon: "clock",
                    text: PGI18n.t("detecting"),
                    foreground: PGTheme.muted,
                    background: PGTheme.neutralSoft,
                    help: PGI18n.t("checking_system_agents")
                )
            } else if let installation {
                switch installation.status {
                case .installed:
                    badge(
                        icon: "checkmark.circle.fill",
                        text: PGI18n.t("system_installed"),
                        foreground: PGTheme.success,
                        background: PGTheme.successSoft,
                        help: PGI18n.pick(
                            "已在本机检测到可执行文件：\(installation.adapter?.path ?? "")",
                            "Detected executable on this Mac: \(installation.adapter?.path ?? "")"
                        )
                    )
                case .cliOnly:
                    badge(
                        icon: "exclamationmark.circle.fill",
                        text: PGI18n.t("cli_only"),
                        foreground: PGTheme.waiting,
                        background: PGTheme.waitingSoft,
                        help: PGI18n.pick(
                            "仅检测到 CLI：\(installation.cli?.path ?? "")；缺少 ACP 适配器 \(installation.adapterNames.joined(separator: " / "))",
                            "Only the CLI was found: \(installation.cli?.path ?? ""); ACP adapter \(installation.adapterNames.joined(separator: " / ")) is missing"
                        )
                    )
                case .incomplete:
                    badge(
                        icon: "exclamationmark.triangle.fill",
                        text: PGI18n.t("missing_runtime_component"),
                        foreground: PGTheme.waiting,
                        background: PGTheme.waitingSoft,
                        help: PGI18n.pick(
                            "检测到 ACP 适配器，但缺少配套运行组件：\(installation.cliNames.joined(separator: " / "))",
                            "ACP adapter detected, but its runtime is missing: \(installation.cliNames.joined(separator: " / "))"
                        )
                    )
                case .missing:
                    badge(
                        icon: "circle.dashed",
                        text: PGI18n.t("not_detected"),
                        foreground: PGTheme.muted,
                        background: PGTheme.neutralSoft,
                        help: PGI18n.pick(
                            "未在登录 shell PATH 或 PolyGate Agents 目录中找到：\(installation.adapterNames.joined(separator: " / "))",
                            "Not found in login shell PATH or PolyGate Agents directory: \(installation.adapterNames.joined(separator: " / "))"
                        )
                    )
                }
            }
        }
        .animation(reduceMotion ? nil : PGMotion.quick, value: installation)
        .animation(reduceMotion ? nil : PGMotion.quick, value: detecting)
    }

    private func badge(
        icon: String,
        text: String,
        foreground: Color,
        background: Color,
        help: String
    ) -> some View {
        HStack(spacing: 4) {
            Image(systemName: icon)
                .font(.system(size: 9.5, weight: .semibold))
            Text(text)
                .font(.system(size: 10, weight: .semibold))
                .lineLimit(1)
        }
        .foregroundStyle(foreground)
        .padding(.horizontal, 7)
        .padding(.vertical, 3.5)
        .background(Capsule().fill(background))
        .help(help)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(help)
    }
}

// MARK: - 通用小组件

/// 资源图标：ACP 用 AgentIconCatalog 浅色图标（固定白底圆角瓦片）；MCP / 文档用色调瓦片 + SF Symbol。
struct LibraryLogoTile: View {
    /// 要渲染图标的资源条目（决定 ACP 浅色图标 / 其他类型的 SF Symbol 与色调）。
    let item: LibraryItem
    /// 图标瓦片边长（点）；默认 38。
    var size: CGFloat = 38
    /// 是否位于深色背景（推荐位）上；开启时非 ACP 图标改用半透明白底与白色前景。
    var onDark: Bool = false

    var body: some View {
        if item.kind == .acp {
            RoundedRectangle(cornerRadius: size * 0.27, style: .continuous)
                .fill(Color.white)
                .frame(width: size, height: size)
                .overlay(
                    acpGlyph
                )
                .overlay(
                    RoundedRectangle(cornerRadius: size * 0.27, style: .continuous)
                        .strokeBorder(onDark ? Color.black.opacity(0.10) : PGTheme.border, lineWidth: 1)
                )
                .shadow(color: onDark ? .clear : Color.black.opacity(0.05), radius: 4, x: 0, y: 1)
        } else if onDark {
            RoundedRectangle(cornerRadius: size * 0.27, style: .continuous)
                .fill(Color.white.opacity(0.10))
                .frame(width: size, height: size)
                .overlay(
                    Image(systemName: item.glyph)
                        .font(.system(size: size * 0.46, weight: .medium))
                        .foregroundStyle(Color(red: 245 / 255, green: 245 / 255, blue: 247 / 255))
                )
        } else {
            let colors = glyphColors
            RoundedRectangle(cornerRadius: size * 0.29, style: .continuous)
                .fill(colors.bg)
                .frame(width: size, height: size)
                .overlay(
                    Image(systemName: item.glyph)
                        .font(.system(size: size * 0.50, weight: .medium))
                        .foregroundStyle(colors.fg)
                )
        }
    }

    /// ACP 图标始终使用浅色变体：瓦片背景固定为白色，深色模式下的浅色图形会因对比度过低而不可见。
    @MainActor @ViewBuilder
    private var acpGlyph: some View {
        let glyphSize = size * 0.68
        if let icon = item.agentIcon, let image = AgentIconCatalog.image(named: icon, dark: false) {
            Image(nsImage: image)
                .resizable()
                .interpolation(.high)
                .scaledToFit()
                .frame(width: glyphSize, height: glyphSize)
                .accessibilityHidden(true)
        } else {
            Image(systemName: "terminal")
                .font(.system(size: glyphSize * 0.72, weight: .semibold))
                .foregroundStyle(PGTheme.indigo)
                .frame(width: glyphSize, height: glyphSize)
                .accessibilityHidden(true)
        }
    }

    private var glyphColors: (fg: Color, bg: Color) {
        switch item.tone {
        case "violet": return (PGTheme.violet, PGTheme.violetSoft)
        case "blue": return (PGTheme.accent, PGTheme.runningSoft)
        case "teal": return (PGTheme.teal, PGTheme.teal.opacity(0.15))
        case "success": return (PGTheme.success, PGTheme.successSoft)
        case "cyan": return (PGTheme.cyan, PGTheme.cyanSoft)
        case "danger": return (PGTheme.danger, PGTheme.dangerSoft)
        default: return (PGTheme.softCaption, PGTheme.neutralSoft)
        }
    }
}

/// 类型徽标（ACP 靛蓝 / MCP 紫 / 文档灰）。
struct LibraryKindBadge: View {
    /// 资源类型，决定徽标文案、图标与配色。
    let kind: LibraryKind

    var body: some View {
        let style = colors
        HStack(spacing: 4) {
            Image(systemName: kind == .acp ? "cpu" : kind == .mcp ? "server.rack" : "scroll")
                .font(.system(size: 9, weight: .bold))
            Text(kind.label)
                .font(.system(size: 10.5, weight: .semibold))
                .lineLimit(1)
        }
        .foregroundStyle(style.fg)
        .padding(.horizontal, 7)
        .padding(.vertical, 2.8)
        .background(Capsule().fill(style.bg))
    }

    private var colors: (fg: Color, bg: Color) {
        switch kind {
        case .acp: return (PGTheme.indigo, PGTheme.indigo.opacity(0.13))
        case .mcp: return (PGTheme.violet, PGTheme.violetSoft)
        case .doc: return (PGTheme.muted, PGTheme.neutralSoft)
        }
    }
}

/// 「已接入」胶囊（成功色描边）。
struct LibraryInstalledPill: View {
    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: "checkmark")
                .font(.system(size: 9, weight: .bold))
            Text(PGI18n.t("connected"))
                .font(.system(size: 10.5, weight: .semibold))
                .lineLimit(1)
        }
        .foregroundStyle(PGTheme.success)
        .padding(.horizontal, 8)
        .frame(height: 24)
        .background(Capsule().fill(PGTheme.successSoft))
        .overlay(Capsule().strokeBorder(PGTheme.success.opacity(0.35), lineWidth: 1))
    }
}

/// 「检测中」胶囊：本机探测尚未完成时替代卡片操作按钮，避免误报构建动作。
struct LibraryDetectingBadge: View {
    var body: some View {
        HStack(spacing: 4) {
            ProgressView()
                .controlSize(.small)
                .scaleEffect(0.55)
                .frame(width: 11, height: 11)
            Text(PGI18n.t("detecting"))
                .font(.system(size: 10, weight: .semibold))
                .lineLimit(1)
        }
        .foregroundStyle(PGTheme.muted)
        .padding(.horizontal, 7)
        .padding(.vertical, 3.5)
        .background(Capsule().fill(PGTheme.neutralSoft))
        .accessibilityElement(children: .combine)
        .accessibilityLabel(PGI18n.t("detecting"))
    }
}

/// 轻底标签（对应原型 `.mini-tag-soft`）。
struct LibraryTagChip: View {
    /// 标签文案。
    let text: String

    var body: some View {
        Text(PGI18n.t(text))
            .font(.system(size: 10.5, weight: .medium))
            .foregroundStyle(PGTheme.softCaption)
            .lineLimit(1)
            .padding(.horizontal, 6)
            .padding(.vertical, 2.8)
            .background(RoundedRectangle(cornerRadius: 5, style: .continuous).fill(PGTheme.neutralSoft))
    }
}
