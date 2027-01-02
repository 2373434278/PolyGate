import XCTest
import PolyGateAdapters
import PolyGateCore
import PolyGateDomain

final class BuiltinPluginRealVerificationTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("polygate-builtin-real-bun-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let root {
            try? FileManager.default.removeItem(at: root)
        }
    }

    private func builtinManifests() throws -> [PluginManifest] {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Sources/PolyGateCore/Resources/Plugins/builtin.json")
        let index = try JSONDecoder().decode(PluginCatalogIndex.self, from: Data(contentsOf: url))
        return index.plugins
    }

    func testRealBunMaterializesAllBuiltinPlugins() async throws {
        guard ProcessInfo.processInfo.environment["POLYGATE_RUN_REAL_BUN_PLUGIN_TESTS"] == "1" else {
            throw XCTSkip("设置 POLYGATE_RUN_REAL_BUN_PLUGIN_TESTS=1 后才运行真实 Bun 下载与内置插件物化测试")
        }
        let architecture = try HostArchitecture().currentArchitecture()
        let runtimeStaging = root.appendingPathComponent("staging", isDirectory: true)
        try FileManager.default.createDirectory(
            at: runtimeStaging,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let verified = try await BunRuntimeInstaller().install(
            plan: .current,
            architecture: architecture,
            stagingDirectory: runtimeStaging,
            onStage: { _ in }
        )
        XCTAssertEqual(verified.version, BunRuntimePlan.current.version)

        let materializer = BunPluginMaterializer()
        let manifests = try builtinManifests()
        XCTAssertEqual(manifests.count, 4)
        for manifest in manifests {
            let pluginRoot = root.appendingPathComponent("\(manifest.id)/plugin", isDirectory: true)
            let cache = root.appendingPathComponent("\(manifest.id)/cache", isDirectory: true)
            try FileManager.default.createDirectory(at: pluginRoot, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
            let result = try await materializer.materialize(
                manifest: manifest,
                runtimeBinaryURL: verified.binaryURL,
                stagingDirectory: pluginRoot,
                cacheDirectory: cache,
                onStage: { _ in }
            )
            XCTAssertEqual(result.entryRelativePath, manifest.entry, manifest.id)
            XCTAssertEqual(result.manifestDigest, try PluginManifestDigest.digest(of: manifest), manifest.id)
            let entry = pluginRoot.appendingPathComponent(manifest.entry, isDirectory: false)
            XCTAssertTrue(FileManager.default.fileExists(atPath: entry.path), manifest.id)
            XCTAssertTrue(
                FileManager.default.fileExists(atPath: pluginRoot.appendingPathComponent("bun.lock").path),
                manifest.id
            )
        }
    }
}
