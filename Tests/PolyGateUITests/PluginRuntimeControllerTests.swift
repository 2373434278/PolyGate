import XCTest
import PolyGateCore
import PolyGateDomain
import PolyGateTestSupport
@testable import PolyGateUI

@MainActor
private final class ToastRecorder {
    private(set) var toasts: [(text: String, kind: ToastKind)] = []

    func record(_ text: String, _ kind: ToastKind) {
        toasts.append((text, kind))
    }
}

final class PluginRuntimeControllerTests: XCTestCase {
    private func makeInstallation() -> BunRuntimeInstallation {
        BunRuntimeInstallation(
            version: "1.5.0",
            architecture: .arm64,
            sha256: BunRuntimePlan.current.arm64.sha256,
            binaryRelativePath: "bun",
            sourceURL: BunRuntimePlan.current.arm64.url,
            byteSize: 67_869_248,
            installedAt: Date(timeIntervalSince1970: 0)
        )
    }

    @MainActor
    private func makeController(
        initial: ManagedRuntimeSnapshot = ManagedRuntimeSnapshot(),
        service: FakeManagedRuntimeService? = nil,
        toasts: ToastRecorder = ToastRecorder()
    ) -> (PluginRuntimeController, FakeManagedRuntimeService, ToastRecorder) {
        let service = service ?? FakeManagedRuntimeService(initial: initial)
        let controller = PluginRuntimeController(
            service: service,
            showToast: { text, kind in toasts.record(text, kind) }
        )
        return (controller, service, toasts)
    }

    @MainActor
    private func waitUntil(
        timeout: Duration = .seconds(1),
        _ predicate: @MainActor () -> Bool
    ) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if predicate() { return true }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return predicate()
    }

    @MainActor
    func testPluginSecurityErrorDescriptionLocalizesStableCodeAndDiagnostic() {
        let (controller, _, _) = makeController()
        let message = "包版本未通过安全策略"
        let error = PluginManagementError(
            code: .pluginSecurityRejected,
            message: message,
            diagnostic: .securityPolicyRejected
        )

        let text = controller.pluginErrorDescription(error)

        let code = PluginManagementErrorCode.pluginSecurityRejected.rawValue
        let codeLabel = PGI18n.source(code)
        let prefix = codeLabel == code ? code : "\(code) (\(codeLabel))"
        XCTAssertEqual(
            text,
            "\(prefix): \(PGI18n.source(message)) · \(PGI18n.source("failure_diagnostic_security_policy_rejected"))"
        )
    }

    @MainActor
    func testStartReconcilesAndPublishesBrokenState() async {
        let broken = ManagedRuntimeSnapshot(
            runtimeStatus: .broken(reason: "RUNTIME_CORRUPT_STATE: 状态损坏"),
            runtimeBinaryPath: nil,
            runtimeError: RuntimeManagementError(code: .corruptState, message: "状态损坏")
        )
        let (controller, service, _) = makeController(initial: broken)

        await controller.start()

        XCTAssertTrue(controller.isStarted)
        let reconcileCount = await service.reconcileCount
        XCTAssertEqual(reconcileCount, 1)
        XCTAssertEqual(controller.runtimeStatus, broken.runtimeStatus)
        XCTAssertEqual(controller.statusText, PGI18n.t("runtime_status_broken"))
        XCTAssertTrue(controller.canInstall)
        XCTAssertFalse(controller.canUninstall)
        XCTAssertFalse(controller.isReady)
        XCTAssertFalse(controller.isWorking)
        XCTAssertFalse(controller.canCancel)
    }

    @MainActor
    func testInstallPublishesReadySnapshotAndSuccessToast() async {
        let (controller, service, toasts) = makeController()
        await controller.start()

        await controller.install()

        let reachedReady = await waitUntil { controller.isReady }
        XCTAssertTrue(reachedReady)
        XCTAssertTrue(controller.canUninstall)
        XCTAssertTrue(controller.canInstall)
        XCTAssertFalse(controller.isWorking)
        XCTAssertEqual(controller.statusText, PGI18n.t("runtime_status_ready"))
        let installCount = await service.installCount
        XCTAssertEqual(installCount, 1)
        XCTAssertEqual(toasts.toasts.last?.text, PGI18n.t("runtime_installed"))
        XCTAssertEqual(toasts.toasts.last?.kind, .success)
    }

    @MainActor
    func testInstallFailureShowsFormattedErrorToastAndKeepsSnapshot() async {
        let (controller, service, toasts) = makeController()
        await controller.start()
        let failure = RuntimeManagementError(code: .busy, message: "已有运行时操作在进行中")
        await service.setInstallError(failure)

        await controller.install()

        XCTAssertEqual(toasts.toasts.count, 1)
        XCTAssertEqual(toasts.toasts.first?.text, "RUNTIME_BUSY: 已有运行时操作在进行中")
        XCTAssertEqual(toasts.toasts.first?.kind, .error)
        XCTAssertEqual(controller.snapshot, ManagedRuntimeSnapshot())
    }

    @MainActor
    func testInstallingStateDisablesInstallAndAllowsCancelWithStageText() async {
        let installing = ManagedRuntimeSnapshot(
            runtimeStatus: .installing(stage: .downloading),
            runtimeBinaryPath: nil,
            runtimeError: nil
        )
        let (controller, service, _) = makeController(initial: installing)
        await controller.start()

        XCTAssertTrue(controller.isWorking)
        XCTAssertFalse(controller.canInstall)
        XCTAssertTrue(controller.canCancel)
        XCTAssertNotNil(controller.stageText)
        XCTAssertFalse(controller.stageText?.isEmpty ?? true)
        XCTAssertEqual(controller.statusText, PGI18n.t("runtime_status_installing"))

        await controller.cancel()
        let cancelCount = await service.cancelCount
        XCTAssertEqual(cancelCount, 1)
    }

    @MainActor
    func testUninstallInUseShowsFormattedErrorAndKeepsReadyState() async {
        let ready = ManagedRuntimeSnapshot(
            runtimeStatus: .ready(makeInstallation()),
            runtimeBinaryPath: "/fake/bun",
            runtimeError: nil
        )
        let (controller, service, toasts) = makeController(initial: ready)
        await controller.start()
        let failure = RuntimeManagementError(code: .inUse, message: "存在已安装插件，无法卸载")
        await service.setUninstallError(failure)

        await controller.uninstall()

        XCTAssertEqual(toasts.toasts.last?.text, "RUNTIME_IN_USE: 存在已安装插件，无法卸载")
        XCTAssertEqual(toasts.toasts.last?.kind, .error)
        XCTAssertEqual(controller.runtimeStatus, ready.runtimeStatus)
        let uninstallCount = await service.uninstallCount
        XCTAssertEqual(uninstallCount, 1)
    }

    @MainActor
    func testUninstallCancellationDoesNotShowFailureToast() async {
        let ready = ManagedRuntimeSnapshot(
            runtimeStatus: .ready(makeInstallation()),
            runtimeBinaryPath: "/fake/bun",
            runtimeError: nil
        )
        let (controller, service, toasts) = makeController(initial: ready)
        await controller.start()
        await service.setUninstallCancellation(true)

        await controller.uninstall()

        XCTAssertTrue(toasts.toasts.isEmpty)
        XCTAssertFalse(controller.isUninstalling)
        let uninstallCount = await service.uninstallCount
        XCTAssertEqual(uninstallCount, 1)
    }

    @MainActor
    func testUninstallSuccessClearsReadyStateAndShowsToast() async {
        let ready = ManagedRuntimeSnapshot(
            runtimeStatus: .ready(makeInstallation()),
            runtimeBinaryPath: "/fake/bun",
            runtimeError: nil
        )
        let (controller, _, toasts) = makeController(initial: ready)
        await controller.start()

        await controller.uninstall()

        let reachedNotInstalled = await waitUntil { controller.runtimeStatus == .notInstalled }
        XCTAssertTrue(reachedNotInstalled)
        XCTAssertFalse(controller.canUninstall)
        XCTAssertTrue(controller.canInstall)
        XCTAssertEqual(toasts.toasts.last?.text, PGI18n.t("runtime_uninstalled"))
        XCTAssertEqual(toasts.toasts.last?.kind, .success)
    }

    @MainActor
    func testCheckForUpdateDisablesActionsWhileRequestInFlight() async {
        let candidate = BunRuntimeUpdateDescriptor(
            plan: BunRuntimePlan(
                version: "1.6.0",
                arm64: BunRuntimePlan.current.arm64,
                x64: BunRuntimePlan.current.x64
            ),
            publishedAt: Date(timeIntervalSince1970: 900)
        )
        let ready = ManagedRuntimeSnapshot(
            runtimeStatus: .ready(makeInstallation()),
            runtimeBinaryPath: "/fake/bun",
            runtimeError: nil,
            availableRuntimeUpdate: candidate,
            previousRuntimeInstallation: makeInstallation()
        )
        let service = FakeManagedRuntimeService(initial: ready)
        await service.setRuntimeUpdateCandidate(candidate)
        let gate = PauseGate()
        await service.setUpdateCheckGate(gate)
        let (controller, _, toasts) = makeController(service: service)
        await controller.start()

        let checkTask = Task { await controller.checkForUpdate() }
        let started = await waitUntil { controller.isCheckingUpdate }
        XCTAssertTrue(started)
        await gate.waitUntilStarted()
        XCTAssertFalse(controller.canCheckUpdate)
        XCTAssertFalse(controller.canInstallUpdate)
        XCTAssertFalse(controller.canRollback)
        XCTAssertFalse(controller.canInstall)
        XCTAssertFalse(controller.canUninstall)
        XCTAssertFalse(controller.canCancel)

        await controller.checkForUpdate()
        let checkCountWhilePaused = await service.checkUpdateCount
        XCTAssertEqual(checkCountWhilePaused, 1)

        await gate.release()
        await checkTask.value
        XCTAssertFalse(controller.isCheckingUpdate)
        XCTAssertEqual(toasts.toasts.last?.text, PGI18n.t("runtime_update_found") + " 1.6.0")
        XCTAssertEqual(toasts.toasts.last?.kind, .info)
    }

    @MainActor
    func testRollbackDisablesConcurrentActionsWhileInFlight() async {
        let ready = ManagedRuntimeSnapshot(
            runtimeStatus: .ready(makeInstallation()),
            runtimeBinaryPath: "/fake/bun",
            runtimeError: nil,
            previousRuntimeInstallation: makeInstallation()
        )
        let service = FakeManagedRuntimeService(initial: ready)
        let gate = PauseGate()
        await service.setRollbackGate(gate)
        let (controller, _, _) = makeController(service: service)
        await controller.start()

        let rollbackTask = Task { await controller.rollback() }
        let started = await waitUntil { controller.isRollingBack }
        XCTAssertTrue(started)
        await gate.waitUntilStarted()
        XCTAssertFalse(controller.canInstall)
        XCTAssertFalse(controller.canUninstall)
        XCTAssertFalse(controller.canCancel)
        XCTAssertFalse(controller.canCheckUpdate)
        XCTAssertFalse(controller.canInstallUpdate)
        XCTAssertFalse(controller.canRollback)

        await controller.rollback()
        await controller.checkForUpdate()
        let rollbackCount = await service.rollbackCount
        let checkCount = await service.checkUpdateCount
        XCTAssertEqual(rollbackCount, 1)
        XCTAssertEqual(checkCount, 0)

        await gate.release()
        await rollbackTask.value
        XCTAssertFalse(controller.isRollingBack)
    }

    @MainActor
    func testInstallRuntimeDisablesConcurrentActionsWhileDraining() async {
        let service = FakeManagedRuntimeService(initial: ManagedRuntimeSnapshot())
        let installGate = PauseGate()
        await service.setInstallGate(installGate)
        let (controller, _, _) = makeController(service: service)
        await controller.start()

        let installTask = Task { await controller.install() }
        let started = await waitUntil { controller.isInstallingRuntime }
        XCTAssertTrue(started)
        await installGate.waitUntilStarted()
        XCTAssertTrue(controller.isWorking)
        XCTAssertFalse(controller.canInstall)
        XCTAssertFalse(controller.canUninstall)
        XCTAssertFalse(controller.canCheckUpdate)
        XCTAssertFalse(controller.canInstallUpdate)
        XCTAssertFalse(controller.canRollback)

        await controller.install()
        let installCountWhilePaused = await service.installCount
        XCTAssertEqual(installCountWhilePaused, 1)

        await installGate.release()
        await installTask.value
        XCTAssertFalse(controller.isInstallingRuntime)
        XCTAssertFalse(controller.isWorking)
    }

    @MainActor
    func testUninstallDisablesConcurrentActionsWhileDraining() async {
        let ready = ManagedRuntimeSnapshot(
            runtimeStatus: .ready(makeInstallation()),
            runtimeBinaryPath: "/fake/bun",
            runtimeError: nil,
            previousRuntimeInstallation: makeInstallation()
        )
        let service = FakeManagedRuntimeService(initial: ready)
        let uninstallGate = PauseGate()
        await service.setUninstallGate(uninstallGate)
        let (controller, _, _) = makeController(service: service)
        await controller.start()

        let uninstallTask = Task { await controller.uninstall() }
        let started = await waitUntil { controller.isUninstalling }
        XCTAssertTrue(started)
        await uninstallGate.waitUntilStarted()
        XCTAssertTrue(controller.isWorking)
        XCTAssertFalse(controller.canInstall)
        XCTAssertFalse(controller.canUninstall)
        XCTAssertFalse(controller.canCheckUpdate)
        XCTAssertFalse(controller.canInstallUpdate)
        XCTAssertFalse(controller.canRollback)

        await controller.uninstall()
        await controller.checkForUpdate()
        await controller.rollback()
        let uninstallCountWhilePaused = await service.uninstallCount
        let checkCountWhilePaused = await service.checkUpdateCount
        let rollbackCountWhilePaused = await service.rollbackCount
        XCTAssertEqual(uninstallCountWhilePaused, 1)
        XCTAssertEqual(checkCountWhilePaused, 0)
        XCTAssertEqual(rollbackCountWhilePaused, 0)

        await uninstallGate.release()
        await uninstallTask.value
        XCTAssertFalse(controller.isUninstalling)
        XCTAssertFalse(controller.isWorking)
    }

    @MainActor
    func testInstallUpdateDisablesConcurrentActionsWhileInFlight() async {
        let candidate = BunRuntimeUpdateDescriptor(
            plan: BunRuntimePlan(
                version: "1.6.0",
                arm64: BunRuntimePlan.current.arm64,
                x64: BunRuntimePlan.current.x64
            ),
            publishedAt: Date(timeIntervalSince1970: 900)
        )
        let ready = ManagedRuntimeSnapshot(
            runtimeStatus: .ready(makeInstallation()),
            runtimeBinaryPath: "/fake/bun",
            runtimeError: nil,
            availableRuntimeUpdate: candidate,
            previousRuntimeInstallation: makeInstallation()
        )
        let service = FakeManagedRuntimeService(initial: ready)
        await service.setRuntimeUpdateCandidate(candidate)
        let gate = PauseGate()
        await service.setInstallGate(gate)
        let (controller, _, _) = makeController(service: service)
        await controller.start()

        let installTask = Task { await controller.installUpdate() }
        let started = await waitUntil { controller.isInstallingUpdate }
        XCTAssertTrue(started)
        await gate.waitUntilStarted()
        XCTAssertFalse(controller.canInstallUpdate)
        XCTAssertFalse(controller.canCheckUpdate)
        XCTAssertFalse(controller.canRollback)
        XCTAssertFalse(controller.canInstall)
        XCTAssertFalse(controller.canUninstall)

        await controller.installUpdate()
        let installCountWhilePaused = await service.installUpdateCount
        XCTAssertEqual(installCountWhilePaused, 1)

        await gate.release()
        await installTask.value
        XCTAssertFalse(controller.isInstallingUpdate)
    }

    @MainActor
    func testRollbackCancellationDoesNotShowErrorToast() async {
        let ready = ManagedRuntimeSnapshot(
            runtimeStatus: .ready(makeInstallation()),
            runtimeBinaryPath: "/fake/bun",
            runtimeError: nil,
            previousRuntimeInstallation: makeInstallation()
        )
        let service = FakeManagedRuntimeService(initial: ready)
        await service.setRollbackCancellation(true)
        let (controller, _, toasts) = makeController(service: service)
        await controller.start()

        await controller.rollback()

        XCTAssertTrue(toasts.toasts.isEmpty)
        let rollbackCount = await service.rollbackCount
        XCTAssertEqual(rollbackCount, 1)
    }

    @MainActor
    func testPluginInstallBindsAgentAndUninstallUnbindsBeforeRemovingPlugin() async {
        let manifest = PluginManifest(
            id: "acp-demo",
            name: "Demo ACP",
            summary: "Demo plugin",
            distribution: PluginDistribution(kind: .npm, package: "@demo/acp", version: "1.0.0"),
            entry: "node_modules/@demo/acp/index.js",
            runtimeRequirement: ">=1.5.0 <2.0.0",
            source: .builtin
        )
        let readyInstallation = makeInstallation()
        let ready = ManagedRuntimeSnapshot(
            runtimeStatus: .ready(readyInstallation),
            runtimeBinaryPath: "/fake/bun",
            runtimeError: nil
        )
        let service = FakeManagedRuntimeService(initial: ready)
        await service.setPluginCatalog([manifest])
        let recorder = PluginBindingRecorder()
        let hooks = PluginAgentBindingHooks(
            listAgents: { [] },
            bindAgent: { manifest in
                recorder.events.append("bind:\(manifest.id)")
                return AgentConfig(
                    id: "00000000-0000-0000-0000-000000000001",
                    name: manifest.name,
                    command: AgentConfig.pluginCommandSentinel(for: manifest.id),
                    libraryId: manifest.id,
                    pluginID: manifest.id
                )
            },
            unbindAgents: { id in
                let uninstallCount = await service.pluginUninstallCount
                recorder.events.append(
                    uninstallCount == 1 ? "unbind-after-uninstall:\(id)" : "unbind-before-uninstall:\(id)"
                )
            },
            openInvokeDraft: { _ in }
        )
        let controller = PluginRuntimeController(
            service: service,
            showToast: { _, _ in },
            agentHooks: hooks
        )
        await controller.start()

        await controller.installPlugin(manifest)
        let installed = await waitUntil {
            if case .installed = controller.pluginStatus(for: manifest.id) { return true }
            return false
        }
        XCTAssertTrue(installed)
        XCTAssertEqual(recorder.events, ["bind:acp-demo"])

        await controller.uninstallPlugin(manifest.id)
        let removed = await waitUntil {
            controller.pluginStatus(for: manifest.id) == .notInstalled
        }
        XCTAssertTrue(removed)
        XCTAssertEqual(recorder.events, ["bind:acp-demo", "unbind-after-uninstall:acp-demo"])
        let uninstallCount = await service.pluginUninstallCount
        XCTAssertEqual(uninstallCount, 1)
        XCTAssertNil(controller.pluginErrorText(for: manifest.id))
    }

    @MainActor
    func testPluginInstallKeepsInstalledWhenBindingFailsAndRetryRegisters() async throws {
        let manifest = PluginManifest(
            id: "acp-demo",
            name: "Demo ACP",
            summary: "Demo plugin",
            distribution: PluginDistribution(kind: .npm, package: "@demo/acp", version: "1.0.0"),
            entry: "node_modules/@demo/acp/index.js",
            runtimeRequirement: ">=1.5.0 <2.0.0",
            source: .builtin
        )
        let ready = ManagedRuntimeSnapshot(
            runtimeStatus: .ready(makeInstallation()),
            runtimeBinaryPath: "/fake/bun",
            runtimeError: nil
        )
        let service = FakeManagedRuntimeService(initial: ready)
        await service.setPluginCatalog([manifest])
        let recorder = PluginBindingRecorder()
        let hooks = PluginAgentBindingHooks(
            listAgents: { [] },
            bindAgent: { _ in
                if recorder.events.isEmpty {
                    recorder.events.append("bind-failed")
                    throw AgentEditError.notReady
                }
                recorder.events.append("bind-retried")
                return AgentConfig(
                    id: "00000000-0000-0000-0000-000000000001",
                    name: manifest.name,
                    command: AgentConfig.pluginCommandSentinel(for: manifest.id),
                    libraryId: manifest.id,
                    pluginID: manifest.id
                )
            },
            unbindAgents: { _ in },
            openInvokeDraft: { _ in }
        )
        let controller = PluginRuntimeController(
            service: service,
            showToast: { _, _ in },
            agentHooks: hooks
        )
        await controller.start()

        await controller.installPlugin(manifest)
        let installed = await waitUntil {
            if case .installed = controller.pluginStatus(for: manifest.id) { return true }
            return false
        }
        XCTAssertTrue(installed)
        XCTAssertEqual(recorder.events, ["bind-failed"])

        await controller.registerAgent(for: manifest)
        XCTAssertEqual(recorder.events, ["bind-failed", "bind-retried"])
        let installCount = await service.pluginInstallCount
        XCTAssertEqual(installCount, 1)
    }
}

/// 记录插件绑定与解绑调用顺序。
@MainActor
private final class PluginBindingRecorder {
    var events: [String] = []
}
