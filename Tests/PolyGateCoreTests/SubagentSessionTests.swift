import Foundation
import XCTest
import PolyGateTestSupport
@testable import PolyGateCore
import PolyGateDomain

final class SubagentSessionTests: XCTestCase {
    private let options = [PermissionOption(optionId: "allow", name: "Allow")]

    private func foldedItems(_ events: [PipelineEvent], invocationID: String) -> [SessionItem] {
        var order: [String] = []
        var latest: [String: SessionItem] = [:]
        for event in events {
            guard case .sessionItem(let item) = event.payload, item.invocationID == invocationID else { continue }
            if latest[item.id] == nil { order.append(item.id) }
            latest[item.id] = item
        }
        return order.compactMap { latest[$0] }
    }

    private func foldedSubagents(_ events: [PipelineEvent], invocationID: String) -> [SubagentSessionRecord] {
        var order: [String] = []
        var latest: [String: SubagentSessionRecord] = [:]
        for event in events {
            guard case .subagentUpdated(let id, let subagent) = event.payload, id == invocationID else { continue }
            if latest[subagent.id] == nil { order.append(subagent.id) }
            latest[subagent.id] = subagent
        }
        return order.compactMap { latest[$0] }
    }

    private func subagentRecords(_ events: [PipelineEvent], invocationID: String, sessionID: String) -> [SubagentSessionRecord] {
        events.compactMap { event -> SubagentSessionRecord? in
            guard case .subagentUpdated(let id, let subagent) = event.payload,
                  id == invocationID,
                  subagent.id == sessionID else { return nil }
            return subagent
        }
    }

    func testOwnerIsolatedStreamsInterleaveRootAndChildren() async throws {
        let agent = makeTestAgent(name: "Subagent Projection Agent")
        let behavior = FakeBehavior.custom { ctx in
            await ctx.sendEvent(.subagentUpdate(SubagentUpdateEvent(
                sessionID: "child-1",
                parentSessionID: "root",
                patch: SubagentUpdatePatch(
                    title: .set("Child 1"),
                    capabilities: .set(SubagentCapabilities(canCancel: true)),
                    state: .set(.running)
                )
            )))
            await ctx.sendEvent(.subagentUpdate(SubagentUpdateEvent(
                sessionID: "child-2",
                parentSessionID: "root",
                patch: SubagentUpdatePatch(
                    title: .set("Child 2"),
                    state: .set(.requiresAction)
                )
            )))
            await ctx.sendEvent(.update(.messageChunk(messageID: "m-root", text: "root-a")))
            await ctx.sendEvent(.childUpdate(sessionID: "child-1", update: .thoughtChunk(messageID: "c1-th", text: "c1-th-a")))
            await ctx.sendEvent(.childUpdate(sessionID: "child-1", update: .messageChunk(messageID: "m1", text: "c1-a")))
            await ctx.sendEvent(.update(.messageChunk(messageID: "m-root", text: "root-b")))
            await ctx.sendEvent(.childUpdate(sessionID: "child-1", update: .messageChunk(messageID: "m1", text: "c1-b")))
            await ctx.sendEvent(.update(.thoughtChunk(messageID: "th-root", text: "rt-a")))
            await ctx.sendEvent(.childUpdate(sessionID: "child-2", update: .thoughtChunk(messageID: "c2-th", text: "c2-th-a")))
            await ctx.sendEvent(.update(.thoughtChunk(messageID: "th-root", text: "rt-b")))
            await ctx.sendEvent(.childUpdate(sessionID: "child-2", update: .thoughtChunk(messageID: "c2-th", text: "c2-th-b")))
            await ctx.sendEvent(.childUpdate(sessionID: "child-1", update: .toolCallDetail(
                id: "same",
                update: ToolCallUpdatePayload(title: "C1 Tool", status: "in_progress")
            )))
            await ctx.sendEvent(.childUpdate(sessionID: "child-2", update: .toolCallDetail(
                id: "same",
                update: ToolCallUpdatePayload(title: "C2 Tool", status: "pending")
            )))
            await ctx.sendEvent(.childUpdate(sessionID: "child-1", update: .planEntries([
                PlanStepInfo(content: "c1 step"),
            ])))
            await ctx.sendEvent(.childUpdate(sessionID: "child-2", update: .messageChunk(messageID: "m2", text: "c2-a")))
            await ctx.sendEvent(.update(.notice(severity: "info", title: "root notice", detail: nil)))
            await ctx.sendEvent(.childUpdate(sessionID: "child-2", update: .unknown(kind: "mystery", summary: "detail")))
            await ctx.sendEvent(.update(.textDelta("ROOT")))
            return PromptOutcome(stopReason: "end_turn")
        }
        let harness = await CoreHarness(agents: [agent], behaviors: [agent.id: behavior])
        let idBox = ValueBox<String>()
        let callTask = Task {
            try await harness.invokeAgent.call(
                InvokeAgentCommand(caller: .external, targetAgentID: agent.id, prompt: "project", cwd: "/tmp"),
                onStarted: { id in idBox.set(id) }
            )
        }
        let result = try await callTask.value
        let id = try XCTUnwrap(idBox.get())
        try await harness.waitUntil { await harness.coordinator.activeInvocationCount() == 0 }

        XCTAssertEqual(result.stopReason, "end_turn")
        let snapshot = await harness.coordinator.snapshot(invocationID: id)
        XCTAssertEqual(snapshot?.output, "ROOT", "子代理文本片段不得进入根输出")

        let events = await harness.events()
        let items = foldedItems(events, invocationID: id)

        let rootMessage = try XCTUnwrap(items.first { $0.kind == .message && $0.sessionID == nil })
        XCTAssertTrue(rootMessage.id.hasPrefix("msg-"))
        XCTAssertEqual(rootMessage.text, "root-aroot-b", "子代理事件不得打断根的当前消息线程")
        XCTAssertEqual(rootMessage.messageID, "m-root")

        let child1Message = try XCTUnwrap(items.first { $0.kind == .message && $0.sessionID == "child-1" })
        XCTAssertTrue(child1Message.id.hasPrefix("subagent:child-1:msg-"))
        XCTAssertEqual(child1Message.text, "c1-ac1-b", "根事件不得打断 child-1 的当前消息线程")
        XCTAssertEqual(child1Message.messageID, "m1")

        let child2Message = try XCTUnwrap(items.first { $0.kind == .message && $0.sessionID == "child-2" })
        XCTAssertTrue(child2Message.id.hasPrefix("subagent:child-2:msg-"))
        XCTAssertEqual(child2Message.text, "c2-a")
        XCTAssertEqual(child2Message.messageID, "m2")

        let rootThought = try XCTUnwrap(items.first { $0.kind == .thought && $0.sessionID == nil })
        XCTAssertTrue(rootThought.id.hasPrefix("thought-"))
        XCTAssertEqual(rootThought.text, "rt-art-b")

        let child1Thought = try XCTUnwrap(items.first { $0.kind == .thought && $0.sessionID == "child-1" })
        XCTAssertTrue(child1Thought.id.hasPrefix("subagent:child-1:thought-"))
        XCTAssertEqual(child1Thought.text, "c1-th-a")

        let child2Thought = try XCTUnwrap(items.first { $0.kind == .thought && $0.sessionID == "child-2" })
        XCTAssertTrue(child2Thought.id.hasPrefix("subagent:child-2:thought-"))
        XCTAssertEqual(child2Thought.text, "c2-th-ac2-th-b", "根事件不得打断 child-2 的当前思考线程")

        let child1Tool = try XCTUnwrap(items.first { $0.kind == .tool && $0.sessionID == "child-1" })
        XCTAssertEqual(child1Tool.id, "subagent:child-1:tool-same")
        XCTAssertEqual(child1Tool.tool?.title, "C1 Tool")
        XCTAssertEqual(child1Tool.tool?.status, "in_progress")

        let child2Tool = try XCTUnwrap(items.first { $0.kind == .tool && $0.sessionID == "child-2" })
        XCTAssertEqual(child2Tool.id, "subagent:child-2:tool-same")
        XCTAssertEqual(child2Tool.tool?.title, "C2 Tool")
        XCTAssertEqual(child2Tool.tool?.status, "pending")
        XCTAssertNil(items.first { $0.id == "tool-same" }, "不同子会话的同名 toolCallId 不得合并到根或彼此")
        XCTAssertFalse(items.contains { $0.kind == .tool && $0.sessionID == nil })

        let child1Plan = try XCTUnwrap(items.first { $0.kind == .plan && $0.sessionID == "child-1" })
        XCTAssertEqual(child1Plan.id, "subagent:child-1:plan")
        XCTAssertEqual(child1Plan.planSteps?.map(\.content), ["c1 step"])

        let rootNotice = try XCTUnwrap(items.first { $0.kind == .notice && $0.sessionID == nil })
        XCTAssertEqual(rootNotice.text, "root notice")
        XCTAssertEqual(rootNotice.noticeSeverity, "info")

        XCTAssertTrue(events.contains { event in
            guard case .timeline(let entry) = event.payload else { return false }
            return entry.invocationID == id && entry.text.contains("[子会话 child-2]") && entry.text.contains("mystery")
        })
    }

    func testSubagentPatchClearAndRecordOnlyContextUsage() async throws {
        let agent = makeTestAgent(name: "Subagent Record Agent")
        let behavior = FakeBehavior.custom { ctx in
            await ctx.sendEvent(.subagentUpdate(SubagentUpdateEvent(
                sessionID: "child-1",
                parentSessionID: "root",
                patch: SubagentUpdatePatch(
                    title: .set("Initial"),
                    description: .set("Desc"),
                    capabilities: .set(SubagentCapabilities(canCancel: true)),
                    state: .set(.running),
                    cwd: .set("/tmp/child"),
                    additionalDirectories: .set(["/a"])
                )
            )))
            await ctx.sendEvent(.childUpdate(
                sessionID: "child-1",
                update: .contextUsage(used: 10, size: 100, model: "m1", costAmount: 1.5, currency: "USD")
            ))
            await ctx.sendEvent(.childUpdate(
                sessionID: "child-1",
                update: .state(.set(.idle(stopReason: "end_turn", error: SubagentError(code: 7, message: "oops"))))
            ))
            await ctx.sendEvent(.subagentUpdate(SubagentUpdateEvent(
                sessionID: "child-1",
                parentSessionID: "root",
                patch: SubagentUpdatePatch(
                    title: .clear,
                    description: .set("Updated"),
                    capabilities: .unchanged,
                    state: .unchanged,
                    cwd: .clear,
                    additionalDirectories: .set(["/b", "/c"])
                )
            )))
            await ctx.sendEvent(.childUpdate(sessionID: "child-1", update: .state(.clear)))
            await ctx.sendEvent(.subagentUpdate(SubagentUpdateEvent(
                sessionID: "child-1",
                parentSessionID: "other-parent",
                patch: SubagentUpdatePatch(title: .set("Moved"))
            )))
            return PromptOutcome(stopReason: "end_turn")
        }
        let harness = await CoreHarness(agents: [agent], behaviors: [agent.id: behavior])
        let idBox = ValueBox<String>()
        let callTask = Task {
            try await harness.invokeAgent.call(
                InvokeAgentCommand(caller: .external, targetAgentID: agent.id, prompt: "record", cwd: "/tmp"),
                onStarted: { id in idBox.set(id) }
            )
        }
        _ = try await callTask.value
        let id = try XCTUnwrap(idBox.get())
        try await harness.waitUntil { await harness.coordinator.activeInvocationCount() == 0 }

        let events = await harness.events()
        let records = foldedSubagents(events, invocationID: id)
        XCTAssertEqual(records.map(\.id), ["child-1"])
        let record = try XCTUnwrap(records.first)
        XCTAssertEqual(record.parentSessionID, "root")
        XCTAssertNil(record.title)
        XCTAssertEqual(record.description, "Updated")
        XCTAssertEqual(record.capabilities, SubagentCapabilities(canCancel: true))
        XCTAssertNil(record.state, "state clear 后应为 nil")
        XCTAssertNil(record.cwd)
        XCTAssertEqual(record.additionalDirectories, ["/b", "/c"])
        XCTAssertEqual(record.contextUsage?.used, 10)
        XCTAssertEqual(record.contextUsage?.size, 100)
        XCTAssertEqual(record.contextUsage?.model, "m1")
        XCTAssertEqual(record.contextUsage?.costAmount, 1.5)
        XCTAssertEqual(record.contextUsage?.currency, "USD")

        let history = subagentRecords(events, invocationID: id, sessionID: "child-1")
        XCTAssertEqual(history.map(\.state), [
            .running,
            .running,
            .idle(stopReason: "end_turn", error: SubagentError(code: 7, message: "oops")),
            .idle(stopReason: "end_turn", error: SubagentError(code: 7, message: "oops")),
            nil,
        ])
        XCTAssertEqual(history[1].contextUsage?.used, 10)
        XCTAssertEqual(history[3].title, nil, "title clear 应生效")
        XCTAssertEqual(history[4].title, nil, "移动已有子会话的更新应被忽略且不发布记录更新")

        let rootUsageEvents = events.filter { event in
            if case .contextUsage = event.payload { return true }
            return false
        }
        XCTAssertTrue(rootUsageEvents.isEmpty, "子代理 contextUsage 不得写入根上下文")
        let observed = await harness.coordinator.observedInfo(agentID: agent.id)
        XCTAssertNil(observed?.currentModel, "子代理 contextUsage 不得更新根 observed model")
    }

    func testSessionMessagesOwnershipAndPatchSemantics() async throws {
        let agent = makeTestAgent(name: "Session Message Agent")
        let behavior = FakeBehavior.custom { ctx in
            await ctx.sendEvent(.subagentUpdate(SubagentUpdateEvent(
                sessionID: "child-1",
                parentSessionID: "root",
                patch: SubagentUpdatePatch(title: .set("Child 1"))
            )))
            await ctx.sendEvent(.update(.sessionMessage(SessionMessageUpdate(
                messageID: "same-msg",
                senderSessionID: .set("root"),
                recipientSessionID: .set("child-1"),
                content: .replace([SessionMessageBlock(type: "text", text: "root-A")])
            ))))
            await ctx.sendEvent(.update(.sessionMessage(SessionMessageUpdate(
                messageID: "same-msg",
                recipientSessionID: .clear,
                senderMessageID: .set("ref-1")
            ))))
            await ctx.sendEvent(.update(.sessionMessage(SessionMessageUpdate(
                messageID: "same-msg",
                content: .append([SessionMessageBlock(type: "image", text: "[image]")])
            ))))
            await ctx.sendEvent(.update(.sessionMessage(SessionMessageUpdate(
                messageID: "same-msg",
                content: .replace([])
            ))))
            await ctx.sendEvent(.childUpdate(
                sessionID: "child-1",
                update: .sessionMessage(SessionMessageUpdate(
                    messageID: "same-msg",
                    senderSessionID: .set("child-1"),
                    recipientSessionID: .set("root"),
                    content: .replace([SessionMessageBlock(type: "text", text: "child-content")])
                ))
            ))
            await ctx.sendEvent(.childUpdate(
                sessionID: "child-1",
                update: .sessionMessage(SessionMessageUpdate(
                    messageID: "unseen",
                    content: .append([SessionMessageBlock(type: "text", text: "chunk-only")])
                ))
            ))
            return PromptOutcome(stopReason: "end_turn")
        }
        let harness = await CoreHarness(agents: [agent], behaviors: [agent.id: behavior])
        let idBox = ValueBox<String>()
        let callTask = Task {
            try await harness.invokeAgent.call(
                InvokeAgentCommand(caller: .external, targetAgentID: agent.id, prompt: "messages", cwd: "/tmp"),
                onStarted: { id in idBox.set(id) }
            )
        }
        _ = try await callTask.value
        let id = try XCTUnwrap(idBox.get())
        try await harness.waitUntil { await harness.coordinator.activeInvocationCount() == 0 }

        let events = await harness.events()
        let rootUpdates = events.compactMap { event -> SessionItem? in
            guard case .sessionItem(let item) = event.payload,
                  item.invocationID == id,
                  item.kind == .sessionMessage,
                  item.sessionID == nil else { return nil }
            return item
        }
        XCTAssertEqual(rootUpdates.map(\.text), ["root-A", "root-A", "root-A\n[image]", ""])
        XCTAssertEqual(rootUpdates[0].id, "sessionmsg-same-msg")
        XCTAssertEqual(rootUpdates[0].sessionMessage?.senderSessionID, "root")
        XCTAssertEqual(rootUpdates[0].sessionMessage?.recipientSessionID, "child-1")
        XCTAssertEqual(rootUpdates[1].sessionMessage?.senderSessionID, "root")
        XCTAssertNil(rootUpdates[1].sessionMessage?.recipientSessionID, "recipient null 应清除")
        XCTAssertEqual(rootUpdates[1].sessionMessage?.senderMessageID, "ref-1")
        XCTAssertNil(rootUpdates[1].sessionMessage?.recipientMessageID)
        XCTAssertEqual(rootUpdates[2].text, "root-A\n[image]", "chunk 应追加")
        XCTAssertEqual(rootUpdates[3].text, "", "content null/replace([]) 应清空")
        XCTAssertEqual(rootUpdates[3].sessionMessage?.senderMessageID, "ref-1", "content 更新不得清除元数据")

        let items = foldedItems(events, invocationID: id)
        let rootItem = try XCTUnwrap(items.first { $0.id == "sessionmsg-same-msg" })
        let childItem = try XCTUnwrap(items.first { $0.id == "subagent:child-1:sessionmsg-same-msg" })
        XCTAssertEqual(rootItem.text, "")
        XCTAssertEqual(childItem.sessionID, "child-1")
        XCTAssertEqual(childItem.text, "child-content", "根与子会话相同 messageId 不得互相覆盖")
        XCTAssertEqual(childItem.sessionMessage?.senderSessionID, "child-1")
        XCTAssertEqual(childItem.sessionMessage?.recipientSessionID, "root")

        let unseenItem = try XCTUnwrap(items.first { $0.id == "subagent:child-1:sessionmsg-unseen" })
        XCTAssertEqual(unseenItem.sessionID, "child-1")
        XCTAssertEqual(unseenItem.text, "chunk-only")
        XCTAssertEqual(unseenItem.sessionMessage?.messageID, "unseen")
        XCTAssertNil(unseenItem.sessionMessage?.senderSessionID)
        XCTAssertNil(unseenItem.sessionMessage?.recipientSessionID)
        XCTAssertNil(unseenItem.sessionMessage?.senderMessageID)
        XCTAssertNil(unseenItem.sessionMessage?.recipientMessageID)
    }

    func testCancelSubagentCancelsOnlyChildPermissionsAndLeavesRootOpen() async throws {
        let agent = makeTestAgent(name: "Child Cancel Agent")
        let behavior = FakeBehavior.custom { ctx in
            await ctx.sendEvent(.subagentUpdate(SubagentUpdateEvent(
                sessionID: "child-1",
                parentSessionID: "root",
                patch: SubagentUpdatePatch(
                    title: .set("Worker"),
                    capabilities: .set(SubagentCapabilities(canCancel: true)),
                    state: .set(.running)
                )
            )))
            let opts = [PermissionOption(optionId: "allow", name: "Allow")]
            let childResolution = await ctx.requestPermission("Child Tool", opts, sessionID: "child-1")
            let rootResolution = await ctx.requestPermission("Root Tool", opts)
            let ok = childResolution == .cancelled && rootResolution == .selected("allow")
            return PromptOutcome(stopReason: ok ? "end_turn" : "mismatch")
        }
        let harness = await CoreHarness(agents: [agent], behaviors: [agent.id: behavior])
        let idBox = ValueBox<String>()
        let callTask = Task {
            try await harness.invokeAgent.call(
                InvokeAgentCommand(caller: .external, targetAgentID: agent.id, prompt: "permissions", cwd: "/tmp"),
                onStarted: { id in idBox.set(id) }
            )
        }
        try await harness.waitUntil {
            let events = await harness.events()
            return events.contains { event in
                if case .permissionRequested(let request) = event.payload {
                    return request.sessionID == "child-1"
                }
                return false
            } && idBox.get() != nil
        }
        let id = try XCTUnwrap(idBox.get())
        let initialEvents = await harness.events()
        let childRequest = try XCTUnwrap(initialEvents.compactMap { event -> PermissionRequest? in
            if case .permissionRequested(let request) = event.payload, request.sessionID == "child-1" {
                return request
            }
            return nil
        }.first)

        await harness.coordinator.cancelSubagent(invocationID: id, sessionID: "child-1")
        try await harness.waitUntil {
            let session = await harness.factory.lastSession()
            let calls = await session?.cancelSubagentCalls ?? []
            let events = await harness.events()
            let hasRootRequest = events.contains { event in
                if case .permissionRequested(let request) = event.payload {
                    return request.sessionID == nil
                }
                return false
            }
            return calls == ["child-1"] && hasRootRequest
        }

        let midEvents = await harness.events()
        let rootRequest = try XCTUnwrap(midEvents.compactMap { event -> PermissionRequest? in
            if case .permissionRequested(let request) = event.payload, request.sessionID == nil {
                return request
            }
            return nil
        }.first)
        let sessionMaybe = await harness.factory.lastSession()
        let session = try XCTUnwrap(sessionMaybe)
        let midRespondCalls = await session.respondCalls
        XCTAssertEqual(midRespondCalls[childRequest.id], .cancelled)
        XCTAssertNil(midRespondCalls[rootRequest.id], "根权限应保持待决")
        let midCancelCalled = await session.cancelCalled
        XCTAssertFalse(midCancelCalled, "cancelSubagent 不得发送根取消")
        let midSnapshot = await harness.coordinator.snapshot(invocationID: id)
        XCTAssertEqual(midSnapshot?.state, .waitingForPermission, "调用应保持开放并等待根权限")
        let activeCount = await harness.coordinator.activeInvocationCount()
        XCTAssertEqual(activeCount, 1)

        XCTAssertTrue(midEvents.contains { event in
            guard case .timeline(let entry) = event.payload else { return false }
            return entry.invocationID == id && entry.text == "权限结果：cancelled（子代理取消）"
        })
        XCTAssertTrue(midEvents.contains { event in
            if case .permissionResolved(let permissionID, let invocationID, let resolution) = event.payload {
                return permissionID == childRequest.id && invocationID == id && resolution == .cancelled
            }
            return false
        })

        await harness.broker.resolve(permissionID: rootRequest.id, resolution: .selected("allow"))
        let result = try await callTask.value
        XCTAssertEqual(result.stopReason, "end_turn")
        try await harness.waitUntil { await harness.coordinator.activeInvocationCount() == 0 }
        let finalSnapshot = await harness.coordinator.snapshot(invocationID: id)
        XCTAssertEqual(finalSnapshot?.state, .completed)
        let finalRespondCalls = await session.respondCalls
        XCTAssertEqual(finalRespondCalls[rootRequest.id], .selected("allow"))
        let cancelSubagentCalls = await session.cancelSubagentCalls
        XCTAssertEqual(cancelSubagentCalls, ["child-1"], "仅取消一次指定子代理")
        let cancelCalled = await session.cancelCalled
        XCTAssertFalse(cancelCalled)
        let shutdownCalled = await session.shutdownCalled
        XCTAssertTrue(shutdownCalled, "终态清理应关闭会话")
    }

    func testCancelSubagentNoOpWithoutCapabilityOrAfterTerminal() async throws {
        // capability 为 false / nil：发送声明后保持调用挂起，取消子代理不得有任何副作用。
        for capability in [SubagentCapabilities(canCancel: false), nil] {
            let agent = makeTestAgent(name: "No Cancel Agent")
            let harness = await CoreHarness(agents: [agent], behaviors: [agent.id: .hang])
            let idBox = ValueBox<String>()
            let callTask = Task {
                try await harness.invokeAgent.call(
                    InvokeAgentCommand(caller: .external, targetAgentID: agent.id, prompt: "hang", cwd: "/tmp"),
                    onStarted: { id in idBox.set(id) }
                )
            }
            try await harness.waitUntil {
                let sessionExists = await harness.factory.lastSession() != nil
                return sessionExists && idBox.get() != nil
            }
            let id = try XCTUnwrap(idBox.get())
            let sessionMaybe = await harness.factory.lastSession()
            let session = try XCTUnwrap(sessionMaybe)
            let capabilitiesPatch: SubagentPatch<SubagentCapabilities>
            if let capability {
                capabilitiesPatch = .set(capability)
            } else {
                capabilitiesPatch = .unchanged
            }
            await session.sendEvent(.subagentUpdate(SubagentUpdateEvent(
                sessionID: "child-1",
                parentSessionID: "root",
                patch: SubagentUpdatePatch(
                    title: .set("Worker"),
                    capabilities: capabilitiesPatch,
                    state: .set(.running)
                )
            )))
            try await harness.waitUntil {
                let events = await harness.events()
                return events.contains { event in
                    if case .subagentUpdated(_, let subagent) = event.payload {
                        return subagent.id == "child-1"
                    }
                    return false
                }
            }
            await harness.coordinator.cancelSubagent(invocationID: id, sessionID: "child-1")
            await harness.coordinator.cancelSubagent(invocationID: id, sessionID: "missing")
            let calls = await session.cancelSubagentCalls
            XCTAssertTrue(calls.isEmpty, "capability=\(String(describing: capability)) 时不得发送 cancel")

            await harness.coordinator.cancel(invocationID: id)
            let outcome = await callTask.result
            if case .success = outcome {
                XCTFail("挂起的调用取消后不应成功")
            }
            try await harness.waitUntil { await harness.coordinator.activeInvocationCount() == 0 }
            let callsAfter = await session.cancelSubagentCalls
            XCTAssertTrue(callsAfter.isEmpty)
        }

        // 已终态调用：即便曾声明可取消，cancelSubagent 仍为空操作。
        let terminalAgent = makeTestAgent(name: "Terminal Subagent Agent")
        let terminalBehavior = FakeBehavior.custom { ctx in
            await ctx.sendEvent(.subagentUpdate(SubagentUpdateEvent(
                sessionID: "child-1",
                parentSessionID: "root",
                patch: SubagentUpdatePatch(
                    capabilities: .set(SubagentCapabilities(canCancel: true)),
                    state: .set(.running)
                )
            )))
            return PromptOutcome(stopReason: "end_turn")
        }
        let terminalHarness = await CoreHarness(agents: [terminalAgent], behaviors: [terminalAgent.id: terminalBehavior])
        let terminalIDBox = ValueBox<String>()
        let terminalTask = Task {
            try await terminalHarness.invokeAgent.call(
                InvokeAgentCommand(caller: .external, targetAgentID: terminalAgent.id, prompt: "done", cwd: "/tmp"),
                onStarted: { id in terminalIDBox.set(id) }
            )
        }
        _ = try await terminalTask.value
        let terminalID = try XCTUnwrap(terminalIDBox.get())
        try await terminalHarness.waitUntil { await terminalHarness.coordinator.activeInvocationCount() == 0 }
        let terminalSessionMaybe = await terminalHarness.factory.lastSession()
        let terminalSession = try XCTUnwrap(terminalSessionMaybe)
        await terminalHarness.coordinator.cancelSubagent(invocationID: terminalID, sessionID: "child-1")
        let terminalCalls = await terminalSession.cancelSubagentCalls
        XCTAssertTrue(terminalCalls.isEmpty, "终态调用的子代理取消应为空操作")
        let terminalRespond = await terminalSession.respondCalls
        XCTAssertTrue(terminalRespond.isEmpty)
        let terminalSnapshot = await terminalHarness.coordinator.snapshot(invocationID: terminalID)
        XCTAssertEqual(terminalSnapshot?.state, .completed)
    }

    func testLateChildEventsAfterPromptReturnIgnoredAndCleanupLeavesNoSession() async throws {
        let agent = makeTestAgent(name: "Late Event Agent")
        let behavior = FakeBehavior.custom { ctx in
            await ctx.sendEvent(.subagentUpdate(SubagentUpdateEvent(
                sessionID: "child-1",
                parentSessionID: "root",
                patch: SubagentUpdatePatch(
                    title: .set("Worker"),
                    capabilities: .set(SubagentCapabilities(canCancel: true)),
                    state: .set(.running)
                )
            )))
            await ctx.sendEvent(.childUpdate(
                sessionID: "child-1",
                update: .messageChunk(messageID: "m1", text: "child early")
            ))
            await ctx.sendEvent(.update(.textDelta("ROOT")))
            return PromptOutcome(stopReason: "end_turn")
        }
        let harness = await CoreHarness(agents: [agent], behaviors: [agent.id: behavior])
        let idBox = ValueBox<String>()
        let callTask = Task {
            try await harness.invokeAgent.call(
                InvokeAgentCommand(caller: .external, targetAgentID: agent.id, prompt: "late", cwd: "/tmp"),
                onStarted: { id in idBox.set(id) }
            )
        }
        let result = try await callTask.value
        XCTAssertEqual(result.stopReason, "end_turn")
        let id = try XCTUnwrap(idBox.get())
        try await harness.waitUntil {
            let active = await harness.coordinator.activeInvocationCount()
            guard active == 0 else { return false }
            let shutdownCalled = await harness.factory.lastSession()?.shutdownCalled ?? false
            return shutdownCalled
        }
        let sessionMaybe = await harness.factory.lastSession()
        let session = try XCTUnwrap(sessionMaybe)
        let baseline = await harness.events()

        await session.sendEvent(.childUpdate(
            sessionID: "child-1",
            update: .messageChunk(messageID: "m1", text: "LATE-CHILD")
        ))
        await session.sendEvent(.subagentUpdate(SubagentUpdateEvent(
            sessionID: "child-2",
            parentSessionID: "root",
            patch: SubagentUpdatePatch(title: .set("Late Child"), state: .set(.running))
        )))
        await session.sendEvent(.update(.textDelta("LATE-ROOT")))
        try await Task.sleep(for: .milliseconds(120))

        let after = await harness.events()
        let newPayloads = after.dropFirst(baseline.count).map(\.payload)
        XCTAssertFalse(newPayloads.contains { payload in
            switch payload {
            case .sessionItem(let item): return item.text.contains("LATE")
            case .textDelta(_, let text): return text.contains("LATE")
            case .subagentUpdated(_, let subagent): return subagent.id == "child-2"
            default: return false
            }
        }, "根 prompt 返回/清理后到达的子代理事件必须被忽略")
        let snapshot = await harness.coordinator.snapshot(invocationID: id)
        XCTAssertEqual(snapshot?.state, .completed)
        XCTAssertEqual(snapshot?.output, "ROOT")
        let active = await harness.coordinator.activeInvocationCount()
        let reserved = await harness.coordinator.reservedSlotCount()
        XCTAssertEqual(active, 0)
        XCTAssertEqual(reserved, 0)
    }

    func testCancelSubagentTransitionsWaitingPermissionToPrompting() async throws {
        let agent = makeTestAgent(name: "Child Permission Resume Agent")
        let behavior = FakeBehavior.custom { ctx in
            await ctx.sendEvent(.subagentUpdate(SubagentUpdateEvent(
                sessionID: "child-1",
                parentSessionID: "root",
                patch: SubagentUpdatePatch(
                    title: .set("Worker"),
                    capabilities: .set(SubagentCapabilities(canCancel: true)),
                    state: .set(.running)
                )
            )))
            let resolution = await ctx.requestPermission(
                "Child-only Tool",
                [PermissionOption(optionId: "allow", name: "Allow")],
                sessionID: "child-1"
            )
            let ok = resolution == .cancelled
            return PromptOutcome(stopReason: ok ? "end_turn" : "mismatch")
        }
        let harness = await CoreHarness(agents: [agent], behaviors: [agent.id: behavior])
        let idBox = ValueBox<String>()
        let callTask = Task {
            try await harness.invokeAgent.call(
                InvokeAgentCommand(caller: .external, targetAgentID: agent.id, prompt: "perm-resume", cwd: "/tmp"),
                onStarted: { id in idBox.set(id) }
            )
        }
        try await harness.waitUntil {
            let events = await harness.events()
            let hasChildRequest = events.contains { event in
                if case .permissionRequested(let request) = event.payload {
                    return request.sessionID == "child-1"
                }
                return false
            }
            return hasChildRequest && idBox.get() != nil
        }
        let id = try XCTUnwrap(idBox.get())
        let initialEvents = await harness.events()
        let childRequest = try XCTUnwrap(initialEvents.compactMap { event -> PermissionRequest? in
            if case .permissionRequested(let request) = event.payload, request.sessionID == "child-1" {
                return request
            }
            return nil
        }.first)
        let beforeSnapshot = await harness.coordinator.snapshot(invocationID: id)
        XCTAssertEqual(beforeSnapshot?.state, .waitingForPermission)

        await harness.coordinator.cancelSubagent(invocationID: id, sessionID: "child-1")

        let result = try await callTask.value
        XCTAssertEqual(result.stopReason, "end_turn")
        try await harness.waitUntil { await harness.coordinator.activeInvocationCount() == 0 }
        let events = await harness.events()
        let promptingIndex = events.firstIndex { event in
            guard case .invocationUpdated(let snapshot) = event.payload else { return false }
            return snapshot.id == id && snapshot.state == .prompting
        }
        let resolvedIndex = events.firstIndex { event in
            guard case .permissionResolved(let permissionID, let invocationID, let resolution) = event.payload else {
                return false
            }
            return permissionID == childRequest.id && invocationID == id && resolution == .cancelled
        }
        XCTAssertNotNil(promptingIndex, "取消最后一个待决权限后应迁回 prompting")
        XCTAssertNotNil(resolvedIndex)
        if let promptingIndex, let resolvedIndex {
            XCTAssertLessThan(promptingIndex, resolvedIndex, "状态恢复发布应先于回复 Agent")
        }
        let finalSnapshot = await harness.coordinator.snapshot(invocationID: id)
        XCTAssertEqual(finalSnapshot?.state, .completed)
        let sessionMaybe = await harness.factory.lastSession()
        let session = try XCTUnwrap(sessionMaybe)
        let respondCalls = await session.respondCalls
        XCTAssertEqual(respondCalls[childRequest.id], .cancelled)
        let cancelCalled = await session.cancelCalled
        XCTAssertFalse(cancelCalled)
    }

    func testSessionMessageContentIsBoundedByOutputLimit() async throws {
        let agent = makeTestAgent(name: "Bounded Session Message Agent")
        let behavior = FakeBehavior.custom { ctx in
            func update(content: SessionMessageContentUpdate) -> AgentUpdate {
                .sessionMessage(SessionMessageUpdate(
                    messageID: "bounded-1",
                    senderSessionID: .unchanged,
                    recipientSessionID: .unchanged,
                    senderMessageID: .unchanged,
                    recipientMessageID: .unchanged,
                    content: content
                ))
            }
            await ctx.sendEvent(.update(update(content: .replace([
                SessionMessageBlock(type: "text", text: "abcdefgh"),
            ]))))
            await ctx.sendEvent(.update(update(content: .append([
                SessionMessageBlock(type: "text", text: "ijklmnop"),
            ]))))
            await ctx.sendEvent(.update(update(content: .append([
                SessionMessageBlock(type: "text", text: "zzz"),
            ]))))
            return PromptOutcome(stopReason: "end_turn")
        }
        let harness = await CoreHarness(
            agents: [agent],
            behaviors: [agent.id: behavior],
            limits: GatewayLimits(maxOutputCharacters: 12)
        )
        let idBox = ValueBox<String>()
        let callTask = Task {
            try await harness.invokeAgent.call(
                InvokeAgentCommand(caller: .external, targetAgentID: agent.id, prompt: "bounded", cwd: "/tmp"),
                onStarted: { id in idBox.set(id) }
            )
        }
        _ = try await callTask.value
        let id = try XCTUnwrap(idBox.get())
        try await harness.waitUntil { await harness.coordinator.activeInvocationCount() == 0 }
        let events = await harness.events()
        let item = try XCTUnwrap(
            foldedItems(events, invocationID: id).first { $0.id == "sessionmsg-bounded-1" }
        )
        XCTAssertEqual(String(item.text.prefix(12)), "abcdefgh\nijk")
        XCTAssertGreaterThan(item.text.count, 12, "超出上限应附加截断标记")
        XCTAssertFalse(item.text.contains("zzz"), "截断后的追加不得改变文本")
    }
}
