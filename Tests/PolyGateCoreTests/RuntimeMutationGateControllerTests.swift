import XCTest
import PolyGateCore
import PolyGateTestSupport

@MainActor
final class RuntimeMutationGateControllerTests: XCTestCase {
    private actor FakeGateCoordinator: RuntimeMutationGateCoordinating {
        private var beginResults: [Bool]
        private let usage: ExclusiveMutationUsage
        private let beginGate: PauseGate?
        private let endGate: PauseGate?
        private(set) var beginCount = 0
        private(set) var endCount = 0
        private(set) var beginDeferralCount = 0
        private(set) var endDeferralCount = 0

        init(
            beginResults: [Bool],
            usage: ExclusiveMutationUsage,
            beginGate: PauseGate? = nil,
            endGate: PauseGate? = nil
        ) {
            self.beginResults = beginResults
            self.usage = usage
            self.beginGate = beginGate
            self.endGate = endGate
        }

        func beginExclusiveMutation() async -> Bool {
            beginCount += 1
            if let beginGate {
                await beginGate.hold()
            }
            guard !beginResults.isEmpty else { return false }
            return beginResults.removeFirst()
        }

        func endExclusiveMutation() async {
            endCount += 1
            if let endGate {
                await endGate.hold()
            }
        }

        func beginExclusiveMutationDeferral() async {
            beginDeferralCount += 1
        }

        func endExclusiveMutationDeferral() async {
            endDeferralCount += 1
        }

        func exclusiveMutationUsage() async -> ExclusiveMutationUsage {
            usage
        }

        func counts() -> (begin: Int, end: Int) {
            (beginCount, endCount)
        }

        func deferralCounts() -> (begin: Int, end: Int) {
            (beginDeferralCount, endDeferralCount)
        }
    }

    private final class TestClock {
        var instant: ContinuousClock.Instant = .now
        var sleeps = 0
    }

    private func makeUsage(
        active: Int = 1,
        sessionsClosing: Int = 0
    ) -> ExclusiveMutationUsage {
        ExclusiveMutationUsage(
            active: active,
            reserved: 0,
            probesInFlight: 0,
            sessionsClosing: sessionsClosing,
            runtimeSwitchDepth: 0
        )
    }

    func testAcquireWaitsForDrainingCallsAndReleasesLease() async {
        let coordinator = FakeGateCoordinator(
            beginResults: [false, false, true],
            usage: makeUsage()
        )
        let clock = TestClock()
        var holdEvents: [Bool] = []
        let gate = RuntimeMutationGateController(
            maximumActiveInvocationDeferral: .seconds(1),
            deferralPollInterval: .milliseconds(200),
            now: { clock.instant },
            sleep: { _ in
                clock.sleeps += 1
                clock.instant = clock.instant + .milliseconds(200)
            }
        )
        gate.activeCoordinator = coordinator
        gate.onMutationHoldChanged = { holdEvents.append($0) }

        let result = await gate.acquire()

        XCTAssertEqual(clock.sleeps, 2)
        XCTAssertTrue(gate.isHoldingMutation)
        XCTAssertEqual(holdEvents, [true])
        guard case let .acquired(lease) = result else {
            return XCTFail("期望取得租约，实际 \(result)")
        }
        await lease.release()
        let counts = await coordinator.counts()
        XCTAssertEqual(counts.begin, 3)
        XCTAssertEqual(counts.end, 1)
        let deferrals = await coordinator.deferralCounts()
        XCTAssertEqual(deferrals.begin, 1)
        XCTAssertEqual(deferrals.end, 1)
        XCTAssertFalse(gate.isHoldingMutation)
        XCTAssertEqual(holdEvents, [true, false])
    }

    func testDuplicateReleaseIsNoOpWhileEndIsSuspended() async {
        let endGate = PauseGate()
        let coordinator = FakeGateCoordinator(
            beginResults: [true],
            usage: makeUsage(active: 0),
            endGate: endGate
        )
        let gate = RuntimeMutationGateController()
        gate.activeCoordinator = coordinator
        let result = await gate.acquire()
        guard case let .acquired(lease) = result else {
            return XCTFail("期望取得租约，实际 \(result)")
        }

        let releaseTask = Task { await lease.release() }
        await endGate.waitUntilStarted()
        await lease.release()
        let countsWhileSuspended = await coordinator.counts()
        XCTAssertEqual(countsWhileSuspended.end, 1)
        XCTAssertTrue(gate.isHoldingMutation)
        let reacquire = await gate.acquire()
        guard case .busy = reacquire else {
            await endGate.release()
            await releaseTask.value
            return XCTFail("释放挂起期间不得再次取得许可，实际 \(reacquire)")
        }
        await endGate.release()
        await releaseTask.value

        let countsAfterRelease = await coordinator.counts()
        XCTAssertEqual(countsAfterRelease.end, 1)
        XCTAssertFalse(gate.isHoldingMutation)
    }

    func testStaleLeaseReleaseDoesNotReleaseNewerLease() async {
        let coordinator = FakeGateCoordinator(
            beginResults: [true, true],
            usage: makeUsage(active: 0)
        )
        let gate = RuntimeMutationGateController()
        gate.activeCoordinator = coordinator
        guard case let .acquired(firstLease) = await gate.acquire() else {
            return XCTFail("期望取得首个租约")
        }
        await firstLease.release()
        guard case let .acquired(secondLease) = await gate.acquire() else {
            return XCTFail("期望取得第二个租约")
        }
        await firstLease.release()
        let counts = await coordinator.counts()
        XCTAssertEqual(counts.end, 1)
        XCTAssertTrue(gate.isHoldingMutation)
        await secondLease.release()
        let finalCounts = await coordinator.counts()
        XCTAssertEqual(finalCounts.end, 2)
        XCTAssertFalse(gate.isHoldingMutation)
    }

    /// 排空工作刚在快照前完成时不得误报忙碌，应重试并成功取得许可。
    func testAcquireRetriesWhenDrainingWorkFinishesBeforeUsageSnapshot() async {
        let coordinator = FakeGateCoordinator(
            beginResults: [false, true],
            usage: makeUsage(active: 0)
        )
        let clock = TestClock()
        let gate = RuntimeMutationGateController(
            maximumActiveInvocationDeferral: .seconds(1),
            deferralPollInterval: .milliseconds(200),
            now: { clock.instant },
            sleep: { _ in
                clock.sleeps += 1
                clock.instant = clock.instant + .milliseconds(200)
            }
        )
        gate.activeCoordinator = coordinator

        let result = await gate.acquire()

        guard case let .acquired(lease) = result else {
            return XCTFail("期望取得租约，实际 \(result)")
        }
        let counts = await coordinator.counts()
        XCTAssertEqual(counts.begin, 2)
        await lease.release()
        XCTAssertEqual(clock.sleeps, 0)
    }

    func testAcquireReturnsInUseAfterDrainingDeadline() async {
        let coordinator = FakeGateCoordinator(beginResults: [], usage: makeUsage())
        let clock = TestClock()
        let gate = RuntimeMutationGateController(
            maximumActiveInvocationDeferral: .seconds(1),
            deferralPollInterval: .milliseconds(200),
            now: { clock.instant },
            sleep: { _ in
                clock.sleeps += 1
                clock.instant = clock.instant + .milliseconds(200)
            }
        )
        gate.activeCoordinator = coordinator

        let result = await gate.acquire()

        guard case .inUse = result else {
            return XCTFail("期望 .inUse，实际 \(result)")
        }
        XCTAssertEqual(clock.sleeps, 5)
        XCTAssertFalse(gate.isHoldingMutation)
        let counts = await coordinator.counts()
        XCTAssertEqual(counts.end, 0)
        let deferrals = await coordinator.deferralCounts()
        XCTAssertEqual(deferrals.begin, 1)
        XCTAssertEqual(deferrals.end, 1)
    }

    func testAcquireReturnsCancelledWhenTaskCancelledWhileDraining() async {
        let coordinator = FakeGateCoordinator(beginResults: [], usage: makeUsage())
        let sleepGate = PauseGate()
        var holdEvents: [Bool] = []
        let gate = RuntimeMutationGateController(
            maximumActiveInvocationDeferral: .seconds(1),
            deferralPollInterval: .milliseconds(200),
            sleep: { _ in await sleepGate.hold() }
        )
        gate.activeCoordinator = coordinator
        gate.onMutationHoldChanged = { holdEvents.append($0) }

        let task = Task { await gate.acquire() }
        await sleepGate.waitUntilStarted()
        task.cancel()
        await sleepGate.release()
        let result = await task.value

        guard case .cancelled = result else {
            return XCTFail("期望 .cancelled，实际 \(result)")
        }
        XCTAssertFalse(gate.isHoldingMutation)
        XCTAssertEqual(holdEvents, [])
        let counts = await coordinator.counts()
        XCTAssertEqual(counts.end, 0)
        let deferrals = await coordinator.deferralCounts()
        XCTAssertEqual(deferrals.begin, 1)
        XCTAssertEqual(deferrals.end, 1)
    }

    func testAcquireWithoutCoordinatorHoldsSingleLease() async {
        var holdEvents: [Bool] = []
        let gate = RuntimeMutationGateController()
        gate.onMutationHoldChanged = { holdEvents.append($0) }

        let first = await gate.acquire()
        guard case let .acquired(lease) = first else {
            return XCTFail("期望取得租约，实际 \(first)")
        }
        XCTAssertTrue(gate.isHoldingMutation)
        XCTAssertEqual(holdEvents, [true])
        let second = await gate.acquire()
        guard case .busy = second else {
            return XCTFail("重复申请应返回 .busy，实际 \(second)")
        }
        await lease.release()
        XCTAssertFalse(gate.isHoldingMutation)
        XCTAssertEqual(holdEvents, [true, false])
        let third = await gate.acquire()
        guard case .acquired = third else {
            return XCTFail("释放后应可再次取得租约，实际 \(third)")
        }
    }

    func testAcquireRejectsWhenHostBlockedOrRuntimeLocked() async {
        let coordinator = FakeGateCoordinator(beginResults: [true], usage: makeUsage())
        let gate = RuntimeMutationGateController()
        gate.activeCoordinator = coordinator
        gate.isHostWorkBlocked = { true }
        let blocked = await gate.acquire()
        guard case .busy = blocked else {
            return XCTFail("宿主忙碌时应返回 .busy，实际 \(blocked)")
        }
        gate.isHostWorkBlocked = { false }
        gate.isHostRuntimeLocked = { true }
        let locked = await gate.acquire()
        guard case .busy = locked else {
            return XCTFail("运行时锁定时应返回 .busy，实际 \(locked)")
        }
        let counts = await coordinator.counts()
        XCTAssertEqual(counts.begin, 0)
    }

    func testAcquireRollsBackWhenHostBlocksDuringBegin() async {
        let beginGate = PauseGate()
        let coordinator = FakeGateCoordinator(
            beginResults: [true],
            usage: makeUsage(),
            beginGate: beginGate
        )
        let gate = RuntimeMutationGateController()
        gate.activeCoordinator = coordinator
        let task = Task { await gate.acquire() }
        await beginGate.waitUntilStarted()
        gate.isHostWorkBlocked = { true }
        await beginGate.release()
        let result = await task.value
        guard case .busy = result else {
            return XCTFail("复核失败应返回 .busy，实际 \(result)")
        }
        XCTAssertFalse(gate.isHoldingMutation)
        let counts = await coordinator.counts()
        XCTAssertEqual(counts.end, 1)
    }

    func testAcquireRollsBackWhenCancelledDuringBegin() async {
        let beginGate = PauseGate()
        let coordinator = FakeGateCoordinator(beginResults: [true], usage: makeUsage(), beginGate: beginGate)
        let gate = RuntimeMutationGateController()
        gate.activeCoordinator = coordinator
        let task = Task { await gate.acquire() }
        await beginGate.waitUntilStarted()
        task.cancel()
        await beginGate.release()
        let result = await task.value
        guard case .cancelled = result else {
            return XCTFail("取消应返回 .cancelled，实际 \(result)")
        }
        XCTAssertFalse(gate.isHoldingMutation)
        let counts = await coordinator.counts()
        XCTAssertEqual(counts.begin, 1)
        XCTAssertEqual(counts.end, 1)
    }
}
