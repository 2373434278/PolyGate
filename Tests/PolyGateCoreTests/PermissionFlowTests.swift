import Foundation
import XCTest
import PolyGateTestSupport
@testable import PolyGateCore
import PolyGateDomain

final class PermissionFlowTests: XCTestCase {
    private let options = [PermissionOption(optionId: "allow", name: "Allow")]

    func testSecondConcurrentPermissionRequestIsAcceptedAndResolvedIndividually() async throws {
        let agent = makeTestAgent(name: "Multi Permission Agent")
        let behavior = FakeBehavior.custom { ctx in
            let opts = [PermissionOption(optionId: "allow", name: "Allow")]
            async let first = ctx.requestPermission("Tool A", opts)
            async let second = ctx.requestPermission("Tool B", opts)
            let r1 = await first
            let r2 = await second
            let ok = r1 == .selected("allow") && r2 == .selected("allow")
            return PromptOutcome(stopReason: ok ? "end_turn" : "cancelled")
        }
        let harness = await CoreHarness(agents: [agent], behaviors: [agent.id: behavior])
        let callTask = Task {
            try await harness.invokeAgent.call(InvokeAgentCommand(
                caller: .external,
                targetAgentID: agent.id,
                prompt: "two permissions",
                cwd: "/tmp"
            ))
        }

        try await harness.waitUntil {
            let events = await harness.events()
            let count = events.filter { event in
                if case .permissionRequested = event.payload { return true }
                return false
            }.count
            return count == 2
        }
        let events = await harness.events()
        let requests = events.compactMap { event -> PermissionRequest? in
            if case .permissionRequested(let request) = event.payload { return request }
            return nil
        }
        XCTAssertEqual(requests.count, 2)
        XCTAssertNotEqual(requests[0].id, requests[1].id)
        let invocationID = try XCTUnwrap(requests.first?.invocationID)
        let waiting = await harness.coordinator.snapshot(invocationID: invocationID)
        XCTAssertEqual(waiting?.state, .waitingForPermission)

        await harness.broker.resolve(permissionID: requests[0].id, resolution: .selected("allow"))
        try await harness.waitUntil {
            let events = await harness.events()
            return events.contains { event in
                if case .permissionResolved(let id, _, let resolution) = event.payload {
                    return id == requests[0].id && resolution == .selected("allow")
                }
                return false
            }
        }
        let mid = await harness.coordinator.snapshot(invocationID: invocationID)
        XCTAssertEqual(mid?.state, .waitingForPermission, "仍有第二个待处理权限时应保持 waitingForPermission")

        await harness.broker.resolve(permissionID: requests[1].id, resolution: .selected("allow"))
        let result = try await callTask.value
        XCTAssertEqual(result.stopReason, "end_turn")
        let final = await harness.coordinator.snapshot(invocationID: invocationID)
        XCTAssertEqual(final?.state, .completed)

        let session = await harness.factory.lastSession()
        let respondCalls = await session?.respondCalls ?? [:]
        XCTAssertEqual(respondCalls[requests[0].id], .selected("allow"))
        XCTAssertEqual(respondCalls[requests[1].id], .selected("allow"))

        let timelineEntries = (await harness.events()).compactMap { event -> TimelineEntry? in
            if case .timeline(let entry) = event.payload { return entry }
            return nil
        }
        let requestEntry = try XCTUnwrap(timelineEntries.first { $0.text.hasPrefix("session/request_permission：") })
        XCTAssertTrue(requestEntry.isLocalizable)
        let selectedEntry = try XCTUnwrap(timelineEntries.first { $0.text.hasPrefix("权限结果：selected(") })
        XCTAssertFalse(selectedEntry.isLocalizable)
    }

    func testCancelWhileWaitingForPermissionRespondsCancelledToAgent() async throws {
        let agent = makeTestAgent(name: "Cancel Permission Agent")
        let behavior = FakeBehavior.custom { ctx in
            let opts = [PermissionOption(optionId: "allow", name: "Allow")]
            let resolution = await ctx.requestPermission("Dangerous Tool", opts)
            return PromptOutcome(stopReason: resolution == .cancelled ? "cancelled" : "end_turn")
        }
        let harness = await CoreHarness(agents: [agent], behaviors: [agent.id: behavior])
        let idBox = ValueBox<String>()
        let callTask = Task {
            try await harness.invokeAgent.call(
                InvokeAgentCommand(caller: .external, targetAgentID: agent.id, prompt: "need permission", cwd: "/tmp"),
                onStarted: { id in idBox.set(id) }
            )
        }

        try await harness.waitUntil {
            let events = await harness.events()
            let hasPermission = events.contains { event in
                if case .permissionRequested = event.payload { return true }
                return false
            }
            return hasPermission && idBox.get() != nil
        }
        let invocationID = try XCTUnwrap(idBox.get())
        await harness.coordinator.cancel(invocationID: invocationID)

        let outcome = await callTask.result
        switch outcome {
        case .success:
            XCTFail("取消的调用不应成功")
        case .failure(let error):
            XCTAssertEqual((error as? GatewayError)?.code, .cancelled)
        }
        let snapshot = await harness.coordinator.snapshot(invocationID: invocationID)
        XCTAssertEqual(snapshot?.state, .cancelled)

        let session = await harness.factory.lastSession()
        let respondCalls = await session?.respondCalls ?? [:]
        XCTAssertEqual(respondCalls.count, 1, "取消时必须向 Agent 回传 cancelled，而不是只取消 Broker 等待")
        XCTAssertEqual(respondCalls.values.first, .cancelled)
    }

    func testUnknownOptionResolutionIsTreatedAsCancelled() async throws {
        let agent = makeTestAgent(name: "Forged Option Agent")
        let behavior = FakeBehavior.custom { ctx in
            let opts = [PermissionOption(optionId: "allow", name: "Allow")]
            let resolution = await ctx.requestPermission("Dangerous Tool", opts)
            return PromptOutcome(stopReason: resolution == .selected("allow") ? "end_turn" : "cancelled")
        }
        let harness = await CoreHarness(agents: [agent], behaviors: [agent.id: behavior])
        let callTask = Task {
            try await harness.invokeAgent.call(InvokeAgentCommand(
                caller: .external,
                targetAgentID: agent.id,
                prompt: "need permission",
                cwd: "/tmp"
            ))
        }
        try await harness.waitUntil {
            let events = await harness.events()
            return events.contains { event in
                if case .permissionRequested = event.payload { return true }
                return false
            }
        }
        let events = await harness.events()
        let request = try XCTUnwrap(events.compactMap { event -> PermissionRequest? in
            if case .permissionRequested(let request) = event.payload { return request }
            return nil
        }.first)

        await harness.broker.resolve(permissionID: request.id, resolution: .selected("forged-option"))

        let outcome = await callTask.result
        switch outcome {
        case .success:
            XCTFail("未知选项不应被接受为允许，调用应按取消结束")
        case .failure(let error):
            XCTAssertEqual((error as? GatewayError)?.code, .cancelled)
        }
        let snapshot = await harness.coordinator.snapshot(invocationID: request.invocationID)
        XCTAssertEqual(snapshot?.state, .cancelled)
        let session = await harness.factory.lastSession()
        let respondCalls = await session?.respondCalls ?? [:]
        XCTAssertEqual(respondCalls[request.id], .cancelled)
    }

    func testPromptCompletionWhilePermissionPendingCompletesAndCancelsPending() async throws {
        let agent = makeTestAgent(name: "Pending Permission Agent")
        let releaseBox = ValueBox<Bool>()
        let behavior = FakeBehavior.custom { ctx in
            let opts = [PermissionOption(optionId: "allow", name: "Allow")]
            let pending = Task { await ctx.requestPermission("Pending Tool", opts) }
            while releaseBox.get() != true {
                try? await Task.sleep(for: .milliseconds(5))
            }
            return PromptOutcome(stopReason: "end_turn")
        }
        let harness = await CoreHarness(agents: [agent], behaviors: [agent.id: behavior])
        let idBox = ValueBox<String>()
        let callTask = Task {
            try await harness.invokeAgent.call(
                InvokeAgentCommand(caller: .external, targetAgentID: agent.id, prompt: "finish early", cwd: "/tmp"),
                onStarted: { id in idBox.set(id) }
            )
        }
        try await harness.waitUntil {
            let events = await harness.events()
            return events.contains { event in
                if case .permissionRequested = event.payload { return true }
                return false
            }
        }
        let invocationID = try XCTUnwrap(idBox.get())
        let waiting = await harness.coordinator.snapshot(invocationID: invocationID)
        XCTAssertEqual(waiting?.state, .waitingForPermission)

        releaseBox.set(true)
        let result = try await callTask.value
        XCTAssertEqual(result.stopReason, "end_turn")
        let final = await harness.coordinator.snapshot(invocationID: invocationID)
        XCTAssertEqual(final?.state, .completed)

        let events = await harness.events()
        let request = try XCTUnwrap(events.compactMap { event -> PermissionRequest? in
            if case .permissionRequested(let request) = event.payload { return request }
            return nil
        }.first)
        let session = await harness.factory.lastSession()
        let respondCalls = await session?.respondCalls ?? [:]
        XCTAssertEqual(respondCalls[request.id], .cancelled, "完成时仍 pending 的权限必须向 Agent 回传 cancelled")
    }
}
