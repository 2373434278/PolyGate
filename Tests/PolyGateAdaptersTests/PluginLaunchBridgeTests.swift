import XCTest
@testable import PolyGateAdapters
import PolyGateCore
import PolyGateDomain
import PolyGateTestSupport

private actor RecordingLaunchResolver: AgentLaunchResolving {
    private let result: Result<AgentLaunchPlan?, GatewayError>
    private var configs: [AgentConfig] = []

    init(result: Result<AgentLaunchPlan?, GatewayError>) {
        self.result = result
    }

    func resolveLaunchPlan(for config: AgentConfig) async throws -> AgentLaunchPlan? {
        configs.append(config)
        return try result.get()
    }

    func resolvedConfigs() -> [AgentConfig] {
        configs
    }
}

final class PluginLaunchBridgeTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("polygate-launch-bridge-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let root {
            try? FileManager.default.removeItem(at: root)
        }
    }

    private func makeConfig(pluginID: String = "demo-plugin") -> AgentConfig {
        AgentConfig(
            name: "Plugin Agent",
            command: AgentConfig.pluginCommandSentinel(for: pluginID),
            arguments: [],
            environment: [:],
            enabled: true,
            libraryId: "acp-claude",
            pluginID: pluginID
        )
    }

    private func fixturePath() -> String {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .appendingPathComponent("Fixtures/acp_plugin_launch_fixture.py")
            .path
    }

    private func waitForMarker(_ url: URL, expectedLines: Int) async throws -> [[String: Any]] {
        for _ in 0..<100 {
            if let content = try? String(contentsOf: url, encoding: .utf8) {
                let lines = content
                    .split(separator: "\n")
                    .compactMap { line -> [String: Any]? in
                        guard let data = line.data(using: .utf8),
                              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                            return nil
                        }
                        return object
                    }
                if lines.count >= expectedLines {
                    return lines
                }
            }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        return []
    }

    func testFactoryPropagatesPluginLaunchErrorsBeforeSpawning() async throws {
        for code in [
            GatewayErrorCode.runtimeNotInstalled,
            .pluginNotInstalled,
            .pluginIntegrityFailed,
            .pluginIncompatible,
        ] {
            let expected = GatewayError(code: code, message: "无法解析插件 \(code.rawValue)")
            let resolver = RecordingLaunchResolver(result: .failure(expected))
            let factory = ACPAgentSessionFactory(
                limits: .default,
                loginPath: "/usr/bin:/bin",
                launchResolver: resolver
            )
            do {
                _ = try await factory.makeSession(
                    config: makeConfig(),
                    cwd: root.path,
                    invocationID: "inv-\(code.rawValue)"
                )
                XCTFail("解析失败应在启动会话前抛出")
            } catch let error as GatewayError {
                XCTAssertEqual(error.code, code)
                XCTAssertEqual(error.message, expected.message)
            }
            let configs = await resolver.resolvedConfigs()
            XCTAssertEqual(configs.count, 1)
            XCTAssertEqual(configs.first?.pluginID, "demo-plugin")
        }
    }

    func testFactoryStartsPluginLaunchPlanWithManagedFieldsAndPreservesPermissionPolicy() async throws {
        let managedBin = root.appendingPathComponent("managed-bin", isDirectory: true)
        try FileManager.default.createDirectory(at: managedBin, withIntermediateDirectories: true)
        let marker = root.appendingPathComponent("marker.jsonl", isDirectory: false)
        let plan = AgentLaunchPlan(
            executablePath: "/usr/bin/python3",
            arguments: [fixturePath(), marker.path],
            environmentOverrides: [
                "POLYGATE_AGENT_ENV": "plan-value",
                "POLYGATE_PLAN_ONLY": "plan-only",
            ],
            pathPrepend: managedBin.path
        )
        let resolver = RecordingLaunchResolver(result: .success(plan))
        let factory = ACPAgentSessionFactory(
            limits: .default,
            loginPath: "/usr/bin:/bin",
            launchResolver: resolver
        )
        let config = AgentConfig(
            name: "Plugin Agent",
            command: AgentConfig.pluginCommandSentinel(for: "demo-plugin"),
            arguments: ["--host-argument"],
            environment: [
                "POLYGATE_AGENT_ENV": "agent-value",
                "POLYGATE_CONFIG_ONLY": "config-value",
            ],
            enabled: true,
            libraryId: "acp-claude",
            pluginID: "demo-plugin"
        )

        let anySession = try await factory.makeSession(
            config: config,
            cwd: root.path,
            invocationID: "inv-plugin"
        )
        let session = try XCTUnwrap(anySession as? ACPAgentSession)
        let actualConfig = await session.config
        let actualPlan = await session.launchPlan
        let policyValue = await session.permissionModePolicy
        let policy = try XCTUnwrap(policyValue)
        XCTAssertEqual(actualConfig, config)
        XCTAssertEqual(actualPlan, plan)
        XCTAssertTrue(policy.requiresManualApprovalMode)

        _ = try await session.initialize()
        let mcpServer = MCPServerConfig(
            name: "polygate",
            url: "http://127.0.0.1:7432/mcp",
            headers: ["Authorization": "Bearer test-token"]
        )
        _ = try await session.newSession(cwd: root.path, mcpServers: [mcpServer])
        let outcome = try await session.prompt(sessionID: "root", text: "hello")
        XCTAssertEqual(outcome.stopReason, "end_turn")
        await session.shutdown()

        let lines = try await waitForMarker(marker, expectedLines: 2)
        XCTAssertEqual(lines.count, 2)
        let launch = try XCTUnwrap(lines.first { ($0["kind"] as? String) == "launch" })
        let argv = try XCTUnwrap(launch["argv"] as? [String])
        XCTAssertEqual(Array(argv.dropFirst(2)), [], "宿主命令参数不得传入插件")
        XCTAssertEqual(argv.dropFirst().first, marker.path)
        XCTAssertEqual(launch["agentEnv"] as? String, "plan-value")
        XCTAssertEqual(launch["configOnlyEnv"] as? String, "config-value")
        XCTAssertEqual(launch["planOnlyEnv"] as? String, "plan-only")
        let path = try XCTUnwrap(launch["path"] as? String)
        XCTAssertTrue(path.hasPrefix("\(managedBin.path):"), path)
        XCTAssertTrue(path.hasSuffix(":/usr/bin:/bin"), path)

        let sessionNew = try XCTUnwrap(lines.first { ($0["kind"] as? String) == "session_new" })
        let params = try XCTUnwrap(sessionNew["params"] as? [String: Any])
        let servers = try XCTUnwrap(params["mcpServers"] as? [[String: Any]])
        let headers = try XCTUnwrap(servers.first?["headers"] as? [[String: Any]])
        let authorization = headers.first { ($0["name"] as? String) == "Authorization" }
        XCTAssertEqual(authorization?["value"] as? String, "Bearer test-token")
    }

    func testFactoryWithoutResolverKeepsLegacyLaunchBehavior() async throws {
        let marker = root.appendingPathComponent("legacy.jsonl", isDirectory: false)
        let factory = ACPAgentSessionFactory(
            limits: .default,
            loginPath: "/usr/bin:/bin"
        )
        let config = AgentConfig(
            name: "Legacy Agent",
            command: "/usr/bin/python3",
            arguments: [fixturePath(), marker.path],
            environment: ["POLYGATE_CONFIG_ONLY": "legacy-value"],
            enabled: true,
            libraryId: "acp-claude"
        )
        let session = try await factory.makeSession(
            config: config,
            cwd: root.path,
            invocationID: "inv-legacy"
        )
        await session.shutdown()
        let lines = try await waitForMarker(marker, expectedLines: 1)
        let launch = try XCTUnwrap(lines.first { ($0["kind"] as? String) == "launch" })
        XCTAssertEqual(launch["configOnlyEnv"] as? String, "legacy-value")
        XCTAssertTrue(launch["planOnlyEnv"] == nil || launch["planOnlyEnv"] is NSNull)
        let path = try XCTUnwrap(launch["path"] as? String)
        XCTAssertEqual(path, "/usr/bin:/bin")
    }
}
