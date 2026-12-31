import Foundation
import XCTest
import PolyGateTestSupport
@testable import PolyGateCore
import PolyGateDomain

final class RichInvocationTests: XCTestCase {
    // MARK: - 预检

    func testPrecheckPassesWithoutCreatingInvocationOrReservingSlot() async throws {
        let agent = makeTestAgent(name: "Agent A")
        let harness = await CoreHarness(agents: [agent], behaviors: [agent.id: .echo(prefix: "echo: ")])
        let command = InvokeAgentCommand(
            caller: .external,
            targetAgentID: agent.id,
            prompt: "ping",
            cwd: "/tmp"
        )
        let report = await harness.invokeAgent.precheck(command)
        XCTAssertTrue(report.ok)
        XCTAssertNil(report.code)
        XCTAssertEqual(report.steps.map(\.key), ["target", "recursion", "concurrency", "execute"])
        XCTAssertTrue(report.steps.allSatisfy(\.passed))
        XCTAssertEqual(report.path, [agent.id])
        XCTAssertEqual(report.resolvedCwd, URL(fileURLWithPath: "/tmp").resolvingSymlinksInPath().path)
        let active = await harness.coordinator.activeInvocationCount()
        let reserved = await harness.coordinator.reservedSlotCount()
        let created = await harness.factory.created.count
        XCTAssertEqual(active, 0)
        XCTAssertEqual(reserved, 0)
        XCTAssertEqual(created, 0)
    }

    func testPrecheckRejectsCodesAndStepOrder() async throws {
        let agentA = makeTestAgent(name: "Agent A")
        let agentB = makeTestAgent(name: "Agent B")
        let disabled = makeTestAgent(name: "Disabled", enabled: false)
        let agents = [agentA, agentB, disabled] + (0..<4).map { makeTestAgent(name: "Pool \($0)") }
        let harness = await CoreHarness(
            agents: agents,
            behaviors: Dictionary(uniqueKeysWithValues: agents.map { ($0.id, FakeBehavior.echo(prefix: "")) })
        )

        let unknown = await harness.invokeAgent.precheck(InvokeAgentCommand(
            caller: .external,
            targetAgentID: "missing",
            prompt: "ping"
        ))
        XCTAssertFalse(unknown.ok)
        XCTAssertEqual(unknown.code, .agentNotFound)
        XCTAssertEqual(unknown.steps[0].code, .agentNotFound)

        let disabledReport = await harness.invokeAgent.precheck(InvokeAgentCommand(
            caller: .external,
            targetAgentID: disabled.id,
            prompt: "ping"
        ))
        XCTAssertEqual(disabledReport.code, .agentDisabled)

        let emptyPrompt = await harness.invokeAgent.precheck(InvokeAgentCommand(
            caller: .external,
            targetAgentID: agentA.id,
            prompt: ""
        ))
        XCTAssertEqual(emptyPrompt.code, .invalidArgument)

        let tooLarge = await harness.invokeAgent.precheck(InvokeAgentCommand(
            caller: .external,
            targetAgentID: agentA.id,
            prompt: String(repeating: "a", count: 64_001)
        ))
        XCTAssertEqual(tooLarge.code, .promptTooLarge)

        let badCwd = await harness.invokeAgent.precheck(InvokeAgentCommand(
            caller: .external,
            targetAgentID: agentA.id,
            prompt: "ping",
            cwd: "/no/such/polygate-dir"
        ))
        XCTAssertEqual(badCwd.code, .invalidCwd)
        XCTAssertEqual(badCwd.steps[3].code, .invalidCwd)
        XCTAssertEqual(badCwd.steps[2].passed, true)
        XCTAssertEqual(badCwd.path, [agentA.id])

        let selfAndBadCwd = await harness.invokeAgent.precheck(InvokeAgentCommand(
            caller: CallerContext(source: .agent(agentA.id), path: [agentA.id]),
            targetAgentID: agentA.id,
            prompt: "ping",
            cwd: "/no/such/polygate-dir"
        ))
        XCTAssertEqual(selfAndBadCwd.code, .selfCallRejected, "cwd 校验应在 RecursionGuard 之后")

        let selfCall = await harness.invokeAgent.precheck(InvokeAgentCommand(
            caller: CallerContext(source: .agent(agentA.id), path: [agentA.id]),
            targetAgentID: agentA.id,
            prompt: "ping"
        ))
        XCTAssertEqual(selfCall.code, .selfCallRejected)
        XCTAssertEqual(selfCall.steps[1].code, .selfCallRejected)

        let recursion = await harness.invokeAgent.precheck(InvokeAgentCommand(
            caller: CallerContext(source: .agent(agentB.id), path: [agentA.id, agentB.id]),
            targetAgentID: agentA.id,
            prompt: "ping"
        ))
        XCTAssertEqual(recursion.code, .recursionRejected)

        let pool = Array(agents.dropFirst(3).prefix(4))
        let tooDeep = await harness.invokeAgent.precheck(InvokeAgentCommand(
            caller: CallerContext(source: .agent(pool[3].id), path: pool.map(\.id)),
            targetAgentID: agentA.id,
            prompt: "ping"
        ))
        XCTAssertEqual(tooDeep.code, .depthExceeded)
        XCTAssertEqual(tooDeep.steps[1].code, .depthExceeded)
    }

    func testPrecheckReturnsBusyWhenConcurrencyFull() async throws {
        let agent = makeTestAgent(name: "Busy Agent")
        let limits = GatewayLimits(maxConcurrent: 1, invocationTimeout: .seconds(30))
        let harness = await CoreHarness(
            agents: [agent],
            behaviors: [agent.id: .hang],
            limits: limits
        )
        let idBox = ValueBox<String>()
        let running = Task {
            try await harness.invokeAgent.call(
                InvokeAgentCommand(caller: .external, targetAgentID: agent.id, prompt: "hang"),
                onStarted: { id in idBox.set(id) }
            )
        }
        try await harness.waitUntil { idBox.get() != nil }
        let report = await harness.invokeAgent.precheck(InvokeAgentCommand(
            caller: .external,
            targetAgentID: agent.id,
            prompt: "second",
            cwd: "/tmp"
        ))
        XCTAssertFalse(report.ok)
        XCTAssertEqual(report.code, .busy)
        XCTAssertEqual(report.steps[2].code, .busy)
        XCTAssertEqual(report.steps[0].passed, true)
        XCTAssertEqual(report.steps[1].passed, true)

        await harness.coordinator.cancel(invocationID: try XCTUnwrap(idBox.get()))
        _ = await running.result
    }

    // MARK: - 会话条目、上下文、协议帧、审计事件

    func testRichUpdatesPublishSessionItemsContextFramesAndTokenAudit() async throws {
        let agent = makeTestAgent(name: "Rich Agent")
        let behavior = FakeBehavior.custom { ctx in
            await ctx.sendProtocolFrame(ProtocolFrame(channel: .acp, direction: .send, payload: "{\"jsonrpc\":\"2.0\"}", summary: "test"))
            await ctx.sendUpdate(.thoughtChunk(messageID: "m1", text: "思考中"))
            await ctx.sendUpdate(.textDelta("你好"))
            await ctx.sendUpdate(.messageChunk(messageID: "m1", text: "你好"))
            await ctx.sendUpdate(.toolCallDetail(
                id: "tool-1",
                update: ToolCallUpdatePayload(
                    title: "Run echo",
                    name: "Bash",
                    kind: "execute",
                    status: "in_progress",
                    rawInput: "{\"command\":\"echo hi\"}"
                )
            ))
            await ctx.sendUpdate(.toolCallDetail(
                id: "tool-1",
                update: ToolCallUpdatePayload(status: "completed", rawOutput: "hi")
            ))
            await ctx.sendUpdate(.planEntries([
                PlanStepInfo(content: "步骤一", priority: "high", status: "completed")
            ]))
            await ctx.sendUpdate(.contextUsage(used: 1200, size: 200_000, model: "test-model", costAmount: 0.01, currency: "USD"))
            await ctx.sendUpdate(.observed(AgentObservedInfo(supportsHTTPMCP: true, promptImage: true, currentModel: "test-model")))
            await ctx.sendUpdate(.notice(severity: "warning", title: "注意", detail: "演示通知"))
            return PromptOutcome(stopReason: "end_turn")
        }
        let harness = await CoreHarness(agents: [agent], behaviors: [agent.id: behavior])
        let result = try await harness.invokeAgent.call(InvokeAgentCommand(
            caller: .external,
            targetAgentID: agent.id,
            prompt: "请测试",
            cwd: "/tmp"
        ))
        XCTAssertEqual(result.text, "你好")
        let events = await harness.events()

        var latestItems: [String: SessionItem] = [:]
        for event in events {
            if case .sessionItem(let item) = event.payload {
                latestItems[item.id] = item
            }
        }
        let kinds = Set(latestItems.values.map(\.kind))
        XCTAssertTrue(kinds.contains(.userPrompt))
        XCTAssertTrue(kinds.contains(.thought))
        XCTAssertTrue(kinds.contains(.message))
        XCTAssertTrue(kinds.contains(.tool))
        XCTAssertTrue(kinds.contains(.plan))
        XCTAssertTrue(kinds.contains(.notice))
        XCTAssertEqual(latestItems.values.first(where: { $0.kind == .thought })?.text, "思考中")
        XCTAssertEqual(latestItems.values.first(where: { $0.kind == .message })?.text, "你好")
        let tool = latestItems.values.first(where: { $0.kind == .tool })?.tool
        XCTAssertEqual(tool?.status, "completed")
        XCTAssertEqual(tool?.rawOutput, "hi")
        XCTAssertEqual(tool?.kind, "execute")
        XCTAssertEqual(latestItems.values.first(where: { $0.kind == .plan })?.planSteps?.first?.content, "步骤一")
        XCTAssertEqual(latestItems.values.first(where: { $0.kind == .notice })?.noticeSeverity, "warning")

        let timelineEntries = events.compactMap { event -> TimelineEntry? in
            if case .timeline(let entry) = event.payload { return entry }
            return nil
        }
        XCTAssertEqual(timelineEntries.first(where: { $0.kind == .plan })?.isLocalizable, false)
        XCTAssertEqual(timelineEntries.first(where: { $0.kind == .update && $0.text.hasPrefix("notice（") })?.isLocalizable, false)
        XCTAssertEqual(timelineEntries.first(where: { $0.kind == .toolCall })?.isLocalizable, true)

        let contextEvent = events.compactMap { event -> ContextUsageSnapshot? in
            if case .contextUsage(_, let usage) = event.payload { return usage }
            return nil
        }.last
        XCTAssertEqual(contextEvent?.used, 1200)
        XCTAssertEqual(contextEvent?.size, 200_000)
        XCTAssertEqual(contextEvent?.model, "test-model")
        XCTAssertEqual(contextEvent?.currency, "USD")

        let frame = events.compactMap { event -> ProtocolFrame? in
            if case .protocolFrame(let frame) = event.payload { return frame }
            return nil
        }.first
        XCTAssertEqual(frame?.invocationID, result.invocationID)
        XCTAssertEqual(frame?.channel, .acp)

        let observed = events.compactMap { event -> AgentObservedInfo? in
            if case .agentObserved(let agentID, let info) = event.payload,
               agentID == agent.id { return info }
            return nil
        }
        XCTAssertTrue(observed.contains { $0.supportsHTTPMCP == true })
        XCTAssertTrue(observed.contains { $0.currentModel == "test-model" })

        let audits = events.compactMap { event -> TokenAuditRecord? in
            if case .tokenAudit(let record) = event.payload { return record }
            return nil
        }
        XCTAssertFalse(audits.isEmpty, "支持 HTTP MCP 的调用应铸造短期 token 并发布审计")
        XCTAssertEqual(audits.last?.invocationID, result.invocationID)
        XCTAssertNotNil(audits.last?.revokedAt, "终态后应撤销并发布更新审计")
        let vaultRecord = await harness.vault.auditRecord(invocationID: result.invocationID)
        XCTAssertNotNil(vaultRecord?.revokedAt)
    }

    func testTokenVaultAuditTracksMintAndRevoke() async {
        let vault = TokenVault()
        let token = await vault.mintShortLived(invocationID: "inv-1", agentID: "agent-a", path: ["agent-a"])
        let active = await vault.auditRecord(invocationID: "inv-1")
        XCTAssertEqual(active?.token, token)
        XCTAssertEqual(active?.isActive, true)
        let resolved = await vault.resolveToken(token)
        XCTAssertEqual(resolved?.source, .agent("agent-a"))
        await vault.revoke(invocationID: "inv-1")
        let revoked = await vault.auditRecord(invocationID: "inv-1")
        XCTAssertEqual(revoked?.isActive, false)
        XCTAssertNotNil(revoked?.revokedAt)
        let resolvedAfter = await vault.resolveToken(token)
        XCTAssertNil(resolvedAfter)
    }

    func testTokenVaultRerollUsesStableAuditIDAndPrunesOldestRevoked() async {
        let vault = TokenVault()
        let first = await vault.mintShortLived(invocationID: "inv-re", agentID: "a", path: ["a"])
        let firstAudit = await vault.auditRecord(invocationID: "inv-re")
        let second = await vault.mintShortLived(invocationID: "inv-re", agentID: "a", path: ["a"])
        let secondAudit = await vault.auditRecord(invocationID: "inv-re")
        XCTAssertNotEqual(first, second)
        XCTAssertEqual(firstAudit?.id, secondAudit?.id, "重铸应复用稳定审计 id，避免产生幽灵 active 记录")
        let oldResolved = await vault.resolveToken(first)
        let newResolved = await vault.resolveToken(second)
        XCTAssertNil(oldResolved)
        XCTAssertNotNil(newResolved)

        for index in 0..<205 {
            let inv = "inv-\(index)"
            _ = await vault.mintShortLived(invocationID: inv, agentID: "a", path: ["a"])
            await vault.revoke(invocationID: inv)
        }
        let removed = await vault.enforceAuditLimit(200)
        XCTAssertFalse(removed.isEmpty)
        let all = await vault.allAuditRecords()
        XCTAssertLessThanOrEqual(all.count, 200)
        XCTAssertTrue(all.contains { $0.invocationID == "inv-re" && $0.isActive }, "active 记录应优先保留")
    }
}
