import Foundation
import XCTest
import PolyGateTestSupport
import PolyGateAdapters
@testable import PolyGateCore
@testable import PolyGateUI
import PolyGateDomain

final class MemoryConfigProvider: GatewayConfigurationProviding, @unchecked Sendable {
    private let lock = NSLock()
    private var stored: GatewayConfig
    private var saveCount = 0

    init(config: GatewayConfig) {
        self.stored = config
    }

    func loadConfiguration() throws -> GatewayConfig {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }

    func saveConfiguration(_ config: GatewayConfig) throws {
        lock.lock()
        defer { lock.unlock() }
        stored = config
        saveCount += 1
    }

    func recoverCorruptConfiguration() throws -> GatewayConfig {
        lock.lock()
        defer { lock.unlock() }
        stored = GatewayConfig(ingressToken: "recovered-token")
        return stored
    }

    func recoverCorruptAgents() throws {}

    var configurationDataDirectoryPath: String { "/tmp/polygate-ui-tests" }

    func saved() -> GatewayConfig {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }

    func saves() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return saveCount
    }
}

actor TestGateway: GatewayControlling {
    private var startedPort: Int?
    private var portInUse: Set<Int> = []
    private(set) var startCalls: [Int] = []

    func setPortInUse(_ ports: Set<Int>) {
        portInUse = ports
    }

    func start(port: Int) async throws -> Int {
        startCalls.append(port)
        if portInUse.contains(port) {
            throw GatewayStartError.portInUse(port: port)
        }
        startedPort = port
        return port
    }

    func stop() async {
        startedPort = nil
    }

    func currentPort() async -> Int? {
        startedPort
    }
}

struct UITestHarness {
    let model: AppModel
    let configProvider: MemoryConfigProvider
    let gateway: TestGateway
    let registry: FakeAgentRegistry
}

@MainActor
func makeUIHarness(
    config: GatewayConfig = GatewayConfig(port: 7432, ingressToken: "test-ingress-token"),
    agents: [AgentConfig] = [],
    textFlushInterval: Duration = .milliseconds(30),
    libraryStore: LibraryStore? = nil
) async -> UITestHarness {
    let resolvedLibraryStore = libraryStore ?? makeLibraryStore()
    let provider = MemoryConfigProvider(config: config)
    let gateway = TestGateway()
        let registry = FakeAgentRegistry(agents)
    let tokenVault = TokenVault()
    await tokenVault.addIngressToken(config.ingressToken)
    let events = EventBus()
    let broker = PermissionBroker(timeout: .seconds(60))
    let coordinator = InvocationCoordinator(
        limits: GatewayLimits(),
        registry: registry,
        sessionFactory: UnusedSessionFactory(),
        tokenVault: tokenVault,
        events: events,
        permissions: broker,
        endpoint: GatewayEndpoint(port: config.port)
    )
    let limits = GatewayLimits()
    let invokeAgent = InvokeAgent(registry: registry, coordinator: coordinator, limits: limits)
    let runtime = AppRuntime(
        eventBus: events,
        coordinator: coordinator,
        registry: registry,
        permissionBroker: broker,
        gateway: gateway,
        invokeAgent: invokeAgent,
        gatewayProbe: StubGatewayProbe(),
        tokenVault: tokenVault,
        limits: limits,
        config: config
    )
    let model = AppModel(
        configProvider: provider,
        dataDirectoryPath: "/tmp/polygate-ui-tests",
        homeDirectoryPath: FileManager.default.homeDirectoryForCurrentUser.path,
        runtime: runtime,
        textFlushInterval: textFlushInterval,
        libraryStore: resolvedLibraryStore
    )
    await model.refreshAgents()
    return UITestHarness(model: model, configProvider: provider, gateway: gateway, registry: registry)
}

private struct EmptyOnlineFetcher: LibraryOnlineFetching {
    func fetchLatestReleases(for items: [LibraryOnlineItem]) async -> LibraryOnlineFetchResult {
        LibraryOnlineFetchResult()
    }
}

private struct UnusedSourceBuilder: LibrarySourceBuilding {
    func buildAndInstall(
        spec: LibrarySourceBuildSpec,
        onPhase: @escaping @MainActor @Sendable (LibrarySourceBuildPhase) async -> Void
    ) async throws -> SourceBuildInstalledBinaries {
        throw LibrarySourceBuildFailure.missingTool("unused")
    }
}

@MainActor
func makeLibraryStore(
    catalog: [PolyGateUI.LibraryItem] = LibraryCatalog.items,
    onlineFetcher: any LibraryOnlineFetching = EmptyOnlineFetcher(),
    sourceBuilder: any LibrarySourceBuilding = UnusedSourceBuilder(),
    systemProbe: any SystemAgentDetecting = SystemAgentDetector(),
    systemSearchPaths: [String]? = nil
) -> LibraryStore {
    LibraryStore(
        catalog: catalog,
        onlineFetcher: onlineFetcher,
        sourceBuilder: sourceBuilder,
        systemProbe: systemProbe,
        systemSearchPaths: systemSearchPaths
    )
}

func testSnapshot(
    id: String,
    rootID: String? = nil,
    parentID: String? = nil,
    callerAgentID: String? = nil,
    targetAgentID: String = "agent-a",
    path: [String]? = nil,
    state: InvocationState,
    output: String = "",
    stopReason: String? = nil,
    error: GatewayError? = nil
) -> InvocationSnapshot {
    InvocationSnapshot(
        id: id,
        rootID: rootID ?? id,
        parentID: parentID,
        callerAgentID: callerAgentID,
        targetAgentID: targetAgentID,
        path: path ?? [targetAgentID],
        cwd: "/tmp",
        prompt: "ping",
        state: state,
        output: output,
        stopReason: stopReason,
        error: error
    )
}

func event(_ sequence: Int, _ payload: PipelineEventPayload) -> PipelineEvent {
    PipelineEvent(sequence: sequence, payload: payload)
}

@MainActor
func waitUntil(
    timeout: Duration = .seconds(2),
    _ condition: @MainActor () -> Bool
) async throws {
    let ok = await pollUntil(timeout: timeout, interval: .milliseconds(5)) {
        await MainActor.run { condition() }
    }
    if !ok {
        XCTFail("等待条件超时")
    }
}
