import Foundation
import PolyGateDomain

/// 从 `PolyGateCore` 资源 bundle 加载内置可信插件清单（离线可用）。
public enum BuiltinPluginCatalogLoader {
    /// 资源文件名（`Plugins/builtin.json`）。
    private static let resourceName = "builtin"
    /// 资源文件扩展名。
    private static let resourceExtension = "json"
    /// 资源子目录名。
    private static let resourceSubdirectory = "Plugins"

    /// 加载并校验内置插件目录；所有清单强制标记为 `builtin` 来源。
    /// - Returns: 通过结构校验的插件索引。
    /// - Throws: `PluginManagementError`（资源缺失或索引非法）。
    public static func load() throws -> PluginCatalogIndex {
        let bundle = Self.resolveResourceBundle()
        guard let url = bundle?.url(
            forResource: resourceName,
            withExtension: resourceExtension,
            subdirectory: resourceSubdirectory
        ) ?? bundle?.url(forResource: resourceName, withExtension: resourceExtension) else {
            throw PluginManagementError(
                code: .marketplaceInvalidIndex,
                message: "内置插件目录资源缺失：\(resourceSubdirectory)/\(resourceName).\(resourceExtension)"
            )
        }
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            throw PluginManagementError(
                code: .marketplaceInvalidIndex,
                message: "无法读取内置插件目录：\(error.localizedDescription)"
            )
        }
        let decoded: PluginCatalogIndex
        do {
            decoded = try JSONDecoder().decode(PluginCatalogIndex.self, from: data)
        } catch {
            throw PluginManagementError(
                code: .marketplaceInvalidIndex,
                message: "内置插件目录解码失败：\(error.localizedDescription)"
            )
        }
        let normalized = PluginCatalogIndex(
            schemaVersion: decoded.schemaVersion,
            generatedAt: decoded.generatedAt,
            plugins: decoded.plugins.map { manifest in
                var copy = manifest
                copy.source = .builtin
                return copy
            }
        )
        try PluginCatalogValidator.validate(normalized)
        return normalized
    }

    /// 以非陷阱方式定位 PolyGateCore 资源包；缺失时返回 `nil` 由调用方抛出稳定错误。
    private static func resolveResourceBundle() -> Bundle? {
        let bundleFileName = "PolyGate_PolyGateCore.bundle"
        let mainBundle = Bundle.main
        let tokenBundle = Bundle(for: BundleToken.self)
        let candidates: [URL?] = [
            mainBundle.resourceURL?.appendingPathComponent(bundleFileName),
            mainBundle.bundleURL.appendingPathComponent(bundleFileName),
            mainBundle.bundleURL.deletingLastPathComponent().appendingPathComponent(bundleFileName),
            tokenBundle.resourceURL?.appendingPathComponent(bundleFileName),
            tokenBundle.bundleURL.deletingLastPathComponent().appendingPathComponent(bundleFileName)
        ]
        for candidate in candidates.compactMap({ $0 }) {
            if let bundle = Bundle(url: candidate) {
                return bundle
            }
        }
        if let bundle = Bundle.allBundles.first(where: { $0.bundleURL.lastPathComponent == bundleFileName }) {
            return bundle
        }
        if let bundle = Bundle.allFrameworks.first(where: { $0.bundleURL.lastPathComponent == bundleFileName }) {
            return bundle
        }
        return nil
    }

    /// 资源包定位锚点类型。
    private final class BundleToken {}
}
