import Foundation
import XCTest
@testable import PolyGateAdapters
@testable import PolyGateCore
import PolyGateDomain
import PolyGateTestSupport

final class GatewayHostTests: XCTestCase {
    func testStopWhileServeFinishesPublishesStoppedExactlyOnce() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("polygate-gateway-host-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let store = ConfigStore(dataDirectory: root)
        let config = try store.loadOrCreate()
        let registry = try JSONAgentRegistry(configStore: store)
        let vault = TokenVault()
        await vault.addIngressToken(config.ingressToken)
        let limits = GatewayLimits(
            maxConcurrent: 1,
            maxDepth: 1,
            invocationTimeout: .seconds(5),
            permissionTimeout: .seconds(5)
        )
        let events = EventBus(historyLimit: limits.eventHistoryLimit)
        let endpoint = GatewayEndpoint()
        let broker = PermissionBroker(timeout: limits.permissionTimeout)
        let coordinator = InvocationCoordinator(
            limits: limits,
            registry: registry,
            sessionFactory: UnusedSessionFactory(),
            tokenVault: vault,
            events: events,
            permissions: broker,
            endpoint: endpoint,
            history: FakeCallHistoryStore()
        )
        let invokeAgent = InvokeAgent(registry: registry, coordinator: coordinator, limits: limits)
        let mcpHost = MCPServerHost(
            invokeAgent: invokeAgent,
            registry: registry,
            coordinator: coordinator,
            events: events
        )
        let host = GatewayHost(
            mcpHost: mcpHost,
            authenticator: IngressAuthenticator(tokenVault: vault),
            endpoint: endpoint,
            events: events
        )

        let port = try await host.start(port: 0)
        XCTAssertGreaterThan(port, 0)

        await host.stop()
        await host.stop()

        let snapshot = await events.snapshot()
        let stoppedCount = snapshot.events.reduce(0) { count, event in
            if case .gatewayStatus(.stopped) = event.payload { return count + 1 }
            return count
        }
        XCTAssertEqual(stoppedCount, 1)
    }
}
