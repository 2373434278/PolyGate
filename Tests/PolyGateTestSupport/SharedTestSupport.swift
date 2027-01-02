import Foundation
import PolyGateCore
import PolyGateDomain

/// 内存 Agent 仓库假实现；供 Core / Adapters / UI 测试共用。
public actor FakeAgentRegistry: AgentRegistry {
    private var configs: [AgentConfig]
    private var queuedReload: Result<[AgentConfig], AgentRegistryError>?

    public init(_ configs: [AgentConfig] = []) {
        self.configs = configs
    }

    public func queueReload(_ result: Result<[AgentConfig], AgentRegistryError>) {
        queuedReload = result
    }

    public func reloadFromDisk() async throws -> Bool {
        guard let result = queuedReload else { return false }
        queuedReload = nil
        switch result {
        case .failure(let error):
            throw error
        case .success(let newConfigs):
            guard newConfigs != configs else { return false }
            configs = newConfigs
            return true
        }
    }

    public func all() async -> [AgentConfig] { configs }

    public func find(id: String) async -> AgentConfig? {
        configs.first { $0.id == id }
    }

    public func add(_ config: AgentConfig) async throws {
        configs.append(config)
    }

    public func update(_ config: AgentConfig) async throws {
        if let index = configs.firstIndex(where: { $0.id == config.id }) {
            configs[index] = config
        }
    }

    @discardableResult
    public func setEnabled(id: String, enabled: Bool) async throws -> AgentConfig {
        guard let index = configs.firstIndex(where: { $0.id == id }) else {
            throw AgentRegistryError.notFound(id)
        }
        configs[index].enabled = enabled
        return configs[index]
    }

    public func remove(id: String) async throws {
        configs.removeAll { $0.id == id }
    }
}

/// 不应被调用的会话工厂；用于只测试配置/状态、不真正发起调用的场景。
public actor UnusedSessionFactory: AgentSessionFactory {
    public init() {}

    public func makeSession(config: AgentConfig, cwd: String, invocationID: String) async throws -> any AgentSession {
        throw GatewayError(code: .agentError, message: "unused session factory")
    }
}

/// 不发起真实 HTTP 验票的网关探测桩。
public struct StubGatewayProbe: GatewayProbing {
    public init() {}

    public func probe(token: String, url: URL) async -> GatewayProbeOutcome {
        GatewayProbeOutcome(statusCode: nil, body: "", failureMessage: "stub")
    }
}

/// 轮询等待异步条件成立；超时返回 false，由调用方决定如何报告失败。
public func pollUntil(
    timeout: Duration,
    interval: Duration,
    _ condition: @Sendable () async -> Bool
) async -> Bool {
    let deadline = ContinuousClock.now.advanced(by: timeout)
    while ContinuousClock.now < deadline {
        if await condition() { return true }
        try? await Task.sleep(for: interval)
    }
    return false
}

/// 查找真实 `claude-agent-acp` 可执行文件；未设置 `POLYGATE_RUN_REAL_AGENT_TESTS=1` 时返回 `nil`。
public func findRealAgentExecutable() -> String? {
    guard ProcessInfo.processInfo.environment["POLYGATE_RUN_REAL_AGENT_TESTS"] == "1" else { return nil }
    let candidates = [
        "/opt/homebrew/bin/claude-agent-acp",
        "/usr/local/bin/claude-agent-acp"
    ]
    for path in candidates where FileManager.default.isExecutableFile(atPath: path) {
        return path
    }
    if let pathEnv = ProcessInfo.processInfo.environment["PATH"] {
        for directory in pathEnv.split(separator: ":") {
            let candidate = String(directory) + "/claude-agent-acp"
            if FileManager.default.isExecutableFile(atPath: candidate) {
                return candidate
            }
        }
    }
    return nil
}

/// 构造测试用 Agent 配置（默认 `/usr/bin/true`、无参数、无环境变量、启用）。
public func makeTestAgent(
    name: String,
    id: String = AgentConfig.newID(),
    command: String = "/usr/bin/true",
    arguments: [String] = [],
    enabled: Bool = true
) -> AgentConfig {
    AgentConfig(id: id, name: name, command: command, arguments: arguments, environment: [:], enabled: enabled)
}
