import XCTest
import Foundation
import PolyGateDomain
@testable import PolyGateUI

@MainActor
final class LibraryCatalogTests: XCTestCase {

    // MARK: 种子 Agents

    private func makeAgents() -> [AgentConfig] {
        [
            // 经 libraryId 接入且启用的 ACP 资源
            AgentConfig(
                name: "Claude (本机登记)",
                command: "/usr/bin/env",
                arguments: ["true"],
                enabled: true,
                libraryId: "acp-claude"
            ),
            // 经 libraryId 接入但停用的 ACP 资源
            AgentConfig(
                name: "Codex (已停用)",
                command: "/usr/bin/env",
                arguments: ["true"],
                enabled: false,
                libraryId: "acp-codex"
            )
        ]
    }

    // MARK: 目录

    func testCatalogHas31ItemsWithKindCountsAndUniqueIDs() {
        let items = LibraryCatalog.items
        XCTAssertEqual(items.count, 31)
        XCTAssertEqual(items.filter { $0.kind == .acp }.count, 18)
        XCTAssertEqual(items.filter { $0.kind == .mcp }.count, 8)
        XCTAssertEqual(items.filter { $0.kind == .doc }.count, 5)
        XCTAssertEqual(Set(items.map(\.id)).count, items.count)

        let acpIDs = items.filter { $0.kind == .acp }.map(\.id)
        XCTAssertEqual(acpIDs, [
            "acp-claude", "acp-codex", "acp-cursor", "acp-gemini",
            "acp-opencode", "acp-goose", "acp-cline", "acp-amp", "acp-qwen", "acp-opencodereview",
            "acp-kimi", "acp-kilo", "acp-mistral-vibe", "acp-pi", "acp-deepagents", "acp-crush",
            "acp-codewhale", "acp-hermes"
        ])
        let mcpIDs = items.filter { $0.kind == .mcp }.map(\.id)
        XCTAssertEqual(mcpIDs, [
            "mcp-github", "mcp-notion", "mcp-figma", "mcp-playwright",
            "mcp-filesystem", "mcp-sentry", "mcp-linear", "mcp-supabase"
        ])
        let docIDs = items.filter { $0.kind == .doc }.map(\.id)
        XCTAssertEqual(docIDs, [
            "doc-acp-intro", "doc-acp-registry", "doc-acp-mcp",
            "doc-mcp-registry", "doc-mcp-resources"
        ])

        XCTAssertEqual(LibraryCatalog.snapshotDate, "2026-12-30")
        XCTAssertEqual(items.filter(\.heroPick).map(\.id), ["acp-cursor", "mcp-notion", "mcp-figma"])
        XCTAssertEqual(LibraryCatalog.heroPicks.map(\.id), ["acp-cursor", "mcp-notion", "mcp-figma"])
    }

    func testFindByID() {
        XCTAssertEqual(LibraryCatalog.find("acp-claude")?.name, "Claude Agent")
        XCTAssertEqual(LibraryCatalog.find("mcp-supabase")?.kind, .mcp)
        XCTAssertEqual(LibraryCatalog.find("doc-mcp-resources")?.kind, .doc)
        XCTAssertNil(LibraryCatalog.find("does-not-exist"))
    }

    func testMCPCatalogConfigsAreValidJSON() throws {
        let mcpItems = LibraryCatalog.items.filter { $0.kind == .mcp }
        XCTAssertEqual(mcpItems.count, 8)
        for item in mcpItems {
            let json = try XCTUnwrap(item.mcpConfigJSON, "\(item.id) 缺少 MCP 配置")
            let data = try XCTUnwrap(json.data(using: .utf8))
            let object = try JSONSerialization.jsonObject(with: data) as? [String: Any]
            let servers = try XCTUnwrap(object?["mcpServers"] as? [String: Any], "\(item.id) 缺少 mcpServers")
            XCTAssertFalse(servers.isEmpty, "\(item.id) mcpServers 为空")
        }
    }

    // MARK: 搜索

    func testSearchMatchesNameAuthorTagAndKindWords() {
        let store = makeLibraryStore()
        let agents = makeAgents()

        store.query = "claude"
        XCTAssertEqual(store.filteredItems(agents: agents).map(\.id), ["acp-claude"])

        store.query = "GITHUB" // 大小写不敏感；原型 searchText 包含 repo / url 等字段
        XCTAssertEqual(store.filteredItems(agents: agents).map(\.id), [
            "acp-claude", "acp-codex", "acp-gemini", "acp-opencode", "acp-goose", "acp-cline", "acp-amp",
            "acp-qwen", "acp-opencodereview", "acp-mistral-vibe", "acp-crush",
            "acp-codewhale", "acp-hermes",
            "mcp-github", "mcp-figma", "mcp-playwright", "mcp-filesystem", "mcp-sentry", "mcp-supabase"
        ])

        store.query = "知识库" // 标签文本
        XCTAssertEqual(store.filteredItems(agents: agents).map(\.id), ["mcp-notion"])

        store.query = "官方文档" // 类型关键词：命中全部 5 条文档
        XCTAssertEqual(store.filteredItems(agents: agents).count, 5)
        XCTAssertTrue(store.filteredItems(agents: agents).allSatisfy { $0.kind == .doc })

        store.query = "server" // MCP kindWords 含 server：命中名称含 Server 的条目
        let serverIDs = store.filteredItems(agents: agents).map(\.id)
        XCTAssertTrue(serverIDs.contains("mcp-github"))
        XCTAssertTrue(serverIDs.contains("mcp-playwright"))

        store.query = "   " // 空白查询返回全部
        XCTAssertEqual(store.filteredItems(agents: agents).count, 31)
    }

    func testSearchUsesANDSemanticsAcrossTokens() {
        let store = makeLibraryStore()
        let agents = makeAgents()

        // 原型 searchText 包含 transportLabel：所有远程 MCP 条目的 transportLabel 都含「远程」
        store.query = "github 远程"
        XCTAssertEqual(store.filteredItems(agents: agents).map(\.id), ["mcp-github", "mcp-figma", "mcp-sentry", "mcp-supabase"])

        // 两个 token 同时命中同一仓库标识，唯一定位 mcp-github
        store.query = "github-mcp-server 远程"
        XCTAssertEqual(store.filteredItems(agents: agents).map(\.id), ["mcp-github"])

        // 两个 token 分别命中不同条目：AND 语义下必须为空
        store.query = "github 知识库"
        XCTAssertTrue(store.filteredItems(agents: agents).isEmpty)

        // token 顺序不影响结果
        store.query = "远程   github"
        XCTAssertEqual(store.filteredItems(agents: agents).map(\.id), ["mcp-github", "mcp-figma", "mcp-sentry", "mcp-supabase"])

        // 多 token 命中同一文档
        store.query = "mcp 架构"
        XCTAssertEqual(store.filteredItems(agents: agents).map(\.id), ["doc-acp-mcp"])
    }

    // MARK: 分类

    func testCategoryFiltersWithSeededAgents() {
        let store = makeLibraryStore()
        let agents = makeAgents()

        store.category = .all
        XCTAssertEqual(store.filteredItems(agents: agents).count, 31)

        store.category = .acp
        XCTAssertEqual(store.filteredItems(agents: agents).count, 18)
        XCTAssertTrue(store.filteredItems(agents: agents).allSatisfy { $0.kind == .acp })

        store.category = .mcp
        XCTAssertEqual(store.filteredItems(agents: agents).count, 8)
        XCTAssertTrue(store.filteredItems(agents: agents).allSatisfy { $0.kind == .mcp })

        store.category = .doc
        XCTAssertEqual(store.filteredItems(agents: agents).count, 5)
        XCTAssertTrue(store.filteredItems(agents: agents).allSatisfy { $0.kind == .doc })

        // 已接入：acp-claude（启用）+ mcp-github + mcp-filesystem（默认清单）；停用的 acp-codex 不计入
        store.category = .installed
        XCTAssertEqual(store.filteredItems(agents: agents).map(\.id), ["acp-claude", "mcp-github", "mcp-filesystem"])

        // 分类与搜索叠加
        store.category = .installed
        store.query = "mcp"
        XCTAssertEqual(store.filteredItems(agents: agents).map(\.id), ["mcp-github", "mcp-filesystem"])

        store.category = .doc
        store.query = "mcp"
        XCTAssertEqual(store.filteredItems(agents: agents).map(\.id), ["doc-acp-mcp", "doc-mcp-registry", "doc-mcp-resources"])
    }

    // MARK: 安装状态

    func testIsInstalledRulesForACPEnabledAndDisabledSeeds() {
        let store = makeLibraryStore()
        let agents = makeAgents()
        let claude = LibraryCatalog.find("acp-claude")!
        let codex = LibraryCatalog.find("acp-codex")!
        let cursor = LibraryCatalog.find("acp-cursor")!

        XCTAssertTrue(store.isInstalled(claude, agents: agents), "启用中的 libraryId 登记应视为已接入")
        XCTAssertFalse(store.isInstalled(codex, agents: agents), "停用的 libraryId 登记不算已接入")
        XCTAssertFalse(store.isInstalled(cursor, agents: agents), "未登记的 ACP 资源不算已接入")

        let claudeAgents = store.installedAgents(for: claude, agents: agents)
        XCTAssertEqual(claudeAgents.map(\.name), ["Claude (本机登记)"])
        XCTAssertEqual(store.installedAgents(for: codex, agents: agents).map(\.name), ["Codex (已停用)"])
        XCTAssertTrue(store.installedAgents(for: cursor, agents: agents).isEmpty)
    }

    func testSeedAgentTakesPrecedenceOverLibraryIdAndDisabledSeedBlocksInstall() throws {
        let store = makeLibraryStore()
        let cursor = LibraryCatalog.find("acp-codex")!
        let seedID = try XCTUnwrap(cursor.seedAgentId)

        // seed agent（按 id 命中）停用，同时另有一条启用的 libraryId 登记
        let agents = [
            AgentConfig(
                id: seedID,
                name: "Cursor (种子, 停用)",
                command: "/usr/bin/env",
                arguments: ["true"],
                enabled: false,
                libraryId: "acp-cursor"
            ),
            AgentConfig(
                name: "Cursor (手动, 启用)",
                command: "/usr/bin/env",
                arguments: ["true"],
                enabled: true,
                libraryId: "acp-codex"
            )
        ]

        // 原型 agentForResource 先按 seed id 命中，再退回 libraryId；首个命中者决定启用状态
        let matches = store.installedAgents(for: cursor, agents: agents)
        XCTAssertEqual(matches.map(\.name), ["Cursor (种子, 停用)", "Cursor (手动, 启用)"])
        XCTAssertFalse(store.isInstalled(cursor, agents: agents), "停用的 seed 登记优先，资源不应视为已接入")

        // 仅有停用的 seed 时也不应视为已接入
        let onlyDisabledSeed = [
            AgentConfig(
                id: seedID,
                name: "Cursor (种子, 停用)",
                command: "/usr/bin/env",
                arguments: ["true"],
                enabled: false,
                libraryId: "acp-cursor"
            )
        ]
        XCTAssertFalse(store.isInstalled(cursor, agents: onlyDisabledSeed))

        // 仅有启用 seed 时应视为已接入
        let enabledSeed = [
            AgentConfig(
                id: seedID,
                name: "Cursor (种子, 启用)",
                command: "/usr/bin/env",
                arguments: ["true"],
                enabled: true,
                libraryId: "acp-cursor"
            )
        ]
        XCTAssertTrue(store.isInstalled(cursor, agents: enabledSeed))
    }

    func testIsInstalledRulesForMCPAndDocs() {
        let store = makeLibraryStore()
        let agents = makeAgents()

        XCTAssertEqual(store.mcpInstalled, ["mcp-github", "mcp-filesystem"])
        XCTAssertTrue(store.isInstalled(LibraryCatalog.find("mcp-github")!, agents: agents))
        XCTAssertTrue(store.isInstalled(LibraryCatalog.find("mcp-filesystem")!, agents: agents))
        XCTAssertFalse(store.isInstalled(LibraryCatalog.find("mcp-figma")!, agents: agents))

        // mcp 不依赖 agents 登记；文档类永不视为已接入
        XCTAssertFalse(store.isInstalled(LibraryCatalog.find("doc-acp-intro")!, agents: agents))
        XCTAssertFalse(store.isInstalled(LibraryCatalog.find("doc-mcp-resources")!, agents: agents))
        XCTAssertTrue(store.installedAgents(for: LibraryCatalog.find("mcp-github")!, agents: agents).isEmpty)

        // 自定义 mcpInstalled 后状态跟随
        store.mcpInstalled = ["mcp-figma"]
        XCTAssertFalse(store.isInstalled(LibraryCatalog.find("mcp-github")!, agents: agents))
        XCTAssertTrue(store.isInstalled(LibraryCatalog.find("mcp-figma")!, agents: agents))
        XCTAssertTrue(makeLibraryStore().isInstalled(LibraryCatalog.find("mcp-github")!, agents: []), "无 agents 时 mcp 状态仍由 mcpInstalled 决定")
    }

    func testCountsWithSeededAgents() {
        let store = makeLibraryStore()
        let counts = store.counts(agents: makeAgents())

        XCTAssertEqual(counts.total, 31)
        XCTAssertEqual(counts.acp, 18)
        XCTAssertEqual(counts.mcp, 8)
        XCTAssertEqual(counts.doc, 5)
        // acp-claude（启用）+ mcp-github + mcp-filesystem
        XCTAssertEqual(counts.installed, 3)

        XCTAssertEqual(counts[.all], 31)
        XCTAssertEqual(counts[.acp], 18)
        XCTAssertEqual(counts[.mcp], 8)
        XCTAssertEqual(counts[.doc], 5)
        XCTAssertEqual(counts[.installed], 3)

        let emptyCounts = store.counts(agents: [])
        XCTAssertEqual(emptyCounts.installed, 2, "无 ACP 登记时仅默认 MCP 计入已接入")
    }

    // MARK: 详情与清理

    func testSelectSheetAndSheetItem() {
        let store = makeLibraryStore()
        XCTAssertNil(store.sheetItemID)
        XCTAssertNil(store.sheetItem)

        store.selectSheet("mcp-figma")
        XCTAssertEqual(store.sheetItemID, "mcp-figma")
        XCTAssertEqual(store.sheetItem?.name, "Figma MCP")
        XCTAssertEqual(store.sheetItem?.kind, .mcp)

        // 未知 id 不改变当前选择（与原型 openSheet 的早退一致）
        store.selectSheet("unknown-id")
        XCTAssertEqual(store.sheetItemID, "mcp-figma")

        store.selectSheet("doc-acp-intro")
        XCTAssertEqual(store.sheetItem?.id, "doc-acp-intro")

        store.selectSheet(nil)
        XCTAssertNil(store.sheetItemID)
        XCTAssertNil(store.sheetItem)

        // 关闭后再传未知 id 应保持关闭
        store.selectSheet("unknown-id")
        XCTAssertNil(store.sheetItemID)
    }

    func testClearFiltersResetsQueryAndCategory() {
        let store = makeLibraryStore()
        store.query = "知识库"
        store.category = .installed
        XCTAssertTrue(store.filteredItems(agents: []).isEmpty)

        store.clearFilters()
        XCTAssertEqual(store.query, "")
        XCTAssertEqual(store.category, .all)
        XCTAssertEqual(store.filteredItems(agents: []).count, 31)
    }

    func testInjectedCatalogIsUsed() {
        let custom = [LibraryCatalog.find("mcp-notion")!]
        let store = makeLibraryStore(catalog: custom)
        XCTAssertEqual(store.catalog, custom)
        XCTAssertEqual(store.filteredItems(agents: []), custom)
        XCTAssertEqual(store.counts(agents: []).total, 1)
        XCTAssertNil(store.sheetItem)
        store.selectSheet("mcp-notion")
        XCTAssertEqual(store.sheetItem?.id, "mcp-notion")
        store.selectSheet("mcp-github")
        XCTAssertEqual(store.sheetItem?.id, "mcp-notion", "目录中没有的 id 不应打开")
    }
}
