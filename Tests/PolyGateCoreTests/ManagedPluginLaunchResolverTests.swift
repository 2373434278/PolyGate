import XCTest
import PolyGateCore
import PolyGateDomain
import PolyGateTestSupport

final class ManagedPluginLaunchResolverTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("polygate-launch-resolver-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let root {
            try? FileManager.default.removeItem(at: root)
        }
    }

    private func makeManifest(
        id: String = "demo-plugin",
        version: String = "1.0.0",
        runtimeRequirement: String = ">=1.5.0 <2.0.0",
        entry: String = "node_modules/@polygate/demo-plugin/index.js",
        args: [String] = ["--acp"]
    ) -> PluginManifest {
        PluginManifest(
            id: id,
            name: "Demo Plugin",
            summary: "测试用插件清单",
            authors: ["PolyGate"],
            tags: ["acp"],
            icon: "agent-default",
            license: "MIT",
            homepage: URL(string: "https://example.com/demo"),
            repo: URL(string: "https://example.com/demo.git"),
            distribution: PluginDistribution(
                kind: .npm,
                package: "@polygate/\(id)",
                version: version
            ),
            entry: entry,
            args: args,
            runtimeRequirement: runtimeRequirement,
            source: .builtin
        )
    }

    private func makeRuntimeInstallation(version: String = "1.5.0") -> BunRuntimeInstallation {
        let asset = BunRuntimePlan.current.arm64
        return BunRuntimeInstallation(
            version: version,
            architecture: .arm64,
            sha256: asset.sha256,
            binaryRelativePath: "bun",
            sourceURL: asset.url,
            byteSize: asset.byteSize,
            installedAt: Date(timeIntervalSince1970: 500)
        )
    }

    private func makeConfig(pluginID: String? = "demo-plugin") -> AgentConfig {
        AgentConfig(
            name: "Demo Agent",
            command: AgentConfig.pluginCommandSentinel(for: "demo-plugin"),
            arguments: [],
            environment: [:],
            enabled: true,
            libraryId: "acp-claude",
            pluginID: pluginID
        )
    }

    private func makeCoordinator(
        store: FakeManagedRuntimeStore,
        builtin: [PluginManifest] = []
    ) -> ManagedRuntimeCoordinator {
        ManagedRuntimeCoordinator(
            plan: .current,
            hostArchitecture: FakeHostArchitecture(.arm64),
            installer: FakeBunRuntimeInstaller(),
            runtimeStore: store,
            pluginStore: store,
            materializer: FakePluginMaterializer(),
            packageSecurityChecker: FakePluginPackageSecurityChecker(),
            marketplaceClient: FakePluginIndexClient(),
            builtinCatalog: PluginCatalogIndex(
                generatedAt: "2027-01-01T00:00:00Z",
                plugins: builtin
            ),
            acquireMutationGate: {
                .acquired(ManagedRuntimeMutationLease(release: {}))
            },
            now: { Date(timeIntervalSince1970: 2_000) }
        )
    }

    private func prepareReadyRuntime(
        store: FakeManagedRuntimeStore,
        coordinator: ManagedRuntimeCoordinator
    ) async {
        store.setInstallation(makeRuntimeInstallation())
        _ = await coordinator.reconcileOnLaunch()
    }

    private func createExecutableRuntimeBinary() throws {
        let binary = root.appendingPathComponent("bun", isDirectory: false)
        try Data("#!/bin/sh\n".utf8).write(to: binary)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: binary.path)
    }

    private func createEntryFile(for manifest: PluginManifest) throws -> URL {
        let url = root
            .appendingPathComponent("plugins", isDirectory: true)
            .appendingPathComponent(manifest.id, isDirectory: true)
            .appendingPathComponent(manifest.version, isDirectory: true)
            .appendingPathComponent(manifest.entry, isDirectory: false)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data("// entry".utf8).write(to: url)
        return url
    }

    private func makeInstallation(
        manifest: PluginManifest,
        digest: String? = nil
    ) throws -> PluginInstallation {
        PluginInstallation(
            pluginID: manifest.id,
            version: manifest.version,
            manifestDigest: try digest ?? PluginManifestDigest.digest(of: manifest),
            entryRelativePath: manifest.entry,
            requiredRuntimeRange: manifest.runtimeRequirement,
            installedAt: Date(timeIntervalSince1970: 2_000),
            source: .builtin
        )
    }

    func testResolveLaunchPlanReturnsNilWhenNoPluginBound() async throws {
        let store = FakeManagedRuntimeStore(root: root)
        let coordinator = makeCoordinator(store: store)
        let plan = try await coordinator.resolveLaunchPlan(for: makeConfig(pluginID: nil))
        XCTAssertNil(plan)
    }

    func testResolveLaunchPlanRequiresReadyRuntime() async throws {
        let manifest = makeManifest()
        let store = FakeManagedRuntimeStore(root: root)
        let coordinator = makeCoordinator(store: store, builtin: [manifest])

        do {
            _ = try await coordinator.resolveLaunchPlan(for: makeConfig())
            XCTFail("未安装运行时不应解析启动计划")
        } catch let error as GatewayError {
            XCTAssertEqual(error.code, .runtimeNotInstalled)
            XCTAssertEqual(error.code.rawValue, "RUNTIME_NOT_INSTALLED")
        }
    }

    func testResolveLaunchPlanRequiresInstalledPlugin() async throws {
        let store = FakeManagedRuntimeStore(root: root)
        let coordinator = makeCoordinator(store: store)
        await prepareReadyRuntime(store: store, coordinator: coordinator)

        do {
            _ = try await coordinator.resolveLaunchPlan(for: makeConfig())
            XCTFail("未安装插件不应解析启动计划")
        } catch let error as GatewayError {
            XCTAssertEqual(error.code, .pluginNotInstalled)
            XCTAssertEqual(error.code.rawValue, "PLUGIN_NOT_INSTALLED")
        }
    }

    func testResolveLaunchPlanRejectsIncompatibleRuntime() async throws {
        let manifest = makeManifest(runtimeRequirement: ">=2.0.0 <3.0.0")
        let store = FakeManagedRuntimeStore(root: root)
        let installation = try makeInstallation(manifest: manifest)
        try store.commitPluginInstallation(installation, manifest: manifest, stagingDirectory: root)
        let coordinator = makeCoordinator(store: store, builtin: [manifest])
        await prepareReadyRuntime(store: store, coordinator: coordinator)

        let snapshot = await coordinator.snapshot()
        XCTAssertEqual(
            snapshot.pluginStatuses[manifest.id],
            .incompatible(required: manifest.runtimeRequirement, current: "1.5.0")
        )
        do {
            _ = try await coordinator.resolveLaunchPlan(for: makeConfig())
            XCTFail("运行时约束不满足应失败")
        } catch let error as GatewayError {
            XCTAssertEqual(error.code, .pluginIncompatible)
            XCTAssertEqual(error.code.rawValue, "PLUGIN_INCOMPATIBLE")
        }
    }

    func testResolveLaunchPlanRejectsMissingEntryThenReturnsManagedPlan() async throws {
        let manifest = makeManifest(args: ["--acp", "--verbose"])
        let store = FakeManagedRuntimeStore(root: root)
        let coordinator = makeCoordinator(store: store, builtin: [manifest])
        await prepareReadyRuntime(store: store, coordinator: coordinator)
        _ = try await coordinator.installPlugin(id: manifest.id)

        do {
            _ = try await coordinator.resolveLaunchPlan(for: makeConfig())
            XCTFail("入口缺失应失败")
        } catch let error as GatewayError {
            XCTAssertEqual(error.code, .pluginIntegrityFailed)
            XCTAssertEqual(error.code.rawValue, "PLUGIN_INTEGRITY_FAILED")
        }

        let entry = try createEntryFile(for: manifest)
        try createExecutableRuntimeBinary()
        let plan = try await coordinator.resolveLaunchPlan(for: makeConfig())
        let runtimeBinary = root.appendingPathComponent("bun", isDirectory: false)
        XCTAssertEqual(plan?.executablePath, runtimeBinary.path)
        XCTAssertEqual(plan?.arguments, [entry.path, "--acp", "--verbose"])
        XCTAssertEqual(plan?.pathPrepend, root.path)
        XCTAssertEqual(plan?.environmentOverrides, [:])
    }

    func testResolveLaunchPlanRejectsInstallationValidationFailure() async throws {
        let manifest = makeManifest()
        let store = FakeManagedRuntimeStore(root: root)
        let coordinator = makeCoordinator(store: store, builtin: [manifest])
        await prepareReadyRuntime(store: store, coordinator: coordinator)
        _ = try await coordinator.installPlugin(id: manifest.id)
        _ = try createEntryFile(for: manifest)
        try createExecutableRuntimeBinary()
        store.setPluginValidationReason("插件目录与记录不一致")

        do {
            _ = try await coordinator.resolveLaunchPlan(for: makeConfig())
            XCTFail("校验失败应拒绝启动")
        } catch let error as GatewayError {
            XCTAssertEqual(error.code, .pluginIntegrityFailed)
            XCTAssertTrue(error.message.contains("插件目录与记录不一致"), error.message)
        }
    }

    func testResolveLaunchPlanRejectsManifestDigestMismatch() async throws {
        let manifest = makeManifest()
        let store = FakeManagedRuntimeStore(root: root)
        let installation = try makeInstallation(
            manifest: manifest,
            digest: String(repeating: "0", count: 64)
        )
        try store.commitPluginInstallation(installation, manifest: manifest, stagingDirectory: root)
        let coordinator = makeCoordinator(store: store, builtin: [manifest])
        await prepareReadyRuntime(store: store, coordinator: coordinator)
        _ = try createEntryFile(for: manifest)
        try createExecutableRuntimeBinary()
        store.setPluginValidationReason("清单摘要与安装记录不一致")

        do {
            _ = try await coordinator.resolveLaunchPlan(for: makeConfig())
            XCTFail("存储层报告摘要不一致时应拒绝启动")
        } catch let error as GatewayError {
            XCTAssertEqual(error.code, .pluginIntegrityFailed)
            XCTAssertTrue(error.message.contains("摘要"), error.message)
        }
    }

    func testResolveLaunchPlanRejectsMissingManifestMarker() async throws {
        let manifest = makeManifest()
        let store = FakeManagedRuntimeStore(root: root)
        let installation = try makeInstallation(manifest: manifest)
        store.setPluginInstallations([installation])
        let coordinator = makeCoordinator(store: store, builtin: [manifest])
        await prepareReadyRuntime(store: store, coordinator: coordinator)
        _ = try createEntryFile(for: manifest)
        try createExecutableRuntimeBinary()

        do {
            _ = try await coordinator.resolveLaunchPlan(for: makeConfig())
            XCTFail("清单标记缺失应拒绝启动")
        } catch let error as GatewayError {
            XCTAssertEqual(error.code, .pluginIntegrityFailed)
        }
    }
}
