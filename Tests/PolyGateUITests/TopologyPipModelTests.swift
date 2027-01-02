import XCTest
import PolyGateTestSupport
import PolyGateDomain
@testable import PolyGateUI

@MainActor
final class TopologyPipModelTests: XCTestCase {
    func testEmptyModelSummariesAndGeometry() async {
        let harness = await makeUIHarness()
        let model = harness.model
        let pip = TopologyPipModel(model: model)

        XCTAssertTrue(pip.isEmpty)
        XCTAssertEqual(pip.total, 0)
        XCTAssertEqual(pip.active, 0)
        XCTAssertEqual(pip.summaryText, "暂无调用")
        XCTAssertEqual(pip.liveSummaryText(hasAnyCalls: false), "暂无调用")
        XCTAssertEqual(pip.liveSummaryText(hasAnyCalls: true), "调用已全部结束")

        let panel = TopologyPipGeometryBuilder.panel(model: pip)
        XCTAssertTrue(panel.isEmpty)
        XCTAssertTrue(panel.edges.isEmpty)
        XCTAssertEqual(panel.ghostEdges.count, 3)
        XCTAssertEqual(panel.ghostDots.count, 6)
        XCTAssertEqual(panel.size, TopologyPipGeometry.emptyPanelSize)

        await model.shutdown()
    }

    func testModelAggregatesCallersAgentsEdgesOrderingAndTooltips() async {
        let harness = await makeUIHarness(agents: [
            makeTestAgent(name: "Agent A", id: "a"),
            makeTestAgent(name: "Agent B", id: "b"),
            makeTestAgent(name: "Agent C", id: "c")
        ])
        let model = harness.model
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        let previousLanguage = PGI18n.language
        defer { PGI18n.language = previousLanguage }
        PGI18n.language = .zhCN

        model.ingest(event(1, .invocationUpdated(testSnapshot(
            id: "inv-c-orphan",
            callerAgentID: "c",
            targetAgentID: "c",
            state: .completed,
            createdAt: base
        ))))
        model.ingest(event(2, .invocationUpdated(testSnapshot(
            id: "inv-a-done",
            targetAgentID: "a",
            model: "claude-sonnet-4-5",
            state: .completed,
            createdAt: base.addingTimeInterval(1)
        ))))
        model.ingest(event(3, .invocationUpdated(testSnapshot(
            id: "inv-a-running",
            targetAgentID: "a",
            state: .prompting,
            createdAt: base.addingTimeInterval(2)
        ))))
        model.ingest(event(4, .invocationUpdated(testSnapshot(
            id: "inv-b-a",
            callerAgentID: "b",
            targetAgentID: "a",
            model: "gpt-5",
            modelExplicit: true,
            state: .waitingForPermission,
            createdAt: base.addingTimeInterval(3)
        ))))
        model.ingest(event(5, .invocationUpdated(testSnapshot(
            id: "inv-b-c-1",
            callerAgentID: "b",
            targetAgentID: "c",
            model: "unknown",
            state: .completed,
            createdAt: base.addingTimeInterval(4)
        ))))
        model.ingest(event(6, .invocationUpdated(testSnapshot(
            id: "inv-b-c-2",
            callerAgentID: "b",
            targetAgentID: "c",
            model: "gpt-5",
            modelExplicit: true,
            state: .completed,
            createdAt: base.addingTimeInterval(5)
        ))))

        let pip = TopologyPipModel(model: model)
        XCTAssertFalse(pip.isEmpty)
        XCTAssertEqual(pip.total, 6)
        XCTAssertEqual(pip.active, 2)
        XCTAssertEqual(pip.summaryText, "6 个调用 · 2 个进行中")

        XCTAssertEqual(
            pip.items.map(\.id),
            ["inv-c-orphan", "inv-a-done", "inv-a-running", "inv-b-a", "inv-b-c-1", "inv-b-c-2"]
        )
        XCTAssertEqual(pip.items.map(\.number), [1, 2, 3, 4, 5, 6])
        let unknownModelItem = try? XCTUnwrap(pip.items.first { $0.id == "inv-b-c-1" })
        XCTAssertNil(unknownModelItem?.model)
        XCTAssertFalse(unknownModelItem?.modelExplicit ?? true)
        let switchedItem = try? XCTUnwrap(pip.items.first { $0.id == "inv-b-a" })
        XCTAssertEqual(switchedItem?.model, "gpt-5")
        XCTAssertTrue(switchedItem?.modelExplicit ?? false)
        XCTAssertEqual(switchedItem?.phaseLabel, "等待授权")

        XCTAssertEqual(
            pip.rows.map(\.id),
            ["inv-a-running", "inv-b-a", "inv-b-c-2", "inv-b-c-1", "inv-a-done", "inv-c-orphan"]
        )

        XCTAssertEqual(pip.callers.map(\.id), ["external", "agent:b", "agent:c"])
        XCTAssertEqual(pip.callers[0].colorIndex, 1)
        XCTAssertEqual(pip.callers[1].colorIndex, 2)
        XCTAssertEqual(pip.callers[2].colorIndex, 0)
        XCTAssertEqual(pip.callers[0].count, 2)
        XCTAssertEqual(pip.callers[1].waiting, 1)
        XCTAssertFalse(pip.callers[0].isAgent)
        XCTAssertTrue(pip.callers[1].isAgent)

        XCTAssertEqual(pip.agents.map(\.id), ["a", "c"])
        XCTAssertEqual(pip.agents[0].edgeClass, .running)
        XCTAssertEqual(pip.agents[0].count, 3)
        XCTAssertEqual(pip.agents[0].running, 1)
        XCTAssertEqual(pip.agents[0].waiting, 1)
        XCTAssertEqual(pip.agents[0].completed, 1)
        XCTAssertEqual(pip.agents[1].edgeClass, .rest)
        XCTAssertEqual(pip.agents[1].count, 3)
        XCTAssertEqual(pip.agents[1].completed, 3)

        XCTAssertEqual(
            pip.edges.map(\.id),
            ["agent:c>c", "external>a", "agent:b>a", "agent:b>c"]
        )
        let externalEdge = pip.edges[1]
        XCTAssertEqual(externalEdge.count, 2)
        XCTAssertEqual(externalEdge.running, 1)
        XCTAssertEqual(externalEdge.rest, 1)
        XCTAssertEqual(externalEdge.edgeClass, .running)
        XCTAssertEqual(externalEdge.representative.id, "inv-a-running")
        let waitingEdge = pip.edges[2]
        XCTAssertEqual(waitingEdge.edgeClass, .waiting)
        XCTAssertEqual(waitingEdge.representative.id, "inv-b-a")
        let restEdge = pip.edges[3]
        XCTAssertEqual(restEdge.edgeClass, .rest)
        XCTAssertEqual(restEdge.representative.id, "inv-b-c-2")

        XCTAssertEqual(
            pip.tooltip(for: waitingEdge.representative),
            "调用 #4 · Agent B → Agent A · 模型 gpt-5（调用方切换）"
        )
        XCTAssertEqual(
            pip.tooltip(for: restEdge.representative),
            "调用 #6 · Agent B → Agent C · 模型 gpt-5（调用方切换）"
        )
        XCTAssertEqual(pip.tooltip(for: restEdge), pip.tooltip(for: restEdge.representative))

        let panel = TopologyPipGeometryBuilder.panel(model: pip)
        XCTAssertFalse(panel.isEmpty)
        XCTAssertEqual(panel.edges.count, 5)
        XCTAssertEqual(panel.edges.map(\.direction), [.inbound, .inbound, .inbound, .outbound, .outbound])
        XCTAssertEqual(
            panel.edges.map(\.color),
            [.caller(1), .caller(2), .caller(0), .agent(1), .agent(0)]
        )
        XCTAssertEqual(panel.callerNodes.count, 3)
        XCTAssertEqual(panel.agentNodes.count, 2)
        XCTAssertEqual(panel.agentNodes.map(\.agentColorIndex), [1, 0])
        XCTAssertTrue(panel.ghostEdges.isEmpty)
        XCTAssertEqual(panel.size, CGSize(width: 316, height: 130))
        XCTAssertTrue(TopologyPipCanvasSupport.isAnimated(edges: panel.edges))
        XCTAssertFalse(
            TopologyPipCanvasSupport.isAnimated(
                edges: panel.edges.filter { $0.edgeClass == .rest }
            )
        )

        PGI18n.language = .en

        let englishPip = TopologyPipModel(model: model)
        XCTAssertEqual(englishPip.summaryText, "6 calls · 2 in progress")
        let englishLive = TopologyPipModel(model: model, activeOnly: true)
        XCTAssertEqual(englishLive.liveSummaryText(hasAnyCalls: true), "2 active calls")
        XCTAssertEqual(
            englishPip.tooltip(for: waitingEdge.representative),
            "Call #4 · Agent B → Agent A · model gpt-5 (switched by caller)"
        )
        XCTAssertEqual(
            englishPip.tooltip(for: restEdge.representative),
            "Call #6 · Agent B → Agent C · model gpt-5 (switched by caller)"
        )
        XCTAssertEqual(englishPip.items[3].phaseLabel, "Waiting approval")
        XCTAssertEqual(PGI18n.t("还有 2 次调用，在实时管道中查看全部"), "2 more calls — open the live pipeline to see all")
        XCTAssertEqual(PGI18n.t("还有 1 次调用，在实时管道中查看全部"), "1 more call — open the live pipeline to see all")
        XCTAssertEqual(PGI18n.t("topology_pip_empty"), "Once a call starts, the live caller → PolyGate → Agent topology appears here.")

        await model.shutdown()
    }

    func testCachedPipModelUpdatesWhenSnapshotsAgentsAndLanguageChange() async {
        let harness = await makeUIHarness(agents: [
            makeTestAgent(name: "Agent A", id: "a")
        ])
        let model = harness.model
        let previousLanguage = PGI18n.language
        defer { PGI18n.language = previousLanguage }
        PGI18n.language = .zhCN
        let base = Date(timeIntervalSince1970: 1_700_000_000)

        XCTAssertTrue(model.topologyPipModel().isEmpty)

        model.ingest(event(1, .invocationUpdated(testSnapshot(
            id: "inv-1",
            targetAgentID: "a",
            state: .prompting,
            createdAt: base
        ))))
        let first = model.topologyPipModel()
        XCTAssertEqual(first.total, 1)
        XCTAssertEqual(first.items.first?.callerName, "你的 Agent")

        PGI18n.language = .en
        let english = model.topologyPipModel()
        XCTAssertEqual(english.items.first?.callerName, "Your Agent")

        model.agents[0].name = "Renamed Agent"
        let renamed = model.topologyPipModel()
        XCTAssertEqual(renamed.agents.first?.name, "Renamed Agent")

        model.ingest(event(2, .invocationUpdated(testSnapshot(
            id: "inv-1",
            targetAgentID: "a",
            model: "gpt-5",
            modelExplicit: true,
            state: .completed,
            createdAt: base
        ))))
        let updated = model.topologyPipModel()
        XCTAssertEqual(updated.items.first?.category, .completed)
        XCTAssertEqual(updated.items.first?.model, "gpt-5")
        XCTAssertTrue(updated.items.first?.modelExplicit ?? false)

        await model.shutdown()
    }

    func testActiveOnlyModelKeepsGlobalColorOrderAndCachesBothVariants() async {
        let harness = await makeUIHarness(agents: [
            makeTestAgent(name: "Agent A", id: "a"),
            makeTestAgent(name: "Agent B", id: "b")
        ])
        let model = harness.model
        let base = Date(timeIntervalSince1970: 1_700_000_000)

        model.ingest(event(1, .invocationUpdated(testSnapshot(
            id: "inv-ext-a",
            targetAgentID: "a",
            state: .completed,
            createdAt: base
        ))))
        model.ingest(event(2, .invocationUpdated(testSnapshot(
            id: "inv-b-a",
            callerAgentID: "b",
            targetAgentID: "a",
            state: .completed,
            createdAt: base.addingTimeInterval(1)
        ))))
        model.ingest(event(3, .invocationUpdated(testSnapshot(
            id: "inv-b-b",
            callerAgentID: "b",
            targetAgentID: "b",
            state: .prompting,
            createdAt: base.addingTimeInterval(2)
        ))))

        let full = model.topologyPipModel()
        XCTAssertEqual(full.total, 3)
        XCTAssertEqual(full.callers.first { $0.id == "external" }?.colorIndex, 0)
        XCTAssertEqual(full.callers.first { $0.id == "agent:b" }?.colorIndex, 1)
        XCTAssertEqual(full.agents.first { $0.id == "a" }?.order, 0)
        XCTAssertEqual(full.agents.first { $0.id == "b" }?.order, 1)

        let live = model.topologyPipModel(activeOnly: true)
        XCTAssertEqual(live.total, 1)
        XCTAssertEqual(live.items.map(\.id), ["inv-b-b"])
        XCTAssertEqual(live.items.first?.number, 3)
        XCTAssertEqual(live.items.first?.callerColorIndex, 1)
        XCTAssertEqual(live.callers.map(\.colorIndex), [1])
        XCTAssertEqual(live.callers.first?.order, 1)
        XCTAssertEqual(live.callers.first?.edgeClass, .running)
        XCTAssertEqual(live.agents.map(\.order), [1])
        XCTAssertEqual(live.agents.first?.edgeClass, .running)
        XCTAssertEqual(
            TopologyPipGeometryBuilder.panel(model: live).edges.map(\.color),
            [.caller(1), .agent(1)]
        )

        XCTAssertEqual(model.topologyPipModel().total, 3)
        XCTAssertEqual(model.topologyPipModel(activeOnly: true).total, 1)

        await model.shutdown()
    }
}
