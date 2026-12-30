import Foundation

// MARK: - 目录

/// 内置联网资源目录：静态条目快照、安装/探测映射与卡片/详情展示辅助。
///
/// 目录快照按 `snapshotDate` 冻结；在线同步只改写 `LibraryStore.catalog` 的字段，不会修改此处的静态条目定义。安全敏感的安装命令、MCP 配置与启动参数均来自受控静态数据或官方 HTTPS 源，新增条目时需同步维护 `LibraryOnlineFetcher.sources` 与本地的可执行文件名映射。
public enum LibraryCatalog {
    /// 快照日期（对应原型 `SNAPSHOT_DATE`）。
    public static let snapshotDate = "2026-12-30"
    /// 推荐位资源 id（对应原型 `PICK_IDS`）。
    public static let pickIDs: [String] = ["acp-cursor", "mcp-notion", "mcp-figma"]
    /// 默认已接入的 MCP 服务（对应原型 `DEFAULT_MCP`）。
    public static let defaultMCPInstalled: [String] = ["mcp-github", "mcp-filesystem"]
    /// ACP 安装说明（对应原型 `ACP_NOTE`）。
    static let acpNote = "由 ACP Registry 分发；安装后只登记为 Agents，不会自动启动子进程，首次调用前请准备对应账号或 API Key。"

    /// 按 id 建立的查表索引；重复 id 保留首次出现的条目，避免启动时触发致命错误。
    private static let byID: [String: LibraryItem] = Dictionary(
        items.map { ($0.id, $0) },
        uniquingKeysWith: { first, _ in first }
    )

    /// 目录中重复出现的条目 id（按首次出现后的重复顺序）；正常应为空，用于诊断与测试复制粘贴错误。
    public static var duplicateIDs: [String] {
        var seen: Set<String> = []
        var duplicates: [String] = []
        for item in items where !seen.insert(item.id).inserted && !duplicates.contains(item.id) {
            duplicates.append(item.id)
        }
        return duplicates
    }

    /// 按 id 查找（对应原型 `PG.Library.find`）。
    public static func find(_ id: String) -> LibraryItem? { byID[id] }

    /// 推荐位三项（顺序与原型 `PICK_IDS` 一致）。
    public static var heroPicks: [LibraryItem] { pickIDs.compactMap { byID[$0] } }

    /// 把搜索框内容拆成小写 token（按空白切分并丢弃空项）。
    public static func tokens(for query: String) -> [String] {
        query.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .split(whereSeparator: { $0.isWhitespace })
            .map(String.init)
    }

    /// 去掉协议头与末尾斜杠（对应原型 `stripProto`）。
    public static func stripProto(_ url: String) -> String {
        var s = url
        if s.hasPrefix("https://") { s.removeFirst("https://".count) }
        else if s.hasPrefix("http://") { s.removeFirst("http://".count) }
        if s.hasSuffix("/") { s.removeLast() }
        return s
    }
}

