import XCTest
import PolyGateTestSupport
import PolyGateDomain
@testable import PolyGateUI

@MainActor
final class TopStatusTopologyTests: XCTestCase {
    func testRoutesAggregateByCallerAndAgentAndPreferActiveInvocation() async {
        let harness = await makeUIHarness(agents: [
            makeTestAgent(name: "Agent A", id: "a"),
            makeTestAgent(name: "Agent B", id: "b")
        ])
        let model = harness.model
        XCTAssertTrue(TopologyGraph(rows: model.rows, model: model).routes.isEmpty)
        XCTAssertNil(model.menuBarTopologyText)

        model.ingest(event(1, .invocationUpdated(testSnapshot(
            id: "inv-completed",
            callerAgentID: nil,
            targetAgentID: "a",
            state: .completed
        ))))
        model.ingest(event(2, .invocationUpdated(testSnapshot(
            id: "inv-running",
            callerAgentID: nil,
            targetAgentID: "a",
            state: .prompting
        ))))
        model.ingest(event(3, .invocationUpdated(testSnapshot(
            id: "inv-child",
            callerAgentID: "b",
            targetAgentID: "a",
            state: .waitingForPermission
        ))))

        let routes = TopologyGraph(rows: model.rows, model: model).routes
        XCTAssertEqual(routes.count, 2)
        XCTAssertEqual(routes.map(\.id), ["external->a", "agent:b->a"])

        let external = routes[0]
        XCTAssertEqual(external.callerID, "external")
        XCTAssertEqual(external.agentID, "a")
        XCTAssertEqual(external.total, 2)
        XCTAssertEqual(external.running, 1)
        XCTAssertEqual(external.tone, .running)
        XCTAssertEqual(external.invocationID, "inv-running")
        XCTAssertFalse(external.callerIsAgent)
        XCTAssertEqual(external.agentName, "Agent A")
        XCTAssertFalse(external.callerName.isEmpty)
        XCTAssertEqual(
            model.menuBarTopologyText,
            "\(external.callerName) → PolyGate → \(external.agentName) +1"
        )

        let child = routes[1]
        XCTAssertEqual(child.callerID, "agent:b")
        XCTAssertEqual(child.agentID, "a")
        XCTAssertEqual(child.total, 1)
        XCTAssertEqual(child.waiting, 1)
        XCTAssertEqual(child.tone, .waiting)
        XCTAssertEqual(child.invocationID, "inv-child")
        XCTAssertTrue(child.callerIsAgent)
        XCTAssertEqual(child.callerName, "Agent B")
        XCTAssertEqual(child.agentName, "Agent A")

        await model.shutdown()
    }

    func testActiveOnlyTopologyAndPipModelExcludeTerminalInvocations() async {
        let harness = await makeUIHarness(agents: [
            makeTestAgent(name: "Agent A", id: "a")
        ])
        let model = harness.model

        model.ingest(event(1, .invocationUpdated(testSnapshot(
            id: "inv-completed",
            targetAgentID: "a",
            state: .completed
        ))))
        XCTAssertNil(model.menuBarTopologyText)
        model.ingest(event(2, .invocationUpdated(testSnapshot(
            id: "inv-running",
            targetAgentID: "a",
            state: .prompting
        ))))
        XCTAssertNotNil(model.menuBarTopologyText)

        let fullPip = TopologyPipModel(model: model)
        XCTAssertEqual(fullPip.total, 2)
        let livePip = model.topologyPipModel(activeOnly: true)
        XCTAssertEqual(livePip.total, 1)
        XCTAssertEqual(livePip.items.map(\.id), ["inv-running"])
        XCTAssertEqual(livePip.agents.map(\.id), ["a"])
        XCTAssertEqual(livePip.agents.first?.completed, 0)
        XCTAssertEqual(model.topologyPipModel().total, 2)

        let liveGraph = model.topologyGraph(activeOnly: true)
        XCTAssertEqual(liveGraph.routes.map(\.id), ["external->a"])
        XCTAssertEqual(liveGraph.agents.first?.count, 1)
        XCTAssertEqual(liveGraph.agents.first?.completed, 0)

        await model.shutdown()
    }

    func testOpenTopologyNavigatesAndSelectsOrClosesInspector() async {
        let harness = await makeUIHarness()
        let model = harness.model

        model.selectedPage = .settings
        model.pipeViewMode = .list
        model.selectInvocation("inv-0")
        model.openFocus("inv-0")
        XCTAssertEqual(model.focusInvocationID, "inv-0")
        model.openTopology()
        XCTAssertEqual(model.selectedPage, .pipeline)
        XCTAssertEqual(model.pipeViewMode, .topo)
        XCTAssertNil(model.focusInvocationID)
        XCTAssertNil(model.selectedInvocationID)
        XCTAssertFalse(model.inspectorOpen)

        model.selectedPage = .agents
        model.pipeViewMode = .list
        model.openTopology(selecting: "inv-42")
        XCTAssertEqual(model.selectedPage, .pipeline)
        XCTAssertEqual(model.pipeViewMode, .topo)
        XCTAssertEqual(model.selectedInvocationID, "inv-42")
        XCTAssertTrue(model.inspectorOpen)

        await model.shutdown()
    }
}
