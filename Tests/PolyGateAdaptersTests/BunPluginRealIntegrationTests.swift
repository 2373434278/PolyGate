import XCTest
import PolyGateAdapters
import PolyGateCore
import PolyGateDomain

final class BunPluginRealIntegrationTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("polygate-real-bun-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let root {
            try? FileManager.default.removeItem(at: root)
        }
    }

    private func requireRealBunTests() throws {
        guard ProcessInfo.processInfo.environment["POLYGATE_RUN_REAL_BUN_PLUGIN_TESTS"] == "1" else {
            throw XCTSkip("设置 POLYGATE_RUN_REAL_BUN_PLUGIN_TESTS=1 后才运行真实 Bun 下载与 npm 物化测试")
        }
    }

    func testRealRuntimeInstallAndNpmPluginMaterialization() async throws {
        try requireRealBunTests()
        let architecture = try HostArchitecture().currentArchitecture()
        let staging = root.appendingPathComponent("staging", isDirectory: true)
        try FileManager.default.createDirectory(
            at: staging,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let installer = BunRuntimeInstaller()
        let verified = try await installer.install(
            plan: .current,
            architecture: architecture,
            stagingDirectory: staging,
            onStage: { _ in }
        )
        XCTAssertEqual(verified.version, BunRuntimePlan.current.version)
        XCTAssertTrue(FileManager.default.isExecutableFile(atPath: verified.binaryURL.path))

        let pluginRoot = root.appendingPathComponent("plugin", isDirectory: true)
        let cache = root.appendingPathComponent("cache", isDirectory: true)
        try FileManager.default.createDirectory(at: pluginRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
        let manifest = PluginManifest(
            id: "is-number",
            name: "is-number",
            summary: "真实 npm 物化验证",
            authors: ["Jon Schlinkert"],
            tags: ["test"],
            icon: nil,
            license: "MIT",
            homepage: URL(string: "https://github.com/jonschlinkert/is-number"),
            repo: URL(string: "https://github.com/jonschlinkert/is-number.git"),
            distribution: PluginDistribution(kind: .npm, package: "is-number", version: "7.0.0"),
            entry: "node_modules/is-number/index.js",
            args: [],
            runtimeRequirement: ">=1.5.0 <2.0.0",
            source: .marketplace
        )
        let materializer = BunPluginMaterializer()
        let result = try await materializer.materialize(
            manifest: manifest,
            runtimeBinaryURL: verified.binaryURL,
            stagingDirectory: pluginRoot,
            cacheDirectory: cache,
            onStage: { _ in }
        )
        XCTAssertEqual(result.manifestDigest, try PluginManifestDigest.digest(of: manifest))
        XCTAssertEqual(result.entryRelativePath, manifest.entry)
        let entry = pluginRoot.appendingPathComponent(manifest.entry, isDirectory: false)
        XCTAssertTrue(FileManager.default.fileExists(atPath: entry.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: pluginRoot.appendingPathComponent("bun.lock").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: pluginRoot.appendingPathComponent("bunfig.toml").path))
    }
}
