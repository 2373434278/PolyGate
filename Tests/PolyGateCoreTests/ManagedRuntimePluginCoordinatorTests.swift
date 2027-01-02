import XCTest
import PolyGateCore
import PolyGateDomain
import PolyGateTestSupport

final class ManagedRuntimePluginCoordinatorTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("polygate-plugin-coordinator-\(UUID().uuidString)", isDirectory: true)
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
        args: [String] = ["--acp"],
        source: PluginSource = .builtin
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
            source: source
        )
    }

    private func makeRuntimeInstallation(
        version: String = "1.5.0"
    ) -> BunRuntimeInstallation {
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

    private func makeCatalog(_ manifests: [PluginManifest]) -> PluginCatalogIndex {
        PluginCatalogIndex(generatedAt: "2027-01-01T00:00:00Z", plugins: manifests)
    }

    private func makeCoordinator(
        plan: BunRuntimePlan = .current,
        store: FakeManagedRuntimeStore,
        materializer: FakePluginMaterializer = FakePluginMaterializer(),
        packageSecurityChecker: FakePluginPackageSecurityChecker = FakePluginPackageSecurityChecker(),
        marketplaceClient: FakePluginIndexClient = FakePluginIndexClient(),
        gate: FakeMutationGate = FakeMutationGate(),
        installer: FakeBunRuntimeInstaller = FakeBunRuntimeInstaller(),
        builtin: [PluginManifest] = []
    ) -> ManagedRuntimeCoordinator {
        ManagedRuntimeCoordinator(
            plan: plan,
            hostArchitecture: FakeHostArchitecture(.arm64),
            installer: installer,
            runtimeStore: store,
            pluginStore: store,
            materializer: materializer,
            packageSecurityChecker: packageSecurityChecker,
            marketplaceClient: marketplaceClient,
            builtinCatalog: makeCatalog(builtin),
            acquireMutationGate: { await gate.acquire() },
            now: { Date(timeIntervalSince1970: 2_000) }
        )
    }

    private func prepareReadyRuntime(
        store: FakeManagedRuntimeStore,
        coordinator: ManagedRuntimeCoordinator,
        version: String = "1.5.0"
    ) async {
        store.setInstallation(makeRuntimeInstallation(version: version))
        _ = await coordinator.reconcileOnLaunch()
    }

    private func makeInstallation(
        manifest: PluginManifest,
        digest: String? = nil,
        source: PluginSource = .builtin
    ) throws -> PluginInstallation {
        PluginInstallation(
            pluginID: manifest.id,
            version: manifest.version,
            manifestDigest: try digest ?? PluginManifestDigest.digest(of: manifest),
            entryRelativePath: manifest.entry,
            requiredRuntimeRange: manifest.runtimeRequirement,
            installedAt: Date(timeIntervalSince1970: 2_000),
            source: source
        )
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

    func testInstallPluginWithoutReadyRuntimeFailsWithoutMaterializing() async throws {
        let manifest = makeManifest()
        let store = FakeManagedRuntimeStore(root: root)
        let materializer = FakePluginMaterializer()
        let coordinator = makeCoordinator(
            store: store,
            materializer: materializer,
            builtin: [manifest]
        )

        do {
            _ = try await coordinator.installPlugin(id: manifest.id)
            XCTFail("未安装运行时不应安装插件")
        } catch let error as PluginManagementError {
            XCTAssertEqual(error.code, .pluginInstallFailed)
            XCTAssertTrue(error.message.contains("未就绪"), error.message)
        }
        let snapshot = await coordinator.snapshot()
        XCTAssertEqual(snapshot.pluginErrors[manifest.id]?.code, .pluginInstallFailed)
        XCTAssertEqual(snapshot.pluginStatuses[manifest.id], .notInstalled)
        let callCount = await materializer.callCount
        XCTAssertEqual(callCount, 0)
        XCTAssertTrue(try store.loadPluginInstallations().isEmpty)
    }

    func testInstallPluginPublishesStagesCommitsOnceAndIsIdempotent() async throws {
        let manifest = makeManifest()
        let store = FakeManagedRuntimeStore(root: root)
        let materializer = FakePluginMaterializer()
        let gate = FakeMutationGate()
        let coordinator = makeCoordinator(
            store: store,
            materializer: materializer,
            gate: gate,
            builtin: [manifest]
        )
        await prepareReadyRuntime(store: store, coordinator: coordinator)

        let installation = try await coordinator.installPlugin(id: manifest.id)
        XCTAssertEqual(installation.pluginID, manifest.id)
        XCTAssertEqual(installation.version, manifest.version)
        XCTAssertEqual(installation.manifestDigest, try PluginManifestDigest.digest(of: manifest))
        XCTAssertEqual(installation.entryRelativePath, manifest.entry)
        XCTAssertEqual(installation.requiredRuntimeRange, manifest.runtimeRequirement)
        XCTAssertEqual(installation.installedAt, Date(timeIntervalSince1970: 2_000))
        XCTAssertEqual(installation.source, .builtin)
        XCTAssertEqual(try store.loadPluginInstallations(), [installation])

        let snapshot = await coordinator.snapshot()
        XCTAssertEqual(
            snapshot.pluginStatuses[manifest.id],
            .installed(installation: installation, updateAvailable: false)
        )
        XCTAssertNil(snapshot.pluginErrors[manifest.id])
        let callCount = await materializer.callCount
        let lastCache = await materializer.lastCacheDirectory
        XCTAssertEqual(callCount, 1)
        XCTAssertEqual(lastCache, root.appendingPathComponent("plugin-cache", isDirectory: true))
        let releaseCount = await gate.releaseCount
        XCTAssertEqual(releaseCount, 1)

        let again = try await coordinator.installPlugin(id: manifest.id)
        XCTAssertEqual(again, installation)
        let callCountAfter = await materializer.callCount
        let acquireCount = await gate.acquireCount
        XCTAssertEqual(callCountAfter, 1)
        XCTAssertEqual(acquireCount, 1)
    }

    func testInstallPluginRejectsRuntimeConstraintMismatch() async throws {
        let manifest = makeManifest(runtimeRequirement: ">=2.0.0 <3.0.0")
        let store = FakeManagedRuntimeStore(root: root)
        let materializer = FakePluginMaterializer()
        let coordinator = makeCoordinator(
            store: store,
            materializer: materializer,
            builtin: [manifest]
        )
        await prepareReadyRuntime(store: store, coordinator: coordinator)

        do {
            _ = try await coordinator.installPlugin(id: manifest.id)
            XCTFail("不兼容运行时约束应拒绝安装")
        } catch let error as PluginManagementError {
            XCTAssertEqual(error.code, .pluginIncompatible)
            XCTAssertEqual(error.code.rawValue, "PLUGIN_INCOMPATIBLE")
        }
        let callCount = await materializer.callCount
        XCTAssertEqual(callCount, 0)
        XCTAssertTrue(try store.loadPluginInstallations().isEmpty)
    }

    func testInstallPluginRejectsMaterializationDigestMismatch() async throws {
        let manifest = makeManifest()
        let store = FakeManagedRuntimeStore(root: root)
        let materializer = FakePluginMaterializer(
            result: VerifiedPluginMaterialization(
                manifestDigest: String(repeating: "0", count: 64),
                entryRelativePath: manifest.entry
            )
        )
        let coordinator = makeCoordinator(
            store: store,
            materializer: materializer,
            builtin: [manifest]
        )
        await prepareReadyRuntime(store: store, coordinator: coordinator)

        do {
            _ = try await coordinator.installPlugin(id: manifest.id)
            XCTFail("摘要不一致应拒绝提交")
        } catch let error as PluginManagementError {
            XCTAssertEqual(error.code, .pluginIntegrityFailed)
            XCTAssertEqual(error.code.rawValue, "PLUGIN_INTEGRITY_FAILED")
        }
        let snapshot = await coordinator.snapshot()
        XCTAssertEqual(snapshot.pluginErrors[manifest.id]?.code, .pluginIntegrityFailed)
        XCTAssertEqual(snapshot.pluginStatuses[manifest.id], .notInstalled)
        XCTAssertTrue(try store.loadPluginInstallations().isEmpty)
    }

    func testConcurrentPluginInstallRejectedBusyAndCancellationLeavesNoState() async throws {
        let manifest = makeManifest()
        let pauseGate = PauseGate()
        let materializer = FakePluginMaterializer(pauseGate: pauseGate)
        let store = FakeManagedRuntimeStore(root: root)
        let gate = FakeMutationGate()
        let coordinator = makeCoordinator(
            store: store,
            materializer: materializer,
            gate: gate,
            builtin: [manifest]
        )
        await prepareReadyRuntime(store: store, coordinator: coordinator)

        let first = Task { try await coordinator.installPlugin(id: manifest.id) }
        await pauseGate.waitUntilStarted()
        let inProgress = await coordinator.snapshot()
        XCTAssertEqual(inProgress.pluginStatuses[manifest.id], .installing(stage: .downloadingDependencies))

        do {
            _ = try await coordinator.installPlugin(id: manifest.id)
            XCTFail("并发安装应返回 BUSY")
        } catch let error as PluginManagementError {
            XCTAssertEqual(error.code, .pluginBusy)
            XCTAssertEqual(error.code.rawValue, "PLUGIN_BUSY")
        }

        await coordinator.cancelPluginOperation(id: manifest.id)
        await pauseGate.release()
        do {
            _ = try await first.value
            XCTFail("已取消的安装应失败")
        } catch is CancellationError {
            // 取消传播给调用方，由 UI 识别为取消而非失败。
        } catch {
            XCTFail("取消应抛出 CancellationError，实际为 \(error)")
        }
        let snapshot = await coordinator.snapshot()
        XCTAssertEqual(snapshot.pluginStatuses[manifest.id], .notInstalled)
        XCTAssertNil(snapshot.pluginErrors[manifest.id])
        XCTAssertTrue(try store.loadPluginInstallations().isEmpty)
        let acquireCount = await gate.acquireCount
        XCTAssertEqual(acquireCount, 0, "取消发生在提交窗口之前，不应获取独占许可")
    }

    func testUpdatePluginSwitchesVersionAndFailurePreservesInstalledVersion() async throws {
        let builtin = makeManifest(version: "1.0.0")
        let remote11 = makeManifest(version: "1.1.0", source: .marketplace)
        let remote12 = makeManifest(version: "1.2.0", source: .marketplace)
        let store = FakeManagedRuntimeStore(root: root)
        let materializer = FakePluginMaterializer()
        let client = FakePluginIndexClient()
        let coordinator = makeCoordinator(
            store: store,
            materializer: materializer,
            marketplaceClient: client,
            builtin: [builtin]
        )
        await prepareReadyRuntime(store: store, coordinator: coordinator)
        _ = try await coordinator.installPlugin(id: builtin.id)

        await client.setSnapshot(
            PluginMarketplaceSnapshot(
                index: makeCatalog([remote11]),
                verifiedAt: Date(timeIntervalSince1970: 3_000),
                isStale: false
            )
        )
        _ = try await coordinator.refreshPluginCatalog()
        let updatedAvailable = await coordinator.snapshot()
        guard case let .installed(installed10, hasUpdate) = updatedAvailable.pluginStatuses[builtin.id] else {
            return XCTFail("期望已安装且有更新")
        }
        XCTAssertEqual(installed10.version, "1.0.0")
        XCTAssertTrue(hasUpdate)

        let installation11 = try await coordinator.updatePlugin(id: builtin.id)
        XCTAssertEqual(installation11.version, "1.1.0")
        XCTAssertEqual(installation11.source, .marketplace)
        XCTAssertEqual(try store.loadPluginInstallations(), [installation11])
        let afterUpdate = await coordinator.snapshot()
        XCTAssertEqual(
            afterUpdate.pluginStatuses[builtin.id],
            .installed(installation: installation11, updateAvailable: false)
        )
        let callCount = await materializer.callCount
        XCTAssertEqual(callCount, 2)

        await client.setSnapshot(
            PluginMarketplaceSnapshot(
                index: makeCatalog([remote12]),
                verifiedAt: Date(timeIntervalSince1970: 4_000),
                isStale: false
            )
        )
        _ = try await coordinator.refreshPluginCatalog()
        await materializer.setError(PluginManagementError(code: .pluginInstallFailed, message: "npm 下载失败"))
        do {
            _ = try await coordinator.updatePlugin(id: builtin.id)
            XCTFail("更新失败应抛出错误")
        } catch let error as PluginManagementError {
            XCTAssertEqual(error.code, .pluginInstallFailed)
        }
        XCTAssertEqual(try store.loadPluginInstallations(), [installation11])
        let afterFailure = await coordinator.snapshot()
        XCTAssertEqual(
            afterFailure.pluginStatuses[builtin.id],
            .installed(installation: installation11, updateAvailable: true)
        )
        XCTAssertEqual(afterFailure.pluginErrors[builtin.id]?.code, .pluginInstallFailed)

        await materializer.setError(nil)
        let installation12 = try await coordinator.updatePlugin(id: builtin.id)
        XCTAssertEqual(installation12.version, "1.2.0")
        XCTAssertEqual(try store.loadPluginInstallations(), [installation12])
    }

    func testRefreshCatalogMergesAndFallsBackToVerifiedCacheOnFailure() async throws {
        let builtin = makeManifest(version: "1.0.0")
        let remote = makeManifest(version: "1.1.0", source: .marketplace)
        let extra = makeManifest(id: "extra-plugin", version: "2.0.0", source: .marketplace)
        let remoteIndex = makeCatalog([remote, extra])
        let verifiedAt = Date(timeIntervalSince1970: 3_000)
        let cachedAt = Date(timeIntervalSince1970: 2_500)
        let store = FakeManagedRuntimeStore(root: root)
        let client = FakePluginIndexClient()
        let coordinator = makeCoordinator(
            store: store,
            marketplaceClient: client,
            builtin: [builtin]
        )

        await client.setSnapshot(
            PluginMarketplaceSnapshot(index: remoteIndex, verifiedAt: verifiedAt, isStale: false)
        )
        let refreshed = try await coordinator.refreshPluginCatalog()
        XCTAssertEqual(refreshed.verifiedAt, verifiedAt)
        XCTAssertFalse(refreshed.isStale)
        let fresh = await coordinator.snapshot()
        XCTAssertEqual(fresh.marketplacePlugins.map(\.id), [builtin.id, extra.id])
        XCTAssertEqual(fresh.marketplacePlugins.first?.version, "1.1.0")
        XCTAssertEqual(fresh.marketplaceVerifiedAt, verifiedAt)
        XCTAssertFalse(fresh.marketplaceIsStale)
        XCTAssertNil(fresh.marketplaceError)

        await client.setSnapshot(
            nil,
            cached: PluginMarketplaceSnapshot(index: remoteIndex, verifiedAt: cachedAt, isStale: true)
        )
        await client.setFetchError(
            PluginManagementError(code: .marketplaceUnavailable, message: "网络不可达")
        )
        do {
            _ = try await coordinator.refreshPluginCatalog()
            XCTFail("刷新失败应抛出错误")
        } catch let error as PluginManagementError {
            XCTAssertEqual(error.code, .marketplaceUnavailable)
        }
        let stale = await coordinator.snapshot()
        XCTAssertEqual(stale.marketplacePlugins.first?.version, "1.1.0")
        XCTAssertEqual(stale.marketplaceVerifiedAt, cachedAt)
        XCTAssertTrue(stale.marketplaceIsStale)
        XCTAssertEqual(stale.marketplaceError?.code, .marketplaceUnavailable)
        let fetchCount = await client.fetchCount
        XCTAssertEqual(fetchCount, 2)
    }

    func testRefreshCatalogSingleFlightSharesOneFetch() async throws {
        let pauseGate = PauseGate()
        let client = FakePluginIndexClient(pauseGate: pauseGate)
        let store = FakeManagedRuntimeStore(root: root)
        let coordinator = makeCoordinator(store: store, marketplaceClient: client)

        let first = Task { try await coordinator.refreshPluginCatalog() }
        let second = Task { try await coordinator.refreshPluginCatalog() }
        await pauseGate.waitUntilStarted()
        await pauseGate.release()
        let firstResult = try await first.value
        let secondResult = try await second.value
        XCTAssertEqual(firstResult, secondResult)
        let fetchCount = await client.fetchCount
        XCTAssertEqual(fetchCount, 1)
    }

    func testUninstallPluginRejectsBusyAndInUseThenRemoves() async throws {
        let manifest = makeManifest()
        let store = FakeManagedRuntimeStore(root: root)
        let gate = FakeMutationGate()
        let coordinator = makeCoordinator(store: store, gate: gate, builtin: [manifest])
        await prepareReadyRuntime(store: store, coordinator: coordinator)
        let installation = try await coordinator.installPlugin(id: manifest.id)

        await gate.setMode(.inUse)
        do {
            try await coordinator.uninstallPlugin(id: manifest.id)
            XCTFail("占用时应拒绝卸载")
        } catch let error as PluginManagementError {
            XCTAssertEqual(error.code, .pluginInUse)
            XCTAssertEqual(error.code.rawValue, "PLUGIN_IN_USE")
        }
        XCTAssertEqual(try store.loadPluginInstallations(), [installation])
        let afterInUse = await coordinator.snapshot()
        XCTAssertEqual(
            afterInUse.pluginStatuses[manifest.id],
            .installed(installation: installation, updateAvailable: false)
        )
        let releaseAfterInUse = await gate.releaseCount
        XCTAssertEqual(releaseAfterInUse, 1)

        await gate.setMode(.busy)
        do {
            try await coordinator.uninstallPlugin(id: manifest.id)
            XCTFail("有切换操作时应拒绝卸载")
        } catch let error as PluginManagementError {
            XCTAssertEqual(error.code, .pluginBusy)
        }
        XCTAssertEqual(try store.loadPluginInstallations(), [installation])

        await gate.setMode(.acquired)
        try await coordinator.uninstallPlugin(id: manifest.id)
        XCTAssertTrue(try store.loadPluginInstallations().isEmpty)
        let final = await coordinator.snapshot()
        XCTAssertEqual(final.pluginStatuses[manifest.id], .notInstalled)
        XCTAssertNil(final.pluginErrors[manifest.id])
        let releaseFinal = await gate.releaseCount
        XCTAssertEqual(releaseFinal, 2)
    }

    func testRollbackRechecksPluginCompatibilityAfterAcquiringGate() async throws {
        let manifest = makeManifest(runtimeRequirement: ">=1.6.0")
        let store = FakeManagedRuntimeStore(root: root)
        let gate = FakeMutationGate()
        let acquirePauseGate = PauseGate()
        await gate.setAcquireGate(acquirePauseGate)
        let coordinator = makeCoordinator(store: store, gate: gate, builtin: [manifest])
        store.setInstallation(makeRuntimeInstallation(version: "1.6.0"))
        store.setPreviousInstallation(makeRuntimeInstallation(version: "1.5.0"))
        _ = await coordinator.reconcileOnLaunch()

        let rollbackTask = Task { try await coordinator.rollbackRuntime() }
        await acquirePauseGate.waitUntilStarted()
        _ = try await coordinator.installPlugin(id: manifest.id)
        await acquirePauseGate.release()

        do {
            _ = try await rollbackTask.value
            XCTFail("获取许可后安装的插件与新运行时冲突时应拒绝回退")
        } catch let error as RuntimeManagementError {
            XCTAssertEqual(error.code, .incompatibleWithPlugins)
        }
        let snapshot = await coordinator.snapshot()
        guard case let .ready(readyInstallation) = snapshot.runtimeStatus else {
            return XCTFail("回退失败后运行时应保持 ready，实际 \(snapshot.runtimeStatus)")
        }
        XCTAssertEqual(readyInstallation.version, "1.6.0")
        XCTAssertEqual(try store.loadPreviousRuntimeInstallation()?.version, "1.5.0")
    }

    func testRuntimeUninstallRejectedWhilePluginInstalled() async throws {
        let manifest = makeManifest()
        let store = FakeManagedRuntimeStore(root: root)
        let gate = FakeMutationGate()
        let coordinator = makeCoordinator(store: store, gate: gate, builtin: [manifest])
        await prepareReadyRuntime(store: store, coordinator: coordinator)
        _ = try await coordinator.installPlugin(id: manifest.id)

        do {
            try await coordinator.uninstallRuntime()
            XCTFail("存在插件时应拒绝卸载运行时")
        } catch let error as RuntimeManagementError {
            XCTAssertEqual(error.code, .inUse)
            XCTAssertEqual(error.code.rawValue, "RUNTIME_IN_USE")
            XCTAssertTrue(error.message.contains(manifest.id), error.message)
        }
        let snapshot = await coordinator.snapshot()
        guard case .ready = snapshot.runtimeStatus else {
            return XCTFail("运行时状态应保持 ready")
        }
        XCTAssertEqual(store.removals, 0)
        XCTAssertEqual(try store.loadPluginInstallations().count, 1)
    }

    func testRuntimeInstallRejectsPluginIncompatibleWithNewPlan() async throws {
        let manifest = makeManifest(runtimeRequirement: ">=1.5.0 <2.0.0")
        let currentAsset = BunRuntimePlan.current.arm64
        let futurePlan = BunRuntimePlan(
            version: "2.0.0",
            arm64: currentAsset,
            x64: BunRuntimePlan.current.x64
        )
        let store = FakeManagedRuntimeStore(root: root)
        let coordinator = makeCoordinator(
            plan: futurePlan,
            store: store,
            builtin: [manifest]
        )
        await prepareReadyRuntime(store: store, coordinator: coordinator, version: "1.5.0")
        _ = try await coordinator.installPlugin(id: manifest.id)

        do {
            _ = try await coordinator.installRuntime()
            XCTFail("新运行时与已安装插件不兼容时应拒绝")
        } catch let error as RuntimeManagementError {
            XCTAssertEqual(error.code, .incompatibleWithPlugins)
            XCTAssertEqual(error.code.rawValue, "RUNTIME_INCOMPATIBLE_WITH_PLUGINS")
            XCTAssertTrue(error.message.contains(manifest.id), error.message)
        }
        XCTAssertEqual(store.commits, 0)
    }

    func testReconcileMarksBrokenPluginOnValidationFailureAndCleansStaging() async throws {
        let manifest = makeManifest()
        let store = FakeManagedRuntimeStore(root: root)
        let installation = try makeInstallation(manifest: manifest)
        try store.commitPluginInstallation(installation, manifest: manifest, stagingDirectory: root)
        store.setPluginValidationReason("入口文件缺失")
        let coordinator = makeCoordinator(store: store, builtin: [manifest])

        let snapshot = await coordinator.reconcileOnLaunch()
        XCTAssertEqual(snapshot.pluginStatuses[manifest.id], .broken(reason: "入口文件缺失"))
        XCTAssertEqual(store.pluginTemporaryCleanups, 1)
    }

    func testInstallPluginRepairsBrokenInstallation() async throws {
        let manifest = makeManifest()
        let store = FakeManagedRuntimeStore(root: root)
        let installation = try makeInstallation(manifest: manifest)
        try store.commitPluginInstallation(installation, manifest: manifest, stagingDirectory: root)
        store.setPluginValidationReason("入口文件缺失")
        let coordinator = makeCoordinator(store: store, builtin: [manifest])
        await prepareReadyRuntime(store: store, coordinator: coordinator)
        let broken = await coordinator.reconcileOnLaunch()
        XCTAssertEqual(broken.pluginStatuses[manifest.id], .broken(reason: "入口文件缺失"))

        let repaired = try await coordinator.installPlugin(id: manifest.id)
        let snapshot = await coordinator.snapshot()
        XCTAssertEqual(
            snapshot.pluginStatuses[manifest.id],
            .installed(installation: repaired, updateAvailable: false)
        )
        XCTAssertEqual(try store.loadPluginInstallations(), [repaired])
    }

    func testInstallPluginExposesSecurityStageAndPropagatesCancellation() async throws {
        let manifest = makeManifest()
        let pauseGate = PauseGate()
        let checker = FakePluginPackageSecurityChecker(pauseGate: pauseGate)
        let store = FakeManagedRuntimeStore(root: root)
        let coordinator = makeCoordinator(
            store: store,
            packageSecurityChecker: checker,
            builtin: [manifest]
        )
        await prepareReadyRuntime(store: store, coordinator: coordinator)

        let task = Task { try await coordinator.installPlugin(id: manifest.id) }
        await pauseGate.waitUntilStarted()
        let inProgress = await coordinator.snapshot()
        XCTAssertEqual(
            inProgress.pluginStatuses[manifest.id],
            .installing(stage: .checkingPackageSecurity)
        )
        let checked = await checker.checkedSpecs
        XCTAssertEqual(checked, ["@polygate/demo-plugin@1.0.0"])

        await coordinator.cancelPluginOperation(id: manifest.id)
        await pauseGate.release()
        do {
            _ = try await task.value
            XCTFail("取消后安全检查应传播取消")
        } catch is CancellationError {
            // 预期取消原样传播。
        }
        let afterCancel = await coordinator.snapshot()
        XCTAssertEqual(afterCancel.pluginStatuses[manifest.id], .notInstalled)
        XCTAssertNil(afterCancel.pluginErrors[manifest.id])
    }

    func testInstallPluginPreservesSecurityRejectionAndDiagnostic() async throws {
        let manifest = makeManifest()
        let checker = FakePluginPackageSecurityChecker(
            error: PluginManagementError(
                code: .pluginSecurityRejected,
                message: "npm 公告命中",
                diagnostic: .securityPolicyRejected
            )
        )
        let store = FakeManagedRuntimeStore(root: root)
        let coordinator = makeCoordinator(
            store: store,
            packageSecurityChecker: checker,
            builtin: [manifest]
        )
        await prepareReadyRuntime(store: store, coordinator: coordinator)

        do {
            _ = try await coordinator.installPlugin(id: manifest.id)
            XCTFail("安全检查拒绝应失败")
        } catch let error as PluginManagementError {
            XCTAssertEqual(error.code, .pluginSecurityRejected)
            XCTAssertEqual(error.diagnostic, .securityPolicyRejected)
        }
        let snapshot = await coordinator.snapshot()
        XCTAssertEqual(snapshot.pluginErrors[manifest.id]?.code, .pluginSecurityRejected)
        XCTAssertEqual(snapshot.pluginErrors[manifest.id]?.diagnostic, .securityPolicyRejected)
    }

    func testInstallPluginClassifiesMissingSecurityDiagnostic() async throws {
        let manifest = makeManifest()
        let checker = FakePluginPackageSecurityChecker(
            error: PluginManagementError(
                code: .pluginSecurityCheckFailed,
                message: "security policy rejected by advisory"
            )
        )
        let store = FakeManagedRuntimeStore(root: root)
        let coordinator = makeCoordinator(
            store: store,
            packageSecurityChecker: checker,
            builtin: [manifest]
        )
        await prepareReadyRuntime(store: store, coordinator: coordinator)

        do {
            _ = try await coordinator.installPlugin(id: manifest.id)
            XCTFail("安全检查失败应失败")
        } catch is PluginManagementError {
            // 预期映射为安全检查错误。
        }
        let snapshot = await coordinator.snapshot()
        XCTAssertEqual(
            snapshot.pluginErrors[manifest.id]?.diagnostic,
            .securityPolicyRejected
        )
    }

    func testReconcileExposesCorruptPluginStateAndKeepsCatalogStatuses() async throws {
        let manifest = makeManifest()
        let store = FakeManagedRuntimeStore(root: root)
        store.setPluginLoadError(
            PluginManagementError(code: .pluginCorruptState, message: "插件状态文件损坏")
        )
        let coordinator = makeCoordinator(store: store, builtin: [manifest])

        let snapshot = await coordinator.reconcileOnLaunch()
        XCTAssertEqual(snapshot.pluginStateError?.code, .pluginCorruptState)
        XCTAssertEqual(snapshot.pluginStateError?.code.rawValue, "PLUGIN_CORRUPT_STATE")
        XCTAssertEqual(snapshot.pluginStatuses[manifest.id], .notInstalled)
    }
}
