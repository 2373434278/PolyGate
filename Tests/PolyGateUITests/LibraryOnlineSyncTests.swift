import XCTest
import Foundation
@testable import PolyGateAdapters
@testable import PolyGateCore
@testable import PolyGateUI

private typealias LibraryItem = PolyGateUI.LibraryItem

private struct StubOnlineFetcher: LibraryOnlineFetching {
    let result: LibraryOnlineFetchResult

    func fetchLatestReleases(for items: [LibraryOnlineItem]) async -> LibraryOnlineFetchResult {
        result
    }
}

/// 可在抓取中途暂停的在线来源桩，用于确定性验证并发同步守卫（不依赖 sleep/时钟）。
private actor GatedOnlineFetcher: LibraryOnlineFetching {
    let result: LibraryOnlineFetchResult
    private(set) var callCount = 0
    private var startWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseContinuations: [CheckedContinuation<Void, Never>] = []
    private var released = false

    init(result: LibraryOnlineFetchResult = LibraryOnlineFetchResult()) {
        self.result = result
    }

    /// 等待首次抓取开始；届时同步控制器已持有 `syncing == true`。
    func waitUntilStarted() async {
        if callCount > 0 { return }
        await withCheckedContinuation { startWaiters.append($0) }
    }

    /// 放行挂起的抓取。
    func release() {
        released = true
        let continuations = releaseContinuations
        releaseContinuations.removeAll()
        for continuation in continuations { continuation.resume() }
    }

    func fetchLatestReleases(for items: [LibraryOnlineItem]) async -> LibraryOnlineFetchResult {
        callCount += 1
        let waiters = startWaiters
        startWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
        if !released {
            await withCheckedContinuation { releaseContinuations.append($0) }
        }
        return result
    }
}

private actor RecordingOnlineFetcher: LibraryOnlineFetching {
    let result: LibraryOnlineFetchResult
    private(set) var callCount = 0
    private(set) var receivedIDs: [String] = []

    init(result: LibraryOnlineFetchResult = LibraryOnlineFetchResult()) {
        self.result = result
    }

    func fetchLatestReleases(for items: [LibraryOnlineItem]) async -> LibraryOnlineFetchResult {
        callCount += 1
        receivedIDs = items.map(\.id)
        return result
    }
}

/// 测试便捷重载：把目录条目直接适配到在线同步端口所需的描述。
private extension LibraryOnlineFetcher {
    static func acpRelease(for item: LibraryItem, registryData: Data) -> LibraryOnlineRelease? {
        acpRelease(for: item.libraryOnlineItem, registryData: registryData)
    }

    static func npmRelease(for item: LibraryItem, package: String, packageData: Data) -> LibraryOnlineRelease? {
        npmRelease(for: item.libraryOnlineItem, package: package, packageData: packageData)
    }

    static func githubRelease(for item: LibraryItem, repo: String, releaseData: Data) -> LibraryOnlineRelease? {
        githubRelease(for: item.libraryOnlineItem, repo: repo, releaseData: releaseData)
    }
}

@MainActor
final class LibraryOnlineSyncTests: XCTestCase {

    private func item(_ id: String) throws -> LibraryItem {
        try XCTUnwrap(LibraryCatalog.find(id), "missing catalog item \(id)")
    }

    // MARK: - 纯解析

    func testACPRegistryBuildsCommandAndArgsForNpxAndBinaryAgents() throws {
        let registry = """
        {
          "version": "1.0.0",
          "agents": [
            {
              "id": "claude-acp",
              "version": "0.120.1",
              "distribution": {
                "npx": { "package": "@agentclientprotocol/claude-agent-acp@0.120.1" }
              }
            },
            {
              "id": "cline",
              "version": "3.0.77",
              "distribution": {
                "npx": { "package": "cline@3.0.77", "args": ["--acp"] }
              }
            },
            {
              "id": "amp-acp",
              "version": "0.15.0",
              "distribution": {
                "binary": {
                  "darwin-aarch64": { "archive": "amp.tar.gz", "cmd": "./amp-acp", "args": ["--acp"] },
                  "darwin-x86_64": { "archive": "amp.tar.gz", "cmd": "./amp-acp-x64", "args": [] }
                }
              }
            },
            {
              "id": "qwen-code",
              "version": "0.36.0",
              "distribution": {
                "npx": { "package": "@qwen-code/qwen-code@0.36.0", "args": ["--acp"] }
              }
            }
          ]
        }
        """
        let data = Data(registry.utf8)

        let claude = LibraryOnlineFetcher.acpRelease(for: try item("acp-claude"), registryData: data)
        XCTAssertEqual(claude?.version, "0.120.1")
        XCTAssertEqual(claude?.installCommand, "npx -y @agentclientprotocol/claude-agent-acp@0.120.1")

        let cline = LibraryOnlineFetcher.acpRelease(for: try item("acp-cline"), registryData: data)
        XCTAssertEqual(cline?.version, "3.0.77")
        XCTAssertEqual(cline?.installCommand, "npx -y cline@3.0.77 --acp")
        XCTAssertEqual(cline?.agentArgs, ["-y", "cline@3.0.77", "--acp"])

        let amp = LibraryOnlineFetcher.acpRelease(for: try item("acp-amp"), registryData: data)
        XCTAssertEqual(amp?.version, "0.15.0")
        #if arch(arm64)
        XCTAssertEqual(amp?.installCommand, "./amp-acp --acp")
        #else
        XCTAssertEqual(amp?.installCommand, "./amp-acp-x64")
        #endif
        XCTAssertNil(amp?.agentArgs, "binary 安装不应改写 npx agentArgs")

        let qwen = LibraryOnlineFetcher.acpRelease(for: try item("acp-qwen"), registryData: data)
        XCTAssertEqual(qwen?.version, "0.36.0")
        XCTAssertEqual(qwen?.installCommand, "npm install -g @qwen-code/qwen-code@0.36.0")
        XCTAssertNil(qwen?.agentArgs)
    }

    func testACPRegistryReturnsNilWhenRegistryMissesItemOrVersionIsEmpty() throws {
        let data = Data(#"{"agents":[{"id":"amp-acp","version":""}]}"#.utf8)
        XCTAssertNil(LibraryOnlineFetcher.acpRelease(for: try item("acp-amp"), registryData: data))
        let empty = Data(#"{"agents":[]}"#.utf8)
        XCTAssertNil(LibraryOnlineFetcher.acpRelease(for: try item("acp-amp"), registryData: empty))
        let invalid = Data("not-json".utf8)
        XCTAssertNil(LibraryOnlineFetcher.acpRelease(for: try item("acp-amp"), registryData: invalid))
    }

    /// 注册表二进制命令若为常见包/脚本运行器，必须拒绝解析；合法二进制仍正常生成命令。
    func testACPRegistryRejectsDisallowedBinaryCommands() throws {
        for command in ["npx", "npm", "bun", "deno", "sudo", "curl"] {
            let registry = """
            {
              "agents": [{
                "id": "amp-acp",
                "version": "0.15.0",
                "distribution": {
                  "binary": {
                    "darwin-aarch64": { "archive": "amp.tar.gz", "cmd": "\(command)", "args": ["--acp"] },
                    "darwin-x86_64": { "archive": "amp.tar.gz", "cmd": "\(command)", "args": ["--acp"] }
                  }
                }
              }]
            }
            """
            let release = LibraryOnlineFetcher.acpRelease(
                for: try item("acp-amp"),
                registryData: Data(registry.utf8)
            )
            XCTAssertNil(release?.installCommand, "命令 \(command) 不应被接受为二进制发布命令")
        }
    }

    func testMCPRegistryPicksHighestNumericVersionForExactServerName() throws {
        let registry = """
        {
          "servers": [
            { "server": { "name": "com.notion/mcp", "version": "1.9.0" } },
            { "server": { "name": "com.notion/mcp", "version": "1.10.0" } },
            { "server": { "name": "com.notion/mcp", "version": "1.2.0" } },
            { "server": { "name": "com.notion/mcp-preview", "version": "9.9.9" } }
          ]
        }
        """
        let release = LibraryOnlineFetcher.mcpRegistryRelease(serverName: "com.notion/mcp", registryData: Data(registry.utf8))
        XCTAssertEqual(release?.version, "1.10.0")
        XCTAssertNil(
            LibraryOnlineFetcher.mcpRegistryRelease(serverName: "com.notion/missing", registryData: Data(registry.utf8))
        )
    }

    func testNpmReleaseReplacesPackageVersionTokenInConfigJSONAndNote() throws {
        let playwright = try item("mcp-playwright")
        let oldConfig = try XCTUnwrap(playwright.mcpConfigJSON)
        XCTAssertTrue(oldConfig.contains("@playwright/mcp@0.0.86"))

        let release = LibraryOnlineFetcher.npmRelease(
            for: playwright,
            package: "@playwright/mcp",
            packageData: Data(#"{"name":"@playwright/mcp","version":"0.0.88"}"#.utf8)
        )
        XCTAssertEqual(release?.version, "0.0.88")
        let newConfig = try XCTUnwrap(release?.mcpConfigJSON)
        XCTAssertTrue(newConfig.contains("@playwright/mcp@0.0.88"))
        XCTAssertFalse(newConfig.contains("@playwright/mcp@0.0.86"))
        let parsed = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(newConfig.utf8)) as? [String: Any])
        let servers = try XCTUnwrap(parsed["mcpServers"] as? [String: Any])
        let playwrightServer = try XCTUnwrap(servers["playwright"] as? [String: Any])
        let args = playwrightServer["args"] as? [String]
        XCTAssertEqual(args?.first, "-y")
        XCTAssertEqual(args?[1], "@playwright/mcp@0.0.88")
        let note = try XCTUnwrap(release?.note)
        XCTAssertTrue(note.contains("@playwright/mcp@0.0.88"))
        XCTAssertFalse(note.contains("@playwright/mcp@0.0.86"))
    }

    func testNpmReleaseHandlesUnchangedVersionAndMalformedPayload() throws {
        let filesystem = try item("mcp-filesystem")
        let release = LibraryOnlineFetcher.npmRelease(
            for: filesystem,
            package: "@modelcontextprotocol/server-filesystem",
            packageData: Data(#"{"version":"2.6.0"}"#.utf8)
        )
        XCTAssertEqual(release?.version, "2.6.0")
        XCTAssertEqual(release?.mcpConfigJSON, filesystem.mcpConfigJSON)
        XCTAssertNil(
            LibraryOnlineFetcher.npmRelease(
                for: filesystem,
                package: "@modelcontextprotocol/server-filesystem",
                packageData: Data("{}".utf8)
            )
        )
    }

    func testGitHubReleaseStripsVPrefixAndReplacesDockerImageTag() throws {
        let github = try item("mcp-github")
        let release = try XCTUnwrap(LibraryOnlineFetcher.githubRelease(
            for: github,
            repo: "github/github-mcp-server",
            releaseData: Data(#"{"tag_name":"v2.5.0"}"#.utf8)
        ))
        XCTAssertEqual(release.version, "2.5.0")
        let note = try XCTUnwrap(release.note)
        XCTAssertTrue(note.contains("ghcr.io/github/github-mcp-server:2.5.0"))
        XCTAssertFalse(note.contains("ghcr.io/github/github-mcp-server:2.4.2"))
        XCTAssertNil(
            LibraryOnlineFetcher.githubRelease(for: github, repo: "github/github-mcp-server", releaseData: Data("bad".utf8))
        )
    }

    func testVersionNormalizationAndNumericComparison() {
        XCTAssertEqual(LibraryOnlineFetcher.normalizedVersion(" v1.2.3 "), "1.2.3")
        XCTAssertEqual(LibraryOnlineFetcher.normalizedVersion("version-1.2"), "version-1.2")
        XCTAssertEqual(LibraryOnlineFetcher.normalizedVersion("2.0.0"), "2.0.0")
        XCTAssertGreaterThan(LibraryOnlineFetcher.compareVersions("1.10.0", "1.9.0"), 0)
        XCTAssertLessThan(LibraryOnlineFetcher.compareVersions("1.9.0", "1.10.0"), 0)
        XCTAssertEqual(LibraryOnlineFetcher.compareVersions("2.6", "2.6.0"), 0)
        XCTAssertGreaterThan(LibraryOnlineFetcher.compareVersions("2.10.0-rc1", "2.9.9"), 0)
    }

    // MARK: - Store 合并

    func testSyncAppliesReleasesUpdatesCatalogAndLastSync() async throws {
        let amp = try item("acp-amp")
        let playwright = try item("mcp-playwright")
        let notion = try item("mcp-notion")
        let oldPlaywrightConfig = try XCTUnwrap(playwright.mcpConfigJSON)
        let newPlaywrightConfig = oldPlaywrightConfig
            .replacingOccurrences(of: "@playwright/mcp@0.0.86", with: "@playwright/mcp@0.0.88")
        let newPlaywrightNote = playwright.note.replacingOccurrences(of: "@playwright/mcp@0.0.86", with: "@playwright/mcp@0.0.88")
        let fetchResult = LibraryOnlineFetchResult(
            releases: [
                "acp-amp": LibraryOnlineRelease(version: "0.15.0", installCommand: "./amp-acp --new"),
                "mcp-playwright": LibraryOnlineRelease(
                    version: "0.0.88",
                    mcpConfigJSON: newPlaywrightConfig,
                    note: newPlaywrightNote
                ),
                "mcp-notion": LibraryOnlineRelease(version: "1.2.0")
            ],
            failedIDs: []
        )
        let store = makeLibraryStore(catalog: [amp, playwright, notion], onlineFetcher: StubOnlineFetcher(result: fetchResult))
        let outcome = await store.syncOnlineIndex()

        XCTAssertEqual(outcome?.checkedCount, 3)
        XCTAssertEqual(outcome?.succeededCount, 3)
        XCTAssertEqual(outcome?.updatedIDs, ["acp-amp", "mcp-playwright"], "未变化的 notion 不应计入更新")
        XCTAssertEqual(outcome?.failedIDs, [])
        XCTAssertFalse(store.syncing)
        XCTAssertFalse(store.lastSync.isEmpty)
        XCTAssertEqual(store.catalog[0].version, "0.15.0")
        XCTAssertEqual(store.catalog[0].installCommand, "./amp-acp --new")
        XCTAssertEqual(store.catalog[1].version, "0.0.88")
        XCTAssertEqual(store.catalog[1].mcpConfigJSON, newPlaywrightConfig)
        XCTAssertEqual(store.catalog[1].note, newPlaywrightNote)
        XCTAssertEqual(store.catalog[2].version, "1.2.0")
        XCTAssertEqual(store.heroPicks.map(\.id), ["mcp-notion"])
    }

    func testHeroPicksIsDerivedFromUpdatedCatalog() async throws {
        let notion = try item("mcp-notion")
        var updated = notion
        updated.version = "1.3.0"
        let store = makeLibraryStore(catalog: [notion])
        store.applyOnlineReleases(["mcp-notion": LibraryOnlineRelease(version: "1.3.0")])
        XCTAssertEqual(store.heroPicks.first?.version, "1.3.0")
        XCTAssertEqual(store.catalog.first?.version, "1.3.0")
        XCTAssertEqual(store.sheetItem, nil)
        store.selectSheet("mcp-notion")
        XCTAssertEqual(store.sheetItem?.version, updated.version)
    }

    func testPartialFailureDropsFailedReleaseAndKeepsCurrentFields() async throws {
        let amp = try item("acp-amp")
        let playwright = try item("mcp-playwright")
        let notion = try item("mcp-notion")
        let result = LibraryOnlineFetchResult(
            releases: [
                "acp-amp": LibraryOnlineRelease(version: "0.15.0", installCommand: "./amp-acp"),
                "mcp-playwright": LibraryOnlineRelease(version: "9.9.9")
            ],
            failedIDs: ["mcp-playwright", "ghost-id"]
        )
        let store = makeLibraryStore(catalog: [amp, playwright, notion], onlineFetcher: StubOnlineFetcher(result: result))
        let outcome = await store.syncOnlineIndex()

        XCTAssertEqual(outcome?.updatedIDs, ["acp-amp"])
        XCTAssertEqual(outcome?.failedIDs, ["mcp-playwright"], "未知 id 不计入失败列表")
        XCTAssertEqual(outcome?.succeededCount, 1)
        XCTAssertEqual(store.catalog[0].version, "0.15.0")
        XCTAssertEqual(store.catalog[1].version, "0.0.86", "失败条目不得被覆盖")
        XCTAssertFalse(store.lastSync.isEmpty)
    }

    func testAllFailedKeepsCatalogUnchangedAndDoesNotMarkSynced() async throws {
        let amp = try item("acp-amp")
        let playwright = try item("mcp-playwright")
        let store = makeLibraryStore(
            catalog: [amp, playwright],
            onlineFetcher: StubOnlineFetcher(result: LibraryOnlineFetchResult(failedIDs: ["acp-amp", "mcp-playwright"]))
        )
        let original = store.catalog
        let outcome = await store.syncOnlineIndex()

        XCTAssertEqual(outcome?.updatedIDs, [])
        XCTAssertEqual(outcome?.failedIDs, ["acp-amp", "mcp-playwright"])
        XCTAssertEqual(outcome?.succeededCount, 0)
        XCTAssertEqual(store.catalog, original)
        XCTAssertTrue(store.lastSync.isEmpty)
        XCTAssertFalse(store.syncing)
    }

    func testAlreadySyncingGuardSkipsFetch() async throws {
        let fetcher = GatedOnlineFetcher(result: LibraryOnlineFetchResult(releases: [
            "acp-amp": LibraryOnlineRelease(version: "0.15.0")
        ]))
        let store = makeLibraryStore(catalog: [try item("acp-amp")], onlineFetcher: fetcher)
        let first = Task { await store.syncOnlineIndex() }
        await fetcher.waitUntilStarted()
        XCTAssertTrue(store.syncing)

        let second = await store.syncOnlineIndex()
        XCTAssertNil(second, "已处于同步中时守卫应直接返回 nil")
        let callsWhileSyncing = await fetcher.callCount
        XCTAssertEqual(callsWhileSyncing, 1)
        XCTAssertTrue(store.syncing, "守卫返回时不应重置进行中的同步状态")
        XCTAssertEqual(store.catalog.first?.version, "0.14.0")

        await fetcher.release()
        let firstOutcome = await first.value
        XCTAssertEqual(firstOutcome?.updatedIDs, ["acp-amp"])
        XCTAssertFalse(store.syncing)
        XCTAssertEqual(store.catalog.first?.version, "0.15.0")
    }

    func testSyncPassesCatalogSnapshotInOrderToFetcher() async throws {
        let fetcher = RecordingOnlineFetcher()
        let store = makeLibraryStore(onlineFetcher: fetcher)
        _ = await store.syncOnlineIndex()

        let calls = await fetcher.callCount
        let ids = await fetcher.receivedIDs
        XCTAssertEqual(calls, 1)
        XCTAssertEqual(ids, LibraryCatalog.items.map(\.id))
        XCTAssertEqual(ids.count, 31)
    }

    func testUnknownReleaseIDsAreIgnored() async throws {
        let amp = try item("acp-amp")
        let store = makeLibraryStore(
            catalog: [amp],
            onlineFetcher: StubOnlineFetcher(result: LibraryOnlineFetchResult(releases: [
                "acp-amp": LibraryOnlineRelease(version: "0.16.0"),
                "not-in-catalog": LibraryOnlineRelease(version: "1.0.0")
            ]))
        )
        let outcome = await store.syncOnlineIndex()
        XCTAssertEqual(outcome?.updatedIDs, ["acp-amp"])
        XCTAssertEqual(outcome?.succeededCount, 1)
        XCTAssertEqual(outcome?.checkedCount, 1)
        XCTAssertEqual(store.catalog.map(\.id), ["acp-amp"])
        XCTAssertEqual(store.catalog.first?.version, "0.16.0")
    }

    func testThirdPartyEntryReleaseParsingAndCatalogMerge() throws {
        let registryData = Data("""
        {
          "agents": [
            {
              "id": "kilo",
              "version": "v7.9.0",
              "distribution": {
                "npx": { "package": "@kilocode/cli" }
              }
            },
            {
              "id": "deepagents",
              "version": "0.2.0",
              "distribution": {
                "npx": { "package": "deepagents-acp" }
              }
            }
          ]
        }
        """.utf8)

        let kilo = try XCTUnwrap(
            LibraryOnlineFetcher.acpRelease(for: try item("acp-kilo"), registryData: registryData)
        )
        XCTAssertEqual(kilo.version, "7.9.0")
        XCTAssertEqual(kilo.installCommand, "npm install -g @kilocode/cli@7.9.0")

        let deepagents = try XCTUnwrap(
            LibraryOnlineFetcher.acpRelease(for: try item("acp-deepagents"), registryData: registryData)
        )
        XCTAssertEqual(deepagents.version, "0.2.0")
        XCTAssertEqual(deepagents.installCommand, "npm install -g deepagents-acp@0.2.0")

        let kimi = try XCTUnwrap(
            LibraryOnlineFetcher.npmRelease(
                for: try item("acp-kimi"),
                package: "@moonshot-ai/kimi-code",
                packageData: Data(#"{"name":"@moonshot-ai/kimi-code","version":"2.13.0"}"#.utf8)
            )
        )
        XCTAssertEqual(kimi.version, "2.13.0")
        XCTAssertNil(kimi.installCommand, "npm 源只更新版本，保持无版本安装命令")

        let pi = try XCTUnwrap(
            LibraryOnlineFetcher.npmRelease(
                for: try item("acp-pi"),
                package: "pi-acp",
                packageData: Data(#"{"name":"pi-acp","version":"0.0.37"}"#.utf8)
            )
        )
        XCTAssertEqual(pi.version, "0.0.37")
        XCTAssertNil(pi.installCommand, "npm 源只更新版本，保持无版本安装命令")

        let vibe = try XCTUnwrap(
            LibraryOnlineFetcher.githubRelease(
                for: try item("acp-mistral-vibe"),
                repo: "mistralai/mistral-vibe",
                releaseData: Data(#"{"tag_name":"v3.2.10"}"#.utf8)
            )
        )
        XCTAssertEqual(vibe.version, "3.2.10")
        XCTAssertNil(vibe.installCommand, "GitHub Release 源只更新版本，保持无版本安装命令")

        let crush = try XCTUnwrap(
            LibraryOnlineFetcher.githubRelease(
                for: try item("acp-crush"),
                repo: "charmbracelet/crush",
                releaseData: Data(#"{"tag_name":"v1.2.1"}"#.utf8)
            )
        )
        XCTAssertEqual(crush.version, "1.2.1")
        XCTAssertNil(crush.installCommand, "GitHub Release 源只更新版本，保持无版本安装命令")

        let store = makeLibraryStore(catalog: LibraryCatalog.items)
        store.applyOnlineReleases([
            "acp-kilo": LibraryOnlineRelease(version: kilo.version, installCommand: kilo.installCommand)
        ])
        let merged = try XCTUnwrap(store.catalog.first { $0.id == "acp-kilo" })
        XCTAssertEqual(merged.version, "7.9.0")
        XCTAssertEqual(merged.installCommand, "npm install -g @kilocode/cli@7.9.0")
    }
}
