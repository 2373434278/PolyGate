import XCTest
import PolyGateDomain
import PolyGateAdapters
import PolyGateTestSupport
@testable import PolyGateUI

@MainActor
final class CallHistoryModelTests: XCTestCase {
    private func makeRecord(
        id: String,
        targetAgentID: String,
        targetAgentName: String,
        state: InvocationState = .completed,
        prompt: String = "prompt",
        output: String = "output",
        error: GatewayError? = nil,
        createdAt: Date,
        finishedAt: Date
    ) throws -> CallHistoryRecord {
        let snapshot = InvocationSnapshot(
            id: id,
            rootID: id,
            targetAgentID: targetAgentID,
            path: [targetAgentID],
            cwd: "/tmp",
            prompt: prompt,
            model: "model-x",
            state: state,
            output: output,
            stopReason: "end_turn",
            error: error,
            createdAt: createdAt,
            updatedAt: finishedAt,
            finishedAt: finishedAt
        )
        return try XCTUnwrap(CallHistoryRecord(
            snapshot: snapshot,
            targetAgentName: targetAgentName,
            usage: nil
        ))
    }

    private func terminalSnapshot(
        id: String,
        targetAgentID: String,
        createdAt: Date,
        finishedAt: Date
    ) -> InvocationSnapshot {
        InvocationSnapshot(
            id: id,
            rootID: id,
            targetAgentID: targetAgentID,
            path: [targetAgentID],
            cwd: "/tmp",
            prompt: "terminal",
            state: .completed,
            output: "done",
            stopReason: "end_turn",
            createdAt: createdAt,
            updatedAt: finishedAt,
            finishedAt: finishedAt
        )
    }

    func testLoadedRecordsSortAndFilterByStateSearchAndAgent() async throws {
        let agentA = makeTestAgent(name: "Agent A")
        let agentB = makeTestAgent(name: "Agent B")
        let t0 = Date(timeIntervalSince1970: 50_000)
        let error = GatewayError(code: .busy, message: "busy now")
        let r1 = try makeRecord(
            id: "r1",
            targetAgentID: agentA.id,
            targetAgentName: "Agent A",
            state: .completed,
            prompt: "alpha prompt",
            createdAt: t0,
            finishedAt: t0.addingTimeInterval(1)
        )
        let r2 = try makeRecord(
            id: "r2",
            targetAgentID: agentA.id,
            targetAgentName: "Agent A",
            state: .failed,
            prompt: "failure case",
            error: error,
            createdAt: t0.addingTimeInterval(2),
            finishedAt: t0.addingTimeInterval(3)
        )
        let r3 = try makeRecord(
            id: "r3",
            targetAgentID: agentB.id,
            targetAgentName: "Agent B",
            state: .completed,
            prompt: "beta prompt",
            createdAt: t0.addingTimeInterval(4),
            finishedAt: t0.addingTimeInterval(5)
        )
        let store = FakeCallHistoryStore(records: [r1, r2, r3])
        let harness = await makeUIHarness(agents: [agentA, agentB], historyStore: store)
        let model = harness.model

        await model.refreshHistory()
        XCTAssertEqual(model.callHistory.records.map(\.id), ["r3", "r2", "r1"])

        model.callHistory.stateFilter = .failed
        XCTAssertEqual(model.callHistory.filteredRecords.map(\.id), ["r2"])

        model.callHistory.stateFilter = .all
        model.callHistory.searchText = "beta prompt"
        XCTAssertEqual(model.callHistory.filteredRecords.map(\.id), ["r3"])

        model.callHistory.searchText = ""
        model.callHistory.agentFilter = agentA.id
        XCTAssertEqual(model.callHistory.filteredRecords.map(\.id), ["r2", "r1"])

        let summaries = CallHistoryAnalytics.agentSummaries(
            records: model.callHistory.records,
            currentNames: Dictionary(
                model.agents.map { ($0.id, $0.name) },
                uniquingKeysWith: { _, latest in latest }
            )
        )
        XCTAssertEqual(summaries.first { $0.agentID == agentA.id }?.calls, 2)
        XCTAssertEqual(summaries.first { $0.agentID == agentB.id }?.calls, 1)
        XCTAssertEqual(model.callHistory.totalCalls, 3)
        XCTAssertEqual(model.callHistory.succeededCount, 2)
        await model.shutdown()
    }

    func testTerminalEventTriggersAutomaticHistoryRefresh() async throws {
        let agent = makeTestAgent(name: "Auto Agent")
        let t0 = Date(timeIntervalSince1970: 60_000)
        let first = try makeRecord(
            id: "auto-1",
            targetAgentID: agent.id,
            targetAgentName: agent.name,
            createdAt: t0,
            finishedAt: t0.addingTimeInterval(1)
        )
        let store = FakeCallHistoryStore(records: [first])
        let harness = await makeUIHarness(agents: [agent], historyStore: store)
        let model = harness.model

        let initialLoaded = await pollUntil(timeout: .seconds(2), interval: .milliseconds(10)) {
            await MainActor.run { model.callHistory.records.count == 1 }
        }
        XCTAssertTrue(initialLoaded)

        let second = try makeRecord(
            id: "auto-2",
            targetAgentID: agent.id,
            targetAgentName: agent.name,
            createdAt: t0.addingTimeInterval(2),
            finishedAt: t0.addingTimeInterval(3)
        )
        try await store.append(second)
        model.ingest(event(1, .invocationUpdated(terminalSnapshot(
            id: "auto-2",
            targetAgentID: agent.id,
            createdAt: t0.addingTimeInterval(2),
            finishedAt: t0.addingTimeInterval(3)
        ))))
        let refreshed = await pollUntil(timeout: .seconds(2), interval: .milliseconds(10)) {
            await MainActor.run { model.callHistory.records.count == 2 }
        }
        XCTAssertTrue(refreshed)
        XCTAssertEqual(model.callHistory.records.map(\.id), ["auto-2", "auto-1"])
        await model.shutdown()
    }

    func testJSONLStoreRecordSurvivesSecondStoreAndHarness() async throws {
        let tempDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("call-history-ui-restart-\(UUID().uuidString)", isDirectory: true)
        defer {
            // 临时目录清理失败不影响断言结果。
            try? FileManager.default.removeItem(at: tempDirectory)
        }
        let agent = makeTestAgent(name: "Restart Agent")
        let t0 = Date(timeIntervalSince1970: 70_000)
        let record = try makeRecord(
            id: "restart-1",
            targetAgentID: agent.id,
            targetAgentName: agent.name,
            createdAt: t0,
            finishedAt: t0.addingTimeInterval(2)
        )
        let firstStore = JSONLCallHistoryStore(dataDirectory: tempDirectory)
        try await firstStore.append(record)

        let secondStore = JSONLCallHistoryStore(dataDirectory: tempDirectory)
        let harness = await makeUIHarness(agents: [agent], historyStore: secondStore)
        let model = harness.model

        let loaded = await pollUntil(timeout: .seconds(2), interval: .milliseconds(10)) {
            await MainActor.run { model.callHistory.records.contains { $0.id == "restart-1" } }
        }
        XCTAssertTrue(loaded)
        XCTAssertEqual(model.callHistory.records.first?.output, "output")
        await model.shutdown()
    }

    func testLoadFailureSurfacesErrorWithoutCrashing() async throws {
        let store = FakeCallHistoryStore(loadError: FakeCallHistoryError(message: "boom"))
        let harness = await makeUIHarness(historyStore: store)
        let model = harness.model

        await model.refreshHistory()
        XCTAssertEqual(model.callHistory.loadError, "boom")
        XCTAssertFalse(model.callHistory.isLoading)
        XCTAssertTrue(model.callHistory.records.isEmpty)
        await model.shutdown()
    }
}
