import XCTest
import PolyGateCore
import PolyGateDomain
import PolyGateTestSupport

final class ManagedRuntimeCoordinatorTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("polygate-runtime-coordinator-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let root {
            try? FileManager.default.removeItem(at: root)
        }
    }

    private func makeCoordinator(
        installer: FakeBunRuntimeInstaller = FakeBunRuntimeInstaller(),
        store: FakeManagedRuntimeStore? = nil,
        gate: FakeMutationGate = FakeMutationGate(),
        architecture: BunRuntimeArchitecture = .arm64,
        runtimeUpdater: FakeRuntimeUpdateChecker? = nil
    ) -> (ManagedRuntimeCoordinator, FakeManagedRuntimeStore, FakeMutationGate) {
        let store = store ?? FakeManagedRuntimeStore(root: root)
        let coordinator = ManagedRuntimeCoordinator(
            plan: .current,
            hostArchitecture: FakeHostArchitecture(architecture),
            installer: installer,
            runtimeStore: store,
            pluginStore: store,
            materializer: FakePluginMaterializer(),
            packageSecurityChecker: FakePluginPackageSecurityChecker(),
            marketplaceClient: FakePluginIndexClient(),
            runtimeUpdater: runtimeUpdater,
            builtinCatalog: PluginCatalogIndex(
                generatedAt: "2027-01-01T00:00:00Z",
                plugins: []
            ),
            acquireMutationGate: { await gate.acquire() },
            now: { Date(timeIntervalSince1970: 1_000) }
        )
        return (coordinator, store, gate)
    }

    private func makeInstallation(
        version: String = BunRuntimePlan.current.version,
        plan: BunRuntimePlan? = nil
    ) -> BunRuntimeInstallation {
        let asset = plan?.asset(for: .arm64) ?? BunRuntimePlan.current.arm64
        return BunRuntimeInstallation(
            version: version,
            architecture: .arm64,
            sha256: asset.sha256,
            binaryRelativePath: "bun",
            sourceURL: asset.url,
            byteSize: asset.byteSize,
            installedAt: Date(timeIntervalSince1970: 500),
            plan: plan
        )
    }

    private func makePlan(version: String) -> BunRuntimePlan {
        let base = "https://github.com/oven-sh/bun/releases/download/bun-v\(version)"
        let arm64 = BunRuntimeAsset(
            url: URL(string: "\(base)/bun-darwin-aarch64.zip")!,
            sha256: BunRuntimePlan.current.arm64.sha256,
            byteSize: BunRuntimePlan.current.arm64.byteSize
        )
        let x64 = BunRuntimeAsset(
            url: URL(string: "\(base)/bun-darwin-x64.zip")!,
            sha256: BunRuntimePlan.current.x64.sha256,
            byteSize: BunRuntimePlan.current.x64.byteSize
        )
        return BunRuntimePlan(version: version, arm64: arm64, x64: x64)
    }

    func testInstallRuntimePublishesStagesCommitsAndReleasesGate() async throws {
        let (coordinator, store, gate) = makeCoordinator()

        let installation = try await coordinator.installRuntime()
        let snapshot = await coordinator.snapshot()

        XCTAssertEqual(installation.version, BunRuntimePlan.current.version)
        XCTAssertEqual(installation.sha256, BunRuntimePlan.current.arm64.sha256)
        XCTAssertEqual(installation.installedAt, Date(timeIntervalSince1970: 1_000))
        XCTAssertEqual(store.commits, 1)
        XCTAssertEqual(store.temporaryCleanups, 1)
        guard case let .ready(readyInstallation) = snapshot.runtimeStatus else {
            return XCTFail("期望 ready，实际 \(snapshot.runtimeStatus)")
        }
        XCTAssertEqual(readyInstallation, installation)
        XCTAssertEqual(snapshot.runtimeBinaryPath, root.appendingPathComponent("bun").path)
        XCTAssertNil(snapshot.runtimeError)
        let acquireCount = await gate.acquireCount
        let releaseCount = await gate.releaseCount
        XCTAssertEqual(acquireCount, 1)
        XCTAssertEqual(releaseCount, 1)
    }

    /// 即使摘要与安装记录一致，持久化计划也不得指向 github.com 上任意仓库资产。
    func testRepairIgnoresPersistedPlanOutsidePinnedReleasePath() async throws {
        let store = FakeManagedRuntimeStore(root: root)
        let evilBase = "https://github.com/evil/repo/releases/download/bun-v1.5.0"
        let evilArm = BunRuntimeAsset(
            url: URL(string: "\(evilBase)/bun-darwin-aarch64.zip")!,
            sha256: BunRuntimePlan.current.arm64.sha256,
            byteSize: BunRuntimePlan.current.arm64.byteSize
        )
        let evilX64 = BunRuntimeAsset(
            url: URL(string: "\(evilBase)/bun-darwin-x64.zip")!,
            sha256: BunRuntimePlan.current.x64.sha256,
            byteSize: BunRuntimePlan.current.x64.byteSize
        )
        let evilPlan = BunRuntimePlan(version: "1.5.0", arm64: evilArm, x64: evilX64)
        let installation = makeInstallation(version: "1.5.0", plan: evilPlan)
        XCTAssertFalse(installation.hasConsistentPlan)
        store.setInstallation(installation)
        let installer = FakeBunRuntimeInstaller()
        let (coordinator, _, _) = makeCoordinator(installer: installer, store: store)

        _ = await coordinator.reconcileOnLaunch()
        _ = try await coordinator.installRuntime()

        let requested = await installer.requestedPlans
        XCTAssertEqual(requested.count, 1)
        XCTAssertEqual(requested.first?.arm64.url, BunRuntimePlan.current.arm64.url)
        XCTAssertEqual(requested.first?.x64.url, BunRuntimePlan.current.x64.url)
    }

    /// 修复安装必须忽略持久化记录中与内置固定计划不一致的运行时计划。
    func testRepairIgnoresUntrustedPersistedPlan() async throws {
        let store = FakeManagedRuntimeStore(root: root)
        let tampered = BunRuntimePlan(
            version: "1.6.0",
            arm64: BunRuntimePlan.current.arm64,
            x64: BunRuntimePlan.current.x64
        )
        store.setInstallation(makeInstallation(version: "1.5.0", plan: tampered))
        let (coordinator, _, _) = makeCoordinator(store: store)

        _ = await coordinator.reconcileOnLaunch()
        let repaired = try await coordinator.installRuntime()

        XCTAssertEqual(repaired.version, BunRuntimePlan.current.version)
    }

    func testConcurrentInstallIsRejectedAsBusy() async throws {
        let pauseGate = PauseGate()
        let installer = FakeBunRuntimeInstaller(gate: pauseGate)
        let (coordinator, store, _) = makeCoordinator(installer: installer)

        let first = Task { try await coordinator.installRuntime() }
        await pauseGate.waitUntilStarted()
        do {
            _ = try await coordinator.installRuntime()
            XCTFail("第二次安装应被拒绝")
        } catch let error as RuntimeManagementError {
            XCTAssertEqual(error.code, .busy)
            XCTAssertEqual(error.code.rawValue, "RUNTIME_BUSY")
        }
        await pauseGate.release()
        let installation = try await first.value
        XCTAssertEqual(installation.version, BunRuntimePlan.current.version)
        XCTAssertEqual(store.commits, 1)
        let installCount = await installer.installCount
        XCTAssertEqual(installCount, 1)
    }

    func testInstallFailureRestoresPriorStateAndDiscardsStaging() async throws {
        let store = FakeManagedRuntimeStore(root: root)
        let existing = makeInstallation(version: "1.4.0")
        store.setInstallation(existing)
        let failure = RuntimeManagementError(code: .checksumMismatch, message: "摘要不符")
        let installer = FakeBunRuntimeInstaller(outcomes: [.failure(failure)])
        let (coordinator, _, gate) = makeCoordinator(installer: installer, store: store)

        let initial = await coordinator.reconcileOnLaunch()
        XCTAssertEqual(initial.runtimeStatus, .ready(existing))

        do {
            _ = try await coordinator.installRuntime()
            XCTFail("安装应失败")
        } catch let error as RuntimeManagementError {
            XCTAssertEqual(error.code, .checksumMismatch)
        }
        let snapshot = await coordinator.snapshot()
        XCTAssertEqual(snapshot.runtimeStatus, .ready(existing))
        XCTAssertEqual(snapshot.runtimeError?.code, .checksumMismatch)
        let releaseCount = await gate.releaseCount
        XCTAssertEqual(releaseCount, 0)
        let stagedContents = try FileManager.default.contentsOfDirectory(atPath: root.path)
            .filter { $0.hasPrefix("staging-") }
        XCTAssertTrue(stagedContents.isEmpty)
    }

    func testInstallCancellationRestoresNotInstalledWithoutError() async throws {
        let installer = FakeBunRuntimeInstaller(outcomes: [.cancelled])
        let (coordinator, store, _) = makeCoordinator(installer: installer)

        do {
            _ = try await coordinator.installRuntime()
            XCTFail("安装应被取消")
        } catch is CancellationError {
            // 预期取消错误。
        }
        let snapshot = await coordinator.snapshot()
        XCTAssertEqual(snapshot.runtimeStatus, .notInstalled)
        XCTAssertNil(snapshot.runtimeError)
        XCTAssertEqual(store.commits, 0)
        let stagedContents = try FileManager.default.contentsOfDirectory(atPath: root.path)
            .filter { $0.hasPrefix("staging-") }
        XCTAssertTrue(stagedContents.isEmpty)
    }

    func testUninstallRejectsInUseAndKeepsInstallation() async throws {
        let store = FakeManagedRuntimeStore(root: root)
        let existing = makeInstallation()
        store.setInstallation(existing)
        let gate = FakeMutationGate(mode: .inUse)
        let (coordinator, _, _) = makeCoordinator(store: store, gate: gate)
        _ = await coordinator.reconcileOnLaunch()

        do {
            try await coordinator.uninstallRuntime()
            XCTFail("卸载应被占用拒绝")
        } catch let error as RuntimeManagementError {
            XCTAssertEqual(error.code, .inUse)
            XCTAssertEqual(error.code.rawValue, "RUNTIME_IN_USE")
        }
        let snapshot = await coordinator.snapshot()
        XCTAssertEqual(snapshot.runtimeStatus, .ready(existing))
        XCTAssertEqual(snapshot.runtimeError?.code, .inUse)
        XCTAssertEqual(store.removals, 0)
        let releaseCount = await gate.releaseCount
        XCTAssertEqual(releaseCount, 0)
    }

    func testUninstallReadyRuntimeRemovesStateAndCleansCache() async throws {
        let store = FakeManagedRuntimeStore(root: root)
        store.setInstallation(makeInstallation())
        let (coordinator, _, gate) = makeCoordinator(store: store)
        _ = await coordinator.reconcileOnLaunch()

        try await coordinator.uninstallRuntime()
        let snapshot = await coordinator.snapshot()
        XCTAssertEqual(snapshot.runtimeStatus, .notInstalled)
        XCTAssertNil(snapshot.runtimeBinaryPath)
        XCTAssertNil(snapshot.runtimeError)
        XCTAssertEqual(store.removals, 1)
        XCTAssertEqual(store.cacheCleanups, 1)
        let releaseCount = await gate.releaseCount
        XCTAssertEqual(releaseCount, 1)
    }

    func testReconcileMarksBrokenWhenValidationFails() async throws {
        let store = FakeManagedRuntimeStore(root: root)
        store.setInstallation(makeInstallation())
        store.setValidationReason("bun 可执行文件缺失")
        let (coordinator, _, _) = makeCoordinator(store: store)

        let snapshot = await coordinator.reconcileOnLaunch()
        guard case let .broken(reason) = snapshot.runtimeStatus else {
            return XCTFail("期望 broken，实际 \(snapshot.runtimeStatus)")
        }
        XCTAssertEqual(reason, "bun 可执行文件缺失")
        XCTAssertNil(snapshot.runtimeBinaryPath)
    }

    func testReconcileRestoresReadyInstallationFromStore() async throws {
        let store = FakeManagedRuntimeStore(root: root)
        let existing = makeInstallation()
        store.setInstallation(existing)
        let (coordinator, _, _) = makeCoordinator(store: store)

        let first = await coordinator.reconcileOnLaunch()
        let second = await coordinator.reconcileOnLaunch()
        XCTAssertEqual(first.runtimeStatus, .ready(existing))
        XCTAssertEqual(second.runtimeStatus, .ready(existing))
        XCTAssertEqual(store.temporaryCleanups, 1)
    }

    func testInstallRejectsWhenGateReportsInUseAndRestoresPriorState() async throws {
        let store = FakeManagedRuntimeStore(root: root)
        let existing = makeInstallation(version: "1.4.0")
        store.setInstallation(existing)
        let gate = FakeMutationGate(mode: .inUse)
        let (coordinator, _, _) = makeCoordinator(store: store, gate: gate)
        _ = await coordinator.reconcileOnLaunch()

        do {
            _ = try await coordinator.installRuntime()
            XCTFail("安装应被占用拒绝")
        } catch let error as RuntimeManagementError {
            XCTAssertEqual(error.code, .inUse)
        }
        let snapshot = await coordinator.snapshot()
        XCTAssertEqual(snapshot.runtimeStatus, .ready(existing))
        XCTAssertEqual(snapshot.runtimeError?.code, .inUse)
        XCTAssertEqual(store.commits, 0)
        let releaseCount = await gate.releaseCount
        XCTAssertEqual(releaseCount, 0)
    }

    func testCheckUpdateFailsClosedWithoutUpdater() async throws {
        let store = FakeManagedRuntimeStore(root: root)
        store.setInstallation(makeInstallation(plan: .current))
        let (coordinator, _, _) = makeCoordinator(store: store)
        _ = await coordinator.reconcileOnLaunch()

        do {
            _ = try await coordinator.checkRuntimeUpdate()
            XCTFail("没有更新检查器时应失败")
        } catch let error as RuntimeManagementError {
            XCTAssertEqual(error.code, .updateCheckFailed)
        }
        let snapshot = await coordinator.snapshot()
        XCTAssertEqual(snapshot.runtimeError?.code, .updateCheckFailed)
    }

    func testCheckAndInstallUpdateUsesUpdaterAndRetainsPrevious() async throws {
        let store = FakeManagedRuntimeStore(root: root)
        store.setInstallation(makeInstallation(version: "1.5.0", plan: .current))
        let candidate = makePlan(version: "1.6.0")
        let updater = FakeRuntimeUpdateChecker(
            descriptor: BunRuntimeUpdateDescriptor(
                plan: candidate,
                publishedAt: Date(timeIntervalSince1970: 900)
            )
        )
        let (coordinator, _, gate) = makeCoordinator(store: store, runtimeUpdater: updater)
        _ = await coordinator.reconcileOnLaunch()

        let descriptor = try await coordinator.checkRuntimeUpdate()
        XCTAssertEqual(descriptor?.plan.version, "1.6.0")
        var snapshot = await coordinator.snapshot()
        XCTAssertEqual(snapshot.availableRuntimeUpdate?.plan.version, "1.6.0")
        let requests = await updater.requests
        XCTAssertEqual(requests.count, 1)
        XCTAssertEqual(requests.first?.0, "1.5.0")
        XCTAssertEqual(requests.first?.1, .arm64)

        let installed = try await coordinator.installAvailableRuntimeUpdate()
        XCTAssertEqual(installed.version, "1.6.0")
        XCTAssertEqual(installed.plan?.version, "1.6.0")
        snapshot = await coordinator.snapshot()
        XCTAssertEqual(snapshot.runtimeStatus, .ready(installed))
        XCTAssertNil(snapshot.availableRuntimeUpdate)
        XCTAssertEqual(snapshot.previousRuntimeInstallation?.version, "1.5.0")
        let releaseCount = await gate.releaseCount
        XCTAssertEqual(releaseCount, 1)
    }

    func testRollbackSwitchesToPreviousAndKeepsCurrentAsPrevious() async throws {
        let store = FakeManagedRuntimeStore(root: root)
        store.setInstallation(makeInstallation(version: "1.6.0", plan: makePlan(version: "1.6.0")))
        store.setPreviousInstallation(makeInstallation(version: "1.5.0", plan: .current))
        let (coordinator, _, gate) = makeCoordinator(store: store)
        _ = await coordinator.reconcileOnLaunch()
        var snapshot = await coordinator.snapshot()
        XCTAssertEqual(snapshot.previousRuntimeInstallation?.version, "1.5.0")

        let rolledBack = try await coordinator.rollbackRuntime()
        XCTAssertEqual(rolledBack.version, "1.5.0")
        snapshot = await coordinator.snapshot()
        XCTAssertEqual(snapshot.runtimeStatus, .ready(rolledBack))
        XCTAssertEqual(snapshot.previousRuntimeInstallation?.version, "1.6.0")
        let persisted = try store.loadRuntimeInstallation()
        XCTAssertEqual(persisted?.version, "1.5.0")
        let releaseCount = await gate.releaseCount
        XCTAssertEqual(releaseCount, 1)
    }

    func testRollbackWithoutPreviousRejectsUnavailable() async throws {
        let store = FakeManagedRuntimeStore(root: root)
        store.setInstallation(makeInstallation(plan: .current))
        let (coordinator, _, _) = makeCoordinator(store: store)
        _ = await coordinator.reconcileOnLaunch()

        do {
            _ = try await coordinator.rollbackRuntime()
            XCTFail("没有上一版本时应拒绝回退")
        } catch let error as RuntimeManagementError {
            XCTAssertEqual(error.code, .rollbackUnavailable)
        }
    }

    func testReconcileFallsBackToPreviousWhenCurrentIsBroken() async throws {
        let store = FakeManagedRuntimeStore(root: root)
        let current = makeInstallation(version: "1.6.0", plan: makePlan(version: "1.6.0"))
        let previous = makeInstallation(version: "1.5.0", plan: .current)
        store.setInstallation(current)
        store.setPreviousInstallation(previous)
        store.setValidationReason("无法启动", forVersion: "1.6.0")
        let (coordinator, _, _) = makeCoordinator(store: store)

        let snapshot = await coordinator.reconcileOnLaunch()
        XCTAssertEqual(snapshot.runtimeStatus, .ready(previous))
        XCTAssertEqual(snapshot.runtimeError?.code, .corruptState)
        XCTAssertTrue(snapshot.runtimeError?.message.contains("无法启动") == true)
        let persisted = try store.loadRuntimeInstallation()
        XCTAssertEqual(persisted?.version, "1.5.0")
    }

    func testCheckUpdateUsesInstalledVersionWhenSchemaV1PlanMissing() async throws {
        let store = FakeManagedRuntimeStore(root: root)
        store.setInstallation(makeInstallation(version: "1.4.0", plan: nil))
        let updater = FakeRuntimeUpdateChecker(
            descriptor: BunRuntimeUpdateDescriptor(
                plan: makePlan(version: "1.5.0"),
                publishedAt: Date(timeIntervalSince1970: 900)
            )
        )
        let (coordinator, _, _) = makeCoordinator(store: store, runtimeUpdater: updater)
        _ = await coordinator.reconcileOnLaunch()

        let descriptor = try await coordinator.checkRuntimeUpdate()

        XCTAssertEqual(descriptor?.plan.version, "1.5.0")
        let requests = await updater.requests
        XCTAssertEqual(requests.first?.0, "1.4.0")
        let snapshot = await coordinator.snapshot()
        XCTAssertEqual(snapshot.availableRuntimeUpdate?.plan.version, "1.5.0")
    }

    func testBrokenRuntimeRetainsPreviousInstallationWhenFallbackFails() async throws {
        let store = FakeManagedRuntimeStore(root: root)
        let current = makeInstallation(version: "1.6.0", plan: makePlan(version: "1.6.0"))
        let previous = makeInstallation(version: "1.5.0", plan: .current)
        store.setInstallation(current)
        store.setPreviousInstallation(previous)
        store.setValidationReason("无法启动", forVersion: "1.6.0")
        store.setActivatePreviousError(
            RuntimeManagementError(code: .installFailed, message: "激活失败")
        )
        let (coordinator, _, _) = makeCoordinator(store: store)

        let snapshot = await coordinator.reconcileOnLaunch()

        guard case .broken = snapshot.runtimeStatus else {
            return XCTFail("期望 broken，实际 \(snapshot.runtimeStatus)")
        }
        XCTAssertEqual(snapshot.previousRuntimeInstallation?.version, "1.5.0")
    }

    /// 调用方取消只放弃本次等待，共享检查任务仍完成并发布候选。
    func testCancelledCallerDoesNotCancelSharedCheck() async throws {
        let store = FakeManagedRuntimeStore(root: root)
        store.setInstallation(makeInstallation(version: "1.5.0", plan: .current))
        let pauseGate = PauseGate()
        let updater = FakeRuntimeUpdateChecker(
            descriptor: BunRuntimeUpdateDescriptor(
                plan: makePlan(version: "1.6.0"),
                publishedAt: Date(timeIntervalSince1970: 900)
            ),
            pauseGate: pauseGate
        )
        let (coordinator, _, _) = makeCoordinator(store: store, runtimeUpdater: updater)
        _ = await coordinator.reconcileOnLaunch()

        let checkTask = Task { try await coordinator.checkRuntimeUpdate() }
        await pauseGate.waitUntilStarted()
        checkTask.cancel()

        do {
            _ = try await checkTask.value
            XCTFail("取消后应抛出 CancellationError")
        } catch is CancellationError {
            // 预期取消传播。
        }
        await pauseGate.release()
        let published = await pollUntil(timeout: .seconds(2), interval: .milliseconds(20)) {
            await coordinator.snapshot().availableRuntimeUpdate?.plan.version == "1.6.0"
        }
        XCTAssertTrue(published)
        let snapshot = await coordinator.snapshot()
        XCTAssertEqual(snapshot.availableRuntimeUpdate?.plan.version, "1.6.0")
        XCTAssertNil(snapshot.runtimeError)
        let requests = await updater.requests
        XCTAssertEqual(requests.count, 1)
    }

    /// 创建者取消等待不影响未取消的加入者，加入者取得共享结果且只发起一次检查。
    func testOwnerCancellationDoesNotFailConcurrentJoiner() async throws {
        let store = FakeManagedRuntimeStore(root: root)
        store.setInstallation(makeInstallation(version: "1.5.0", plan: .current))
        let pauseGate = PauseGate()
        let updater = FakeRuntimeUpdateChecker(
            descriptor: BunRuntimeUpdateDescriptor(
                plan: makePlan(version: "1.6.0"),
                publishedAt: Date(timeIntervalSince1970: 900)
            ),
            pauseGate: pauseGate
        )
        let (coordinator, _, _) = makeCoordinator(store: store, runtimeUpdater: updater)
        _ = await coordinator.reconcileOnLaunch()

        let owner = Task { try await coordinator.checkRuntimeUpdate() }
        await pauseGate.waitUntilStarted()
        let joiner = Task { try await coordinator.checkRuntimeUpdate() }
        try await Task.sleep(for: .milliseconds(50))
        owner.cancel()
        await pauseGate.release()

        do {
            _ = try await owner.value
            XCTFail("创建者取消应抛出 CancellationError")
        } catch is CancellationError {
            // 预期取消传播。
        }
        let descriptor = try await joiner.value
        XCTAssertEqual(descriptor?.plan.version, "1.6.0")
        let snapshot = await coordinator.snapshot()
        XCTAssertEqual(snapshot.availableRuntimeUpdate?.plan.version, "1.6.0")
        XCTAssertNil(snapshot.runtimeError)
        let requests = await updater.requests
        XCTAssertEqual(requests.count, 1)
    }

    /// 加入者取消必须立即返回且不得破坏创建者的单飞登记。
    func testJoinerCancellationKeepsSingleFlightRegistration() async throws {
        let store = FakeManagedRuntimeStore(root: root)
        store.setInstallation(makeInstallation(version: "1.5.0", plan: .current))
        let pauseGate = PauseGate()
        let updater = FakeRuntimeUpdateChecker(
            descriptor: BunRuntimeUpdateDescriptor(
                plan: makePlan(version: "1.6.0"),
                publishedAt: Date(timeIntervalSince1970: 900)
            ),
            pauseGate: pauseGate
        )
        let (coordinator, _, _) = makeCoordinator(store: store, runtimeUpdater: updater)
        _ = await coordinator.reconcileOnLaunch()

        let owner = Task { try await coordinator.checkRuntimeUpdate() }
        await pauseGate.waitUntilStarted()
        let joiner = Task { try await coordinator.checkRuntimeUpdate() }
        try await Task.sleep(for: .milliseconds(50))
        joiner.cancel()
        do {
            _ = try await joiner.value
            XCTFail("加入者取消应抛出 CancellationError")
        } catch is CancellationError {
            // 预期取消传播。
        }
        let requestsAfterJoinerCancel = await updater.requests
        XCTAssertEqual(requestsAfterJoinerCancel.count, 1)
        let third = Task { try await coordinator.checkRuntimeUpdate() }
        try await Task.sleep(for: .milliseconds(50))
        let requestsAfterThirdJoin = await updater.requests
        XCTAssertEqual(requestsAfterThirdJoin.count, 1)

        await pauseGate.release()
        let ownerResult = try await owner.value
        let thirdResult = try await third.value
        XCTAssertEqual(ownerResult?.plan.version, "1.6.0")
        XCTAssertEqual(thirdResult?.plan.version, "1.6.0")
        let snapshot = await coordinator.snapshot()
        XCTAssertEqual(snapshot.availableRuntimeUpdate?.plan.version, "1.6.0")
    }

    /// 检查结果与另一运行时操作竞争（busy）时不发布 runtimeError。
    func testCheckUpdateBusyRaceDoesNotPublishRuntimeError() async throws {
        let store = FakeManagedRuntimeStore(root: root)
        store.setInstallation(makeInstallation(version: "1.5.0", plan: .current))
        let checkGate = PauseGate()
        let updater = FakeRuntimeUpdateChecker(
            descriptor: BunRuntimeUpdateDescriptor(
                plan: makePlan(version: "1.6.0"),
                publishedAt: Date(timeIntervalSince1970: 900)
            ),
            pauseGate: checkGate
        )
        let installerGate = PauseGate()
        let installer = FakeBunRuntimeInstaller(gate: installerGate)
        let (coordinator, _, _) = makeCoordinator(
            installer: installer,
            store: store,
            runtimeUpdater: updater
        )
        _ = await coordinator.reconcileOnLaunch()

        let checkTask = Task { try await coordinator.checkRuntimeUpdate() }
        await checkGate.waitUntilStarted()
        let installTask = Task { try await coordinator.installRuntime() }
        await installerGate.waitUntilStarted()
        await checkGate.release()

        do {
            _ = try await checkTask.value
            XCTFail("竞争中的检查应因运行时操作进行中而失败")
        } catch let error as RuntimeManagementError {
            XCTAssertEqual(error.code, .busy)
        }
        let duringInstall = await coordinator.snapshot()
        XCTAssertNil(duringInstall.runtimeError)

        await installerGate.release()
        _ = try await installTask.value
    }

    /// 并发加入者在创建者未发布候选（运行时未安装）时必须返回 nil，与快照一致。
    func testConcurrentCheckUpdateJoinerMatchesUnpublishedCandidate() async throws {
        let store = FakeManagedRuntimeStore(root: root)
        let pauseGate = PauseGate()
        let updater = FakeRuntimeUpdateChecker(
            descriptor: BunRuntimeUpdateDescriptor(
                plan: makePlan(version: "1.6.0"),
                publishedAt: Date(timeIntervalSince1970: 900)
            ),
            pauseGate: pauseGate
        )
        let (coordinator, _, _) = makeCoordinator(store: store, runtimeUpdater: updater)
        _ = await coordinator.reconcileOnLaunch()

        let first = Task { try await coordinator.checkRuntimeUpdate() }
        await pauseGate.waitUntilStarted()
        let second = Task { try await coordinator.checkRuntimeUpdate() }
        try await Task.sleep(for: .milliseconds(50))
        await pauseGate.release()

        let firstResult = try await first.value
        let secondResult = try await second.value
        XCTAssertNil(firstResult)
        XCTAssertNil(secondResult)
        let snapshot = await coordinator.snapshot()
        XCTAssertNil(snapshot.availableRuntimeUpdate)
        let requests = await updater.requests
        XCTAssertEqual(requests.count, 1)
    }

    /// 远端候选版本号非法时必须失败关闭并发布错误，不得静默当作无更新。
    func testCheckUpdateRejectsUnparseableCandidateVersion() async throws {
        let store = FakeManagedRuntimeStore(root: root)
        store.setInstallation(makeInstallation(version: "1.5.0", plan: .current))
        let updater = FakeRuntimeUpdateChecker(
            descriptor: BunRuntimeUpdateDescriptor(
                plan: makePlan(version: "not-a-version"),
                publishedAt: Date(timeIntervalSince1970: 900)
            )
        )
        let (coordinator, _, _) = makeCoordinator(store: store, runtimeUpdater: updater)
        _ = await coordinator.reconcileOnLaunch()

        do {
            _ = try await coordinator.checkRuntimeUpdate()
            XCTFail("非法候选版本应失败")
        } catch let error as RuntimeManagementError {
            XCTAssertEqual(error.code, .updateCheckFailed)
        }
        let snapshot = await coordinator.snapshot()
        XCTAssertEqual(snapshot.runtimeError?.code, .updateCheckFailed)
        XCTAssertNil(snapshot.availableRuntimeUpdate)
    }

    /// 应用无效候选抛错时必须发布 runtimeError 并清理单飞标记以允许重新检查。
    func testCheckUpdateApplyFailurePublishesErrorAndAllowsRetry() async throws {
        let store = FakeManagedRuntimeStore(root: root)
        store.setInstallation(makeInstallation(version: "1.5.0", plan: .current))
        let invalidAsset = BunRuntimeAsset(url: BunRuntimePlan.current.arm64.url, sha256: "bad", byteSize: 1)
        let invalidPlan = BunRuntimePlan(
            version: "1.6.0",
            arm64: invalidAsset,
            x64: BunRuntimePlan.current.x64
        )
        let updater = FakeRuntimeUpdateChecker(
            descriptor: BunRuntimeUpdateDescriptor(
                plan: invalidPlan,
                publishedAt: Date(timeIntervalSince1970: 900)
            )
        )
        let (coordinator, _, _) = makeCoordinator(store: store, runtimeUpdater: updater)
        _ = await coordinator.reconcileOnLaunch()

        do {
            _ = try await coordinator.checkRuntimeUpdate()
            XCTFail("无效候选应失败")
        } catch let error as RuntimeManagementError {
            XCTAssertEqual(error.code, .updateCheckFailed)
        }
        let snapshot = await coordinator.snapshot()
        XCTAssertEqual(snapshot.runtimeError?.code, .updateCheckFailed)
        XCTAssertNil(snapshot.availableRuntimeUpdate)

        do {
            _ = try await coordinator.checkRuntimeUpdate()
        } catch {
            // 第二次检查仍失败，但必须重新发起请求而非复用已清空标记的旧任务。
        }
        let requests = await updater.requests
        XCTAssertEqual(requests.count, 2)
    }

    func testConcurrentCheckUpdateSharesSingleFlight() async throws {
        let store = FakeManagedRuntimeStore(root: root)
        store.setInstallation(makeInstallation(version: "1.5.0", plan: .current))
        let pauseGate = PauseGate()
        let updater = FakeRuntimeUpdateChecker(
            descriptor: BunRuntimeUpdateDescriptor(
                plan: makePlan(version: "1.6.0"),
                publishedAt: Date(timeIntervalSince1970: 900)
            ),
            pauseGate: pauseGate
        )
        let (coordinator, _, _) = makeCoordinator(store: store, runtimeUpdater: updater)
        _ = await coordinator.reconcileOnLaunch()

        let first = Task { try await coordinator.checkRuntimeUpdate() }
        await pauseGate.waitUntilStarted()
        let second = Task { try await coordinator.checkRuntimeUpdate() }
        try await Task.sleep(for: .milliseconds(50))
        await pauseGate.release()

        let firstResult = try await first.value
        let secondResult = try await second.value
        XCTAssertEqual(firstResult?.plan.version, "1.6.0")
        XCTAssertEqual(secondResult?.plan.version, "1.6.0")
        let requests = await updater.requests
        XCTAssertEqual(requests.count, 1)
    }

    func testCheckUpdateDoesNotPublishStaleCandidateAfterRollback() async throws {
        let store = FakeManagedRuntimeStore(root: root)
        store.setInstallation(makeInstallation(version: "1.6.0", plan: makePlan(version: "1.6.0")))
        store.setPreviousInstallation(makeInstallation(version: "1.5.0", plan: .current))
        let pauseGate = PauseGate()
        let updater = FakeRuntimeUpdateChecker(
            descriptor: BunRuntimeUpdateDescriptor(
                plan: makePlan(version: "1.5.0"),
                publishedAt: Date(timeIntervalSince1970: 900)
            ),
            pauseGate: pauseGate
        )
        let (coordinator, _, _) = makeCoordinator(store: store, runtimeUpdater: updater)
        _ = await coordinator.reconcileOnLaunch()

        let checkTask = Task { try await coordinator.checkRuntimeUpdate() }
        await pauseGate.waitUntilStarted()
        let rolledBack = try await coordinator.rollbackRuntime()
        XCTAssertEqual(rolledBack.version, "1.5.0")
        await pauseGate.release()

        let descriptor = try await checkTask.value
        XCTAssertNil(descriptor)
        let snapshot = await coordinator.snapshot()
        XCTAssertNil(snapshot.availableRuntimeUpdate)
        XCTAssertNil(snapshot.runtimeError)
        let requests = await updater.requests
        XCTAssertEqual(requests.first?.0, "1.6.0")
    }
}
