import XCTest
import PolyGateDomain
import PolyGateCore
import PolyGateTestSupport

final class CallHistoryCoordinatorTests: XCTestCase {
    func testSuccessfulInvocationPersistsSingleRecordWithUsage() async throws {
        let agent = makeTestAgent(name: "History Agent")
        let behavior = FakeBehavior.custom { ctx in
            await ctx.sendUpdate(.textDelta("hello back"))
            await ctx.sendUpdate(.contextUsage(
                used: 1200,
                size: 200_000,
                model: "test-model",
                costAmount: 0.01,
                currency: "USD"
            ))
            return PromptOutcome(stopReason: "end_turn")
        }
        let harness = await CoreHarness(agents: [agent], behaviors: [agent.id: behavior])
        let result = try await harness.invokeAgent.call(InvokeAgentCommand(
            caller: .external,
            targetAgentID: agent.id,
            prompt: "hi there",
            cwd: "/tmp"
        ))

        let records = await harness.history.snapshot()
        XCTAssertEqual(records.count, 1)
        let record = try XCTUnwrap(records.first)
        XCTAssertEqual(record.id, result.invocationID)
        XCTAssertEqual(record.targetAgentID, agent.id)
        XCTAssertEqual(record.targetAgentName, agent.name)
        XCTAssertEqual(record.prompt, "hi there")
        XCTAssertEqual(record.output, result.text)
        XCTAssertEqual(record.state, .completed)
        XCTAssertEqual(record.usage?.used, 1200)
        XCTAssertEqual(record.usage?.size, 200_000)
        XCTAssertEqual(record.usage?.model, "test-model")
        XCTAssertEqual(record.usage?.currency, "USD")
    }

    func testCancelledInvocationPersistsSingleCancelledRecord() async throws {
        let agent = makeTestAgent(name: "Hang Agent")
        let harness = await CoreHarness(agents: [agent], behaviors: [agent.id: .hang])
        let idBox = ValueBox<String>()
        let callTask = Task {
            try await harness.invokeAgent.call(
                InvokeAgentCommand(caller: .external, targetAgentID: agent.id, prompt: "hang", cwd: "/tmp"),
                onStarted: { id in idBox.set(id) }
            )
        }
        try await harness.waitUntil {
            let events = await harness.events()
            return events.contains { event in
                guard case .invocationUpdated(let snapshot) = event.payload else { return false }
                return snapshot.state == .prompting
            }
        }
        let invocationID = try XCTUnwrap(idBox.get())
        await harness.coordinator.cancel(invocationID: invocationID)
        let outcome = await callTask.result
        guard case .failure(let error) = outcome else {
            XCTFail("取消的调用不应成功")
            return
        }
        XCTAssertEqual((error as? GatewayError)?.code, .cancelled)

        let records = await harness.history.snapshot()
        XCTAssertEqual(records.count, 1)
        XCTAssertEqual(records.first?.id, invocationID)
        XCTAssertEqual(records.first?.state, .cancelled)
    }

    func testHistoryAppendFailureDoesNotFailInvocationAndAttemptsOnce() async throws {
        let agent = makeTestAgent(name: "Failing History Agent")
        let store = FakeCallHistoryStore(appendError: FakeCallHistoryError(message: "disk full"))
        let harness = await CoreHarness(
            agents: [agent],
            behaviors: [agent.id: .echo(prefix: "echo: ")],
            history: store
        )
        let result = try await harness.invokeAgent.call(InvokeAgentCommand(
            caller: .external,
            targetAgentID: agent.id,
            prompt: "still works",
            cwd: "/tmp"
        ))
        XCTAssertEqual(result.text, "echo: still works")
        let attempts = await store.attemptCount()
        XCTAssertEqual(attempts, 1)
        let records = await store.snapshot()
        XCTAssertTrue(records.isEmpty)
    }
}
