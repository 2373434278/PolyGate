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

    /// 按 id 查找（对应原型 `PG.Library.find`）。
    public static func find(_ id: String) -> LibraryItem? { byID[id] }

    /// 推荐位三项（顺序与原型 `PICK_IDS` 一致）；`pickIDs` 与条目 `heroPick` 标记不一致时在调试构建中断言失败。
    public static var heroPicks: [LibraryItem] {
        let resolved = items.filter(\.heroPick)
        assert(
            resolved.map(\.id) == pickIDs,
            "pickIDs 与条目 heroPick 标记不一致；实际: \(resolved.map(\.id)) 期望: \(pickIDs)"
        )
        return resolved
    }

    /// 规范化发布版本：去除首尾空白与紧邻数字的 `v`/`V` 前缀；仅允许 ASCII 字母、数字与 `.`、`_`、`-`，否则返回 `nil`（失败关闭）。
    public static func normalizedReleaseVersion(_ rawVersion: String) -> String? {
        let trimmed = rawVersion.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let stripped: Substring
        if trimmed.count > 1, let first = trimmed.first, first == "v" || first == "V",
           let second = trimmed.dropFirst().first, second.isASCII, second.isNumber {
            stripped = trimmed.dropFirst()
        } else {
            stripped = trimmed[...]
        }
        guard !stripped.isEmpty else { return nil }
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-")
        guard stripped.unicodeScalars.allSatisfy({ allowed.contains($0) }) else { return nil }
        return String(stripped)
    }

    /// 生成源码构建条目的终端安装命令（当前仅 OpenCodeReview）；与 `LibraryItem.sourceBuildSpec` 使用相同的规范化版本与构建参数，版本缺失或非法时返回 `nil`。
    public static func sourceBuildInstallCommand(version: String) -> String? {
        guard let normalized = normalizedReleaseVersion(version) else { return nil }
        let directory = "open-code-review-\(normalized)"
        return "curl -fsSL https://codeload.github.com/alibaba/open-code-review/tar.gz/refs/tags/v\(normalized) | tar -xz && make -C \(directory) VERSION=v\(normalized) GIT_COMMIT=PolyGate build && make -C \(directory)/acp build"
    }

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

