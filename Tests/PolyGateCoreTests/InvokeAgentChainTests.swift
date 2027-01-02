import Foundation
import XCTest
import PolyGateTestSupport
@testable import PolyGateCore
import PolyGateDomain

final class InvokeAgentChainTests: XCTestCase {
    // MARK: - 参数与预检

    func testAgentNotFoundRejected() async throws {
        let harness = await CoreHarness(agents: [], behaviors: [:])
        let command = InvokeAgentCommand(caller: .external, targetAgentID: "missing", prompt: "ping")
        do {
            _ = try await harness.invokeAgent.call(command)
            XCTFail("应抛出 AGENT_NOT_FOUND")
        } catch let error as GatewayError {
            XCTAssertEqual(error.code, .agentNotFound)
        }
        let activeCount = await harness.coordinator.activeInvocationCount()
        XCTAssertEqual(activeCount, 0)
        let reserved = await harness.coordinator.reservedSlotCount()
        XCTAssertEqual(reserved, 0)
    }

    func testAgentDisabledRejected() async throws {
        let disabled = makeTestAgent(name: "Disabled", enabled: false)
        let harness = await CoreHarness(agents: [disabled], behaviors: [:])
        let command = InvokeAgentCommand(caller: .external, targetAgentID: disabled.id, prompt: "ping")
        do {
            _ = try await harness.invokeAgent.call(command)
            XCTFail("应抛出 AGENT_DISABLED")
        } catch let error as GatewayError {
            XCTAssertEqual(error.code, .agentDisabled)
        }
        let activeCount = await harness.coordinator.activeInvocationCount()
        XCTAssertEqual(activeCount, 0)
    }

    func testSelfCallRejectedBeforePathCheck() async throws {
        let agentA = makeTestAgent(name: "Agent A")
        let harness = await CoreHarness(agents: [agentA], behaviors: [agentA.id: .echo(prefix: "")])
        let caller = CallerContext(source: .agent(agentA.id), parentInvocationID: nil, path: [agentA.id])
        let command = InvokeAgentCommand(caller: caller, targetAgentID: agentA.id, prompt: "ping")
        do {
            _ = try await harness.invokeAgent.call(command)
            XCTFail("应抛出 SELF_CALL_REJECTED")
        } catch let error as GatewayError {
            XCTAssertEqual(error.code, .selfCallRejected)
        }
    }

    func testRecursionRejectedWhenTargetInPath() async throws {
        let agentA = makeTestAgent(name: "Agent A")
        let agentB = makeTestAgent(name: "Agent B")
        let agentC = makeTestAgent(name: "Agent C")
        let harness = await CoreHarness(
            agents: [agentA, agentB, agentC],
            behaviors: [agentA.id: .echo(prefix: ""), agentB.id: .echo(prefix: ""), agentC.id: .echo(prefix: "")]
        )
        // 环形：C 的祖先 path 已有 A 与 B，C 再调用 A。
        let caller = CallerContext(source: .agent(agentC.id), parentInvocationID: nil, path: [agentA.id, agentB.id, agentC.id])
        let command = InvokeAgentCommand(caller: caller, targetAgentID: agentA.id, prompt: "ping")
        do {
            _ = try await harness.invokeAgent.call(command)
            XCTFail("应抛出 RECURSION_REJECTED")
        } catch let error as GatewayError {
            XCTAssertEqual(error.code, .recursionRejected)
        }
    }

    func testDepthExceededWhenFifthTargetAdded() async throws {
        let agents = (0..<6).map { makeTestAgent(name: "Agent \($0)") }
        let harness = await CoreHarness(
            agents: agents,
            behaviors: Dictionary(uniqueKeysWithValues: agents.map { ($0.id, FakeBehavior.echo(prefix: "")) })
        )
        let ancestorPath = Array(agents.prefix(4).map(\.id)) // 长度 4
        let caller = CallerContext(
            source: .agent(ancestorPath.last!),
            parentInvocationID: nil,
            path: ancestorPath
        )
        let command = InvokeAgentCommand(caller: caller, targetAgentID: agents[4].id, prompt: "ping")
        do {
            _ = try await harness.invokeAgent.call(command)
            XCTFail("应抛出 DEPTH_EXCEEDED")
        } catch let error as GatewayError {
            XCTAssertEqual(error.code, .depthExceeded)
        }
        let activeCount = await harness.coordinator.activeInvocationCount()
        XCTAssertEqual(activeCount, 0)
    }

    func testDepthAtLimitAllowedAndPathRecorded() async throws {
        let agents = (0..<5).map { makeTestAgent(name: "Agent \($0)") }
        let harness = await CoreHarness(
            agents: agents,
            behaviors: Dictionary(uniqueKeysWithValues: agents.map { ($0.id, FakeBehavior.echo(prefix: "echo: ")) })
        )
        let ancestorPath = Array(agents.prefix(3).map(\.id)) // 长度 3，加目标后为 4
        let caller = CallerContext(
            source: .agent(ancestorPath.last!),
            parentInvocationID: nil,
            path: ancestorPath
        )
        let command = InvokeAgentCommand(caller: caller, targetAgentID: agents[3].id, prompt: "ping")
        let result = try await harness.invokeAgent.call(command)
        XCTAssertEqual(result.text, "echo: ping")
        let snapshot = await harness.coordinator.snapshot(invocationID: result.invocationID)
        XCTAssertEqual(snapshot?.path, ancestorPath + [agents[3].id])
        XCTAssertEqual(snapshot?.state, .completed)
    }

    func testEmptyPromptRejected() async throws {
        let agentA = makeTestAgent(name: "Agent A")
        let harness = await CoreHarness(agents: [agentA], behaviors: [agentA.id: .echo(prefix: "")])
        let command = InvokeAgentCommand(caller: .external, targetAgentID: agentA.id, prompt: "")
        do {
            _ = try await harness.invokeAgent.call(command)
            XCTFail("应抛出 INVALID_ARGUMENT")
        } catch let error as GatewayError {
            XCTAssertEqual(error.code, .invalidArgument)
        }
    }

    func testOversizedPromptRejectedAt64001Bytes() async throws {
        let agentA = makeTestAgent(name: "Agent A")
        let harness = await CoreHarness(agents: [agentA], behaviors: [agentA.id: .echo(prefix: "")])
        let tooLarge = String(repeating: "x", count: 64_001)
        do {
            _ = try await harness.invokeAgent.call(InvokeAgentCommand(caller: .external, targetAgentID: agentA.id, prompt: tooLarge))
            XCTFail("应抛出 PROMPT_TOO_LARGE")
        } catch let error as GatewayError {
            XCTAssertEqual(error.code, .promptTooLarge)
        }
        // 恰好 64,000 字节应被接受（输出按 32,000 字符截断）
        let exact = String(repeating: "x", count: 64_000)
        let result = try await harness.invokeAgent.call(InvokeAgentCommand(caller: .external, targetAgentID: agentA.id, prompt: exact))
        let marker = "\n\n[PolyGate truncated output at 32000 characters]"
        XCTAssertTrue(result.text.hasSuffix(marker))
        XCTAssertEqual(result.text.count, 32_000 + marker.count)
    }

    func testInvalidCwdRejectedAndReservationReleased() async throws {
        let agentA = makeTestAgent(name: "Agent A")
        let harness = await CoreHarness(agents: [agentA], behaviors: [agentA.id: .echo(prefix: "")])
        let fileURL = FileManager.default.temporaryDirectory.appendingPathComponent("polygate-cwd-file-\(UUID().uuidString)")
        FileManager.default.createFile(atPath: fileURL.path, contents: Data("x".utf8))
        defer { try? FileManager.default.removeItem(at: fileURL) }

        let invalidCwds = ["/no/such/directory/polygate", "relative/dir", fileURL.path]
        for cwd in invalidCwds {
            do {
                _ = try await harness.invokeAgent.call(InvokeAgentCommand(caller: .external, targetAgentID: agentA.id, prompt: "ping", cwd: cwd))
                XCTFail("cwd=\(cwd) 应抛出 INVALID_CWD")
            } catch let error as GatewayError {
                XCTAssertEqual(error.code, .invalidCwd, "cwd=\(cwd)")
            }
        }
        let reserved = await harness.coordinator.reservedSlotCount()
        XCTAssertEqual(reserved, 0)
        let activeCount = await harness.coordinator.activeInvocationCount()
        XCTAssertEqual(activeCount, 0)
    }

    // MARK: - 成功路径与事件

    func testExternalCallSucceedsWithPathDepthOneAndEvents() async throws {
        let agentA = makeTestAgent(name: "Agent A")
        let harness = await CoreHarness(agents: [agentA], behaviors: [agentA.id: .echo(prefix: "echo: ")])
        let result = try await harness.invokeAgent.call(
            InvokeAgentCommand(caller: .external, targetAgentID: agentA.id, prompt: "ping")
        )
        XCTAssertEqual(result.text, "echo: ping")
        XCTAssertEqual(result.stopReason, "end_turn")

        let snapshot = await harness.coordinator.snapshot(invocationID: result.invocationID)
        XCTAssertEqual(snapshot?.state, .completed)
        XCTAssertEqual(snapshot?.path, [agentA.id])
        XCTAssertEqual(snapshot?.rootID, result.invocationID)
        XCTAssertNil(snapshot?.parentID)
        XCTAssertNil(snapshot?.callerAgentID)
        XCTAssertEqual(snapshot?.output, "echo: ping")
        XCTAssertEqual(snapshot?.stopReason, "end_turn")

        let expectedCwd = URL(fileURLWithPath: FileManager.default.homeDirectoryForCurrentUser.path).resolvingSymlinksInPath().path
        XCTAssertEqual(snapshot?.cwd, expectedCwd)

        let events = await harness.events()
        let completedEvents = events.compactMap { event -> InvocationSnapshot? in
            if case .invocationUpdated(let snap) = event.payload, snap.state == .completed { return snap }
            return nil
        }
        XCTAssertEqual(completedEvents.count, 1)
        XCTAssertEqual(completedEvents.first?.id, result.invocationID)
        let sequences = events.map(\.sequence)
        XCTAssertEqual(sequences, sequences.sorted())
        XCTAssertEqual(Set(sequences).count, sequences.count)
        let activeCount = await harness.coordinator.activeInvocationCount()
        XCTAssertEqual(activeCount, 0)
        let reserved = await harness.coordinator.reservedSlotCount()
        XCTAssertEqual(reserved, 0)
    }

    func testExplicitCwdIsResolvedAndPassedToSession() async throws {
        let agentA = makeTestAgent(name: "Agent A")
        let harness = await CoreHarness(agents: [agentA], behaviors: [agentA.id: .echo(prefix: "")])
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("polygate-cwd-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let result = try await harness.invokeAgent.call(
            InvokeAgentCommand(caller: .external, targetAgentID: agentA.id, prompt: "ping", cwd: tempDir.path)
        )
        let resolved = tempDir.resolvingSymlinksInPath().path
        let snapshot = await harness.coordinator.snapshot(invocationID: result.invocationID)
        XCTAssertEqual(snapshot?.cwd, resolved)
    }

    // MARK: - 并发门

    func testConcurrencyGateRejects17thCallWithBusyAndRecovers() async throws {
        let agentA = makeTestAgent(name: "Agent A")
        let agentB = makeTestAgent(name: "Agent B")
        let harness = await CoreHarness(
            agents: [agentA, agentB],
            behaviors: [agentA.id: .hang, agentB.id: .echo(prefix: "ok: ")]
        )

        var tasks: [Task<AgentCallResult, Error>] = []
        for index in 0..<16 {
            let command = InvokeAgentCommand(
                caller: .external,
                targetAgentID: agentA.id,
                prompt: "hang-\(index)"
            )
            tasks.append(Task { try await harness.invokeAgent.call(command) })
        }

        try await harness.waitUntil {
            await harness.coordinator.activeInvocationCount() == 16
        }

        do {
            _ = try await harness.invokeAgent.call(
                InvokeAgentCommand(caller: .external, targetAgentID: agentB.id, prompt: "17th")
            )
            XCTFail("第 17 个并发调用应立即 BUSY")
        } catch let error as GatewayError {
            XCTAssertEqual(error.code, .busy)
        }
        let reservedAfterBusy = await harness.coordinator.reservedSlotCount()
        XCTAssertEqual(reservedAfterBusy, 0)
        let activeWhileFull = await harness.coordinator.activeInvocationCount()
        XCTAssertEqual(activeWhileFull, 16)

        // 取消一个活动调用，释放名额后新的调用应成功
        let activeIDs = await harness.coordinator.activeIDs()
        let victim = try XCTUnwrap(activeIDs.first)
        await harness.coordinator.cancel(invocationID: victim)
        try await harness.waitUntil {
            await harness.coordinator.activeInvocationCount() == 15
        }
        let result = try await harness.invokeAgent.call(
            InvokeAgentCommand(caller: .external, targetAgentID: agentB.id, prompt: "after-cancel")
        )
        XCTAssertEqual(result.text, "ok: after-cancel")

        // 清理剩余挂起调用
        let remainingIDs = await harness.coordinator.activeIDs()
        for id in remainingIDs {
            await harness.coordinator.cancel(invocationID: id)
        }
        try await harness.waitUntil {
            await harness.coordinator.activeInvocationCount() == 0
        }
        for task in tasks {
            let outcome = await task.result
            if case .success = outcome {
                XCTFail("挂起调用应被取消")
            }
        }
        let finalReserved = await harness.coordinator.reservedSlotCount()
        XCTAssertEqual(finalReserved, 0)
    }

    func testRuntimeSwitchGateBlocksReservationsAndConsumesStartTicket() async throws {
        let agentA = makeTestAgent(name: "Agent A")
        let harness = await CoreHarness(agents: [agentA], behaviors: [agentA.id: .echo(prefix: "")])

        let duringSwitch = await harness.coordinator.beginRuntimeSwitch()
        XCTAssertEqual(duringSwitch.active, 0)
        XCTAssertEqual(duringSwitch.reserved, 0)
        do {
            _ = try await harness.coordinator.reserveSlot()
            XCTFail("运行时切换期间应拒绝预占名额")
        } catch let error as GatewayError {
            XCTAssertEqual(error.code, .busy)
        }
        await harness.coordinator.endRuntimeSwitch()

        let ticket = try await harness.coordinator.reserveSlot()
        let gated = await harness.coordinator.beginRuntimeSwitch()
        XCTAssertEqual(gated.reserved, 1)
        let request = InvocationRequest(
            caller: .external,
            target: agentA,
            path: [agentA.id],
            cwd: FileManager.default.homeDirectoryForCurrentUser.path,
            prompt: "ping",
            model: nil,
            approvalMode: nil,
            ticket: ticket
        )
        do {
            _ = try await harness.coordinator.start(request)
            XCTFail("运行时切换期间应拒绝启动")
        } catch let error as GatewayError {
            XCTAssertEqual(error.code, .busy)
        }
        let reserved = await harness.coordinator.reservedSlotCount()
        XCTAssertEqual(reserved, 0, "被拒绝的 start 已消费票据，不应残留预占")
        await harness.coordinator.endRuntimeSwitch()

        let result = try await harness.invokeAgent.call(
            InvokeAgentCommand(caller: .external, targetAgentID: agentA.id, prompt: "ping")
        )
        XCTAssertEqual(result.text, "ping")
    }

    func testRuntimeSwitchGateCountsNestedBeginEnd() async throws {
        let agentA = makeTestAgent(name: "Agent A")
        let harness = await CoreHarness(agents: [agentA], behaviors: [agentA.id: .echo(prefix: "")])

        _ = await harness.coordinator.beginRuntimeSwitch()
        _ = await harness.coordinator.beginRuntimeSwitch()
        await harness.coordinator.endRuntimeSwitch()
        do {
            _ = try await harness.coordinator.reserveSlot()
            XCTFail("嵌套切换尚未全部结束时仍应拒绝预占")
        } catch let error as GatewayError {
            XCTAssertEqual(error.code, .busy)
        }
        await harness.coordinator.endRuntimeSwitch()
        let ticket = try await harness.coordinator.reserveSlot()
        await harness.coordinator.releaseReservation(ticket)
    }

    func testExclusiveMutationDeferralBlocksAdmissionsUntilEnded() async throws {
        let agentA = makeTestAgent(name: "Agent A")
        let harness = await CoreHarness(agents: [agentA], behaviors: [agentA.id: .echo(prefix: "")])

        await harness.coordinator.beginExclusiveMutationDeferral()
        do {
            _ = try await harness.coordinator.reserveSlot()
            XCTFail("等待排空期间应拒绝预占名额")
        } catch let error as GatewayError {
            XCTAssertEqual(error.code, .busy)
        }
        await harness.coordinator.beginExclusiveMutation()
        await harness.coordinator.endExclusiveMutation()
        await harness.coordinator.endExclusiveMutationDeferral()

        let ticket = try await harness.coordinator.reserveSlot()
        await harness.coordinator.releaseReservation(ticket)
    }

    // MARK: - 嵌套调用、token、级联取消

    private func delegateBehavior(
        targetAgentID: String,
        world: WorldBox,
        capturedToken: CaptureBox,
        capturedContext: CaptureBox? = nil
    ) -> FakeBehavior {
        .custom { ctx in
            guard let (invokeAgent, vault) = world.get() else {
                throw GatewayError(code: .agentError, message: "world not ready")
            }
            guard let server = ctx.mcpServers.first(where: { $0.name == "polygate" }),
                  let header = server.headers["Authorization"] else {
                throw GatewayError(code: .agentError, message: "missing polygate MCP server")
            }
            guard server.type == "http", server.url == "http://127.0.0.1:7432/mcp" else {
                throw GatewayError(code: .agentError, message: "bad MCP server config")
            }
            if let token = mcpAuthorizationToken(from: ctx.mcpServers) {
                capturedToken.set(token, for: "a")
            }
            guard header.hasPrefix("Bearer "),
                  let caller = await vault.resolveToken(String(header.dropFirst("Bearer ".count))) else {
                throw GatewayError(code: .unauthorized, message: "short-lived token rejected")
            }
            if let expectedAgent = caller.callingAgentID {
                capturedContext?.set(expectedAgent, for: "callerAgent")
            }
            if let parentID = caller.parentInvocationID {
                capturedContext?.set(parentID, for: "parentInvocation")
            }
            capturedContext?.set(caller.path.joined(separator: ","), for: "path")

            let child = try await invokeAgent.call(
                InvokeAgentCommand(caller: caller, targetAgentID: targetAgentID, prompt: ctx.prompt)
            )
            await ctx.sendUpdate(.textDelta("delegated: " + child.text))
            return PromptOutcome(stopReason: child.stopReason)
        }
    }

    func testNestedCallPathContextAndTokenRevocation() async throws {
        let agentA = makeTestAgent(name: "Agent A")
        let agentB = makeTestAgent(name: "Agent B")
        let capturedA = CaptureBox()
        let capturedContext = CaptureBox()
        var harnessRef: CoreHarness!
        let harness = await CoreHarness(
            agents: [agentA, agentB],
            behaviors: [agentB.id: .echo(prefix: "echo: ")]
        )
        harnessRef = harness
        await harness.factory.setBehavior(
            delegateBehavior(targetAgentID: agentB.id, world: harness.world, capturedToken: capturedA, capturedContext: capturedContext),
            for: agentA.id
        )

        let result = try await harness.invokeAgent.call(
            InvokeAgentCommand(caller: .external, targetAgentID: agentA.id, prompt: "ping")
        )
        XCTAssertEqual(result.text, "delegated: echo: ping")
        XCTAssertEqual(result.stopReason, "end_turn")

        // 父调用快照
        let rootSnap = await harness.coordinator.snapshot(invocationID: result.invocationID)
        XCTAssertEqual(rootSnap?.state, .completed)
        XCTAssertEqual(rootSnap?.path, [agentA.id])
        XCTAssertEqual(rootSnap?.parentID, nil)
        XCTAssertEqual(rootSnap?.output, "delegated: echo: ping")

        // 子调用由 B 的父调用事件或快照找到
        let allSnapshots = await harness.coordinator.allSnapshots()
        let childSnap = try XCTUnwrap(allSnapshots.first { $0.path == [agentA.id, agentB.id] })
        XCTAssertEqual(childSnap.parentID, result.invocationID)
        XCTAssertEqual(childSnap.rootID, result.invocationID)
        XCTAssertEqual(childSnap.callerAgentID, agentA.id)
        XCTAssertEqual(childSnap.targetAgentID, agentB.id)
        XCTAssertEqual(childSnap.state, .completed)
        XCTAssertEqual(childSnap.output, "echo: ping")

        // A 的短期 token 上下文
        XCTAssertEqual(capturedContext.get("callerAgent"), agentA.id)
        XCTAssertEqual(capturedContext.get("parentInvocation"), result.invocationID)
        XCTAssertEqual(capturedContext.get("path"), agentA.id)

        // 调用结束后 A 的短期 token 被撤销（/mcp 将 401）
        let tokenA = try XCTUnwrap(capturedA.get("a"))
        let resolvedA = await harness.vault.resolveToken(tokenA)
        XCTAssertNil(resolvedA, "调用进入终态后短期 token 必须撤销")
        XCTAssertNotEqual(tokenA, CoreHarness.ingressToken)

        // B 的短期 token 也已撤销
        let sessions = await harness.factory.created
        let sessionB = try XCTUnwrap(sessions.first { $0.config.id == agentB.id })
        let serversB = await sessionB.recordedMCPServers
        let tokenB = try XCTUnwrap(mcpAuthorizationToken(from: serversB))
        let resolvedB = await harness.vault.resolveToken(tokenB)
        XCTAssertNil(resolvedB)
        XCTAssertNotEqual(tokenB, tokenA)
        // 子调用的 path 是父 path + B
        let sessionA = try XCTUnwrap(sessions.first { $0.config.id == agentA.id })
        let serversA = await sessionA.recordedMCPServers
        XCTAssertEqual(serversA.first?.url, "http://127.0.0.1:7432/mcp")

        // 事件包含根与子的完成快照，以及父调用上的子调用时间线
        let events = await harness.events()
        let completedIDs = Set(events.compactMap { event -> String? in
            if case .invocationUpdated(let snap) = event.payload, snap.state == .completed { return snap.id }
            return nil
        })
        XCTAssertTrue(completedIDs.isSuperset(of: [result.invocationID, childSnap.id]))
        let hasChildTimeline = events.contains { event in
            if case .timeline(let entry) = event.payload,
               entry.invocationID == result.invocationID,
               entry.kind == .childCall,
               entry.text.contains(agentB.name) {
                return true
            }
            return false
        }
        XCTAssertTrue(hasChildTimeline, "父调用时间线应包含子调用记录")
        _ = harnessRef
    }

    func testTokenValidDuringCallAndRevokedOnTerminal() async throws {
        let agentA = makeTestAgent(name: "Agent A")
        let harness = await CoreHarness(agents: [agentA], behaviors: [agentA.id: .hang])
        let task = Task {
            try await harness.invokeAgent.call(
                InvokeAgentCommand(caller: .external, targetAgentID: agentA.id, prompt: "ping")
            )
        }
        try await harness.waitUntil {
            await harness.factory.lastSession() != nil
        }
        let lastSession = await harness.factory.lastSession()
        let session = try XCTUnwrap(lastSession)
        let servers = await session.recordedMCPServers
        let token = try XCTUnwrap(mcpAuthorizationToken(from: servers))
        let contextDuringCall = await harness.vault.resolveToken(token)
        XCTAssertEqual(contextDuringCall?.callingAgentID, agentA.id)
        XCTAssertEqual(contextDuringCall?.path, [agentA.id])
        let sessions = await harness.factory.created
        let invocationID = try XCTUnwrap(sessions.last?.invocationID)
        XCTAssertEqual(contextDuringCall?.parentInvocationID, invocationID)

        await harness.coordinator.cancel(invocationID: invocationID)
        let outcome = await task.result
        if case .success = outcome { XCTFail("取消的调用应抛错") }
        let contextAfter = await harness.vault.resolveToken(token)
        XCTAssertNil(contextAfter)
    }

    func testLeafAgentWithoutHTTPMCPGetsNoServerAndNoToken() async throws {
        let agentA = makeTestAgent(name: "Leaf")
        let harness = await CoreHarness(
            agents: [agentA],
            behaviors: [agentA.id: .echo(prefix: "leaf: ")],
            supportsHTTP: false
        )
        let result = try await harness.invokeAgent.call(
            InvokeAgentCommand(caller: .external, targetAgentID: agentA.id, prompt: "ping")
        )
        XCTAssertEqual(result.text, "leaf: ping")
        let lastSession = await harness.factory.lastSession()
        let session = try XCTUnwrap(lastSession)
        let servers = await session.recordedMCPServers
        XCTAssertTrue(servers.isEmpty, "未声明 mcpCapabilities.http 的 Agent 必须收到空 mcpServers")
        let hasToken = await harness.vault.hasToken(forInvocationID: result.invocationID)
        XCTAssertFalse(hasToken)
    }

    func testCascadeCancelCancelsParentAndActiveDescendant() async throws {
        let agentA = makeTestAgent(name: "Agent A")
        let agentB = makeTestAgent(name: "Agent B")
        let capturedA = CaptureBox()
        let harness = await CoreHarness(
            agents: [agentA, agentB],
            behaviors: [agentB.id: .hang]
        )
        await harness.factory.setBehavior(
            delegateBehavior(targetAgentID: agentB.id, world: harness.world, capturedToken: capturedA),
            for: agentA.id
        )

        let task = Task {
            try await harness.invokeAgent.call(
                InvokeAgentCommand(caller: .external, targetAgentID: agentA.id, prompt: "ping")
            )
        }
        try await harness.waitUntil {
            let snapshots = await harness.coordinator.allSnapshots()
            return snapshots.contains { $0.path == [agentA.id, agentB.id] && $0.state == .prompting }
        }
        let rootSnapshots = await harness.coordinator.allSnapshots()
        let rootID = try XCTUnwrap(rootSnapshots.first { $0.path == [agentA.id] }?.id)

        await harness.coordinator.cancel(invocationID: rootID)

        try await harness.waitUntil {
            let snapshots = await harness.coordinator.allSnapshots()
            guard let root = snapshots.first(where: { $0.id == rootID }),
                  let child = snapshots.first(where: { $0.path == [agentA.id, agentB.id] }) else { return false }
            return root.state == .cancelled && child.state == .cancelled
        }
        let outcome = await task.result
        guard case .failure(let error) = outcome else {
            XCTFail("级联取消后调用应抛错")
            return
        }
        XCTAssertEqual((error as? GatewayError)?.code, .cancelled)

        let snapshotsAfter = await harness.coordinator.allSnapshots()
        let root = try XCTUnwrap(snapshotsAfter.first { $0.id == rootID })
        let child = try XCTUnwrap(snapshotsAfter.first { $0.path == [agentA.id, agentB.id] })
        XCTAssertEqual(root.error?.code, .cancelled)
        XCTAssertEqual(child.error?.code, .cancelled)
        XCTAssertNotNil(root.finishedAt)
        XCTAssertNotNil(child.finishedAt)
        XCTAssertNil(root.stopReason)
        let activeCount = await harness.coordinator.activeInvocationCount()
        XCTAssertEqual(activeCount, 0)
        let reserved = await harness.coordinator.reservedSlotCount()
        XCTAssertEqual(reserved, 0)

        // 父调用的短期 token 已撤销
        let tokenA = try XCTUnwrap(capturedA.get("a"))
        let resolved = await harness.vault.resolveToken(tokenA)
        XCTAssertNil(resolved)

        // 子会话收到 session/cancel 通知（取消流程）
        let sessions = await harness.factory.created
        let sessionB = try XCTUnwrap(sessions.first(where: { $0.config.id == agentB.id }))
        let cancelCalledB = await sessionB.cancelCalled
        XCTAssertTrue(cancelCalledB)
        let sessionA = try XCTUnwrap(sessions.first(where: { $0.config.id == agentA.id }))
        let cancelCalledA = await sessionA.cancelCalled
        XCTAssertTrue(cancelCalledA)

        // 事件中有两次 cancelled 终态
        let events = await harness.events()
        let cancelledIDs = events.compactMap { event -> String? in
            if case .invocationUpdated(let snap) = event.payload, snap.state == .cancelled { return snap.id }
            return nil
        }
        XCTAssertTrue(cancelledIDs.contains(rootID))
        XCTAssertTrue(cancelledIDs.contains(child.id))
    }

    // MARK: - 超时

    func testInvocationTimeoutFailsWithTimeoutAndRevokesToken() async throws {
        let agentA = makeTestAgent(name: "Agent A")
        let limits = GatewayLimits(invocationTimeout: .milliseconds(120), permissionTimeout: .seconds(2))
        let harness = await CoreHarness(agents: [agentA], behaviors: [agentA.id: .hang], limits: limits)
        let idBox = ValueBox<String>()
        do {
            _ = try await harness.invokeAgent.call(
                InvokeAgentCommand(caller: .external, targetAgentID: agentA.id, prompt: "ping"),
                onStarted: { id in idBox.set(id) }
            )
            XCTFail("应抛出 TIMEOUT")
        } catch let error as GatewayError {
            XCTAssertEqual(error.code, .timeout)
            XCTAssertTrue(error.message.contains("超时"))
        }
        let snapshots = await harness.coordinator.allSnapshots()
        let snapshot = try XCTUnwrap(snapshots.first)
        XCTAssertEqual(snapshot.state, .failed)
        XCTAssertEqual(snapshot.error?.code, .timeout)
        let activeCount = await harness.coordinator.activeInvocationCount()
        XCTAssertEqual(activeCount, 0)
        let reserved = await harness.coordinator.reservedSlotCount()
        XCTAssertEqual(reserved, 0)
        let invocationID = try XCTUnwrap(idBox.get())
        let record = await harness.vault.auditRecord(invocationID: invocationID)
        XCTAssertNotNil(record)
        XCTAssertNotNil(record?.revokedAt, "超时终态后短期 token 必须撤销")
        if let token = record?.token {
            let resolved = await harness.vault.resolveToken(token)
            XCTAssertNil(resolved)
        }
    }

    func testInvocationActivityResetsIdleTimeout() async throws {
        let agentA = makeTestAgent(name: "Agent A")
        // 总时长超过 invocationTimeout，但每 50ms 的进展都会刷新空闲计时
        let limits = GatewayLimits(invocationTimeout: .milliseconds(300), permissionTimeout: .seconds(2))
        let behavior: FakeBehavior = .custom { ctx in
            for index in 0..<8 {
                try await Task.sleep(for: .milliseconds(50))
                await ctx.sendUpdate(.textDelta("tick \(index)"))
            }
            return PromptOutcome(stopReason: "end_turn")
        }
        let harness = await CoreHarness(agents: [agentA], behaviors: [agentA.id: behavior], limits: limits)
        let result = try await harness.invokeAgent.call(
            InvokeAgentCommand(caller: .external, targetAgentID: agentA.id, prompt: "ping")
        )
        XCTAssertEqual(result.text, "tick 0tick 1tick 2tick 3tick 4tick 5tick 6tick 7")
        let snapshot = await harness.coordinator.snapshot(invocationID: result.invocationID)
        XCTAssertEqual(snapshot?.state, .completed)
    }

    // MARK: - 权限

    private func permissionBehavior(
        options: [PermissionOption] = [
            PermissionOption(optionId: "allow-once", name: "Allow once"),
            PermissionOption(optionId: "reject-once", name: "Reject once")
        ]
    ) -> FakeBehavior {
        .custom { ctx in
            let resolution = await ctx.requestPermission("读取 ~/Projects/demo/config.json", options)
            switch resolution {
            case .selected(let optionId):
                await ctx.sendUpdate(.textDelta("approved: \(optionId)"))
                return PromptOutcome(stopReason: "end_turn")
            case .cancelled:
                return PromptOutcome(stopReason: "cancelled")
            }
        }
    }

    func testPermissionSelectionResumesPromptAndCompletes() async throws {
        let agentA = makeTestAgent(name: "Agent A")
        let harness = await CoreHarness(agents: [agentA], behaviors: [agentA.id: permissionBehavior()])
        let task = Task {
            try await harness.invokeAgent.call(
                InvokeAgentCommand(caller: .external, targetAgentID: agentA.id, prompt: "ping")
            )
        }

        let requestBox = ValueBox<PermissionRequest>()
        try await harness.waitUntil {
            let events = await harness.events()
            if let found = events.compactMap({ event -> PermissionRequest? in
                if case .permissionRequested(let req) = event.payload { return req }
                return nil
            }).last {
                requestBox.set(found)
                return true
            }
            return false
        }
        let permissionRequest = try XCTUnwrap(requestBox.get())
        XCTAssertEqual(permissionRequest.toolCallTitle, "读取 ~/Projects/demo/config.json")
        XCTAssertEqual(permissionRequest.options.map(\.optionId), ["allow-once", "reject-once"])
        XCTAssertEqual(permissionRequest.options.map(\.name), ["Allow once", "Reject once"])

        let waitingSnapshots = await harness.coordinator.allSnapshots()
        let waiting = try XCTUnwrap(waitingSnapshots.first { $0.id == permissionRequest.invocationID })
        XCTAssertEqual(waiting.state, .waitingForPermission)
        XCTAssertEqual(waiting.path, [agentA.id])

        await harness.broker.resolve(permissionID: permissionRequest.id, resolution: .selected("allow-once"))
        let result = try await task.value
        XCTAssertEqual(result.text, "approved: allow-once")
        XCTAssertEqual(result.stopReason, "end_turn")

        let snapshot = await harness.coordinator.snapshot(invocationID: result.invocationID)
        XCTAssertEqual(snapshot?.state, .completed)

        let lastPermissionSession = await harness.factory.lastSession()
        let session = try XCTUnwrap(lastPermissionSession)
        let respond = await session.respondCalls[permissionRequest.id]
        XCTAssertEqual(respond, .selected("allow-once"))

        let events = await harness.events()
        let resolved = events.contains { event in
            if case .permissionResolved(let pid, let invID, let resolution) = event.payload {
                return pid == permissionRequest.id && invID == result.invocationID && resolution == .selected("allow-once")
            }
            return false
        }
        XCTAssertTrue(resolved)
        // 状态序列：prompting → waitingForPermission → prompting → completed
        let stateSequence = events.compactMap { event -> InvocationState? in
            if case .invocationUpdated(let snap) = event.payload, snap.id == result.invocationID { return snap.state }
            return nil
        }
        XCTAssertEqual(stateSequence, [.starting, .initializing, .creatingSession, .prompting, .waitingForPermission, .prompting, .completed])
    }

    func testPermissionTimeoutCancelsCallWithCancelledOutcome() async throws {
        let agentA = makeTestAgent(name: "Agent A")
        let limits = GatewayLimits(invocationTimeout: .seconds(5), permissionTimeout: .milliseconds(100))
        let harness = await CoreHarness(agents: [agentA], behaviors: [agentA.id: permissionBehavior()], limits: limits)
        do {
            _ = try await harness.invokeAgent.call(
                InvokeAgentCommand(caller: .external, targetAgentID: agentA.id, prompt: "ping")
            )
            XCTFail("权限超时应按取消处理")
        } catch let error as GatewayError {
            XCTAssertEqual(error.code, .cancelled)
            XCTAssertTrue(error.message.contains("权限等待超时"))
        }
        let snapshots = await harness.coordinator.allSnapshots()
        let snapshot = try XCTUnwrap(snapshots.first)
        XCTAssertEqual(snapshot.state, .cancelled)
        XCTAssertEqual(snapshot.error?.code, .cancelled)

        let events = await harness.events()
        let cancelledOutcome = events.contains { event in
            if case .permissionResolved(_, _, let resolution) = event.payload {
                return resolution == .cancelled
            }
            return false
        }
        XCTAssertTrue(cancelledOutcome)
        let lastTimeoutSession = await harness.factory.lastSession()
        let session = try XCTUnwrap(lastTimeoutSession)
        let respondValues = await session.respondCalls.values
        XCTAssertTrue(respondValues.contains { resolution in
            if case .cancelled = resolution { return true }
            return false
        }, "超时应向 Agent 回传 cancelled outcome")
    }

    // MARK: - 清除已完成与终态保留

    func testClearFinishedKeepsActiveRootTreeAndRemovesOnlyTerminalRootTrees() async throws {
        let agentA = makeTestAgent(name: "Agent A")
        let agentB = makeTestAgent(name: "Agent B")
        let capturedA = CaptureBox()
        let harness = await CoreHarness(agents: [agentA, agentB], behaviors: [agentB.id: .echo(prefix: "echo: ")])
        let world = harness.world
        await harness.factory.setBehavior(
            .custom { ctx in
                guard let (invokeAgent, vault) = world.get() else {
                    throw GatewayError(code: .agentError, message: "world not ready")
                }
                guard let server = ctx.mcpServers.first(where: { $0.name == "polygate" }),
                      let header = server.headers["Authorization"],
                      header.hasPrefix("Bearer "),
                      let caller = await vault.resolveToken(String(header.dropFirst("Bearer ".count))) else {
                    throw GatewayError(code: .unauthorized, message: "bad token")
                }
                if let token = mcpAuthorizationToken(from: ctx.mcpServers) { capturedA.set(token, for: "a") }
                let child = try await invokeAgent.call(
                    InvokeAgentCommand(caller: caller, targetAgentID: agentB.id, prompt: ctx.prompt)
                )
                let resolution = await ctx.requestPermission("继续执行？", [PermissionOption(optionId: "allow-once", name: "Allow once")])
                if case .cancelled = resolution {
                    return PromptOutcome(stopReason: "cancelled")
                }
                await ctx.sendUpdate(.textDelta("done: " + child.text))
                return PromptOutcome(stopReason: "end_turn")
            },
            for: agentA.id
        )

        let task = Task {
            try await harness.invokeAgent.call(
                InvokeAgentCommand(caller: .external, targetAgentID: agentA.id, prompt: "ping")
            )
        }
        try await harness.waitUntil {
            let events = await harness.events()
            return events.contains { if case .permissionRequested = $0.payload { return true } else { return false } }
        }

        // 活动根下的终态子调用应继续保留，clearFinished 不得删除
        let clearedWhileActive = await harness.coordinator.clearFinished()
        XCTAssertTrue(clearedWhileActive.isEmpty)
        let snapshotsWhileActive = await harness.coordinator.allSnapshots()
        XCTAssertTrue(snapshotsWhileActive.contains { $0.path == [agentA.id, agentB.id] && $0.state == .completed })
        XCTAssertTrue(snapshotsWhileActive.contains { $0.path == [agentA.id] && $0.state == .waitingForPermission })

        try await harness.resolvePermission(optionId: "allow-once")
        let result = try await task.value
        XCTAssertEqual(result.text, "done: echo: ping")

        let allTerminal = await harness.coordinator.allSnapshots()
        XCTAssertEqual(allTerminal.count, 2)
        let childID = try XCTUnwrap(allTerminal.first { $0.path == [agentA.id, agentB.id] }?.id)

        let cleared = await harness.coordinator.clearFinished()
        XCTAssertEqual(cleared, Set([result.invocationID, childID]))
        let remaining = await harness.coordinator.allSnapshots()
        XCTAssertTrue(remaining.isEmpty)
        let events = await harness.events()
        let clearedEvents = events.compactMap { event -> [String]? in
            if case .cleared(let ids) = event.payload { return ids }
            return nil
        }
        XCTAssertTrue(clearedEvents.contains { Set($0) == Set([result.invocationID, childID]) })
        let clearedAgain = await harness.coordinator.clearFinished()
        XCTAssertTrue(clearedAgain.isEmpty)
    }

    func testFinishedRootRetentionEvictsOldestWholeTreeBeyondLimit() async throws {
        let agentA = makeTestAgent(name: "Agent A")
        let limits = GatewayLimits(finishedRootLimit: 2)
        let harness = await CoreHarness(agents: [agentA], behaviors: [agentA.id: .echo(prefix: "echo: ")], limits: limits)
        var ids: [String] = []
        for index in 0..<3 {
            let result = try await harness.invokeAgent.call(
                InvokeAgentCommand(caller: .external, targetAgentID: agentA.id, prompt: "call-\(index)")
            )
            ids.append(result.invocationID)
        }
        let retained = await harness.coordinator.retainedInvocationIDs()
        XCTAssertEqual(retained, Set(ids.suffix(2)))
        XCTAssertFalse(retained.contains(ids[0]))
        let events = await harness.events()
        let evicted = events.compactMap { event -> [String]? in
            if case .cleared(let removed) = event.payload { return removed }
            return nil
        }
        XCTAssertEqual(evicted, [[ids[0]]])
    }

    // MARK: - 调用方任务取消（MCP 任务取消路径）

    func testCallerTaskCancellationCancelsInvocation() async throws {
        let agentA = makeTestAgent(name: "Agent A")
        let harness = await CoreHarness(agents: [agentA], behaviors: [agentA.id: .hang])
        let task = Task {
            try await harness.invokeAgent.call(
                InvokeAgentCommand(caller: .external, targetAgentID: agentA.id, prompt: "ping")
            )
        }
        try await harness.waitUntil {
            await harness.coordinator.activeInvocationCount() == 1
        }
        task.cancel()
        let outcome = await task.result
        guard case .failure(let error) = outcome else {
            XCTFail("取消后应抛错")
            return
        }
        XCTAssertEqual((error as? GatewayError)?.code, .cancelled)
        try await harness.waitUntil {
            await harness.coordinator.activeInvocationCount() == 0
        }
        let snapshots = await harness.coordinator.allSnapshots()
        XCTAssertEqual(snapshots.first?.state, .cancelled)
    }

    func testRuntimeSwitchPrecheckReportsBusyWithoutReservingSlot() async throws {
        let agentA = makeTestAgent(name: "Agent A")
        let harness = await CoreHarness(agents: [agentA], behaviors: [agentA.id: .echo(prefix: "")])
        _ = await harness.coordinator.beginRuntimeSwitch()

        let report = await harness.invokeAgent.precheck(InvokeAgentCommand(
            caller: .external,
            targetAgentID: agentA.id,
            prompt: "ping"
        ))
        XCTAssertFalse(report.ok)
        XCTAssertEqual(report.code, .busy)
        XCTAssertEqual(report.message, "运行时正在切换，请稍后重试")
        let concurrencyStep = try XCTUnwrap(report.steps.first { $0.key == "concurrency" })
        XCTAssertFalse(concurrencyStep.passed)
        XCTAssertEqual(concurrencyStep.code, .busy)
        XCTAssertEqual(concurrencyStep.detail, "运行时正在切换，请稍后重试")

        do {
            _ = try await harness.invokeAgent.call(InvokeAgentCommand(
                caller: .external,
                targetAgentID: agentA.id,
                prompt: "ping"
            ))
            XCTFail("运行时切换期间调用应以 busy 拒绝")
        } catch let error as GatewayError {
            XCTAssertEqual(error.code, .busy)
            XCTAssertEqual(error.message, "运行时正在切换，请稍后重试")
        }
        let reserved = await harness.coordinator.reservedSlotCount()
        let active = await harness.coordinator.activeInvocationCount()
        XCTAssertEqual(reserved, 0)
        XCTAssertEqual(active, 0)
        await harness.coordinator.endRuntimeSwitch()
    }
}
