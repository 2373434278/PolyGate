import Foundation

/// 插件清单来源标记：内置可信清单或远端已验签市场索引。
public enum PluginSource: String, Codable, Sendable, Equatable {
    /// 随应用内置的离线清单。
    case builtin
    /// 来自已验签远端市场索引。
    case marketplace
}

/// 插件分发方式（当前仅支持 npm 精确版本）。
public struct PluginDistribution: Codable, Sendable, Equatable {
    /// 分发类型。
    public enum Kind: String, Codable, Sendable, Equatable {
        /// npm 包精确版本。
        case npm
    }

    /// 分发类型；只接受 `npm`。
    public let kind: Kind
    /// npm 包名（例如 `@example/polygate-plugin-foo`）。
    public let package: String
    /// 精确语义化版本号（禁止范围/标签）。
    public let version: String

    /// 创建分发描述。
    public init(kind: Kind, package: String, version: String) {
        self.kind = kind
        self.package = package
        self.version = version
    }
}

/// 插件清单 schema v1。
public struct PluginManifest: Codable, Sendable, Equatable, Identifiable {
    /// 清单 schema 版本；当前仅支持 1。
    public let schemaVersion: Int
    /// 插件唯一 id（小写 kebab/点号；同时用作目录名与 `AgentConfig.libraryId`）。
    public let id: String
    /// 展示名称。
    public let name: String
    /// 一句话摘要。
    public let summary: String
    /// 作者列表。
    public let authors: [String]
    /// 标签列表。
    public let tags: [String]
    /// 图标 id（对应 `AgentIconCatalog`）；nil 使用默认图标。
    public let icon: String?
    /// 许可证标识。
    public let license: String
    /// 项目主页（必须为 HTTPS）。
    public let homepage: URL?
    /// 源码仓库（必须为 HTTPS）。
    public let repo: URL?
    /// npm 分发信息。
    public let distribution: PluginDistribution
    /// 相对插件根目录的入口脚本路径。
    public let entry: String
    /// 传给入口脚本的固定参数（按 argv 逐项传入，不经 shell）。
    public let args: [String]
    /// 运行时版本约束（例如 `>=1.5.0 <2.0.0`）。
    public let runtimeRequirement: String
    /// 清单来源标记；解码时忽略 JSON 内容并恒为 `.marketplace`，内置清单由 `BuiltinPluginCatalogLoader`
    /// 解码后显式置为 `.builtin`，防止不可信 payload 自行声明可信来源。
    public var source: PluginSource

    /// 创建插件清单。
    public init(
        schemaVersion: Int = 1,
        id: String,
        name: String,
        summary: String,
        authors: [String] = [],
        tags: [String] = [],
        icon: String? = nil,
        license: String = "",
        homepage: URL? = nil,
        repo: URL? = nil,
        distribution: PluginDistribution,
        entry: String,
        args: [String] = [],
        runtimeRequirement: String,
        source: PluginSource = .marketplace
    ) {
        self.schemaVersion = schemaVersion
        self.id = id
        self.name = name
        self.summary = summary
        self.authors = authors
        self.tags = tags
        self.icon = icon
        self.license = license
        self.homepage = homepage
        self.repo = repo
        self.distribution = distribution
        self.entry = entry
        self.args = args
        self.runtimeRequirement = runtimeRequirement
        self.source = source
    }

    /// JSON 编解码字段。
    private enum CodingKeys: String, CodingKey {
        case schemaVersion, id, name, summary, authors, tags, icon, license
        case homepage, repo, distribution, entry, args, runtimeRequirement, source
    }

    /// 容错解码：缺失的列表/可选字段回退默认值，非法值交由 `PluginManifestValidator` 拒绝。
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.schemaVersion = try container.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? 1
        self.id = try container.decode(String.self, forKey: .id)
        self.name = try container.decode(String.self, forKey: .name)
        self.summary = try container.decodeIfPresent(String.self, forKey: .summary) ?? ""
        self.authors = try container.decodeIfPresent([String].self, forKey: .authors) ?? []
        self.tags = try container.decodeIfPresent([String].self, forKey: .tags) ?? []
        self.icon = try container.decodeIfPresent(String.self, forKey: .icon)
        self.license = try container.decodeIfPresent(String.self, forKey: .license) ?? ""
        self.homepage = try Self.decodeOptionalURL(from: container, forKey: .homepage)
        self.repo = try Self.decodeOptionalURL(from: container, forKey: .repo)
        self.distribution = try container.decode(PluginDistribution.self, forKey: .distribution)
        self.entry = try container.decode(String.self, forKey: .entry)
        self.args = try container.decodeIfPresent([String].self, forKey: .args) ?? []
        self.runtimeRequirement = try container.decode(String.self, forKey: .runtimeRequirement)
        // 来源由加载方显式赋值（内置加载器覆盖为 .builtin），绝不信任清单 payload 自称的来源。
        self.source = .marketplace
    }

    /// 容错解码可选 URL：空字符串或仅空白视为未提供，非空字符串交给 `URL(string:)`；
    /// 无法解析时回退 nil，避免单个空/坏 URL 字段导致整个市场索引解码失败。
    private static func decodeOptionalURL(
        from container: KeyedDecodingContainer<CodingKeys>,
        forKey key: CodingKeys
    ) throws -> URL? {
        guard let raw = try container.decodeIfPresent(String.self, forKey: key) else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return URL(string: trimmed)
    }

    /// 分发版本的便捷访问器（等价于 `distribution.version`）。
    public var version: String { distribution.version }

    /// npm 包名的便捷访问器（等价于 `distribution.package`）。
    public var packageName: String { distribution.package }
}
