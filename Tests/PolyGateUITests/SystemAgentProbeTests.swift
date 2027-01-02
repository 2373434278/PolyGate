import Foundation
import XCTest
@testable import PolyGateAdapters
@testable import PolyGateCore
@testable import PolyGateUI

/// 测试便捷重载：把目录条目适配为可执行文件探测描述。
private extension SystemAgentProbe {
    static func detect(
        catalog: [PolyGateUI.LibraryItem],
        searchPaths: [String]
    ) -> [String: SystemAgentInstallation] {
        detect(catalog: catalog.map(\.systemAgentCatalogEntry), searchPaths: searchPaths)
    }
}

final class SystemAgentProbeTests: XCTestCase {
    private var temporaryDirectories: [URL] = []

    override func tearDown() {
        for directory in temporaryDirectories {
            try? FileManager.default.removeItem(at: directory)
        }
        temporaryDirectories.removeAll()
        super.tearDown()
    }

    private func makeDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("polygate-probe-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        temporaryDirectories.append(directory)
        return directory
    }

    @discardableResult
    private func makeFile(in directory: URL, named name: String, executable: Bool) throws -> URL {
        let url = directory.appendingPathComponent(name)
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: executable ? 0o755 : 0o644], ofItemAtPath: url.path)
        return url
    }

    func testDetectFindsAdapterAcrossPathsAndIgnoresNonExecutables() throws {
        let loginDir = try makeDirectory()
        let extraDir = try makeDirectory()
        let claudeURL = try makeFile(in: loginDir, named: "claude-agent-acp", executable: true)
        try makeFile(in: loginDir, named: "codex", executable: true)
        let codexAdapterURL = try makeFile(in: extraDir, named: "codex-acp", executable: true)
        let qwenURL = try makeFile(in: loginDir, named: "qwen", executable: true)
        try makeFile(in: loginDir, named: "cursor-agent", executable: false)
        try FileManager.default.createDirectory(
            at: loginDir.appendingPathComponent("gemini"),
            withIntermediateDirectories: true
        )

        let results = SystemAgentProbe.detect(
            catalog: LibraryCatalog.items,
            searchPaths: [loginDir.path, extraDir.path]
        )

        XCTAssertEqual(results.count, 18, "18 个 ACP 条目都应有探测结果")
        let claude = try XCTUnwrap(results["acp-claude"])
        XCTAssertEqual(claude.status, .installed)
        XCTAssertEqual(claude.adapter?.path, claudeURL.standardizedFileURL.path)
        XCTAssertNil(claude.cli, "适配器存在时不再记录伴随 CLI")

        let codex = try XCTUnwrap(results["acp-codex"])
        XCTAssertEqual(codex.status, .installed)
        XCTAssertEqual(codex.adapter?.path, codexAdapterURL.standardizedFileURL.path)

        let qwen = try XCTUnwrap(results["acp-qwen"])
        XCTAssertEqual(qwen.status, .installed)
        XCTAssertEqual(qwen.adapter?.path, qwenURL.standardizedFileURL.path)

        XCTAssertEqual(results["acp-cursor"]?.status, .missing, "非可执行文件不算安装")
        XCTAssertEqual(results["acp-gemini"]?.status, .missing, "同名目录不算可执行文件")
        XCTAssertEqual(results["acp-opencode"]?.status, .missing)
        XCTAssertEqual(results["acp-opencodereview"]?.status, .missing)
    }

    func testSourceBuiltAdapterRequiresRuntimeCLI() throws {
        let directory = try makeDirectory()
        let adapterURL = try makeFile(in: directory, named: "ocr-acp", executable: true)
        let item = try XCTUnwrap(LibraryCatalog.find("acp-opencodereview"))

        var results = SystemAgentProbe.detect(catalog: [item], searchPaths: [directory.path])
        var installation = try XCTUnwrap(results[item.id])
        XCTAssertEqual(installation.status, .incomplete)
        XCTAssertFalse(installation.isSystemInstalled)
        XCTAssertTrue(installation.requiresCLI)
        XCTAssertEqual(installation.adapter?.path, adapterURL.standardizedFileURL.path)
        XCTAssertNil(installation.cli)

        let cliURL = try makeFile(in: directory, named: "ocr", executable: true)
        results = SystemAgentProbe.detect(catalog: [item], searchPaths: [directory.path])
        installation = try XCTUnwrap(results[item.id])
        XCTAssertEqual(installation.status, .installed)
        XCTAssertTrue(installation.isSystemInstalled)
        XCTAssertEqual(installation.adapter?.path, adapterURL.standardizedFileURL.path)
        XCTAssertEqual(installation.cli?.path, cliURL.standardizedFileURL.path)
        XCTAssertEqual(item.systemAdapterExecutables, ["ocr-acp"])
        XCTAssertEqual(item.systemCLIExecutables, ["ocr"])
        XCTAssertEqual(item.runtimeLaunchArguments(runtimePath: cliURL.path), ["--ocr-binary", cliURL.path])
        XCTAssertEqual(item.runtimeLaunchArguments(runtimePath: cliURL.path).first, item.sourceBuildSpec?.runtimeArgumentFlag)
    }

    func testPiAdapterRequiresPiRuntimeCLI() throws {
        let directory = try makeDirectory()
        let adapterURL = try makeFile(in: directory, named: "pi-acp", executable: true)
        let item = try XCTUnwrap(LibraryCatalog.find("acp-pi"))

        var results = SystemAgentProbe.detect(catalog: [item], searchPaths: [directory.path])
        var installation = try XCTUnwrap(results[item.id])
        XCTAssertEqual(installation.status, .incomplete)
        XCTAssertFalse(installation.isSystemInstalled)
        XCTAssertTrue(installation.requiresCLI)
        XCTAssertEqual(installation.adapter?.path, adapterURL.standardizedFileURL.path)
        XCTAssertNil(installation.cli)

        let cliURL = try makeFile(in: directory, named: "pi", executable: true)
        results = SystemAgentProbe.detect(catalog: [item], searchPaths: [directory.path])
        installation = try XCTUnwrap(results[item.id])
        XCTAssertEqual(installation.status, .installed)
        XCTAssertTrue(installation.isSystemInstalled)
        XCTAssertEqual(installation.adapter?.path, adapterURL.standardizedFileURL.path)
        XCTAssertEqual(installation.cli?.path, cliURL.standardizedFileURL.path)
    }

    func testDetectReportsCLIOnlyWhenAdapterIsMissing() throws {
        let directory = try makeDirectory()
        let claudeURL = try makeFile(in: directory, named: "claude", executable: true)
        let codexURL = try makeFile(in: directory, named: "codex", executable: true)

        let results = SystemAgentProbe.detect(
            catalog: LibraryCatalog.items,
            searchPaths: [directory.path]
        )

        let claude = try XCTUnwrap(results["acp-claude"])
        XCTAssertEqual(claude.status, .cliOnly)
        XCTAssertFalse(claude.isSystemInstalled)
        XCTAssertNil(claude.adapter)
        XCTAssertEqual(claude.cli?.path, claudeURL.standardizedFileURL.path)

        let codex = try XCTUnwrap(results["acp-codex"])
        XCTAssertEqual(codex.status, .cliOnly)
        XCTAssertEqual(codex.cli?.path, codexURL.standardizedFileURL.path)
        XCTAssertEqual(codex.adapterNames, ["codex-acp"])

        XCTAssertEqual(results["acp-amp"]?.status, .missing)
    }

    func testSearchPathsDeduplicatesAndIncludesManagedAgentsDirectory() {
        let paths = SystemAgentProbe.searchPaths(loginPath: "/usr/bin:/bin:/usr/bin")
        XCTAssertEqual(paths.prefix(2), ["/usr/bin", "/bin"])
        XCTAssertEqual(Set(paths).count, paths.count, "搜索目录不应重复")
        let managed = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".polygate/agents", isDirectory: true)
            .standardizedFileURL.path
        XCTAssertTrue(paths.contains(managed))
        XCTAssertTrue(paths.contains("/opt/homebrew/bin"))
        XCTAssertTrue(paths.contains("/usr/local/bin"))
    }

    func testSearchPathsUsesInjectedAgentsDirectory() {
        let custom = URL(fileURLWithPath: "/tmp/polygate-custom-agents", isDirectory: true)
        let paths = SystemAgentProbe.searchPaths(
            loginPath: "/usr/bin:/bin",
            agentsDirectory: custom
        )
        XCTAssertTrue(paths.contains(custom.standardizedFileURL.path))
        let defaultManaged = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".polygate/agents", isDirectory: true)
            .standardizedFileURL.path
        XCTAssertFalse(paths.contains(defaultManaged))
    }

    func testLoginShellPathDoesNotHangWhenBackgroundJobInheritsStdout() throws {
        let startupDir = try makeDirectory()
        try Data("sleep 2 &\n".utf8).write(to: startupDir.appendingPathComponent(".zprofile"))
        let previous = ProcessInfo.processInfo.environment["ZDOTDIR"]
        setenv("ZDOTDIR", startupDir.path, 1)
        defer {
            if let previous {
                setenv("ZDOTDIR", previous, 1)
            } else {
                unsetenv("ZDOTDIR")
            }
        }

        let started = Date()
        let path = SystemAgentProbe.loginShellPath(timeout: 1.0)
        let elapsed = Date().timeIntervalSince(started)

        XCTAssertFalse(path.isEmpty)
        XCTAssertLessThan(elapsed, 1.0, "后台子进程持有 stdout 时不应等待管道 EOF")
    }

    func testFallbackLoginPathIsUsable() {
        let paths = SystemAgentProbe.searchPaths(loginPath: SystemAgentProbe.fallbackLoginPath)
        XCTAssertTrue(paths.contains("/usr/bin"))
        XCTAssertTrue(paths.contains("/opt/homebrew/bin"))
        XCTAssertTrue(SystemAgentProbe.fallbackLoginPath.contains("/usr/bin"))
        XCTAssertTrue(SystemAgentProbe.fallbackLoginPath.contains("/bin"))
    }

    func testAdapterLaunchArgumentsMatchCatalogEntryPoints() throws {
        let claude = try XCTUnwrap(LibraryCatalog.find("acp-claude"))
        let codex = try XCTUnwrap(LibraryCatalog.find("acp-codex"))
        let cursor = try XCTUnwrap(LibraryCatalog.find("acp-cursor"))
        let gemini = try XCTUnwrap(LibraryCatalog.find("acp-gemini"))
        let opencode = try XCTUnwrap(LibraryCatalog.find("acp-opencode"))
        let cline = try XCTUnwrap(LibraryCatalog.find("acp-cline"))
        let qwen = try XCTUnwrap(LibraryCatalog.find("acp-qwen"))
        let codewhale = try XCTUnwrap(LibraryCatalog.find("acp-codewhale"))
        let hermes = try XCTUnwrap(LibraryCatalog.find("acp-hermes"))

        XCTAssertEqual(claude.systemLaunchArguments, [])
        XCTAssertEqual(codex.systemLaunchArguments, [])
        XCTAssertEqual(cursor.systemLaunchArguments, ["acp"])
        XCTAssertEqual(gemini.systemLaunchArguments, ["--acp"])
        XCTAssertEqual(opencode.systemLaunchArguments, ["acp"])
        XCTAssertEqual(cline.systemLaunchArguments, ["--acp"])
        XCTAssertEqual(qwen.systemLaunchArguments, ["--acp"])
        XCTAssertEqual(codewhale.systemLaunchArguments, ["serve", "--acp"])
        XCTAssertEqual(hermes.systemLaunchArguments, [])

        XCTAssertEqual(LibraryCatalog.find("mcp-github")?.systemAdapterExecutables, [])
        XCTAssertEqual(LibraryCatalog.find("doc-acp-intro")?.systemAdapterExecutables, [])
    }

   @MainActor
   func testStoreExposesPendingDetectionStateAndSystemCount() throws {
       let store = makeLibraryStore()
       XCTAssertNil(store.lastSystemDetection)
       XCTAssertTrue(store.systemInstallations.isEmpty)
       XCTAssertEqual(store.installedSystemAgentCount, 0)
       XCTAssertNil(store.systemInstallation(for: LibraryCatalog.find("acp-claude")!))
       XCTAssertNil(store.systemInstallation(for: LibraryCatalog.find("mcp-github")!))
   }
}
