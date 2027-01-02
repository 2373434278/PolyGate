import Foundation
import XCTest
@testable import PolyGateAdapters
@testable import PolyGateCore
import PolyGateDomain
import PolyGateTestSupport

private actor EventCollector {
    private var collected: [AgentSessionEvent] = []

    func add(_ event: AgentSessionEvent) {
        collected.append(event)
    }

    func snapshot() -> [AgentSessionEvent] {
        collected
    }

    func text() -> String {
        collected.compactMap { event -> String? in
            if case .update(.textDelta(let text)) = event { return text }
            return nil
        }.joined()
    }
}

/// 使用系统命令验证 stdio 传输、错误分类与取消；真实 ACP Agent（claude-agent-acp）
/// 集成用例默认跳过，仅在设置 `POLYGATE_RUN_REAL_AGENT_TESTS=1` 时运行。
final class ACPTransportTests: XCTestCase {
    private func makeFactory(limits: GatewayLimits = GatewayLimits(invocationTimeout: .seconds(120))) -> ACPAgentSessionFactory {
        ACPAgentSessionFactory(limits: limits, loginPath: LoginShellPath.resolve())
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
        _ condition: @Sendable () async -> Bool
    ) async throws {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while ContinuousClock.now < deadline {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(15))
        }
        XCTFail("等待条件超时")
    }

    // MARK: - 登录 shell PATH

    func testLoginShellPathResolvesOrFallsBackToKnownFormat() {
        let path = LoginShellPath.resolve()
        XCTAssertFalse(path.isEmpty)
        XCTAssertFalse(path.contains("\n"), "PATH 不应包含换行")
        XCTAssertFalse(path.contains(LoginShellPath.marker), "PATH 不应包含标记")
        XCTAssertEqual(LoginShellPath.fallback, "/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin:/usr/local/bin")
    }

    // MARK: - 错误路径（系统命令，非自建假 Agent）

    func testMissingCommandMapsToTargetExited() async throws {
        let factory = makeFactory()
        let config = AgentConfig(
            name: "Missing",
            command: "/no/such/agent-cli",
            arguments: [],
            environment: [:],
            enabled: true
        )
        let session = try await factory.makeSession(config: config, cwd: NSTemporaryDirectory(), invocationID: "inv-missing")
        do {
            _ = try await session.initialize()
            XCTFail("不存在的命令应失败")
        } catch let error as GatewayError {
            XCTAssertEqual(error.code, .targetExited)
            XCTAssertFalse(error.message.isEmpty)
        }
        await session.shutdown()
    }

    func testNonJSONOutputMapsToProtocolError() async throws {
        let factory = makeFactory()
        let config = AgentConfig(
            name: "Echo",
            command: "/bin/echo",
            arguments: ["this is definitely not json"],
            environment: [:],
            enabled: true
        )
        let session = try await factory.makeSession(config: config, cwd: NSTemporaryDirectory(), invocationID: "inv-nonjson")
        do {
            _ = try await session.initialize()
            XCTFail("非 JSON 输出应失败")
        } catch let error as GatewayError {
            XCTAssertEqual(error.code, .protocolError)
        }
        await session.shutdown()
    }

    func testResponseWithoutTrailingNewlineStillParsedAtEOF() async throws {
        let factory = makeFactory()
        let response = #"{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":1,"agentCapabilities":{}}}"#
        let script = "IFS= read -r line; printf '%s' '\(response)'"
        let config = AgentConfig(
            name: "NoNewlineEcho",
            command: "/bin/sh",
            arguments: ["-c", script],
            environment: [:],
            enabled: true
        )
        let session = try await withTimeout(seconds: 10) {
            let session = try await factory.makeSession(config: config, cwd: NSTemporaryDirectory(), invocationID: "inv-no-newline")
            _ = try await session.initialize()
            return session
        }
        await session.shutdown()
    }

    func testOversizedLineWithoutNewlineMapsToProtocolError() async throws {
        let factory = makeFactory()
        // 5 MB NUL 字节且没有换行：超过 4 MiB 单行上限
        let config = AgentConfig(
            name: "HugeLine",
            command: "/usr/bin/head",
            arguments: ["-c", "5000000", "/dev/zero"],
            environment: [:],
            enabled: true
        )
        let session = try await factory.makeSession(config: config, cwd: NSTemporaryDirectory(), invocationID: "inv-huge")
        do {
            _ = try await session.initialize()
            XCTFail("超长无换行输出应失败")
        } catch let error as GatewayError {
            XCTAssertEqual(error.code, .protocolError)
            XCTAssertTrue(error.message.contains("超过"), error.message)
        }
        await session.shutdown()
    }

    func testClosedStdinWriteFailureFinishesEventsWithoutWaitingForExit() async throws {
        let marker = NSTemporaryDirectory() + "/polygate-stdin-closed-\(UUID().uuidString)"
        let factory = makeFactory()
        let config = AgentConfig(
            name: "Closed Stdin",
            command: "/bin/sh",
            arguments: ["-c", "exec 0<&-; : > '\(marker)'; exec /bin/sleep 30"],
            environment: [:],
            enabled: true
        )
        let session = try await factory.makeSession(
            config: config,
            cwd: NSTemporaryDirectory(),
            invocationID: "inv-closed-stdin"
        )
        let reader = Task {
            for await _ in session.events {}
        }
        defer {
            reader.cancel()
            Task { await session.forceKill() }
            try? FileManager.default.removeItem(atPath: marker)
        }
        try await waitUntil(timeout: .seconds(3)) {
            FileManager.default.fileExists(atPath: marker)
        }
        do {
            _ = try await withTimeout(seconds: 2) {
                try await session.initialize()
            }
            XCTFail("stdin 已关闭时应写入失败")
        } catch let error as GatewayError {
            XCTAssertEqual(error.code, .targetExited)
            XCTAssertTrue(error.message.contains("标准输入"), error.message)
        }
        _ = try await withTimeout(seconds: 1) {
            await reader.value
        }
        await session.forceKill()
    }

    // MARK: - 真实 ACP Agent

    func testRealAgentEchoStreamsTextAndCompletes() async throws {
        guard let agentPath = findRealAgentExecutable() else {
            throw XCTSkip("真实 Agent 集成测试已跳过：安装 claude-agent-acp 并设置 POLYGATE_RUN_REAL_AGENT_TESTS=1 后运行")
        }
        let factory = makeFactory(limits: GatewayLimits(invocationTimeout: .seconds(120)))
        let config = AgentConfig(
            name: "Claude ACP",
            command: agentPath,
            arguments: [],
            environment: [:],
            enabled: true
        )
        let cwd = NSTemporaryDirectory()
        let session = try await factory.makeSession(config: config, cwd: cwd, invocationID: "inv-real-echo")

        let collector = EventCollector()
        let events = session.events
        let reader = Task {
            for await event in events {
                await collector.add(event)
            }
        }
        defer { reader.cancel() }

        let capabilities = try await withTimeout(seconds: 20) { try await session.initialize() }
        XCTAssertEqual(capabilities.protocolVersion, 1)
        XCTAssertTrue(capabilities.supportsHTTPMCP, "真实 Agent 应声明 mcpCapabilities.http")

        let sessionID = try await withTimeout(seconds: 20) { try await session.newSession(cwd: cwd, mcpServers: []) }
        XCTAssertFalse(sessionID.isEmpty)

        let outcome = try await withTimeout(seconds: 60) {
            try await session.prompt(
                sessionID: sessionID,
                text: "Reply with exactly one word: pong. Do not use any tools."
            )
        }
        XCTAssertEqual(outcome.stopReason, "end_turn")

        try await waitUntil(timeout: .seconds(3)) {
            let text = await collector.text()
            return text.lowercased().contains("pong")
        }
        let text = await collector.text()
        XCTAssertTrue(text.lowercased().contains("pong"), "流式文本应包含 pong，实际：\(text)")

        let frames = await collector.snapshot().compactMap { event -> ProtocolFrame? in
            if case .protocolFrame(let frame) = event { return frame }
            return nil
        }
        XCTAssertTrue(frames.contains { $0.direction == .send && $0.summary.contains("initialize") }, "应采集到 initialize 发送帧")
        XCTAssertTrue(frames.contains { $0.direction == .receive && !$0.summary.isEmpty }, "应采集到 ACP 回包帧")

        await session.shutdown()
        reader.cancel()
    }

    func testRealAgentCancelReturnsCancelled() async throws {
        guard let agentPath = findRealAgentExecutable() else {
            throw XCTSkip("真实 Agent 集成测试已跳过：安装 claude-agent-acp 并设置 POLYGATE_RUN_REAL_AGENT_TESTS=1 后运行")
        }
        let factory = makeFactory(limits: GatewayLimits(invocationTimeout: .seconds(120)))
        let config = AgentConfig(
            name: "Claude ACP",
            command: agentPath,
            arguments: [],
            environment: [:],
            enabled: true
        )
        let cwd = NSTemporaryDirectory()
        let session = try await factory.makeSession(config: config, cwd: cwd, invocationID: "inv-real-cancel")

        let collector = EventCollector()
        let events = session.events
        let reader = Task {
            for await event in events {
                await collector.add(event)
            }
        }
        defer { reader.cancel() }

        let capabilities = try await withTimeout(seconds: 20) { try await session.initialize() }
        XCTAssertEqual(capabilities.protocolVersion, 1)
        let sessionID = try await withTimeout(seconds: 20) { try await session.newSession(cwd: cwd, mcpServers: []) }

        let promptTask = Task {
            try await session.prompt(
                sessionID: sessionID,
                text: "Write a 3000-word detailed history of computing, one paragraph at a time."
            )
        }

        // 等首个真正的文本增量后取消（不能以任意事件判断：initialize/newSession 也会产生 .observed 事件）；
        // 真实 Agent 收到 session/cancel 后应以 cancelled 结束。
        try await waitUntil(timeout: .seconds(30)) {
            await collector.snapshot().contains { event in
                switch event {
                case .update(.textDelta(let text)) where !text.isEmpty: return true
                case .update(.thoughtChunk(_, let text)) where !text.isEmpty: return true
                default: return false
                }
            }
        }
        await session.cancel(sessionID: sessionID)

        do {
            let outcome = try await withTimeout(seconds: 10) { try await promptTask.value }
            XCTAssertEqual(outcome.stopReason, "cancelled", "取消后 stopReason 应为 cancelled")
        } catch let error as GatewayError where error.code == .timeout {
            XCTFail("取消后 prompt 未在超时内结束：\(error)")
        } catch {
            XCTAssertEqual((error as? GatewayError)?.code, .cancelled, "取消应映射为 CANCELLED：\(error)")
        }

        let start = ContinuousClock.now
        await session.shutdown()
        let elapsed = ContinuousClock.now - start
        XCTAssertLessThan(elapsed, .seconds(5), "取消后应尽快完成关闭序列")
        reader.cancel()
    }

    func testRealAgentManualApprovalModeSelection() async throws {
        guard let agentPath = findRealAgentExecutable() else {
            throw XCTSkip("真实 Agent 集成测试已跳过：安装 claude-agent-acp 并设置 POLYGATE_RUN_REAL_AGENT_TESTS=1 后运行")
        }
        let factory = makeFactory(limits: GatewayLimits(invocationTimeout: .seconds(120)))
        let config = AgentConfig(
            name: "Claude ACP",
            command: agentPath,
            arguments: [],
            environment: [:],
            enabled: true
        )
        let cwd = NSTemporaryDirectory()
        let session = try await factory.makeSession(config: config, cwd: cwd, invocationID: "inv-real-mode")

        let collector = EventCollector()
        let events = session.events
        let reader = Task {
            for await event in events {
                await collector.add(event)
            }
        }
        defer { reader.cancel() }

        _ = try await withTimeout(seconds: 20) { try await session.initialize() }
        let sessionID = try await withTimeout(seconds: 20) { try await session.newSession(cwd: cwd, mcpServers: []) }
        XCTAssertFalse(sessionID.isEmpty)

        guard let configurable = session as? any ApprovalModeConfigurable else {
            XCTFail("ACPAgentSession 应实现 ApprovalModeConfigurable")
            await session.shutdown()
            reader.cancel()
            return
        }
        let modeID = try await withTimeout(seconds: 20) {
            try await configurable.applyApprovalMode(sessionID: sessionID, selection: .manual)
        }
        XCTAssertEqual(modeID, "default")

        try await waitUntil(timeout: .seconds(5)) {
            await collector.snapshot().contains { event in
                if case .update(.observed(let info)) = event {
                    return info.currentMode == "default" && info.modes?.contains("default") == true
                }
                return false
            }
        }

        let frames = await collector.snapshot().compactMap { event -> ProtocolFrame? in
            if case .protocolFrame(let frame) = event { return frame }
            return nil
        }
        let sentModeChange = frames.contains { frame in
            guard frame.direction == .send,
                  let data = frame.payload.data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let method = object["method"] as? String,
                  let params = object["params"] as? [String: Any]
            else { return false }
            return method == "session/set_config_option"
                && params["configId"] as? String == "mode"
                && params["value"] as? String == "default"
        }
        XCTAssertTrue(sentModeChange, "应发送 configId=mode、value=default 的 session/set_config_option 请求帧")

        await session.shutdown()
        reader.cancel()
    }
}
