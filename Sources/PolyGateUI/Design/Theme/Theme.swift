import AppKit
import PolyGateDomain
import SwiftUI

/// 界面色板：Apple macOS 系统语义色，自动跟随系统深浅色。
enum PGTheme {
    private static func hex(_ hex: UInt32, alpha: CGFloat = 1) -> NSColor {
        NSColor(
            srgbRed: CGFloat((hex >> 16) & 0xFF) / 255.0,
            green: CGFloat((hex >> 8) & 0xFF) / 255.0,
            blue: CGFloat(hex & 0xFF) / 255.0,
            alpha: alpha
        )
    }

    /// 构造随系统深浅色自动切换的动态颜色。
    static func dynamic(light: NSColor, dark: NSColor) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let match = appearance.bestMatch(from: [.darkAqua, .aqua])
            return match == .darkAqua ? dark : light
        })
    }

    /// 以两个 0xRRGGBB 色值构造动态颜色。
    static func dynamic(light: UInt32, dark: UInt32) -> Color {
        dynamic(light: hex(light), dark: hex(dark))
    }

    /// 以 0xRRGGBB 色值与 0...1 透明度分别构造浅色/深色变体的动态色。
    static func tint(
        light lightHex: UInt32,
        alpha lightAlpha: CGFloat,
        dark darkHex: UInt32,
        alpha darkAlpha: CGFloat
    ) -> Color {
        dynamic(light: hex(lightHex, alpha: lightAlpha), dark: hex(darkHex, alpha: darkAlpha))
    }

    // MARK: - 基础表面

    /// 页面画布（窗口主内容底色）
    static let canvas = dynamic(light: hex(0xF5F5F7), dark: hex(0x1E1E20))
    /// 通用面板表面色。
    static let surface = dynamic(light: hex(0xFFFFFF), dark: hex(0x2A2A2D))
    /// 卡片底色。
    static let card = dynamic(light: hex(0xFFFFFF), dark: hex(0x2A2A2D))
    /// 浮起卡片底色。
    static let cardRaised = dynamic(light: hex(0xFFFFFF), dark: hex(0x323235))
    /// 发丝线（避免纯黑，使用带透明度的系统灰）
    static let border = tint(light: 0x3C3C43, alpha: 0.14, dark: 0xFFFFFF, alpha: 0.12)
    /// 强化的发丝线，用于需要更明显分隔的边界。
    static let borderStrong = tint(light: 0x3C3C43, alpha: 0.26, dark: 0xFFFFFF, alpha: 0.22)
    /// 主文字色。
    static let ink = dynamic(light: hex(0x1D1D1F), dark: hex(0xF5F5F7))
    /// 次级文字色，略浅于 `ink`。
    static let inkSoft = dynamic(light: hex(0x2C2C2E), dark: hex(0xE5E5EA))
    /// 弱化说明文字色。
    static let muted = dynamic(light: hex(0x616165), dark: hex(0xA9A9B2))
    /// 最弱的辅助文字色，用于分组标签等。
    static let faint = dynamic(light: hex(0x717177), dark: hex(0x8C8C95))
    /// 控件描边灰。
    static let edge = dynamic(light: hex(0xC7C7CC), dark: hex(0x48484A))
    /// 极浅的分隔线色。
    static let hairline = tint(light: 0x3C3C43, alpha: 0.12, dark: 0xFFFFFF, alpha: 0.07)

    // MARK: - 语义色

    /// 主强调色（系统蓝）。
    static let accent = dynamic(light: hex(0x007AFF), dark: hex(0x0A84FF))
    /// 靛紫色语义色。
    static let indigo = dynamic(light: hex(0x5856D6), dark: hex(0x5E5CE6))
    /// 紫罗兰语义色。
    static let violet = dynamic(light: hex(0xAF52DE), dark: hex(0xBF5AF2))
    /// 紫罗兰文字强调色（徽标文字）。
    static let violetInk = dynamic(light: hex(0x8944AB), dark: hex(0xDA8FFF))
    /// 青色语义色。
    static let cyan = dynamic(light: hex(0x32ADE6), dark: hex(0x64D2FF))
    /// 蓝绿色语义色。
    static let teal = dynamic(light: hex(0x30B0C7), dark: hex(0x40C8E0))
    /// 调用进行中的状态色。
    static let running = dynamic(light: hex(0x007AFF), dark: hex(0x0A84FF))
    /// 等待用户授权的状态色。
    static let waiting = dynamic(light: hex(0xFF9500), dark: hex(0xFF9F0A))
    /// 成功状态色。
    static let success = dynamic(light: hex(0x34C759), dark: hex(0x30D158))
    /// 失败/危险状态色。
    static let danger = dynamic(light: hex(0xFF3B30), dark: hex(0xFF453A))
    /// 顶栏与次级控件文字色。
    static let softCaption = dynamic(light: hex(0x4B4B50), dark: hex(0xA9A9B2))

    /// 语义色浅底（12% 系统色叠在卡片上，自动适配深浅色）
    static let runningSoft = tint(light: 0x007AFF, alpha: 0.12, dark: 0x0A84FF, alpha: 0.22)
    /// 等待态浅底。
    static let waitingSoft = tint(light: 0xFF9500, alpha: 0.13, dark: 0xFF9F0A, alpha: 0.22)
    /// 成功态浅底。
    static let successSoft = tint(light: 0x34C759, alpha: 0.14, dark: 0x30D158, alpha: 0.22)
    /// 失败/危险态浅底。
    static let dangerSoft = tint(light: 0xFF3B30, alpha: 0.12, dark: 0xFF453A, alpha: 0.22)
    /// 中性浅底，用于无状态强调的标签与按钮。
    static let neutralSoft = tint(light: 0x3C3C43, alpha: 0.06, dark: 0xFFFFFF, alpha: 0.09)
    /// 紫罗兰浅底。
    static let violetSoft = tint(light: 0xAF52DE, alpha: 0.13, dark: 0xBF5AF2, alpha: 0.24)
    /// 青色浅底。
    static let cyanSoft = tint(light: 0x32ADE6, alpha: 0.14, dark: 0x64D2FF, alpha: 0.22)
    /// 元信息区块背景色。
    static let metaBackground = dynamic(light: hex(0xF7F7F9), dark: hex(0x242426))
    /// 代码块背景色（深浅模板均为近黑）。
    static let codeBackground = dynamic(light: hex(0x1C1C1E), dark: hex(0x151517))
    /// 代码块文字色（深浅模板均为近白）。
    static let codeText = dynamic(light: hex(0xF2F2F7), dark: hex(0xE5E5EA))

    // MARK: - 拓扑工作台（与原型 workbench 色板对齐）

    /// 拓扑工作台画布底色。
    static let topoCanvas = dynamic(light: hex(0xFAFAFC), dark: hex(0x232429))
    /// 拓扑画布的网格点颜色。
    static let topoGridDot = tint(light: 0x3C3C43, alpha: 0.16, dark: 0xFFFFFF, alpha: 0.10)
    /// 拓扑节点/分组的主填充色。
    static let topoFill = tint(light: 0x767680, alpha: 0.12, dark: 0x787880, alpha: 0.30)
    /// 拓扑节点/分组的次级浅填充色。
    static let topoFill2 = tint(light: 0x767680, alpha: 0.075, dark: 0x787880, alpha: 0.14)
    /// 拓扑连线颜色。
    static let topoLine = tint(light: 0x3C3C43, alpha: 0.26, dark: 0xFFFFFF, alpha: 0.24)
    /// 拓扑节点的强化边框色。
    static let topoBorderStrong = tint(light: 0x3C3C43, alpha: 0.20, dark: 0xFFFFFF, alpha: 0.22)
    /// 拓扑强调色浅底。
    static let topoAccentSoft = tint(light: 0x007AFF, alpha: 0.11, dark: 0x0A84FF, alpha: 0.20)
    /// 拓扑强调色更浅的底色。
    static let topoAccentSoft2 = tint(light: 0x007AFF, alpha: 0.065, dark: 0x0A84FF, alpha: 0.11)
    /// 拓扑强调色描边。
    static let topoAccentLine = tint(light: 0x007AFF, alpha: 0.38, dark: 0x0A84FF, alpha: 0.48)
    /// 拓扑强调色文字。
    static let topoAccentInk = dynamic(light: hex(0x0062CC), dark: hex(0x5AB0FF))
    /// 拓扑运行态浅底。
    static let topoRunningSoft = tint(light: 0x007AFF, alpha: 0.11, dark: 0x0A84FF, alpha: 0.20)
    /// 拓扑运行态描边。
    static let topoRunningLine = tint(light: 0x007AFF, alpha: 0.34, dark: 0x0A84FF, alpha: 0.48)
    /// 拓扑运行态文字。
    static let topoRunningInk = dynamic(light: hex(0x0062CC), dark: hex(0x6BB8FF))
    /// 拓扑等待态浅底。
    static let topoWaitingSoft = tint(light: 0xFF9500, alpha: 0.14, dark: 0xFF9F0A, alpha: 0.19)
    /// 拓扑等待态描边。
    static let topoWaitingLine = tint(light: 0xFF9500, alpha: 0.42, dark: 0xFF9F0A, alpha: 0.44)
    /// 拓扑等待态文字。
    static let topoWaitingInk = dynamic(light: hex(0xB25000), dark: hex(0xFFB340))
    /// 拓扑成功态浅底。
    static let topoSuccessSoft = tint(light: 0x34C759, alpha: 0.15, dark: 0x30D158, alpha: 0.18)
    /// 拓扑成功态文字。
    static let topoSuccessInk = dynamic(light: hex(0x1E8E3E), dark: hex(0x5BE07A))
    /// 拓扑失败态浅底。
    static let topoDangerSoft = tint(light: 0xFF3B30, alpha: 0.14, dark: 0xFF453A, alpha: 0.20)
    /// 拓扑失败态描边。
    static let topoDangerLine = tint(light: 0xFF3B30, alpha: 0.36, dark: 0xFF453A, alpha: 0.46)
    /// 拓扑失败态文字。
    static let topoDangerInk = dynamic(light: hex(0xD70015), dark: hex(0xFF7A70))
    /// 拓扑节点的极轻阴影色。
    static let topoShadowXS = dynamic(light: hex(0x000000, alpha: 0.05), dark: hex(0x000000, alpha: 0.30))
    /// 拓扑节点的悬停阴影色。
    static let topoShadowHover = dynamic(light: hex(0x000000, alpha: 0.08), dark: hex(0x000000, alpha: 0.35))

    /// 侧边栏主文字色。
    static let sidebarText = ink
    /// 侧边栏弱化文字色。
    static let sidebarMuted = muted
    /// 侧边栏分隔线色。
    static let sidebarBorder = hairline

    // MARK: - 渐变（仅用于品牌标识与极克制的层次）

    /// 强调色纵向渐变（品牌按钮、选中态）。
    static let accentGradient = LinearGradient(
        colors: [Color(nsColor: hex(0x2B93FF)), Color(nsColor: hex(0x0071E3))],
        startPoint: .top,
        endPoint: .bottom
    )
    /// 品牌标识渐变（蓝到靛紫）。
    static let brandGradient = LinearGradient(
        colors: [Color(nsColor: hex(0x4DA3FF)), Color(nsColor: hex(0x007AFF)), Color(nsColor: hex(0x5856D6))],
        startPoint: .topLeading,
        endPoint: .bottomTrailing
    )
}

/// 统一的动效曲线，保证全应用过渡手感一致。
enum PGMotion {
    /// 悬停 / 按下等即时反馈
    static let quick = Animation.easeOut(duration: 0.14)
    /// 常规界面切换
    static let standard = Animation.spring(response: 0.34, dampingFraction: 0.86)
    /// 弹层、检查器、提示等柔性过渡
    static let panel = Animation.spring(response: 0.38, dampingFraction: 0.88)
    /// 轻快弹跳（badge、toast 等）
    static let bouncy = Animation.spring(response: 0.42, dampingFraction: 0.74)
    /// 纯淡入淡出
    static let fade = Animation.easeInOut(duration: 0.2)
}

