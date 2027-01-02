import Foundation
import PolyGateCore

// MARK: - 基础类型

/// 资源类型（对应原型 `KIND_META`）。
public enum LibraryKind: String, Codable, Sendable {
    /// 资源种类：`acp` 智能体、`mcp` 服务、`doc` 官方文档。
    case acp, mcp, doc

    /// 界面徽标文案。
    public var label: String {
        switch self {
        case .acp: return PGI18n.t("ACP 智能体")
        case .mcp: return PGI18n.t("MCP 服务")
        case .doc: return PGI18n.t("官方文档")
        }
    }

    /// 搜索时附带的类型关键词（与原型 `searchText` 的 kindWords 一致）。
    var searchWords: String {
        switch self {
        case .acp: return "ACP 智能体 agent"
        case .mcp: return "MCP 服务 mcp server 工具"
        case .doc: return "官方文档 文档 docs 规范"
        }
    }
}

/// 资源分类筛选（对应原型 `CAT_ORDER` / `CAT_META`）。
public enum LibraryCategory: String, CaseIterable, Sendable, Identifiable {
    /// 筛选分类：`all` 全部、`acp` 智能体、`mcp` 服务、`plugins` 插件市场、`doc` 官方文档、`installed` 已接入。
    case all, acp, mcp, plugins, doc, installed

    /// 分类的稳定标识（即 `rawValue`），用于 SwiftUI 列表身份。
    public var id: String { rawValue }

    /// 原型筛选条的顺序：全部 → ACP → MCP → 插件市场 → 文档 → 已接入（与 `allCases` 声明顺序一致）。
    public static let displayOrder: [LibraryCategory] = allCases

    /// 界面筛选条文案，随当前界面语言变化。
    public var label: String {
        switch self {
        case .all: return PGI18n.t("全部")
        case .installed: return PGI18n.t("已接入")
        case .acp: return PGI18n.t("ACP 智能体")
        case .mcp: return PGI18n.t("MCP 服务")
        case .plugins: return PGI18n.t("plugin_market")
        case .doc: return PGI18n.t("官方文档")
        }
    }
}

/// 分类计数（对应原型 `computeCounts`；`total` 即原型的 `all`）。
public struct LibraryCounts: Equatable, Sendable {
    /// 目录条目总数（不会因当前搜索或分类筛选而变化）。
    public var total: Int
    /// 类型为 `acp` 的条目数。
    public var acp: Int
    /// 类型为 `mcp` 的条目数。
    public var mcp: Int
    /// 类型为 `doc` 的条目数。
    public var doc: Int
    /// 已接入条目数（按 `LibraryStore.isInstalled` 口径统计）。
    public var installed: Int
    /// 插件市场可用插件数（内置清单 + 已验签市场索引）。
    public var plugins: Int

    /// 创建分类计数快照；未指定的分类默认为 0。
    public init(total: Int = 0, acp: Int = 0, mcp: Int = 0, doc: Int = 0, installed: Int = 0, plugins: Int = 0) {
        self.total = total
        self.acp = acp
        self.mcp = mcp
        self.doc = doc
        self.installed = installed
        self.plugins = plugins
    }

    /// 按筛选分类读取对应计数；`all` 返回 `total`，`installed` 返回 `installed`。
    public subscript(category: LibraryCategory) -> Int {
        switch category {
        case .all: return total
        case .installed: return installed
        case .acp: return acp
        case .mcp: return mcp
        case .plugins: return plugins
        case .doc: return doc
        }
    }
}

/// 详情页「来源与链接」中的一行。
public struct LibraryLink: Identifiable, Sendable, Equatable {
    /// 链接身份：URL（`links` 已按 URL 去重，同一 URL 不会重复出现）。
    public var id: String { url }
    /// 链接显示名称（例如“上游仓库”“官方网站”）。
    public var label: String
    /// 链接副标题，通常为去掉协议头与末尾斜杠的 URL。
    public var subtitle: String
    /// 打开或复制时使用的完整 URL 字符串。
    public var url: String

    /// 创建详情页的一条来源链接。
    public init(label: String, subtitle: String, url: String) {
        self.label = label
        self.subtitle = subtitle
        self.url = url
    }
}

/// 详情页事实项（版本、许可、分发……）。
public struct LibraryFact: Identifiable, Sendable, Equatable {
    /// 事实项身份：复用 `label`，因此同一详情页内标签应唯一。
    public var id: String { label }
    /// 事实项名称（例如“版本”“许可”“传输”）。
    public var label: String
    /// 事实项展示值；允许为空字符串，由调用方按上下文展示。
    public var value: String

    /// 创建详情页的一条事实项。
    public init(label: String, value: String) {
        self.label = label
        self.value = value
    }
}

// MARK: - 资源条目

/// 联网资源库条目（对应原型 `CATALOG` 中每一项）。
public struct LibraryItem: Identifiable, Sendable, Equatable {
    /// 目录内唯一且稳定的条目 id；同时用于在线源映射与本机安装状态查询。
    public var id: String
    /// 条目展示名称。
    public var name: String
    /// 维护方 / 作者（原型 `authors`）。
    public var authors: [String]
    /// 文档发布方（仅 `doc`）。
    public var publisher: String?
    /// 简介（原型 `desc`）。
    public var summary: String
    /// 资源类型，决定卡片与详情页展示及安装/接入方式。
    public var kind: LibraryKind
    /// 供搜索与详情页展示的标签列表。
    public var tags: [String]
    /// 当前版本号（建议不带 `v` 前缀）；`doc` 类型通常为空字符串。在线同步可覆盖该值。
    public var version: String
    /// 文档类无版本时的元信息前缀（原型 `metaLabel`）。
    public var metaLabel: String
    /// 元信息后缀，通常为许可或分发方式（例如“Apache-2.0”“远程 HTTP”“无需安装”）。
    public var metaTail: String
    /// 文档类原始链接（原型 `url`）。
    public var url: String?
    /// 上游仓库链接；用于详情页“上游仓库”与搜索文本。
    public var repo: String?
    /// 官方网站或文档链接；用于 ACP 详情页链接与搜索文本。
    public var website: String?
    /// `website` 在链接列表中的自定义标签；`nil` 时使用“官方网站”。
    public var websiteLabel: String?
    /// 来源注册表 / 文档站（原型 `source`）。
    public var source: String
    /// 是否进入推荐位；决定 `LibraryStore.heroPicks` 是否包含该条目。
    public var heroPick: Bool
    /// 推荐位卡片上的短标题；非推荐条目可为 `nil`。
    public var heroKicker: String?
    /// 许可简称，用于搜索文本。
    public var licenseLabel: String
    /// 许可详情文案，用于 ACP 详情页的“许可”事实项。
    public var licenseFact: String
    /// 分发方式文案，用于 ACP 详情页的“分发”事实项与搜索文本。
    public var distLabel: String
    /// 安装前提示；ACP 代码井会将其作为 `#` 注释置于 `installCommand` 之前。
    public var installHint: String
    /// ACP 安装命令；`nil` 时不生成命令代码井。在线同步可覆盖该值。
    public var installCommand: String?
    /// 补充说明；同时作为在线同步时 npm 包版本与 Docker 镜像标签替换的文本来源。
    public var note: String
    /// 预置 Agent 登记的固定 UUID；命中该 id 的登记优先于 `libraryId` 匹配，移除接入时也会改为停用而非删除。
    public var seedAgentId: String?
    /// 接入 Agents 时建议的显示名；`nil` 时使用 `name`。
    public var agentName: String?
    /// 预置/建议的启动命令文本；含 `npx` 的条目在线同步时会在该文本约束下更新 `agentArgs`。
    public var agentCommand: String?
    /// 默认启动参数；探测到本机适配器时可能由 `systemLaunchArguments` 覆盖，在线同步可更新。
    public var agentArgs: [String]
    /// Agents 列表中使用的图标 id；`nil` 时使用默认图标。
    public var agentIcon: String?
    /// MCP 传输方式文案（例如“远程 HTTP”“本地 stdio”）。
    public var transportLabel: String
    /// MCP 接入渠道文案（例如“npx”“远程 HTTP”）。
    public var installLabel: String
    /// MCP 认证方式文案（例如“OAuth 授权”“Bearer Token / OAuth”）。
    public var authLabel: String
    /// SF Symbol 名称（对应原型 glyph id）。
    public var glyph: String
    /// 图标色调（对应原型 `tone-*`）。
    public var tone: String
    /// MCP 接入配置 JSON（已按原型 `JSON.stringify(config, null, 2)` 格式化）。
    public var mcpConfigJSON: String?

    /// 创建目录条目；除 `id`、`name`、`authors`、`summary`、`kind`、`tags`、`source` 外的字段均有默认值。
    ///
    /// - Parameters:
    ///   - id: 目录内唯一 id，用于在线源、安装状态与 `libraryId` 关联。
    ///   - name: 展示名称。
    ///   - authors: 维护方或作者列表。
    ///   - publisher: 文档发布方；默认 `nil`。
    ///   - summary: 简介文本。
    ///   - kind: 资源类型。
    ///   - tags: 标签列表。
    ///   - version: 版本号；默认空字符串。
    ///   - metaLabel: 文档元信息前缀；默认空字符串。
    ///   - metaTail: 元信息后缀；默认空字符串。
    ///   - url: 文档原始链接；默认 `nil`。
    ///   - repo: 上游仓库链接；默认 `nil`。
    ///   - website: 官方网站链接；默认 `nil`。
    ///   - websiteLabel: 官网链接标签；默认 `nil`。
    ///   - source: 来源注册表或文档站。
    ///   - heroPick: 是否进入推荐位；默认 `false`。
    ///   - heroKicker: 推荐位短标题；默认 `nil`。
    ///   - licenseLabel: 许可简称；默认空字符串。
    ///   - licenseFact: 许可详情文案；默认空字符串。
    ///   - distLabel: 分发方式文案；默认空字符串。
    ///   - installHint: 安装提示；默认空字符串。
    ///   - installCommand: ACP 安装命令；默认 `nil`。
    ///   - note: 补充说明；默认空字符串。
    ///   - seedAgentId: 预置 Agent 的固定 UUID；默认 `nil`。
    ///   - agentName: 接入时的建议显示名；默认 `nil`。
    ///   - agentCommand: 建议启动命令；默认 `nil`。
    ///   - agentArgs: 默认启动参数；默认空数组。
    ///   - agentIcon: 图标 id；默认 `nil`。
    ///   - transportLabel: MCP 传输方式文案；默认空字符串。
    ///   - installLabel: MCP 接入方式文案；默认空字符串。
    ///   - authLabel: MCP 认证方式文案；默认空字符串。
    ///   - glyph: SF Symbol 名称；默认 `"boxes"`。
    ///   - tone: 图标色调；默认 `"neutral"`。
    ///   - mcpConfigJSON: MCP 接入配置 JSON；默认 `nil`。
    public init(
        id: String,
        name: String,
        authors: [String],
        publisher: String? = nil,
        summary: String,
        kind: LibraryKind,
        tags: [String],
        version: String = "",
        metaLabel: String = "",
        metaTail: String = "",
        url: String? = nil,
        repo: String? = nil,
        website: String? = nil,
        websiteLabel: String? = nil,
        source: String,
        heroPick: Bool = false,
        heroKicker: String? = nil,
        licenseLabel: String = "",
        licenseFact: String = "",
        distLabel: String = "",
        installHint: String = "",
        installCommand: String? = nil,
        note: String = "",
        seedAgentId: String? = nil,
        agentName: String? = nil,
        agentCommand: String? = nil,
        agentArgs: [String] = [],
        agentIcon: String? = nil,
        transportLabel: String = "",
        installLabel: String = "",
        authLabel: String = "",
        glyph: String = "boxes",
        tone: String = "neutral",
        mcpConfigJSON: String? = nil
    ) {
        self.id = id
        self.name = name
        self.authors = authors
        self.publisher = publisher
        self.summary = summary
        self.kind = kind
        self.tags = tags
        self.version = version
        self.metaLabel = metaLabel
        self.metaTail = metaTail
        self.url = url
        self.repo = repo
        self.website = website
        self.websiteLabel = websiteLabel
        self.source = source
        self.heroPick = heroPick
        self.heroKicker = heroKicker
        self.licenseLabel = licenseLabel
        self.licenseFact = licenseFact
        self.distLabel = distLabel
        self.installHint = installHint
        self.installCommand = installCommand
        self.note = note
        self.seedAgentId = seedAgentId
        self.agentName = agentName
        self.agentCommand = agentCommand
        self.agentArgs = agentArgs
        self.agentIcon = agentIcon
        self.transportLabel = transportLabel
        self.installLabel = installLabel
        self.authLabel = authLabel
        self.glyph = glyph
        self.tone = tone
        self.mcpConfigJSON = mcpConfigJSON
    }
}
