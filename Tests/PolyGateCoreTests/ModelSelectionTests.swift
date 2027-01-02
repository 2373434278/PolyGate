import Foundation
import XCTest
import PolyGateTestSupport
@testable import PolyGateCore
import PolyGateDomain

final class ModelSelectionTests: XCTestCase {
    // MARK: - 预检

    func testPrecheckStepZeroDetailShowsNormalizedModelOrUnreported() async throws {
        let agent = makeTestAgent(name: "Model Agent")
        let harness = await CoreHarness(agents: [agent], behaviors: [agent.id: .reply])

        let withModel = await harness.invokeAgent.precheck(InvokeAgentCommand(
            caller: .external,
            targetAgentID: agent.id,
            prompt: "ping",
            cwd: "/tmp",
            model: "  gpt-5  "
        ))
        XCTAssertTrue(withModel.ok)
        XCTAssertEqual(withModel.steps[0].detail, "「Model Agent」已启用 · 模型 gpt-5 · prompt 4 B")

        let noModel = await harness.invokeAgent.precheck(InvokeAgentCommand(
            caller: .external,
            targetAgentID: agent.id,
            prompt: "ping",
            cwd: "/tmp"
        ))
        XCTAssertEqual(noModel.steps[0].detail, "「Model Agent」已启用 · 模型 未上报 · prompt 4 B")

        let blankModel = await harness.invokeAgent.precheck(InvokeAgentCommand(
            caller: .external,
            targetAgentID: agent.id,
            prompt: "ping",
            cwd: "/tmp",
            model: "   "
        ))
        XCTAssertEqual(blankModel.steps[0].detail, "「Model Agent」已启用 · 模型 未上报 · prompt 4 B")
    }

    // MARK: - 调用时指定 / 默认模型

    func testExplicitModelCallsSetSessionModelAndPublishesModelTimeline() async throws {
        let agent = makeTestAgent(name: "Model Agent")
        let harness = await CoreHarness(
            agents: [agent],
            behaviors: [agent.id: .reply],
            supportsModelConfig: true
        )
        let result = try await harness.invokeAgent.call(InvokeAgentCommand(
            caller: .external,
            targetAgentID: agent.id,
            prompt: "ping",
            cwd: "/tmp",
            model: "  gpt-5  "
        ))

        let wrapperOpt = await harness.factory.configurableSession(forInvocation: result.invocationID)
        let wrapper = try XCTUnwrap(wrapperOpt)
        let calls = await wrapper.setModelCalls
        XCTAssertEqual(calls, [SetModelCall(sessionID: "sess-\(result.invocationID)", modelID: "gpt-5")])

        let events = await harness.events()
        let timelines = events.compactMap { event -> TimelineEntry? in
            if case .timeline(let entry) = event.payload { return entry }
            return nil
        }
        let sessionEntry = try XCTUnwrap(timelines.first { entry in
            entry.kind == .lifecycle
                && entry.text.hasPrefix("session/new：cwd \(URL(fileURLWithPath: "/tmp").resolvingSymlinksInPath().path)，")
                && entry.text.hasSuffix("，model gpt-5")
        })
        XCTAssertFalse(sessionEntry.isLocalizable)
        let modelEntry = try XCTUnwrap(timelines.first { entry in
            entry.kind == .lifecycle
                && entry.text == "session/new：携带模型配置 model = gpt-5（外部调用方 切换）"
        })
        XCTAssertTrue(modelEntry.isLocalizable)
        let startupEntry = try XCTUnwrap(timelines.first { $0.text.hasPrefix("启动子进程：") })
        XCTAssertFalse(startupEntry.isLocalizable)

        let latestSnapshot = events.compactMap { event -> InvocationSnapshot? in
            if case .invocationUpdated(let snapshot) = event.payload { return snapshot }
            return nil
        }.last
        XCTAssertEqual(latestSnapshot?.model, "gpt-5")
        XCTAssertEqual(latestSnapshot?.modelExplicit, true)
        let observed = await harness.coordinator.observedInfo(agentID: agent.id)
        XCTAssertEqual(observed?.currentModel, "gpt-5")
    }

    func testExplicitModelFailsWhenSessionNotConfigurable() async throws {
        let agent = makeTestAgent(name: "Model Agent")
        let harness = await CoreHarness(agents: [agent], behaviors: [agent.id: .reply])
        do {
            _ = try await harness.invokeAgent.call(InvokeAgentCommand(
                caller: .external,
                targetAgentID: agent.id,
                prompt: "ping",
                cwd: "/tmp",
                model: "gpt-5"
            ))
            XCTFail("应因目标 Agent 不支持切换模型而失败")
        } catch let error as GatewayError {
            XCTAssertEqual(error.code, .modelUnavailable)
            XCTAssertTrue(error.message.contains("目标 Agent 不支持切换模型：gpt-5"))
        }
    }

    func testDefaultModelFollowsObservedCurrentModel() async throws {
        let agent = makeTestAgent(name: "Model Agent")
        let behavior = FakeBehavior.custom { ctx in
            await ctx.sendUpdate(.observed(AgentObservedInfo(
                currentModel: "default-a",
                models: ["default-a", "default-b"]
            )))
            return PromptOutcome(stopReason: "end_turn")
        }
        let harness = await CoreHarness(agents: [agent], behaviors: [agent.id: behavior])
        let result = try await harness.invokeAgent.call(InvokeAgentCommand(
            caller: .external,
            targetAgentID: agent.id,
            prompt: "ping",
            cwd: "/tmp",
            model: "   "
        ))

        let events = await harness.events()
        let timelines = events.compactMap { event -> TimelineEntry? in
            if case .timeline(let entry) = event.payload { return entry }
            return nil
        }
        XCTAssertTrue(timelines.contains { entry in
            entry.kind == .lifecycle && entry.text == "session/new：Agent 默认模型 model = default-a"
        })
        let modelSnapshots = events.compactMap { event -> InvocationSnapshot? in
            if case .invocationUpdated(let snapshot) = event.payload, snapshot.model != nil {
                return snapshot
            }
            return nil
        }
        XCTAssertTrue(modelSnapshots.contains { $0.model == "default-a" && $0.modelExplicit == false })

        let observed = await harness.coordinator.observedInfo(agentID: agent.id)
        XCTAssertEqual(observed?.currentModel, "default-a")
        XCTAssertEqual(observed?.models, ["default-a", "default-b"])

        let finished = await harness.coordinator.snapshot(invocationID: result.invocationID)
        XCTAssertEqual(finished?.model, "default-a")
        XCTAssertEqual(finished?.modelExplicit, false)
    }

    // MARK: - 调用中切换模型

    func testSwitchModelUpdatesSnapshotPublishesTimelineAndSessionConfig() async throws {
        let agent = makeTestAgent(name: "Model Agent")
        let harness = await CoreHarness(
            agents: [agent],
            behaviors: [agent.id: .hang],
            supportsModelConfig: true
        )
        let idBox = ValueBox<String>()
        let running = Task {
            try await harness.invokeAgent.call(
                InvokeAgentCommand(
                    caller: .external,
                    targetAgentID: agent.id,
                    prompt: "hang",
                    cwd: "/tmp",
                    model: "model-a"
                ),
                onStarted: { id in idBox.set(id) }
            )
        }
        try await harness.waitUntil { idBox.get() != nil }
        let invocationID = try XCTUnwrap(idBox.get())
        try await harness.waitUntil {
            guard let wrapper = await harness.factory.configurableSession(forInvocation: invocationID) else {
                return false
            }
            return await wrapper.setModelCalls.count == 1
        }

        let unchanged = try await harness.coordinator.switchModel(invocationID: invocationID, modelID: "  model-a  ")
        XCTAssertEqual(unchanged.model, "model-a")
        XCTAssertEqual(unchanged.modelExplicit, true)

        let switched = try await harness.coordinator.switchModel(invocationID: invocationID, modelID: "  model-b  ")
        XCTAssertEqual(switched.model, "model-b")
        XCTAssertEqual(switched.modelExplicit, true)

        let wrapperOpt = await harness.factory.configurableSession(forInvocation: invocationID)
        let wrapper = try XCTUnwrap(wrapperOpt)
        let calls = await wrapper.setModelCalls
        XCTAssertEqual(calls, [
            SetModelCall(sessionID: "sess-\(invocationID)", modelID: "model-a"),
            SetModelCall(sessionID: "sess-\(invocationID)", modelID: "model-b")
        ])

        let events = await harness.events()
        let timelines = events.compactMap { event -> TimelineEntry? in
            if case .timeline(let entry) = event.payload { return entry }
            return nil
        }
        let modelEntries = timelines.filter { $0.kind == .model }
        XCTAssertEqual(modelEntries.count, 1)
        XCTAssertEqual(
            modelEntries.first?.text,
            "调用方「外部调用方」切换模型：model-a → model-b（session/set_config_option · 仅本次调用生效）"
        )
        let published = events.compactMap { event -> InvocationSnapshot? in
            if case .invocationUpdated(let snapshot) = event.payload,
               snapshot.id == invocationID,
               snapshot.model == "model-b" {
                return snapshot
            }
            return nil
        }
        XCTAssertFalse(published.isEmpty)

        await harness.coordinator.cancel(invocationID: invocationID)
        _ = await running.result
    }

    func testSwitchModelGuardsAndErrors() async throws {
        let agent = makeTestAgent(name: "Model Agent")

        // 未知调用 id
        let unknownHarness = await CoreHarness(
            agents: [agent],
            behaviors: [agent.id: .reply],
            supportsModelConfig: true
        )
        do {
            _ = try await unknownHarness.coordinator.switchModel(invocationID: "missing", modelID: "m2")
            XCTFail("未知调用应报错")
        } catch let error as GatewayError {
            XCTAssertEqual(error.code, .invalidArgument)
            XCTAssertEqual(error.message, "调用已结束，模型不可再切换")
        }

        // 终态调用不可切换
        let done = try await unknownHarness.invokeAgent.call(InvokeAgentCommand(
            caller: .external,
            targetAgentID: agent.id,
            prompt: "ping",
            cwd: "/tmp",
            model: "m1"
        ))
        do {
            _ = try await unknownHarness.coordinator.switchModel(invocationID: done.invocationID, modelID: "m2")
            XCTFail("终态调用应报错")
        } catch let error as GatewayError {
            XCTAssertEqual(error.code, .invalidArgument)
            XCTAssertEqual(error.message, "调用已结束，模型不可再切换")
        }

        // 会话尚未创建
        let pendingHarness = await CoreHarness(
            agents: [agent],
            behaviors: [agent.id: .reply],
            supportsModelConfig: true
        )
        await pendingHarness.factory.holdNextNewSession()
        let pendingID = ValueBox<String>()
        let pending = Task {
            try await pendingHarness.invokeAgent.call(
                InvokeAgentCommand(
                    caller: .external,
                    targetAgentID: agent.id,
                    prompt: "ping",
                    cwd: "/tmp",
                    model: "m1"
                ),
                onStarted: { id in pendingID.set(id) }
            )
        }
        try await pendingHarness.waitUntil { pendingID.get() != nil }
        let pendingInvocationID = try XCTUnwrap(pendingID.get())
        try await pendingHarness.waitUntil {
            guard let wrapper = await pendingHarness.factory.configurableSession(forInvocation: pendingInvocationID) else {
                return false
            }
            return await wrapper.isWaitingForNewSession
        }
        do {
            _ = try await pendingHarness.coordinator.switchModel(invocationID: pendingInvocationID, modelID: "m2")
            XCTFail("会话未创建时切换应报错")
        } catch let error as GatewayError {
            XCTAssertEqual(error.code, .modelUnavailable)
            XCTAssertEqual(error.message, "会话尚未创建，暂不可切换模型")
        }
        let pendingWrapperOpt = await pendingHarness.factory.configurableSession(forInvocation: pendingInvocationID)
        let pendingWrapper = try XCTUnwrap(pendingWrapperOpt)
        await pendingWrapper.releaseNewSession()
        _ = try await pending.result

        // 目标会话不支持模型切换
        let plainHarness = await CoreHarness(agents: [agent], behaviors: [agent.id: .hang])
        let plainID = ValueBox<String>()
        let plainRunning = Task {
            try await plainHarness.invokeAgent.call(
                InvokeAgentCommand(caller: .external, targetAgentID: agent.id, prompt: "hang", cwd: "/tmp"),
                onStarted: { id in plainID.set(id) }
            )
        }
        try await plainHarness.waitUntil { plainID.get() != nil }
        let plainInvocationID = try XCTUnwrap(plainID.get())
        try await plainHarness.waitUntil {
            let events = await plainHarness.events()
            return events.contains { event in
                if case .timeline(let entry) = event.payload {
                    return entry.text.hasPrefix("session/prompt：")
                }
                return false
            }
        }
        do {
            _ = try await plainHarness.coordinator.switchModel(invocationID: plainInvocationID, modelID: "m2")
            XCTFail("不支持模型切换的会话应报错")
        } catch let error as GatewayError {
            XCTAssertEqual(error.code, .modelUnavailable)
            XCTAssertEqual(error.message, "目标 Agent 不支持切换模型：m2")
        }
        await plainHarness.coordinator.cancel(invocationID: plainInvocationID)
        _ = await plainRunning.result
    }

    // MARK: - 模型探测（加载可选模型）

    func testProbeAgentObservationLoadsModelsMergesCacheAndPublishesEvent() async throws {
        let agent = makeTestAgent(name: "Probe Agent")
        let harness = await CoreHarness(
            agents: [agent],
            behaviors: [agent.id: .reply],
            supportsModelConfig: true
        )

        let result = await harness.coordinator.probeAgentObservation(agentID: agent.id, cwd: "/tmp")
        let info = try result.get()
        XCTAssertEqual(info.currentModel, "probed-model")
        XCTAssertEqual(info.modelOptions?.map(\.id), ["probed-model", "probed-alt"])
        XCTAssertEqual(info.modelOptions?.first?.contextLimit, 200_000)

        let cached = await harness.coordinator.observedInfo(agentID: agent.id)
        XCTAssertEqual(cached?.currentModel, "probed-model")
        XCTAssertEqual(cached?.modelOptions?.map(\.id), ["probed-model", "probed-alt"])

        let events = await harness.events()
        let observed = events.compactMap { event -> (String, AgentObservedInfo)? in
            if case .agentObserved(let agentID, let info) = event.payload { return (agentID, info) }
            return nil
        }
        XCTAssertEqual(observed.last?.0, agent.id)
        XCTAssertEqual(observed.last?.1.currentModel, "probed-model")
    }

    func testProbeAgentObservationRejectsMissingAndDisabledAgents() async throws {
        let enabled = makeTestAgent(name: "Enabled Agent")
        let disabled = makeTestAgent(name: "Disabled Agent", enabled: false)
        let harness = await CoreHarness(
            agents: [enabled, disabled],
            behaviors: [:],
            supportsModelConfig: true
        )

        switch await harness.coordinator.probeAgentObservation(agentID: "missing", cwd: "/tmp") {
        case .failure(let error):
            XCTAssertEqual(error.code, .agentNotFound)
            XCTAssertEqual(error.message, "未找到 Agent：missing")
        case .success:
            XCTFail("未知 Agent 探测应失败")
        }

        switch await harness.coordinator.probeAgentObservation(agentID: disabled.id, cwd: "/tmp") {
        case .failure(let error):
            XCTAssertEqual(error.code, .agentDisabled)
            XCTAssertEqual(error.message, "Agent 已停用：Disabled Agent")
        case .success:
            XCTFail("停用 Agent 探测应失败")
        }
    }

    func testProbeAgentObservationTimeoutForceKillsAndReportsTimeout() async throws {
        let agent = makeTestAgent(name: "Slow Probe")
        let harness = await CoreHarness(
            agents: [agent],
            behaviors: [agent.id: .reply],
            supportsModelConfig: true
        )
        await harness.factory.setProbeHangs(true)

        let start = ContinuousClock.now
        let result = await harness.coordinator.probeAgentObservation(
            agentID: agent.id,
            cwd: "/tmp",
            timeout: .milliseconds(80)
        )
        let elapsed = ContinuousClock.now - start

        switch result {
        case .failure(let error):
            XCTAssertEqual(error.code, .timeout)
            XCTAssertTrue(error.message.hasPrefix("探测模型超时（"))
        case .success:
            XCTFail("探测挂起应超时")
        }
        XCTAssertLessThan(elapsed, .seconds(2))

        let probeInvocationIDs = await harness.factory.sessionsByInvocation.keys.filter { $0.hasPrefix("probe-") }
        XCTAssertEqual(probeInvocationIDs.count, 1)
        let invocationID = try XCTUnwrap(probeInvocationIDs.first)
        let sessionOpt = await harness.factory.session(forInvocation: invocationID)
        let session = try XCTUnwrap(sessionOpt)
        let forceKilled = await session.forceKillCalled
        XCTAssertTrue(forceKilled)

        let cached = await harness.coordinator.observedInfo(agentID: agent.id)
        XCTAssertNil(cached)
    }

    func testProbeAgentObservationPropagatesFailureAsAgentError() async throws {
        let agent = makeTestAgent(name: "Failing Probe")
        let harness = await CoreHarness(
            agents: [agent],
            behaviors: [agent.id: .reply],
            supportsModelConfig: true
        )
        await harness.factory.setNextProbeResult(.failure(
            GatewayError(code: .protocolError, message: "session/new 失败：boom")
        ))

        switch await harness.coordinator.probeAgentObservation(agentID: agent.id, cwd: "/tmp") {
        case .failure(let error):
            XCTAssertEqual(error.code, .protocolError)
            XCTAssertEqual(error.message, "session/new 失败：boom")
        case .success:
            XCTFail("探测失败应返回错误")
        }
    }

    func testProbeAgentObservationCancellationForceKillsAndReportsCancelled() async throws {
        let agent = makeTestAgent(name: "Cancelled Probe")
        let harness = await CoreHarness(
            agents: [agent],
            behaviors: [agent.id: .reply],
            supportsModelConfig: true
        )
        await harness.factory.setProbeHangs(true)

        let probeTask = Task {
            await harness.coordinator.probeAgentObservation(
                agentID: agent.id,
                cwd: "/tmp",
                timeout: .seconds(60)
            )
        }
        try await harness.waitUntil {
            let ids = await harness.factory.sessionsByInvocation.keys
            return ids.contains { $0.hasPrefix("probe-") }
        }
        let probeInvocationIDs = await harness.factory.sessionsByInvocation.keys.filter { $0.hasPrefix("probe-") }
        let probeInvocationID = try XCTUnwrap(probeInvocationIDs.first)
        probeTask.cancel()
        let outcome = await probeTask.value

        switch outcome {
        case .failure(let error):
            XCTAssertEqual(error.code, .cancelled)
            XCTAssertEqual(error.message, "探测已取消")
        case .success:
            XCTFail("取消的探测不应成功")
        }
        let sessionOpt = await harness.factory.session(forInvocation: probeInvocationID)
        let session = try XCTUnwrap(sessionOpt)
        let forceKilled = await session.forceKillCalled
        XCTAssertTrue(forceKilled)
        let cached = await harness.coordinator.observedInfo(agentID: agent.id)
        XCTAssertNil(cached)
    }

    func testSwitchingToSameObservedModelMarksExplicitAndBlocksLaterObservedOverride() async throws {
        let agent = makeTestAgent(name: "Model Agent")
        let harness = await CoreHarness(
            agents: [agent],
            behaviors: [agent.id: .hang],
            supportsModelConfig: true
        )
        let idBox = ValueBox<String>()
        let running = Task {
            try await harness.invokeAgent.call(
                InvokeAgentCommand(
                    caller: .external,
                    targetAgentID: agent.id,
                    prompt: "hang",
                    cwd: "/tmp"
                ),
                onStarted: { id in idBox.set(id) }
            )
        }
        try await harness.waitUntil { idBox.get() != nil }
        let invocationID = try XCTUnwrap(idBox.get())
        try await harness.waitUntil {
            let events = await harness.events()
            return events.contains { event in
                if case .timeline(let entry) = event.payload {
                    return entry.text.hasPrefix("session/prompt：")
                }
                return false
            }
        }
        let sessionOpt = await harness.factory.session(forInvocation: invocationID)
        let session = try XCTUnwrap(sessionOpt)

        await session.sendUpdate(.observed(AgentObservedInfo(
            currentModel: "default-a",
            models: ["default-a", "default-b"]
        )))
        try await harness.waitUntil {
            let events = await harness.events()
            let hasTimeline = events.contains { event in
                if case .timeline(let entry) = event.payload {
                    return entry.text == "session/new：Agent 默认模型 model = default-a"
                }
                return false
            }
            let snapshot = await harness.coordinator.snapshot(invocationID: invocationID)
            return hasTimeline && snapshot?.model == "default-a" && snapshot?.modelExplicit == false
        }

        let switched = try await harness.coordinator.switchModel(invocationID: invocationID, modelID: "default-a")
        XCTAssertEqual(switched.model, "default-a")
        XCTAssertTrue(switched.modelExplicit, "显式选择与当前默认模型相同的模型也必须记录为显式决定")

        await session.sendUpdate(.observed(AgentObservedInfo(
            currentModel: "default-b",
            models: ["default-a", "default-b"]
        )))
        // 后续通知充当顺序屏障：事件按顺序处理，收到该条时间线时前面的 observed 更新已处理完。
        await session.sendUpdate(.notice(severity: "info", title: "sync", detail: nil))
        try await harness.waitUntil {
            let events = await harness.events()
            return events.contains { event in
                if case .timeline(let entry) = event.payload {
                    return entry.text == "notice（info）：sync"
                }
                return false
            }
        }
        let afterObserved = await harness.coordinator.snapshot(invocationID: invocationID)
        XCTAssertEqual(afterObserved?.model, "default-a", "显式选择后，后续观测到的默认模型不得覆盖当前模型")
        XCTAssertEqual(afterObserved?.modelExplicit, true)

        let wrapperOpt = await harness.factory.configurableSession(forInvocation: invocationID)
        let wrapper = try XCTUnwrap(wrapperOpt)
        let setModelCalls = await wrapper.setModelCalls
        XCTAssertTrue(setModelCalls.isEmpty, "同模型切换不应再次向会话发送 setSessionModel")

        await harness.coordinator.cancel(invocationID: invocationID)
        _ = await running.result
    }
}
