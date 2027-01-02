import AppKit
import SwiftUI

/// 图标目录中的一个可选项，`id` 同时对应打包资源文件名。
struct AgentIconOption: Identifiable, Hashable {
    /// 资源文件名（不含扩展名），例如 `claude-color`。
    let id: String
    /// 展示给用户的名称。
    let title: String
}

/// 常用 Agent 图标目录；图片来自 Lobe Icons（MIT），按系统深浅色加载对应变体。
@MainActor
enum AgentIconCatalog {
    /// 可选的常用 Agent 图标列表，顺序即界面展示顺序。
    static let options: [AgentIconOption] = [
        AgentIconOption(id: "claude-color", title: "Claude"),
        AgentIconOption(id: "claudecode-color", title: "Claude Code"),
        AgentIconOption(id: "codex-color", title: "Codex"),
        AgentIconOption(id: "gemini-color", title: "Gemini"),
        AgentIconOption(id: "geminicli-color", title: "Gemini CLI"),
        AgentIconOption(id: "cursor", title: "Cursor"),
        AgentIconOption(id: "githubcopilot", title: "GitHub Copilot"),
        AgentIconOption(id: "opencode", title: "OpenCode"),
        AgentIconOption(id: "cline", title: "Cline"),
        AgentIconOption(id: "windsurf", title: "Windsurf"),
        AgentIconOption(id: "roocode", title: "Roo Code"),
        AgentIconOption(id: "qwen-color", title: "Qwen"),
        AgentIconOption(id: "deepseek-color", title: "DeepSeek"),
        AgentIconOption(id: "kimi-color", title: "Kimi"),
        AgentIconOption(id: "zhipu-color", title: "Zhipu GLM"),
        AgentIconOption(id: "minimax-color", title: "MiniMax"),
        AgentIconOption(id: "grok", title: "Grok"),
        AgentIconOption(id: "mistral-color", title: "Mistral"),
        AgentIconOption(id: "goose", title: "Goose"),
        AgentIconOption(id: "amp-color", title: "Amp"),
        AgentIconOption(id: "trae-color", title: "Trae"),
        AgentIconOption(id: "qoder-color", title: "Qoder")
    ]

    /// 已加载图片的成功缓存，键为 `id-light` / `id-dark`。
    private static var imageCache: [String: NSImage] = [:]
    /// 已确认资源缺失的键，避免重复访问文件系统。
    private static var missingKeys: Set<String> = []

    /// 返回图标 id 对应的展示名称；`nil` 或未知 id 返回 `nil`。
    static func title(for id: String?) -> String? {
        guard let id else { return nil }
        return options.first { $0.id == id }?.title
    }

    /// 按深浅色变体加载指定 id 的图标图片，结果会缓存；目录之外的 id 直接返回 `nil`。
    /// - Parameters:
    ///   - id: 图标资源标识（见 `options`）。
    ///   - dark: 为 `true` 时优先使用 `dark` 变体，缺失时回退 `light` 变体；否则只使用 `light` 变体。
    /// - Returns: 加载到的图片；资源缺失时返回 `nil`（缺失结果也会被记忆）。
    static func image(named id: String, dark: Bool) -> NSImage? {
        guard isSupportedIconID(id) else { return nil }
        let cacheKey = "\(id)-\(dark ? "dark" : "light")"
        if let cached = imageCache[cacheKey] { return cached }
        if missingKeys.contains(cacheKey) { return nil }
        var loaded = loadImage(named: id, dark: dark)
        if loaded == nil, dark {
            let lightKey = "\(id)-light"
            if let lightImage = imageCache[lightKey] {
                loaded = lightImage
            } else if let lightImage = loadImage(named: id, dark: false) {
                imageCache[lightKey] = lightImage
                loaded = lightImage
            } else {
                missingKeys.insert(lightKey)
            }
        }
        guard let image = loaded else {
            missingKeys.insert(cacheKey)
            return nil
        }
        imageCache[cacheKey] = image
        return image
    }

    /// 仅允许加载目录中登记的图标标识，防止配置中的任意字符串进入文件路径或缓存。
    private static func isSupportedIconID(_ id: String) -> Bool {
        options.contains { $0.id == id }
    }

    private static func loadImage(named id: String, dark: Bool) -> NSImage? {
        let variant = dark ? "dark" : "light"
        let bundle = PGResourceBundle.bundle
        guard let resourceURL = bundle.resourceURL else { return nil }
        let candidates = [
            resourceURL.appendingPathComponent("AgentIcons/\(variant)/\(id).png"),
            resourceURL.appendingPathComponent("Resources/AgentIcons/\(variant)/\(id).png"),
            resourceURL.appendingPathComponent("\(variant)/\(id).png"),
            bundle.url(forResource: id, withExtension: "png", subdirectory: "AgentIcons/\(variant)"),
            bundle.url(forResource: id, withExtension: "png", subdirectory: "Resources/AgentIcons/\(variant)")
        ]
        for candidate in candidates.compactMap({ $0 }) where FileManager.default.fileExists(atPath: candidate.path) {
            if let image = NSImage(contentsOf: candidate) {
                image.isTemplate = false
                return image
            }
        }
        return nil
    }
}

/// 通用图标回退：未选图标或资源缺失时使用 SF Symbol。
struct AgentIconView: View {
    /// 图标资源标识；为 `nil` 时直接显示回退符号。
    let icon: String?
    /// 资源缺失或未选图标时使用的 SF Symbol 名称。
    var fallbackSymbol: String = "cpu"
    /// 回退符号的颜色。
    var fallbackTint: Color = PGTheme.accent
    /// 图标边长（点）。
    var size: CGFloat = 24

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        if let icon, let image = AgentIconCatalog.image(named: icon, dark: colorScheme == .dark) {
            Image(nsImage: image)
                .resizable()
                .interpolation(.high)
                .scaledToFit()
                .frame(width: size, height: size)
                .accessibilityHidden(true)
        } else {
            Image(systemName: fallbackSymbol)
                .font(.system(size: size * 0.72, weight: .semibold))
                .foregroundStyle(fallbackTint)
                .frame(width: size, height: size)
                .accessibilityHidden(true)
        }
    }
}

/// Agent 列表/卡片使用的圆角图标底板。
struct AgentIconTile: View {
    /// 图标资源标识；`nil` 时内部使用 `cpu` 回退符号。
    let icon: String?
    /// 底板与图标的主色。
    let accent: Color
    /// 圆角底板的边长（点），图标按比例缩放。
    var size: CGFloat = 42

    var body: some View {
        let radius = size * 0.262
        RoundedRectangle(cornerRadius: radius, style: .continuous)
            .fill(accent.opacity(0.08))
            .frame(width: size, height: size)
            .overlay(
                AgentIconView(
                    icon: icon,
                    fallbackSymbol: "cpu",
                    fallbackTint: accent,
                    size: size * 0.48
                )
            )
            .overlay(
                RoundedRectangle(cornerRadius: radius, style: .continuous)
                    .strokeBorder(accent.opacity(0.19), lineWidth: 1)
            )
    }
}
