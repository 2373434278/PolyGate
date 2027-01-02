import XCTest
import PolyGateCore
import PolyGateDomain
@testable import PolyGateUI

final class UpdateControllerTests: XCTestCase {
    @MainActor
    private func makeController(
        service: FakeAppUpdateService,
        defaults: UserDefaults,
        gate: UpdateTestGate = UpdateTestGate(isOpen: true),
        recorder: UpdateTestRecorder = UpdateTestRecorder(),
        initialCheckDelay: Duration = .seconds(3600),
        automaticCheckInterval: Duration = .seconds(3600),
        idlePollInterval: Duration = .milliseconds(10),
        installWaitTimeout: Duration = .seconds(600)
    ) -> UpdateController {
        UpdateController(
            service: service,
            defaults: defaults,
            canInstallNow: { gate.availability },
            requestRelaunch: { recorder.noteRelaunch() },
            showToast: { text, kind in recorder.noteToast(text, kind) },
            initialCheckDelay: initialCheckDelay,
            automaticCheckInterval: automaticCheckInterval,
            idlePollInterval: idlePollInterval,
            installWaitTimeout: installWaitTimeout
        )
    }

    @MainActor
    func testManualCheckDownloadsInstallsAndRequestsRelaunchWhenIdle() async {
        guard let current = AppVersion("0.1.0"), let latest = AppVersion("0.2.0") else {
            XCTFail("版本解析失败")
            return
        }
        let service = FakeAppUpdateService(currentVersion: current, releaseVersion: latest)
        let gate = UpdateTestGate(isOpen: true)
        let recorder = UpdateTestRecorder()
        let controller = makeController(
            service: service,
            defaults: makeUpdateDefaults(automatic: false),
            gate: gate,
            recorder: recorder
        )

        await controller.checkForUpdates()

        XCTAssertEqual(controller.state, .installing(latest))
        let stageCount = await service.stageCallCount
        let installCount = await service.installCallCount
        let pid = await service.lastInstalledProcessID
        XCTAssertEqual(stageCount, 1)
        XCTAssertEqual(installCount, 1)
        XCTAssertEqual(pid, getpid())
        XCTAssertEqual(recorder.relaunchCount, 1)
        // 预检取得并释放一次租约；安装成功后最终租约保持持有直至进程退出。
        XCTAssertEqual(gate.releaseCount, 1)
    }

    @MainActor
    func testInstallFailureReleasesGateAndReportsFailure() async {
        guard let current = AppVersion("0.1.0"), let latest = AppVersion("0.2.0") else {
            XCTFail("版本解析失败")
            return
        }
        let service = FakeAppUpdateService(currentVersion: current, releaseVersion: latest)
        await service.setInstallError(.installer("脚本启动失败"))
        let gate = UpdateTestGate(isOpen: true)
        let recorder = UpdateTestRecorder()
        let controller = makeController(
            service: service,
            defaults: makeUpdateDefaults(automatic: false),
            gate: gate,
            recorder: recorder
        )

        await controller.checkForUpdates()

        XCTAssertEqual(controller.state, .failed(.service(.installer("脚本启动失败"))))
        XCTAssertEqual(gate.releaseCount, 2)
        XCTAssertEqual(recorder.relaunchCount, 0)
        XCTAssertEqual(
            controller.statusText,
            PGI18n.pick(
                "更新失败：无法启动安装辅助程序",
                "Update failed: Could not start the update installer"
            )
        )
    }

    @MainActor
    func testInstallWaitsWhileGateClosedThenInstallsWhenGateOpens() async {
        guard let current = AppVersion("0.1.0"), let latest = AppVersion("0.2.0") else {
            XCTFail("版本解析失败")
            return
        }
        let service = FakeAppUpdateService(currentVersion: current, releaseVersion: latest)
        let gate = UpdateTestGate(isOpen: false)
        let recorder = UpdateTestRecorder()
        let controller = makeController(
            service: service,
            defaults: makeUpdateDefaults(automatic: false),
            gate: gate,
            recorder: recorder,
            idlePollInterval: .milliseconds(10)
        )

        let checkTask = Task { @MainActor in
            await controller.checkForUpdates()
        }
        await waitForUpdateCondition {
            controller.state == .readyToInstall(latest)
        }
        let installsBeforeOpen = await service.installCallCount
        XCTAssertEqual(installsBeforeOpen, 0)
        XCTAssertEqual(recorder.relaunchCount, 0)

        gate.set(isOpen: true)
        await waitForUpdateCondition {
            controller.state == .installing(latest)
        }
        await checkTask.value

        let installCount = await service.installCallCount
        XCTAssertEqual(installCount, 1)
        XCTAssertEqual(recorder.relaunchCount, 1)
    }

    @MainActor
    func testInstallWaitTimeoutAbortsAndDiscardsPreparedUpdate() async {
        guard let current = AppVersion("0.1.0"), let latest = AppVersion("0.2.0") else {
            XCTFail("版本解析失败")
            return
        }
        let service = FakeAppUpdateService(currentVersion: current, releaseVersion: latest)
        let gate = UpdateTestGate(isOpen: false)
        let recorder = UpdateTestRecorder()
        let controller = makeController(
            service: service,
            defaults: makeUpdateDefaults(automatic: false),
            gate: gate,
            recorder: recorder,
            idlePollInterval: .milliseconds(10),
            installWaitTimeout: .milliseconds(120)
        )

        let checkTask = Task { @MainActor in
            await controller.checkForUpdates()
        }
        await waitForUpdateCondition {
            controller.state == .readyToInstall(latest)
        }
        await checkTask.value

        XCTAssertEqual(controller.state, .idle)
        let stageCount = await service.stageCallCount
        let installCount = await service.installCallCount
        let discardCount = await service.discardCallCount
        XCTAssertEqual(stageCount, 1)
        XCTAssertEqual(installCount, 0)
        XCTAssertGreaterThanOrEqual(discardCount, 1)
        XCTAssertEqual(recorder.relaunchCount, 0)
    }

    @MainActor
    func testStartupFailureSuppressesAutomaticRetryButManualCheckRetries() async {
        guard let current = AppVersion("0.1.0"), let latest = AppVersion("0.2.0") else {
            XCTFail("版本解析失败")
            return
        }
        let service = FakeAppUpdateService(currentVersion: current, releaseVersion: latest)
        await service.setInstallResult(
            UpdateInstallResult(version: latest, outcome: .failure(.replaceFailed))
        )
        let recorder = UpdateTestRecorder()
        let controller = makeController(
            service: service,
            defaults: makeUpdateDefaults(automatic: true),
            gate: UpdateTestGate(isOpen: true),
            recorder: recorder,
            initialCheckDelay: .milliseconds(10)
        )

        await controller.start()
        XCTAssertEqual(controller.state, .failed(.install(.replaceFailed, latest)))
        XCTAssertEqual(
            controller.statusText,
            PGI18n.pick(
                "安装 v0.2.0 失败：无法替换当前应用",
                "Failed to install v0.2.0: Could not replace the current app"
            )
        )
        await waitForUpdateCondition {
            let count = await service.latestReleaseCallCount
            return count >= 1
        }
        let stagesAfterAutoCheck = await service.stageCallCount
        XCTAssertEqual(stagesAfterAutoCheck, 0)
        XCTAssertEqual(controller.state, .failed(.install(.replaceFailed, latest)))

        await controller.checkForUpdates()

        XCTAssertEqual(controller.state, .installing(latest))
        let stagesAfterManualCheck = await service.stageCallCount
        let installsAfterManualCheck = await service.installCallCount
        XCTAssertEqual(stagesAfterManualCheck, 1)
        XCTAssertEqual(installsAfterManualCheck, 1)
        XCTAssertEqual(recorder.relaunchCount, 1)
    }

    @MainActor
    func testStartupFailedResultSuppressesAutomaticRetryButManualCheckRetries() async {
        guard let current = AppVersion("0.1.0"), let latest = AppVersion("0.2.0") else {
            XCTFail("版本解析失败")
            return
        }
        let service = FakeAppUpdateService(currentVersion: current, releaseVersion: latest)
        await service.setInstallResult(
            UpdateInstallResult(version: latest, outcome: .failure(.startupFailed))
        )
        let recorder = UpdateTestRecorder()
        let controller = makeController(
            service: service,
            defaults: makeUpdateDefaults(automatic: true),
            gate: UpdateTestGate(isOpen: true),
            recorder: recorder,
            initialCheckDelay: .milliseconds(10)
        )

        await controller.start()
        XCTAssertEqual(controller.state, .failed(.install(.startupFailed, latest)))
        XCTAssertTrue(controller.statusText.contains(PGI18n.source("update_failure_startup")))
        await waitForUpdateCondition {
            let count = await service.latestReleaseCallCount
            return count >= 1
        }
        let stagesAfterAutoCheck = await service.stageCallCount
        XCTAssertEqual(stagesAfterAutoCheck, 0)
        XCTAssertEqual(controller.state, .failed(.install(.startupFailed, latest)))

        await controller.checkForUpdates()

        XCTAssertEqual(controller.state, .installing(latest))
        let stagesAfterManualCheck = await service.stageCallCount
        let installsAfterManualCheck = await service.installCallCount
        XCTAssertEqual(stagesAfterManualCheck, 1)
        XCTAssertEqual(installsAfterManualCheck, 1)
        XCTAssertEqual(recorder.relaunchCount, 1)
    }

    @MainActor
    func testWaitForInstallResultWaitsForDelayedResultThenStartShowsSuccessToast() async {
        guard let version = AppVersion("0.2.0") else {
            XCTFail("版本解析失败")
            return
        }
        let service = FakeAppUpdateService(currentVersion: version, releaseVersion: version)
        await service.setInstallResult(
            UpdateInstallResult(version: version, outcome: .success),
            availableAfterAttempts: 2
        )
        let recorder = UpdateTestRecorder()
        let controller = makeController(
            service: service,
            defaults: makeUpdateDefaults(automatic: false),
            gate: UpdateTestGate(isOpen: true),
            recorder: recorder
        )

        await controller.waitForInstallResult(of: version, timeout: .seconds(2))
        let readsBeforeStart = await service.readResultCallCount
        XCTAssertGreaterThanOrEqual(readsBeforeStart, 3)

        await controller.start()

        XCTAssertEqual(controller.state, .upToDate(version))
        XCTAssertEqual(recorder.toasts.count, 1)
        XCTAssertEqual(recorder.toasts.first?.kind, .success)
        XCTAssertTrue(recorder.toasts.first?.text.contains("0.2.0") ?? false)
    }

    @MainActor
    func testWaitForInstallResultTimesOutWithoutResultWithoutError() async {
        guard let version = AppVersion("0.2.0") else {
            XCTFail("版本解析失败")
            return
        }
        let service = FakeAppUpdateService(currentVersion: version, releaseVersion: version)
        let recorder = UpdateTestRecorder()
        let controller = makeController(
            service: service,
            defaults: makeUpdateDefaults(automatic: false),
            gate: UpdateTestGate(isOpen: true),
            recorder: recorder
        )

        await controller.waitForInstallResult(of: version, timeout: .milliseconds(150))
        let readsAfterWait = await service.readResultCallCount
        XCTAssertGreaterThanOrEqual(readsAfterWait, 1)

        await controller.start()

        XCTAssertTrue(recorder.toasts.isEmpty)
        let totalReads = await service.readResultCallCount
        XCTAssertGreaterThan(totalReads, readsAfterWait)
    }

    @MainActor
    func testApplyInstallResultAfterStartShowsDelayedSuccessToast() async {
        guard let version = AppVersion("0.2.0") else {
            XCTFail("版本解析失败")
            return
        }
        let service = FakeAppUpdateService(currentVersion: version, releaseVersion: version)
        let recorder = UpdateTestRecorder()
        let controller = makeController(
            service: service,
            defaults: makeUpdateDefaults(automatic: false),
            gate: UpdateTestGate(isOpen: true),
            recorder: recorder
        )

        await controller.start()
        XCTAssertTrue(recorder.toasts.isEmpty)

        await service.setInstallResult(UpdateInstallResult(version: version, outcome: .success))
        await controller.applyInstallResultIfAvailable()

        XCTAssertEqual(controller.state, .upToDate(version))
        XCTAssertEqual(recorder.toasts.count, 1)
        XCTAssertEqual(recorder.toasts.first?.kind, .success)
        XCTAssertTrue(recorder.toasts.first?.text.contains("0.2.0") ?? false)
    }

    @MainActor
    func testApplyInstallResultAfterStartDisplaysFailureAndBlocksVersion() async {
        guard let current = AppVersion("0.1.0"), let latest = AppVersion("0.2.0") else {
            XCTFail("版本解析失败")
            return
        }
        let service = FakeAppUpdateService(currentVersion: current, releaseVersion: latest)
        let recorder = UpdateTestRecorder()
        let controller = makeController(
            service: service,
            defaults: makeUpdateDefaults(automatic: false),
            gate: UpdateTestGate(isOpen: true),
            recorder: recorder
        )

        await controller.start()

        await service.setInstallResult(
            UpdateInstallResult(version: latest, outcome: .failure(.startupFailed))
        )
        await controller.applyInstallResultIfAvailable()

        XCTAssertEqual(controller.state, .failed(.install(.startupFailed, latest)))
        XCTAssertTrue(controller.statusText.contains(PGI18n.source("update_failure_startup")))
    }

    @MainActor
    func testDisablingAutoUpdateCancelsPreparedAutomaticCheck() async {
        guard let current = AppVersion("0.1.0"), let latest = AppVersion("0.2.0") else {
            XCTFail("版本解析失败")
            return
        }
        let service = FakeAppUpdateService(currentVersion: current, releaseVersion: latest)
        let gate = UpdateTestGate(isOpen: false)
        let recorder = UpdateTestRecorder()
        let defaults = makeUpdateDefaults(automatic: true)
        let controller = makeController(
            service: service,
            defaults: defaults,
            gate: gate,
            recorder: recorder,
            initialCheckDelay: .milliseconds(10),
            idlePollInterval: .milliseconds(10)
        )

        await controller.start()
        await waitForUpdateCondition {
            controller.state == .readyToInstall(latest)
        }

        controller.setAutomaticUpdatesEnabled(false)

        XCTAssertEqual(controller.state, .idle)
        XCTAssertFalse(controller.isAutoUpdateEnabled)
        XCTAssertEqual(defaults.object(forKey: UpdateController.automaticUpdatesKey) as? Bool, false)
        await waitForUpdateCondition {
            let count = await service.discardCallCount
            return count >= 2
        }

        gate.set(isOpen: true)
        try? await Task.sleep(for: .milliseconds(80))

        XCTAssertEqual(controller.state, .idle)
        let installCount = await service.installCallCount
        let stageCount = await service.stageCallCount
        XCTAssertEqual(installCount, 0)
        XCTAssertEqual(stageCount, 1)
        XCTAssertEqual(recorder.relaunchCount, 0)
    }

    @MainActor
    func testStartupSuccessResultMarksUpToDateAndShowsToast() async {
        guard let version = AppVersion("0.2.0") else {
            XCTFail("版本解析失败")
            return
        }
        let service = FakeAppUpdateService(currentVersion: version, releaseVersion: version)
        await service.setInstallResult(UpdateInstallResult(version: version, outcome: .success))
        let recorder = UpdateTestRecorder()
        let controller = makeController(
            service: service,
            defaults: makeUpdateDefaults(automatic: false),
            gate: UpdateTestGate(isOpen: true),
            recorder: recorder
        )

        await controller.start()

        XCTAssertEqual(controller.state, .upToDate(version))
        let clearCount = await service.clearResultCallCount
        let discardCount = await service.discardCallCount
        XCTAssertGreaterThanOrEqual(clearCount, 1)
        XCTAssertGreaterThanOrEqual(discardCount, 1)
        XCTAssertEqual(recorder.toasts.count, 1)
        XCTAssertEqual(recorder.toasts.first?.kind, .success)
        XCTAssertTrue(recorder.toasts.first?.text.contains("0.2.0") ?? false)
    }

    @MainActor
    func testUnsupportedLocationsDisableToggleAndChecking() async {
        let cases: [(UpdateInstallSupport, AppVersion?, String)] = [
            (.developmentBuild, nil, "update_unavailable_development_build"),
            (.readOnlyLocation, AppVersion("0.1.0"), "update_unavailable_read_only")
        ]
        for (support, current, expectedStatusKey) in cases {
            let service = FakeAppUpdateService(
                currentVersion: current,
                installSupport: support,
                releaseVersion: AppVersion("0.2.0")
            )
            let defaults = makeUpdateDefaults(automatic: true)
            let controller = makeController(
                service: service,
                defaults: defaults,
                gate: UpdateTestGate(isOpen: true)
            )

            XCTAssertEqual(controller.state, .unsupported(support))
            XCTAssertFalse(controller.isAutoUpdateEnabled)
            XCTAssertFalse(controller.canToggleAutoUpdate)
            XCTAssertFalse(controller.canCheckForUpdates)

            controller.setAutomaticUpdatesEnabled(false)
            controller.setAutomaticUpdatesEnabled(true)
            XCTAssertEqual(defaults.object(forKey: UpdateController.automaticUpdatesKey) as? Bool, true)

            await controller.start()
            await controller.checkForUpdates()

            XCTAssertEqual(controller.state, .unsupported(support))
            XCTAssertEqual(controller.statusText, PGI18n.t(expectedStatusKey))
            if support == .developmentBuild {
                XCTAssertEqual(controller.currentVersionText, PGI18n.t("update_development_build"))
            }
            let stageCount = await service.stageCallCount
            let readCount = await service.readResultCallCount
            XCTAssertEqual(stageCount, 0)
            XCTAssertEqual(readCount, 0)
        }
    }

    @MainActor
    func testManualCheckIsBlockedDuringStartupResultRead() async {
        guard let current = AppVersion("0.1.0") else {
            XCTFail("版本解析失败")
            return
        }
        let service = FakeAppUpdateService(currentVersion: current, releaseVersion: AppVersion("0.2.0"))
        await service.setReadResultDelay(.milliseconds(80))
        let controller = makeController(
            service: service,
            defaults: makeUpdateDefaults(automatic: false)
        )

        let startTask = Task { @MainActor in
            await controller.start()
        }
        await waitForUpdateCondition {
            let count = await service.readResultCallCount
            return count == 1
        }

        XCTAssertFalse(controller.canCheckForUpdates)
        await controller.checkForUpdates()
        let latestCount = await service.latestReleaseCallCount
        let stageCount = await service.stageCallCount
        XCTAssertEqual(latestCount, 0)
        XCTAssertEqual(stageCount, 0)

        await startTask.value
        let discardCount = await service.discardCallCount
        XCTAssertEqual(discardCount, 1)
        XCTAssertTrue(controller.canCheckForUpdates)
    }

    @MainActor
    func testStartDoesNotDiscardStagingWhileCheckIsWaitingForInstallGate() async {
        guard let current = AppVersion("0.1.0"), let latest = AppVersion("0.2.0") else {
            XCTFail("版本解析失败")
            return
        }
        let service = FakeAppUpdateService(currentVersion: current, releaseVersion: latest)
        let gate = UpdateTestGate(isOpen: false)
        let controller = makeController(
            service: service,
            defaults: makeUpdateDefaults(automatic: false),
            gate: gate
        )

        let checkTask = Task { @MainActor in
            await controller.checkForUpdates()
        }
        await waitForUpdateCondition {
            controller.state == .readyToInstall(latest)
        }

        await controller.start()
        let discardCount = await service.discardCallCount
        XCTAssertEqual(discardCount, 0)
        XCTAssertEqual(controller.state, .readyToInstall(latest))

        gate.set(isOpen: true)
        await waitForUpdateCondition {
            controller.state == .installing(latest)
        }
        await checkTask.value
    }

    @MainActor
    func testBlockedInstallGateAbortsBeforeStaging() async {
        guard let current = AppVersion("0.1.0"), let latest = AppVersion("0.2.0") else {
            XCTFail("版本解析失败")
            return
        }
        let service = FakeAppUpdateService(currentVersion: current, releaseVersion: latest)
        let gate = UpdateTestGate(isOpen: false)
        gate.setAvailability(.blocked)
        let controller = makeController(
            service: service,
            defaults: makeUpdateDefaults(automatic: false),
            gate: gate
        )

        await controller.checkForUpdates()

        XCTAssertEqual(controller.state, .idle)
        let latestCount = await service.latestReleaseCallCount
        let stageCount = await service.stageCallCount
        let installCount = await service.installCallCount
        XCTAssertEqual(latestCount, 1)
        XCTAssertEqual(stageCount, 0)
        XCTAssertEqual(installCount, 0)
        XCTAssertEqual(gate.releaseCount, 0)
    }

    @MainActor
    func testBlockedInstallGateAbortsWaitingAndDiscardsPreparedUpdate() async {
        guard let current = AppVersion("0.1.0"), let latest = AppVersion("0.2.0") else {
            XCTFail("版本解析失败")
            return
        }
        let service = FakeAppUpdateService(currentVersion: current, releaseVersion: latest)
        let gate = UpdateTestGate(isOpen: false)
        let recorder = UpdateTestRecorder()
        let controller = makeController(
            service: service,
            defaults: makeUpdateDefaults(automatic: false),
            gate: gate,
            recorder: recorder
        )

        let checkTask = Task { @MainActor in
            await controller.checkForUpdates()
        }
        await waitForUpdateCondition {
            controller.state == .readyToInstall(latest)
        }

        gate.setAvailability(.blocked)
        await checkTask.value

        XCTAssertEqual(controller.state, .idle)
        let discardCount = await service.discardCallCount
        let stageCount = await service.stageCallCount
        let installCount = await service.installCallCount
        XCTAssertGreaterThanOrEqual(discardCount, 1)
        XCTAssertEqual(stageCount, 1)
        XCTAssertEqual(installCount, 0)
        XCTAssertEqual(recorder.relaunchCount, 0)
        XCTAssertEqual(gate.releaseCount, 0)
    }

    @MainActor
    func testDroppedLeaseAutoReleasesAndExplicitReleaseIsIdempotent() async {
        let recorder = UpdateTestRecorder()
        let explicitLease = UpdateInstallLease { await recorder.noteRelease() }
        await explicitLease.release()
        await explicitLease.release()
        XCTAssertEqual(recorder.releaseCount, 1)

        var droppedLease: UpdateInstallLease? = UpdateInstallLease { await recorder.noteRelease() }
        XCTAssertNotNil(droppedLease)
        droppedLease = nil
        await waitForUpdateCondition { recorder.releaseCount == 2 }
    }

    @MainActor
    func testWaitForInstallResultReturnsPromptlyOnCancellation() async {
        guard let current = AppVersion("0.1.0"), let latest = AppVersion("0.2.0") else {
            XCTFail("版本解析失败")
            return
        }
        let service = FakeAppUpdateService(currentVersion: current, releaseVersion: latest)
        await service.setReadResultDelay(.seconds(10))
        let controller = makeController(
            service: service,
            defaults: makeUpdateDefaults(automatic: false)
        )

        let waitTask = Task { @MainActor in
            await controller.waitForInstallResult(of: latest, timeout: .seconds(5))
        }
        try? await Task.sleep(for: .milliseconds(50))
        waitTask.cancel()
        let clock = ContinuousClock()
        let start = clock.now
        await waitTask.value
        XCTAssertLessThan(clock.now - start, .milliseconds(500), "取消后不应继续自旋等待")
    }
}
