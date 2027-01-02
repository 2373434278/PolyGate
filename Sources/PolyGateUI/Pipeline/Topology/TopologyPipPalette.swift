import AppKit
import SwiftUI

/// 顶栏小窗拓扑图的颜色与透明度映射，集中复用 `PGTheme` 语义色。
enum TopologyPipPalette {
    /// 调用者颜色调色板，按首次出现顺序循环使用（与原型 `--tp-c1..c10` 对齐）。
    static let callerColors: [Color] = [
        PGTheme.dynamic(light: 0x007AFF, dark: 0x5AB0FF),
        PGTheme.dynamic(light: 0xFF9500, dark: 0xFFB340),
        PGTheme.dynamic(light: 0x5E5CE6, dark: 0xA5A4FF),
        PGTheme.dynamic(light: 0x00A6A6, dark: 0x3FD0D0),
        PGTheme.dynamic(light: 0xE64980, dark: 0xFF7AA8),
        PGTheme.dynamic(light: 0x2F9E44, dark: 0x5BE584),
        PGTheme.dynamic(light: 0xB15CE6, dark: 0xD68FFF),
        PGTheme.dynamic(light: 0xC2410C, dark: 0xFF8A5C),
        PGTheme.dynamic(light: 0x0EA5E9, dark: 0x7CD8FF),
        PGTheme.dynamic(light: 0x7A8B00, dark: 0xC8D64A),
    ]

    /// 返回调用者调色板颜色；越界（含负数）时循环。
    static func callerColor(_ index: Int) -> Color {
        let count = callerColors.count
        let normalized = ((index % count) + count) % count
        return callerColors[normalized]
    }

    /// Agent 连线调色板，前 10 色与调用者调色板一致，并补充 8 个独立色相。
    static let agentColors: [Color] = callerColors + [
        PGTheme.dynamic(light: 0xD946EF, dark: 0xF0ABFC),
        PGTheme.dynamic(light: 0x0D9488, dark: 0x5EEAD4),
        PGTheme.dynamic(light: 0xB91C1C, dark: 0xFCA5A5),
        PGTheme.dynamic(light: 0x4D7C0F, dark: 0xBEF264),
        PGTheme.dynamic(light: 0x0369A1, dark: 0x7DD3FC),
        PGTheme.dynamic(light: 0x9333EA, dark: 0xD8B4FE),
        PGTheme.dynamic(light: 0xDB2777, dark: 0xF9A8D4),
        PGTheme.dynamic(light: 0x0891B2, dark: 0x67E8F9),
    ]

    /// 缓存越界生成的颜色，避免 Canvas 每帧重复分配动态 `NSColor`。
    private static let generatedColorLock = NSLock()
    /// 由 `generatedColorLock` 保护的越界色缓存。
    nonisolated(unsafe) private static var generatedAgentColors: [Int: Color] = [:]

    /// 返回 Agent 连线颜色；超出静态色表后按黄金角生成新的色相，并为浅色/深色主题分别校准时明度。
    static func agentColor(_ index: Int) -> Color {
        if index >= 0, index < agentColors.count {
            return agentColors[index]
        }
        let normalizedIndex = max(index, 0)
        generatedColorLock.lock()
        if let cached = generatedAgentColors[normalizedIndex] {
            generatedColorLock.unlock()
            return cached
        }
        generatedColorLock.unlock()
        let hue = CGFloat(
            (Double(normalizedIndex) * 0.618033988749895)
                .truncatingRemainder(dividingBy: 1)
        )
        let color = PGTheme.dynamic(
            light: NSColor(hue: hue, saturation: 0.68, brightness: 0.72, alpha: 1),
            dark: NSColor(hue: hue, saturation: 0.62, brightness: 0.92, alpha: 1)
        )
        generatedColorLock.lock()
        generatedAgentColors[normalizedIndex] = color
        generatedColorLock.unlock()
        return color
    }

    /// 状态点颜色：进行中为成功绿、等待为橙、失败为红、其余为弱灰。
    static func statusColor(_ edgeClass: TopologyPipModel.EdgeClass) -> Color {
        switch edgeClass {
        case .running: PGTheme.success
        case .waiting: PGTheme.waiting
        case .failed: PGTheme.danger
        case .rest: PGTheme.faint
        }
    }

    /// 状态文字颜色：使用拓扑语义文字色，保证浅色/深色主题对比度。
    static func statusInk(_ edgeClass: TopologyPipModel.EdgeClass) -> Color {
        switch edgeClass {
        case .running: PGTheme.topoSuccessInk
        case .waiting: PGTheme.topoWaitingInk
        case .failed: PGTheme.topoDangerInk
        case .rest: PGTheme.muted
        }
    }

    /// 连线不透明度：进行中 0.95、等待 0.86、失败 0.5、其余 0.66。
    static func edgeOpacity(_ edgeClass: TopologyPipModel.EdgeClass) -> Double {
        switch edgeClass {
        case .running: 0.95
        case .waiting: 0.86
        case .failed: 0.5
        case .rest: 0.66
        }
    }

    /// 连线虚线样式：按路由状态区分流动、失败与空闲节奏。
    static func edgeDash(_ edgeClass: TopologyPipModel.EdgeClass) -> [CGFloat] {
        switch edgeClass {
        case .running, .waiting:
            [1.6, 4.4]
        case .failed:
            [1.6, 3.8]
        case .rest:
            [3, 5]
        }
    }

    /// 空态骨架连线虚线样式。
    static func ghostDash() -> [CGFloat] {
        [3, 5]
    }
}
