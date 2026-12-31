import Foundation
import XCTest
@testable import PolyGateAdapters
import PolyGateCore
import PolyGateDomain
import PolyGateTestSupport

private func makeFixtureSession(mode: String, markerURL: URL? = nil, invocationID: String = UUID().uuidString) async throws -> ACPAgentSession {
    let fixturePath = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .appendingPathComponent("Fixtures/acp_subagent_fixture.py").path
    var args = [fixturePath, mode]
    if let markerURL {
        args.append(markerURL.path)
    }
    let config = AgentConfig(
        name: "ACP Fixture",
        command: "/usr/bin/python3",
        arguments: args,
        environment: [:],
        enabled: true
    )
    let factory = ACPAgentSessionFactory(
        limits: GatewayLimits(invocationTimeout: .seconds(60)),
        loginPath: LoginShellPath.resolve()
    )
    let session = try await factory.makeSession(config: config, cwd: NSTemporaryDirectory(), invocationID: invocationID)
    return try XCTUnwrap(session as? ACPAgentSession)
}

private func withTimeout<T: Sendable>(
    seconds: Double,
    _ operation: @escaping @Sendable () async throws -> T
) async throws -> T {
    try await withThrowingTaskGroup(of: T.self) { group in
        group.addTask { try await operation() }
        group.addTask {
            try await Task.sleep(for: .milliseconds(Int(seconds * 1000)))
            throw GatewayError(code: .timeout, message: "测试操作超时（\(seconds)s）")
        }
        guard let value = try await group.next() else {
            throw GatewayError(code: .timeout, message: "测试操作未返回值")
        }
        group.cancelAll()
        return value
    }
}

private func waitUntil(
    timeout: Duration = .seconds(5),
    _ condition: @escaping @Sendable () async -> Bool
) async throws {
    let deadline = ContinuousClock.now.advanced(by: timeout)
    while ContinuousClock.now < deadline {
        if await condition() { return }
        try await Task.sleep(for: .milliseconds(15))
    }
    XCTFail("等待条件超时")
}

private func waitForProcessExit(_ session: ACPAgentSession, timeout: Duration = .seconds(5)) async -> Bool {
    let deadline = ContinuousClock.now.advanced(by: timeout)
    while ContinuousClock.now < deadline {
        if await session.processExited { return true }
        try? await Task.sleep(for: .milliseconds(20))
    }
    return await session.processExited
}

private actor EventCollector {
    private var events: [AgentSessionEvent] = []

    func append(_ event: AgentSessionEvent) {
        events.append(event)
    }

    func snapshot() -> [AgentSessionEvent] {
        events
    }

    func hasSubagentDeclaration() -> Bool {
        events.contains { event in
            if case .subagentUpdate(let update) = event, update.sessionID == "child-1" {
                return true
            }
            return false
        }
    }
}

final class ACPSubagentTransportTests: XCTestCase {
    func testObserveSubagentLifecycleEventsAndShutdown() async throws {
        let session = try await makeFixtureSession(mode: "observe")
        do {
            let capabilities = try await session.initialize()
            XCTAssertEqual(capabilities.protocolVersion, 1)
            XCTAssertTrue(capabilities.supportsHTTPMCP)

            let sessionID = try await session.newSession(cwd: NSTemporaryDirectory(), mcpServers: [])
            XCTAssertEqual(sessionID, "root")

            let outcome = try await session.prompt(sessionID: sessionID, text: "investigate")
            XCTAssertEqual(outcome.stopReason, "end_turn")

            // prompt 响应到达后事件流结束，缓冲中的事件按 stdout 顺序保留。
            var events: [AgentSessionEvent] = []
            for await event in session.events {
                events.append(event)
            }

            var subagentUpdates: [SubagentUpdateEvent] = []
            var childUpdates: [(sessionID: String, update: SubagentChildUpdate)] = []
            var rootTextDeltas: [String] = []
            for event in events {
                switch event {
                case .subagentUpdate(let update):
                    subagentUpdates.append(update)
                case .childUpdate(let sessionID, let update):
                    childUpdates.append((sessionID, update))
                case .update(.textDelta(let text)):
                    rootTextDeltas.append(text)
                default:
                    break
                }
            }

            XCTAssertTrue(rootTextDeltas.isEmpty, "child 的 message chunk 不得进入根 textDelta")
            XCTAssertEqual(subagentUpdates.count, 2)
            if subagentUpdates.count == 2 {
                let declaration = subagentUpdates[0]
                XCTAssertEqual(declaration.sessionID, "child-1")
                XCTAssertEqual(declaration.parentSessionID, "root")
                XCTAssertEqual(declaration.patch.title, .set("Researcher"))
                XCTAssertEqual(declaration.patch.description, .unchanged)
                XCTAssertEqual(declaration.patch.capabilities, .set(SubagentCapabilities(canCancel: true)))
                XCTAssertEqual(declaration.patch.state, .set(.running))
                XCTAssertEqual(declaration.patch.cwd, .unchanged)
                XCTAssertEqual(declaration.patch.additionalDirectories, .unchanged)

                let final = subagentUpdates[1]
                XCTAssertEqual(final.sessionID, "child-1")
                XCTAssertEqual(final.parentSessionID, "root")
                XCTAssertEqual(final.patch.title, .clear)
                XCTAssertEqual(final.patch.capabilities, .unchanged)
                XCTAssertEqual(final.patch.state, .set(.idle(stopReason: "end_turn", error: nil)))
            }

            XCTAssertEqual(childUpdates.count, 5)
            XCTAssertTrue(childUpdates.allSatisfy { $0.sessionID == "child-1" })
            if childUpdates.count == 5 {
                XCTAssertEqual(
                    childUpdates[0].update,
                    .messageChunk(messageID: "cm1", text: "researching")
                )
                XCTAssertEqual(
                    childUpdates[1].update,
                    .unknown(kind: "agent_message_chunk", summary: "非文本内容块"),
                    "子代理非文本内容块不得静默丢失"
                )

                guard case .toolCallDetail(let toolID, let toolUpdate) = childUpdates[2].update else {
                    XCTFail("第三条应为子代理 toolCallDetail")
                    await session.shutdown()
                    return
                }
                XCTAssertEqual(toolID, "t1")
                XCTAssertEqual(toolUpdate.title, "Search")
                XCTAssertEqual(toolUpdate.name, "search")
                XCTAssertEqual(toolUpdate.kind, "search")
                XCTAssertEqual(toolUpdate.status, "in_progress")

                guard case .sessionMessage(let messageUpdate) = childUpdates[3].update else {
                    XCTFail("第四条应为子代理 session_message")
                    await session.shutdown()
                    return
                }
                XCTAssertEqual(messageUpdate.messageID, "msg-1")
                XCTAssertEqual(messageUpdate.senderSessionID, .set("root"))
                XCTAssertEqual(messageUpdate.recipientSessionID, .set("child-1"))
                XCTAssertEqual(messageUpdate.senderMessageID, .unchanged)
                XCTAssertEqual(messageUpdate.recipientMessageID, .unchanged)
                XCTAssertEqual(messageUpdate.content, .unchanged)

                guard case .sessionMessage(let chunkUpdate) = childUpdates[4].update else {
                    XCTFail("第五条应为子代理 session_message_chunk")
                    await session.shutdown()
                    return
                }
                XCTAssertEqual(chunkUpdate.messageID, "msg-1")
                XCTAssertEqual(chunkUpdate.senderSessionID, .unchanged)
                XCTAssertEqual(chunkUpdate.recipientSessionID, .unchanged)
                XCTAssertEqual(chunkUpdate.content, .append([
                    SessionMessageBlock(type: "text", text: "Please investigate"),
                ]))
            }

            await session.shutdown()
            let exited = await waitForProcessExit(session)
            XCTAssertTrue(exited, "prompt 返回并 shutdown 后 fixture 进程应退出")
        } catch {
            await session.shutdown()
            throw error
        }
    }

    func testCancelSubagentSendsOnlyChildCancelAndReportsIdleCancelled() async throws {
        let markerURL = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("polygate-acp-cancel-\(UUID().uuidString).marker")
        defer { try? FileManager.default.removeItem(at: markerURL) }

        let session = try await makeFixtureSession(mode: "cancel", markerURL: markerURL)
        do {
            _ = try await session.initialize()
            let sessionID = try await session.newSession(cwd: NSTemporaryDirectory(), mcpServers: [])
            XCTAssertEqual(sessionID, "root")

            let collector = EventCollector()
            let stream = session.events
            let drainTask = Task {
                for await event in stream {
                    await collector.append(event)
                }
            }
            let promptTask = Task {
                try await session.prompt(sessionID: "root", text: "work")
            }

            try await waitUntil {
                await collector.hasSubagentDeclaration()
            }
            await session.cancelSubagent(sessionID: "child-1")

            let outcome = try await withTimeout(seconds: 5) {
                try await promptTask.value
            }
            XCTAssertEqual(outcome.stopReason, "end_turn")
            _ = try await withTimeout(seconds: 5) {
                await drainTask.value
            }

            let cancelRequested = await session.cancelRequested
            XCTAssertFalse(cancelRequested, "cancelSubagent 不得设置根取消标志")

            let events = await collector.snapshot()
            let subagentUpdates = events.compactMap { event -> SubagentUpdateEvent? in
                if case .subagentUpdate(let update) = event { return update }
                return nil
            }
            XCTAssertEqual(subagentUpdates.count, 2)
            XCTAssertEqual(subagentUpdates.first?.patch.title, .set("Worker"))
            XCTAssertEqual(subagentUpdates.last?.sessionID, "child-1")
            XCTAssertEqual(
                subagentUpdates.last?.patch.state,
                .set(.idle(stopReason: "cancelled", error: nil))
            )

            let marker = try String(contentsOf: markerURL, encoding: .utf8)
            let canceledSessions = marker
                .split(whereSeparator: \.isNewline)
                .map(String.init)
            XCTAssertEqual(canceledSessions, ["child-1"], "仅应发送 child-1 的 session/cancel，不得发送根取消")

            await session.shutdown()
            let exited = await waitForProcessExit(session)
            XCTAssertTrue(exited, "shutdown 后 fixture 进程应退出")
        } catch {
            await session.shutdown()
            throw error
        }
    }
}
