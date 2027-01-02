import Foundation
import XCTest
@testable import PolyGateUI
import PolyGateDomain

@MainActor
final class PrototypeFeatureModelTests: XCTestCase {
    func testSessionItemsContextFramesAndObservedEventsAreReduced() async {
        let harness = await makeUIHarness()
        let model = harness.model
        let id = "inv-rich"
        model.ingest(event(1, .invocationUpdated(testSnapshot(id: id, state: .prompting))))
        let item = SessionItem(id: "msg-1", invocationID: id, kind: .message, text: "hello")
        model.ingest(event(2, .sessionItem(item)))
        var updated = item
        updated.text = "hello world"
        model.ingest(event(3, .sessionItem(updated)))
        model.ingest(event(4, .contextUsage(
            invocationID: id,
            usage: ContextUsageSnapshot(used: 500, size: 1000, model: "m", costAmount: 0.2, currency: "USD")
        )))
        let frame = ProtocolFrame(invocationID: id, channel: .mcp, direction: .send, payload: "{}", summary: "tools/call")
        model.ingest(event(5, .protocolFrame(frame)))
        model.ingest(event(6, .agentObserved(agentID: "agent-a", info: AgentObservedInfo(supportsHTTPMCP: true))))
        model.ingest(event(7, .agentObserved(agentID: "agent-a", info: AgentObservedInfo(currentModel: "model-x"))))

        XCTAssertEqual(model.sessionItems(for: id).count, 1, "同 id 的 sessionItem 应 upsert 而不新增")
        XCTAssertEqual(model.sessionItems(for: id).first?.text, "hello world")
        XCTAssertEqual(model.contextUsage(for: id)?.used, 500)
        if let fraction = model.contextUsage(for: id)?.fraction {
            XCTAssertEqual(fraction, 0.5, accuracy: 0.0001)
        } else {
            XCTFail("上下文占用比例缺失")
        }
        XCTAssertEqual(model.protocolFrames(for: id).count, 1)
        XCTAssertEqual(model.protocolFrames(for: id).first?.channel, .mcp)
        XCTAssertEqual(model.observedInfo(for: "agent-a")?.supportsHTTPMCP, true)
        XCTAssertEqual(model.observedInfo(for: "agent-a")?.currentModel, "model-x")

        model.ingest(event(8, .cleared(invocationIDs: [id])))
        XCTAssertTrue(model.sessionItems(for: id).isEmpty)
        XCTAssertNil(model.contextUsage(for: id))
        XCTAssertTrue(model.protocolFrames(for: id).isEmpty)
        await model.shutdown()
    }

    func testVisibleRowsApplySearchStateAndAgentFiltersKeepingAncestors() async {
        let harness = await makeUIHarness()
        let model = harness.model
        let rootID = "inv-root"
        let childID = "inv-child"
        model.ingest(event(1, .invocationUpdated(testSnapshot(
            id: rootID,
            targetAgentID: "agent-a",
            state: .completed,
            output: "root done"
        ))))
        var child = testSnapshot(
            id: childID,
            rootID: rootID,
            parentID: rootID,
            callerAgentID: "child-caller",
            targetAgentID: "agent-b",
            path: ["child-caller", "agent-b"],
            state: .failed,
            error: GatewayError(code: .targetExited, message: "exit")
        )
        model.ingest(event(2, .invocationUpdated(child)))
        child.output = "partial"
        model.ingest(event(3, .invocationUpdated(child)))

        XCTAssertEqual(model.visibleRows.map(\.id), [rootID, childID])
        model.pipeStateFilter = .failed
        XCTAssertEqual(model.visibleRows.map(\.id), [rootID, childID], "匹配子调用时应保留祖先节点")
        model.pipeStateFilter = .completed
        XCTAssertEqual(model.visibleRows.map(\.id), [rootID])
        model.pipeStateFilter = .all
        model.pipeAgentFilter = "agent-b"
        XCTAssertEqual(model.visibleRows.map(\.id), [rootID, childID])
        model.pipeAgentFilter = nil
        model.pipeSearchText = "child-caller"
        XCTAssertEqual(model.visibleRows.map(\.id), [rootID, childID])
        model.pipeSearchText = "no-match-anywhere"
        XCTAssertTrue(model.visibleRows.isEmpty)
        await model.shutdown()
    }

    func testPrecheckRejectRecordDedupeReplayAndClear() async {
        let harness = await makeUIHarness()
        let model = harness.model
        let draft = InvokeDraft(
            targetAgentID: "agent-a",
            caller: .external,
            prompt: "ping",
            cwd: "/tmp"
        )
        model.recordPrecheckReject(draft: draft, code: .busy, message: "并发已满")
        model.recordPrecheckReject(draft: draft, code: .busy, message: "并发已满")
        XCTAssertEqual(model.precheckRejects.count, 1, "相同失败应去重")

        model.openInvokeDraft(replay: model.precheckRejects[0].draft)
        XCTAssertNotNil(model.invokeDraft)
        XCTAssertEqual(model.invokeDraft?.targetAgentID, "agent-a")
        XCTAssertEqual(model.invokeDraft?.prompt, "ping")
        XCTAssertNil(model.invokeDraft?.precheck, "回放弹窗应清空旧预检结果")
        model.closeInvokeDraft()
        XCTAssertNil(model.invokeDraft)

        model.removePrecheckReject(id: model.precheckRejects[0].id)
        XCTAssertTrue(model.precheckRejects.isEmpty)
        model.recordPrecheckReject(draft: draft, code: .invalidCwd, message: "cwd")
        model.clearPrecheckRejects()
        XCTAssertTrue(model.precheckRejects.isEmpty)
        await model.shutdown()
    }

    func testSubmitInvokeFailureToastIsLocalizedForCurrentLanguage() async {
        let previous = PGI18n.language
        defer { PGI18n.language = previous }
        let agentID = "00000000-0000-4000-8000-000000000001"
        let harness = await makeUIHarness(agents: [
            AgentConfig(id: agentID, name: "Agent A", command: "/usr/bin/true")
        ])
        let model = harness.model
        PGI18n.language = .en
        let draft = InvokeDraft(
            targetAgentID: agentID,
            caller: .parentInvocation("missing-parent"),
            prompt: "ping",
            cwd: "/tmp"
        )
        let report = await model.submitInvoke(draft)
        XCTAssertFalse(report.ok)
        XCTAssertEqual(model.toast?.text, "Parent call already ended or cleared: missing-parent")
        await model.shutdown()
    }

    func testAgentStatsCountTerminalSnapshotOnceAndRecordLastError() async {
        let harness = await makeUIHarness()
        let model = harness.model
        let id = "inv-stat"
        model.ingest(event(1, .invocationUpdated(testSnapshot(id: id, targetAgentID: "agent-a", state: .prompting))))
        XCTAssertEqual(model.stats(for: "agent-a").calls, 0)
        let completed = testSnapshot(id: id, targetAgentID: "agent-a", state: .completed, output: "ok")
        model.ingest(event(2, .invocationUpdated(completed)))
        model.ingest(event(3, .invocationUpdated(completed)))
        XCTAssertEqual(model.stats(for: "agent-a").calls, 1, "同一终态快照重复到达只统计一次")
        XCTAssertEqual(model.stats(for: "agent-a").successes, 1)
        XCTAssertEqual(model.stats(for: "agent-a").successRate, 100, accuracy: 0.001)

        let failedID = "inv-fail"
        let failed = testSnapshot(
            id: failedID,
            targetAgentID: "agent-a",
            state: .failed,
            error: GatewayError(code: .targetExited, message: "进程退出")
        )
        model.ingest(event(4, .invocationUpdated(failed)))
        XCTAssertEqual(model.stats(for: "agent-a").calls, 2)
        XCTAssertEqual(model.stats(for: "agent-a").failures, 1)
        XCTAssertEqual(model.stats(for: "agent-a").lastError, "TARGET_EXITED: 进程退出")
        await model.shutdown()
    }

    func testTokenAuditsPreferActiveThenNewest() async {
        let harness = await makeUIHarness()
        let model = harness.model
        var oldRevoked = TokenAuditRecord(id: "t1", token: "tok1", agentID: "a", path: ["a"], invocationID: "i1")
        oldRevoked.revokedAt = Date()
        let activeOld = TokenAuditRecord(id: "t2", token: "tok2", agentID: "a", path: ["a"], invocationID: "i2", createdAt: Date().addingTimeInterval(-10))
        let activeNew = TokenAuditRecord(id: "t3", token: "tok3", agentID: "a", path: ["a"], invocationID: "i3")
        model.ingest(event(1, .tokenAudit(oldRevoked)))
        model.ingest(event(2, .tokenAudit(activeOld)))
        model.ingest(event(3, .tokenAudit(activeNew)))
        XCTAssertEqual(model.tokenAudits.map(\.id), ["t3", "t2", "t1"])
        XCTAssertEqual(model.activeTokenCount, 2)
        await model.shutdown()
    }

    func testInspectorAutoSelectsFirstInvocationAndCloseClears() async {
        let harness = await makeUIHarness()
        let model = harness.model
        let firstID = "inv-first"
        model.ingest(event(1, .invocationUpdated(testSnapshot(id: firstID, state: .prompting))))
        XCTAssertEqual(model.selectedInvocationID, firstID)
        XCTAssertTrue(model.inspectorOpen)
        model.closeInspector()
        XCTAssertNil(model.selectedInvocationID)
        XCTAssertFalse(model.inspectorOpen)

        model.ingest(event(2, .invocationUpdated(testSnapshot(id: "inv-second", state: .prompting))))
        XCTAssertNil(model.selectedInvocationID, "用户关闭检查器后，新调用不应强行重新选中")

        model.selectInvocation("inv-second")
        model.openFocus("inv-second")
        XCTAssertEqual(model.focusInvocationID, "inv-second")
        model.ingest(event(3, .cleared(invocationIDs: ["inv-second"])))
        XCTAssertNil(model.focusInvocationID)
        await model.shutdown()
    }

    func testInvokeCallerChoicesOnlyActiveLeavesAndPrecheckRejectsMissingParent() async {
        let harness = await makeUIHarness(agents: [AgentConfig(id: "00000000-0000-4000-8000-000000000001", name: "Agent A", command: "/usr/bin/true")])
        let model = harness.model
        let id = "inv-choice"
        model.ingest(event(1, .invocationUpdated(testSnapshot(id: id, targetAgentID: "00000000-0000-4000-8000-000000000001", state: .prompting))))
        XCTAssertTrue(model.invokeCallerChoices.contains { $0.id == "parent:\(id)" }, "活动叶节点应可选为父调用")

        let terminal = testSnapshot(id: id, targetAgentID: "00000000-0000-4000-8000-000000000001", state: .completed, output: "ok")
        model.ingest(event(2, .invocationUpdated(terminal)))
        XCTAssertFalse(model.invokeCallerChoices.contains { $0.id == "parent:\(id)" }, "终态调用不能作为父调用来源")

        let draft = InvokeDraft(targetAgentID: "00000000-0000-4000-8000-000000000001", caller: .parentInvocation(id), prompt: "ping", cwd: "/tmp")
        let checked = await model.precheck(draft)
        XCTAssertEqual(checked.precheck?.ok, false)
        XCTAssertEqual(checked.precheck?.code, .cancelled)
        XCTAssertTrue(model.precheckRejects.contains { $0.code == .cancelled }, "父调用失效的预检失败应记录到拦截条")
        await model.shutdown()
    }

    func testPrecheckFailureIsRecordedAndMaskedTokenPreviewsHideSecret() async {
        let token = "mask-token-123"
        let harness = await makeUIHarness(
            config: GatewayConfig(port: 7432, ingressToken: token),
            agents: [AgentConfig(id: "00000000-0000-4000-8000-000000000001", name: "Agent A", command: "/usr/bin/true")]
        )
        let model = harness.model
        XCTAssertTrue(model.mcpConfigJSON.contains(token))
        XCTAssertFalse(model.maskedMCPConfigJSON.contains(token))
        XCTAssertTrue(model.maskedMCPConfigJSON.contains("••••••••"))
        XCTAssertFalse(model.maskedConfigJSONPreview.contains(token))

        let draft = InvokeDraft(targetAgentID: "00000000-0000-4000-8000-000000000001", caller: .external, prompt: "ping", cwd: "/no/such/polygate-dir")
        let checked = await model.precheck(draft)
        XCTAssertEqual(checked.precheck?.code, .invalidCwd)
        XCTAssertEqual(model.precheckRejects.count, 1)
        await model.shutdown()
    }

    func testPrunedTokenAuditsAreRemovedAndAutoSelectResetsAfterClear() async {
        let harness = await makeUIHarness()
        let model = harness.model
        let record = TokenAuditRecord(id: "inv-audit", token: "tok", agentID: "agent-a", path: ["agent-a"], invocationID: "inv-audit")
        model.ingest(event(1, .tokenAudit(record)))
        XCTAssertEqual(model.tokenAudits.count, 1)
        model.ingest(event(2, .tokenAuditsPruned(ids: ["inv-audit"])))
        XCTAssertTrue(model.tokenAudits.isEmpty)

        model.ingest(event(3, .invocationUpdated(testSnapshot(id: "inv-1", state: .completed))))
        XCTAssertEqual(model.selectedInvocationID, "inv-1")
        model.ingest(event(4, .cleared(invocationIDs: ["inv-1"])))
        XCTAssertNil(model.selectedInvocationID)
        model.ingest(event(5, .invocationUpdated(testSnapshot(id: "inv-2", state: .prompting))))
        XCTAssertEqual(model.selectedInvocationID, "inv-2", "清空全部调用后新调用应重新自动选中")
        XCTAssertTrue(model.inspectorOpen)
        await model.shutdown()
    }
}

