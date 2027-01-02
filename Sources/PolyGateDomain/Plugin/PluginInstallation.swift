import Foundation

/// 已安装插件的持久化元数据（`plugins/state.json` 与插件目录内标记文件共用）。
public struct PluginInstallation: Codable, Sendable, Equatable, Identifiable {
    /// 插件 id（即 `PluginManifest.id`）。
    public let pluginID: String
    /// 已安装的插件版本号。
    public let version: String
    /// 允许的清单摘要（SHA-256 十六进制小写），用于启动前完整性校验。
    public let manifestDigest: String
    /// 相对插件版本目录的入口脚本路径。
    public let entryRelativePath: String
    /// 插件声明的运行时版本约束原文。
    public let requiredRuntimeRange: String
    /// 安装完成时间（整秒精度，确保 ISO-8601 持久化往返后仍可精确比较）。
    public let installedAt: Date
    /// 清单来源。
    public let source: PluginSource

    /// `Identifiable` 的 id 即插件 id。
    public var id: String { pluginID }

    /// 创建已安装插件元数据。
    /// - Parameters:
    ///   - pluginID: 插件 id。
    ///   - version: 已安装版本。
    ///   - manifestDigest: 清单摘要。
    ///   - entryRelativePath: 入口脚本相对路径。
    ///   - requiredRuntimeRange: 运行时版本约束。
    ///   - installedAt: 安装时间。
    ///   - source: 清单来源。
    public init(
        pluginID: String,
        version: String,
        manifestDigest: String,
        entryRelativePath: String,
        requiredRuntimeRange: String,
        installedAt: Date,
        source: PluginSource
    ) {
        self.pluginID = pluginID
        self.version = version
        self.manifestDigest = manifestDigest
        self.entryRelativePath = entryRelativePath
        self.requiredRuntimeRange = requiredRuntimeRange
        // 整秒精度由构造器强制，确保与 ISO-8601 持久化往返后仍可精确比较。
        self.installedAt = Date(timeIntervalSince1970: installedAt.timeIntervalSince1970.rounded(.down))
        self.source = source
    }

    private enum CodingKeys: String, CodingKey {
        case pluginID, version, manifestDigest, entryRelativePath, requiredRuntimeRange, installedAt, source
    }

    /// 容错解码：`pluginID`/`version`/`manifestDigest`/`entryRelativePath`/`installedAt` 必填（类型错误视为损坏），
    /// `requiredRuntimeRange` 缺失回退空串，`source` 缺失或非法回退 `.marketplace`。
    /// 后续新增字段必须使用 `decodeIfPresent` 回退默认值，避免旧版本写入的状态与标记文件在字段演进后整体解码失败。
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            pluginID: try container.decode(String.self, forKey: .pluginID),
            version: try container.decode(String.self, forKey: .version),
            manifestDigest: try container.decode(String.self, forKey: .manifestDigest),
            entryRelativePath: try container.decode(String.self, forKey: .entryRelativePath),
            requiredRuntimeRange: try container.decodeIfPresent(String.self, forKey: .requiredRuntimeRange) ?? "",
            installedAt: try container.decode(Date.self, forKey: .installedAt),
            source: (try? container.decode(PluginSource.self, forKey: .source)) ?? .marketplace
        )
    }

    /// 入口相对路径是否安全。
    public var hasSafeEntryPath: Bool {
        ManagedRelativePath.isSafe(entryRelativePath)
    }
}
