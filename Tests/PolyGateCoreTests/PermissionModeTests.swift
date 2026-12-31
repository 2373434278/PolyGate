import Foundation
import XCTest
import PolyGateTestSupport
@testable import PolyGateCore
import PolyGateDomain

final class PermissionModeTests: XCTestCase {
    private func claudeAgent() -> AgentConfig {
        AgentConfig(
            name: "Claude Agent",
            command: "claude-agent-acp",
            arguments: [],
            environment: [:],
            enabled: true,
            libraryId: "acp-claude"
        )
    }

    private func command(for agent: AgentConfig) -> InvokeAgentCommand {
        InvokeAgentCommand(
            caller: .external,
            targetAgentID: agent.id,
            prompt: "ping",
            cwd: "/tmp"
        )
    }

    private func timelineTexts(_ events: [PipelineEvent]) -> [String] {
        events.compactMap { event -> String? in
            if case .timeline(let entry) = event.payload { return entry.text }
            return nil
        }
    }

    func testAgentDefaultApprovalModeSkipsModeSwitchBeforePrompt() async throws {
        let agent = AgentConfig(
            name: "Claude Agent",
            command: "claude-agent-acp",
            arguments: [],
            libraryId: "acp-claude",
            approvalMode: .agentDefault
        )
        let harness = await CoreHarness(
            agents: [agent],
            behaviors: [agent.id: .reply],
            supportsPermissionMode: true
        )

        let result = try await harness.invokeAgent.call(command(for: agent))

        let wrapperOpt = await harness.factory.configurableSession(forInvocation: result.invocationID)
        let wrapper = try XCTUnwrap(wrapperOpt)
        let calls = await wrapper.enableApprovalModeCalls
        XCTAssertTrue(calls.isEmpty, "agent-default 不应发送模式切换请求")

        let events = await harness.events()
        let timelines = timelineTexts(events)
        let modeIndex = try XCTUnwrap(timelines.firstIndex(of: "权限模式：沿用 Agent 默认（未切换）"), "\(timelines)")
        let promptIndex = try XCTUnwrap(timelines.firstIndex { $0.hasPrefix("session/prompt：") }, "\(timelines)")
        XCTAssertLessThan(modeIndex, promptIndex)

        let entries = events.compactMap { event -> TimelineEntry? in
            if case .timeline(let entry) = event.payload { return entry }
            return nil
        }
        XCTAssertEqual(entries.first(where: { $0.text == "权限模式：沿用 Agent 默认（未切换）" })?.isLocalizable, true)
        XCTAssertEqual(entries.first(where: { $0.text.hasPrefix("session/prompt：") })?.isLocalizable, false)
        XCTAssertEqual(entries.first(where: { $0.text.hasPrefix("调用创建：") })?.isLocalizable, false)
    }

    func testCustomApprovalModeSwitchesBeforePromptAndReportsCurrentMode() async throws {
        let agent = AgentConfig(
            name: "Claude Agent",
            command: "claude-agent-acp",
            arguments: [],
            libraryId: "acp-claude",
            approvalMode: .mode("acceptEdits")
        )
        let harness = await CoreHarness(
            agents: [agent],
            behaviors: [agent.id: .reply],
            supportsPermissionMode: true
        )

        let result = try await harness.invokeAgent.call(command(for: agent))

        let wrapperOpt = await harness.factory.configurableSession(forInvocation: result.invocationID)
        let wrapper = try XCTUnwrap(wrapperOpt)
        let calls = await wrapper.approvalModeCalls
        XCTAssertEqual(calls, [ApprovalModeCall(sessionID: "sess-\(result.invocationID)", selection: .mode("acceptEdits"))])

        let timelines = timelineTexts(await harness.events())
        let modeIndex = try XCTUnwrap(timelines.firstIndex(of: "权限模式：mode = acceptEdits（自定义）"), "\(timelines)")
        let promptIndex = try XCTUnwrap(timelines.firstIndex { $0.hasPrefix("session/prompt：") }, "\(timelines)")
        XCTAssertLessThan(modeIndex, promptIndex)

        let observed = await harness.coordinator.observedInfo(agentID: agent.id)
        XCTAssertEqual(observed?.currentMode, "acceptEdits")
        XCTAssertEqual(observed?.modeOptions?.first?.id, "acceptEdits")
    }

    func testCommandApprovalModeOverrideWinsOverAgentConfig() async throws {
        let agent = AgentConfig(
            name: "Claude Agent",
            command: "claude-agent-acp",
            arguments: [],
            libraryId: "acp-claude",
            approvalMode: .agentDefault
        )
        let harness = await CoreHarness(
            agents: [agent],
            behaviors: [agent.id: .reply],
            supportsPermissionMode: true
        )
        var overridden = command(for: agent)
        overridden.approvalMode = .manual

        let result = try await harness.invokeAgent.call(overridden)

        let wrapperOpt = await harness.factory.configurableSession(forInvocation: result.invocationID)
        let wrapper = try XCTUnwrap(wrapperOpt)
        let calls = await wrapper.approvalModeCalls
        XCTAssertEqual(calls, [ApprovalModeCall(sessionID: "sess-\(result.invocationID)", selection: .manual)])
        let timelines = timelineTexts(await harness.events())
        XCTAssertTrue(timelines.contains("权限模式：mode = default（手动审批）"), "\(timelines)")
    }

    func testCustomApprovalModeFailsBeforePromptWhenSessionLacksModeProtocol() async throws {
        let agent = AgentConfig(
            name: "Plain Agent",
            command: "/bin/echo",
            arguments: [],
            approvalMode: .mode("auto")
        )
        let harness = await CoreHarness(
            agents: [agent],
            behaviors: [agent.id: .reply],
            supportsPermissionMode: false
        )

        do {
            _ = try await harness.invokeAgent.call(command(for: agent))
            XCTFail("不支持模式切换时应中止调用")
        } catch let error as GatewayError {
            XCTAssertEqual(error.code, .permissionModeUnavailable)
            XCTAssertTrue(error.message.contains("目标 Agent 不支持切换审批模式：auto"), error.message)
        }

        let timelines = timelineTexts(await harness.events())
        XCTAssertFalse(timelines.contains { $0.hasPrefix("session/prompt：") }, "不应进入 prompt：\(timelines)")
    }

    func testUnexpectedNilAppliedApprovalModeFailsBeforePrompt() async throws {
        let cases: [(ApprovalMode, String)] = [
            (.manual, "目标 Agent 未返回手动权限审批模式"),
            (.mode("acceptEdits"), "切换审批模式失败：目标 Agent 未返回生效的模式")
        ]
        for (selection, expectedMessage) in cases {
            let agent = AgentConfig(
                name: "Claude Agent",
                command: "claude-agent-acp",
                arguments: [],
                libraryId: "acp-claude",
                approvalMode: selection
            )
            let harness = await CoreHarness(
                agents: [agent],
                behaviors: [agent.id: .reply],
                supportsPermissionMode: true,
                approvalModeReturnsNil: true
            )

            do {
                _ = try await harness.invokeAgent.call(command(for: agent))
                XCTFail("\(selection.rawValue)：applyApprovalMode 返回 nil 时应中止调用")
            } catch let error as GatewayError {
                XCTAssertEqual(error.code, .permissionModeUnavailable)
                XCTAssertEqual(error.message, expectedMessage)
            }

            let timelines = timelineTexts(await harness.events())
            XCTAssertFalse(
                timelines.contains { $0.hasPrefix("session/prompt：") || $0.contains("权限模式：mode =") },
                "\(selection.rawValue) 不应发布成功切换或进入 prompt：\(timelines)"
            )
        }
    }

    func testClaudeAgentEnablesManualApprovalModeBeforePromptAndReportsCurrentMode() async throws {
        let agent = claudeAgent()
        let harness = await CoreHarness(
            agents: [agent],
            behaviors: [agent.id: .reply],
            supportsPermissionMode: true
        )

        let result = try await harness.invokeAgent.call(command(for: agent))

        let wrapperOpt = await harness.factory.configurableSession(forInvocation: result.invocationID)
        let wrapper = try XCTUnwrap(wrapperOpt)
        let calls = await wrapper.enableApprovalModeCalls
        XCTAssertEqual(calls, ["sess-\(result.invocationID)"])

        let timelines = timelineTexts(await harness.events())
        let modeIndex = try XCTUnwrap(timelines.firstIndex(of: "权限模式：mode = default（手动审批）"), "时间线应包含权限模式记录：\(timelines)")
        let promptIndex = try XCTUnwrap(timelines.firstIndex { $0.hasPrefix("session/prompt：") }, "时间线应包含 prompt 记录：\(timelines)")
        XCTAssertLessThan(modeIndex, promptIndex)

        let observed = await harness.coordinator.observedInfo(agentID: agent.id)
        XCTAssertEqual(observed?.currentMode, "default")
    }

    func testClaudeAgentFailsBeforePromptWhenSessionLacksApprovalMode() async throws {
        let agent = claudeAgent()
        let harness = await CoreHarness(
            agents: [agent],
            behaviors: [agent.id: .reply],
            supportsPermissionMode: false
        )

        do {
            _ = try await harness.invokeAgent.call(command(for: agent))
            XCTFail("缺少手动审批模式时应在 prompt 前失败")
        } catch let error as GatewayError {
            XCTAssertEqual(error.code, .permissionModeUnavailable)
            XCTAssertTrue(error.message.contains("目标 Agent 不支持手动权限审批模式"), error.message)
        }

        let timelines = timelineTexts(await harness.events())
        XCTAssertFalse(timelines.contains { $0.hasPrefix("session/prompt：") }, "不应进入 prompt：\(timelines)")
    }

    func testClaudeAgentPropagatesApprovalModeFailureBeforePrompt() async throws {
        let agent = claudeAgent()
        let harness = await CoreHarness(
            agents: [agent],
            behaviors: [agent.id: .reply],
            supportsPermissionMode: true
        )
        await harness.factory.failNextApprovalMode(
            GatewayError(code: .permissionModeUnavailable, message: "模拟权限模式切换失败")
        )

        do {
            _ = try await harness.invokeAgent.call(command(for: agent))
            XCTFail("权限模式切换失败时应中止调用")
        } catch let error as GatewayError {
            XCTAssertEqual(error.code, .permissionModeUnavailable)
            XCTAssertEqual(error.message, "模拟权限模式切换失败")
        }

        let timelines = timelineTexts(await harness.events())
        XCTAssertFalse(timelines.contains { $0.hasPrefix("session/prompt：") }, "不应进入 prompt：\(timelines)")
    }

    func testApprovalModeNonPermissionErrorMapsToPermissionModeUnavailable() async throws {
        for code in [GatewayErrorCode.targetExited, .protocolError] {
            let agent = claudeAgent()
            let harness = await CoreHarness(
                agents: [agent],
                behaviors: [agent.id: .reply],
                supportsPermissionMode: true
            )
            await harness.factory.failNextApprovalMode(
                GatewayError(
                    code: code,
                    message: "模拟模式切换失败-\(code.rawValue)",
                    stderrTail: "模拟 stderr"
                )
            )

            do {
                _ = try await harness.invokeAgent.call(command(for: agent))
                XCTFail("权限模式切换传输失败时应中止调用")
            } catch let error as GatewayError {
                XCTAssertEqual(error.code, .permissionModeUnavailable)
                XCTAssertTrue(error.message.contains("模拟模式切换失败-\(code.rawValue)"), error.message)
                XCTAssertEqual(error.stderrTail, "模拟 stderr")
            }

            let timelines = timelineTexts(await harness.events())
            XCTAssertFalse(timelines.contains { $0.hasPrefix("session/prompt：") }, "不应进入 prompt：\(timelines)")
        }
    }

    func testPolicySupportedGeminiAgentEnablesManualApprovalModeBeforePrompt() async throws {
        let agent = AgentConfig(
            name: "Gemini Agent",
            command: "gemini",
            arguments: ["--acp"],
            environment: [:],
            enabled: true,
            libraryId: "acp-gemini"
        )
        let harness = await CoreHarness(
            agents: [agent],
            behaviors: [agent.id: .reply],
            supportsPermissionMode: true
        )

        let result = try await harness.invokeAgent.call(command(for: agent))

        let wrapperOpt = await harness.factory.configurableSession(forInvocation: result.invocationID)
        let wrapper = try XCTUnwrap(wrapperOpt)
        let calls = await wrapper.enableApprovalModeCalls
        XCTAssertEqual(calls, ["sess-\(result.invocationID)"])

        let timelines = timelineTexts(await harness.events())
        let modeIndex = try XCTUnwrap(timelines.firstIndex(of: "权限模式：mode = default（手动审批）"), "\(timelines)")
        let promptIndex = try XCTUnwrap(timelines.firstIndex { $0.hasPrefix("session/prompt：") }, "\(timelines)")
        XCTAssertLessThan(modeIndex, promptIndex)
    }

    func testPolicyUnsupportedAgentSkipsManualApprovalMode() async throws {
        let agent = AgentConfig(
            name: "OpenCode Agent",
            command: "opencode",
            arguments: ["acp"],
            environment: [:],
            enabled: true,
            libraryId: "acp-opencode"
        )
        let harness = await CoreHarness(
            agents: [agent],
            behaviors: [agent.id: .reply],
            supportsPermissionMode: true
        )

        let result = try await harness.invokeAgent.call(command(for: agent))

        let wrapperOpt = await harness.factory.configurableSession(forInvocation: result.invocationID)
        let wrapper = try XCTUnwrap(wrapperOpt)
        let calls = await wrapper.enableApprovalModeCalls
        XCTAssertTrue(calls.isEmpty)

        let timelines = timelineTexts(await harness.events())
        XCTAssertFalse(timelines.contains { $0.hasPrefix("权限模式：") }, "不支持的 Agent 不应产生权限模式时间线：\(timelines)")
    }

    func testNonClaudeAgentSkipsManualApprovalMode() async throws {
        let agent = makeTestAgent(name: "Plain Agent")
        let harness = await CoreHarness(
            agents: [agent],
            behaviors: [agent.id: .reply],
            supportsPermissionMode: true
        )

        let result = try await harness.invokeAgent.call(command(for: agent))

        let wrapperOpt = await harness.factory.configurableSession(forInvocation: result.invocationID)
        let wrapper = try XCTUnwrap(wrapperOpt)
        let calls = await wrapper.enableApprovalModeCalls
        XCTAssertTrue(calls.isEmpty)

        let timelines = timelineTexts(await harness.events())
        XCTAssertFalse(timelines.contains { $0.hasPrefix("权限模式：") }, "普通 Agent 不应产生权限模式时间线：\(timelines)")
    }
}
