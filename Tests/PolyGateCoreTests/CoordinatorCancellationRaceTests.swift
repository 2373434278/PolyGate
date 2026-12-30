import Foundation
import XCTest
import PolyGateTestSupport
@testable import PolyGateCore
import PolyGateDomain

/// 可暂停指定事件发布的透传事件总线，用于确定性复现 await 窗口内的取消竞态。
private actor PausingEventPublisher: EventPublishing {
    private let base: EventPublishing
    private let shouldPause: @Sendable (PipelineEventPayload) -> Bool
    private var armed = false
    private var paused = false
    private var released = false
    private var pauseContinuation: CheckedContinuation<Void, Never>?

    init(base: EventPublishing, shouldPause: @escaping @Sendable (PipelineEventPayload) -> Bool) {
        self.base = base
        self.shouldPause = shouldPause
    }

    func arm() {
        armed = true
    }

    func publish(_ payload: PipelineEventPayload) async {
        if armed && shouldPause(payload) {
            armed = false
            paused = true
            if !released {
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    pauseContinuation = continuation
                }
            }
        }
        await base.publish(payload)
    }

    func waitUntilPaused() async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while !paused {
            if ContinuousClock.now >= deadline {
                throw GatewayError(code: .timeout, message: "测试事件门未暂停")
            }
            try await Task.sleep(for: .milliseconds(2))
        }
    }

    func release() {
        released = true
        pauseContinuation?.resume()
        pauseContinuation = nil
    }
}

final class CoordinatorCancellationRaceTests: XCTestCase {
    func testCancelAfterPromptTimelineDoesNotSendPrompt() async throws {
        let agent = makeTestAgent(name: "Prompt Race")
        let gateBox = ValueBox<PausingEventPublisher>()
        let harness = await CoreHarness(
            agents: [agent],
            behaviors: [agent.id: .reply],
            eventPublisherFactory: { bus in
                let gate = PausingEventPublisher(base: bus) { payload in
                    if case .timeline(let entry) = payload {
                        return entry.text.hasPrefix("session/prompt：")
                    }
                    return false
                }
                gateBox.set(gate)
                return gate
            }
        )
        let gate = try XCTUnwrap(gateBox.get())
        await gate.arm()
        let idBox = ValueBox<String>()
        let callTask = Task {
            try await harness.invokeAgent.call(
                InvokeAgentCommand(caller: .external, targetAgentID: agent.id, prompt: "race", cwd: "/tmp"),
                onStarted: { id in idBox.set(id) }
            )
        }

        try await gate.waitUntilPaused()
        let invocationID = try XCTUnwrap(idBox.get())
        await harness.coordinator.cancel(invocationID: invocationID)
        await gate.release()

        let outcome = await callTask.result
        guard case .failure(let error) = outcome else {
            XCTFail("取消的调用不应成功")
            return
        }
        XCTAssertEqual((error as? GatewayError)?.code, .cancelled)
        try await Task.sleep(for: .milliseconds(80))
        let session = await harness.factory.lastSession()
        let promptCalls = await session?.promptCallCount ?? -1
        XCTAssertEqual(promptCalls, 0, "取消后不应再发送 session/prompt")
    }

    func testCancelInsideSelectedPermissionPublishRespondsCancelled() async throws {
        let agent = makeTestAgent(name: "Permission Race")
        let options = [PermissionOption(optionId: "allow", name: "Allow")]
        let behavior = FakeBehavior.custom { ctx in
            let resolution = await ctx.requestPermission("Dangerous Tool", options)
            return PromptOutcome(stopReason: resolution == .selected("allow") ? "end_turn" : "cancelled")
        }
        let gateBox = ValueBox<PausingEventPublisher>()
        let harness = await CoreHarness(
            agents: [agent],
            behaviors: [agent.id: behavior],
            eventPublisherFactory: { bus in
                let gate = PausingEventPublisher(base: bus) { payload in
                    if case .invocationUpdated(let snapshot) = payload {
                        return snapshot.state == .prompting
                    }
                    return false
                }
                gateBox.set(gate)
                return gate
            }
        )
        let gate = try XCTUnwrap(gateBox.get())
        let idBox = ValueBox<String>()
        let requestBox = ValueBox<String>()
        let callTask = Task {
            try await harness.invokeAgent.call(
                InvokeAgentCommand(caller: .external, targetAgentID: agent.id, prompt: "race", cwd: "/tmp"),
                onStarted: { id in idBox.set(id) }
            )
        }

        try await harness.waitUntil {
            let events = await harness.events()
            if let request = events.compactMap({ event -> PermissionRequest? in
                if case .permissionRequested(let request) = event.payload { return request }
                return nil
            }).first {
                requestBox.set(request.id)
                return true
            }
            return false
        }
        let invocationID = try XCTUnwrap(idBox.get())
        let permissionID = try XCTUnwrap(requestBox.get())
        await gate.arm()
        await harness.broker.resolve(permissionID: permissionID, resolution: .selected("allow"))
        try await gate.waitUntilPaused()

        await harness.coordinator.cancel(invocationID: invocationID)
        await gate.release()
        try await harness.waitUntil {
            let session = await harness.factory.lastSession()
            return await session?.respondCalls[permissionID] != nil
        }
        let session = await harness.factory.lastSession()
        let response = await session?.respondCalls[permissionID]
        XCTAssertEqual(response, .cancelled, "取消后不得回复 selected")

        let events = await harness.events()
        let selectedPublished = events.contains { event in
            if case .permissionResolved(let id, _, let resolution) = event.payload {
                return id == permissionID && resolution == .selected("allow")
            }
            return false
        }
        XCTAssertFalse(selectedPublished, "取消后不应发布 selected 权限结果")
        let outcome = await callTask.result
        guard case .failure(let error) = outcome else {
            XCTFail("取消的调用不应成功")
            return
        }
        XCTAssertEqual((error as? GatewayError)?.code, .cancelled)
    }
}
