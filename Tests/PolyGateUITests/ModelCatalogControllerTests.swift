import XCTest
import PolyGateDomain
@testable import PolyGateUI

/// 可控探测闭包的挂起门：让测试先让旧探测挂起，再触发新探测/失效，最后放行旧结果验证令牌与代际门槛。
private actor ProbeGate {
    private var continuation: CheckedContinuation<Result<AgentObservedInfo, GatewayError>, Never>?
    private var resumed = false
    private var suspended = false

    func suspend() async -> Result<AgentObservedInfo, GatewayError> {
        if resumed {
            return .success(AgentObservedInfo(models: ["late"]))
        }
        return await withCheckedContinuation { continuation in
            self.continuation = continuation
            suspended = true
        }
    }

    var isSuspended: Bool { suspended }

    func resume(_ result: Result<AgentObservedInfo, GatewayError>) {
        resumed = true
        continuation?.resume(returning: result)
        continuation = nil
    }
}

@MainActor
final class ModelCatalogControllerTests: XCTestCase {
    private func waitUntil(
        timeout: Duration = .seconds(1),
        _ predicate: @MainActor () async -> Bool
    ) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if await predicate() { return true }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return await predicate()
    }

    func testInvalidatedLateProbeResultDoesNotOverwriteNewerProbe() async {
        let controller = ModelCatalogController(homeDirectoryPath: "/tmp")
        let gate = ProbeGate()
        let oldProbe = Task { @MainActor in
            await controller.loadModels(forAgentID: "a1", force: false, enabledAgentIDs: ["a1"]) { _, _ in
                await gate.suspend()
            }
        }
        let suspended = await waitUntil { await gate.isSuspended }
        XCTAssertTrue(suspended)

        controller.invalidateInFlight()
        XCTAssertFalse(controller.loadingAgents.contains("a1"))
        XCTAssertTrue(controller.isLoading(forAgentID: "a1", isEnabled: true))

        await controller.loadModels(forAgentID: "a1", force: false, enabledAgentIDs: ["a1"]) { _, _ in
            .success(AgentObservedInfo(models: ["new"]))
        }
        XCTAssertEqual(controller.modelOptions(forAgentID: "a1").map(\.id), ["new"])

        await gate.resume(.success(AgentObservedInfo(models: ["late"])))
        await oldProbe.value
        XCTAssertEqual(controller.modelOptions(forAgentID: "a1").map(\.id), ["new"])
        XCTAssertFalse(controller.loadingAgents.contains("a1"))
    }

    func testResetAllClearsLoadingAndRollsBackProbedAgents() async {
        let controller = ModelCatalogController(homeDirectoryPath: "/tmp")
        let gate = ProbeGate()
        let probeTask = Task { @MainActor in
            await controller.loadModels(forAgentID: "a1", force: false, enabledAgentIDs: ["a1"]) { _, _ in
                await gate.suspend()
            }
        }
        let suspended = await waitUntil { await gate.isSuspended }
        XCTAssertTrue(suspended)

        controller.resetAll()
        XCTAssertTrue(controller.loadingAgents.isEmpty)
        XCTAssertTrue(controller.observedAgents.isEmpty)
        XCTAssertTrue(controller.loadErrors.isEmpty)
        XCTAssertTrue(controller.isLoading(forAgentID: "a1", isEnabled: true))

        await gate.resume(.success(AgentObservedInfo(models: ["late"])))
        await probeTask.value
        XCTAssertTrue(controller.observedAgents.isEmpty)
        XCTAssertFalse(controller.loadingAgents.contains("a1"))
    }

    func testForceRetryClearsFailureAndAppliesSuccess() async {
        let controller = ModelCatalogController(homeDirectoryPath: "/tmp")
        await controller.loadModels(forAgentID: "a1", force: false, enabledAgentIDs: ["a1"]) { _, _ in
            .failure(GatewayError(code: .busy, message: "probe boom"))
        }
        XCTAssertEqual(controller.loadError(forAgentID: "a1"), "probe boom")
        XCTAssertFalse(controller.isLoading(forAgentID: "a1", isEnabled: true))

        await controller.loadModels(forAgentID: "a1", force: true, enabledAgentIDs: ["a1"]) { _, _ in
            .success(AgentObservedInfo(currentModel: "m2", models: ["m2"]))
        }
        XCTAssertNil(controller.loadError(forAgentID: "a1"))
        XCTAssertEqual(controller.modelOptions(forAgentID: "a1").map(\.id), ["m2"])
        XCTAssertEqual(controller.currentModel(forAgentID: "a1"), "m2")
    }
}
