import Foundation

/// 插件市场索引（内置或已验签远端 payload）的结构校验。
public enum PluginCatalogValidator {
    /// 当前支持的索引 schema 版本。
    public static let supportedSchemaVersion = 1

    /// 校验索引结构：schema 版本、生成时间、插件 id 唯一性与每个清单的合法性。
    /// - Parameter index: 待校验索引。
    /// - Throws:
    ///   - `PluginManagementError(.marketplaceInvalidIndex, ...)`：索引本身非法或 id 重复。
    ///   - `PluginManagementError(.pluginInvalidManifest, ...)`：某个清单非法。
    public static func validate(_ index: PluginCatalogIndex) throws {
        guard index.schemaVersion == supportedSchemaVersion else {
            throw PluginManagementError(
                code: .marketplaceInvalidIndex,
                message: "不支持的索引 schemaVersion：\(index.schemaVersion)"
            )
        }
        guard Self.parseTimestamp(index.generatedAt) != nil else {
            throw PluginManagementError(
                code: .marketplaceInvalidIndex,
                message: "索引 generatedAt 不是 ISO-8601 时间：\(index.generatedAt)"
            )
        }
        var seen = Set<String>()
        for manifest in index.plugins {
            try PluginManifestValidator.validate(manifest)
            guard seen.insert(manifest.id).inserted else {
                throw PluginManagementError(
                    code: .marketplaceInvalidIndex,
                    message: "索引包含重复插件 id：\(manifest.id)"
                )
            }
        }
    }

    /// 带小数秒 ISO-8601 解析器；仅配置一次后只读，`date(from:)` 线程安全，静态复用避免热路径重复构造。
    nonisolated(unsafe) private static let fractionalFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    /// 整秒 ISO-8601 解析器；静态复用理由同上。
    nonisolated(unsafe) private static let plainFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter
    }()

    /// 解析 ISO-8601 时间戳；同时接受整秒（`2026-01-01T00:00:00Z`）与带小数秒（JS `toISOString()`）格式。
    /// - Parameter raw: 待解析字符串。
    /// - Returns: 解析后的日期；格式非法时返回 `nil`。
    public static func parseTimestamp(_ raw: String) -> Date? {
        if let date = Self.fractionalFormatter.date(from: raw) { return date }
        return Self.plainFormatter.date(from: raw)
    }
}

