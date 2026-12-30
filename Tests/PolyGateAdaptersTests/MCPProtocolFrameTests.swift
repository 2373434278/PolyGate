import Foundation
import MCP
import XCTest
import PolyGateTestSupport
@testable import PolyGateAdapters
@testable import PolyGateCore
import PolyGateDomain

final class MCPProtocolFrameTests: XCTestCase {
    func testCallAgentPublishesReceiveRequestAndSendResultMCPFrames() async throws {
        let agent = makeTestAgent(name: "Echo")
        let harness = try await MCPHarness.start(
            agents: [agent],
            behaviors: [agent.id: .echo(prefix: "echo: ")]
        )
        addTeardownBlock { await harness.stop() }

        let (client, transport) = harness.newClient(token: harness.ingressToken)
        _ = try await client.connect(transport: transport)
        let (content, _) = try await client.callTool(
            name: "polygate_call_agent",
            arguments: ["agent": .string(agent.id), "prompt": .string("ping")]
        )
        XCTAssertEqual(textOf(content), "echo: ping")
        await client.disconnect()

        let events = await harness.events.snapshot().events
        let frames = events.compactMap { event -> ProtocolFrame? in
            if case .protocolFrame(let frame) = event.payload,
               frame.channel == .mcp,
               frame.invocationID != nil {
                return frame
            }
            return nil
        }
        XCTAssertEqual(frames.count, 2, "每次 polygate_call_agent 应发布 tools/call 与 tools/result 两帧")
        XCTAssertEqual(frames[0].direction, .receive, "PolyGate 作为 MCP server 收到 tools/call")
        XCTAssertTrue(frames[0].summary.contains("tools/call"), frames[0].summary)
        XCTAssertTrue(frames[0].payload.contains("polygate_call_agent"), frames[0].payload)
        XCTAssertEqual(frames[1].direction, .send, "PolyGate 作为 MCP server 发出 tools/result")
        XCTAssertTrue(frames[1].summary.contains("tools/result"), frames[1].summary)
        XCTAssertTrue(frames[1].payload.contains("isError"), frames[1].payload)
        XCTAssertEqual(frames[0].invocationID, frames[1].invocationID)
    }

    func testExistingSessionRejectsDifferentCallerContext() async throws {
        let agent = makeTestAgent(name: "Echo")
        let harness = try await MCPHarness.start(
            agents: [agent],
            behaviors: [agent.id: .echo(prefix: "echo: ")]
        )
        addTeardownBlock { await harness.stop() }

        let initBody = Data("""
        {"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"Probe","version":"0.1.0"}}}
        """.utf8)
        let (initStatus, initHeaders, _) = try await harness.rawRequest(
            method: "POST",
            headers: ["Authorization": "Bearer \(harness.ingressToken)"],
            body: initBody
        )
        XCTAssertEqual(initStatus, 200)
        let sessionID = try XCTUnwrap(initHeaders.value(forHTTPHeaderField: "Mcp-Session-Id"))

        let shortToken = await harness.vault.mintShortLived(
            invocationID: "inv-other",
            agentID: agent.id,
            path: [agent.id]
        )
        let (status, _, data) = try await harness.rawRequest(
            method: "POST",
            headers: [
                "Authorization": "Bearer \(shortToken)",
                "Mcp-Session-Id": sessionID
            ],
            body: Data("{}".utf8)
        )
        XCTAssertEqual(status, 401, "已有 MCP 会话不得被另一调用方身份复用")
        XCTAssertTrue(String(decoding: data, as: UTF8.self).contains("Unauthorized"))
    }
}
