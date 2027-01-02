import XCTest
import PolyGateDomain

final class CallHistoryDomainTests: XCTestCase {
    private func snapshot(
        id: String = "inv-1",
        target: String = "agent-a",
        state: InvocationState,
        prompt: String = "hello",
        output: String = "world",
        error: GatewayError? = nil,
        model: String? = "model-x",
        stopReason: String? = "end_turn",
        createdAt: Date,
        finishedAt: Date?
    ) -> InvocationSnapshot {
        InvocationSnapshot(
            id: id,
            rootID: id,
            targetAgentID: target,
            path: [target],
            cwd: "/tmp",
            prompt: prompt,
            model: model,
            state: state,
            output: output,
            stopReason: stopReason,
            error: error,
            createdAt: createdAt,
            updatedAt: finishedAt ?? createdAt,
            finishedAt: finishedAt
        )
    }

    func testNonTerminalSnapshotReturnsNilAndTerminalSnapshotNormalizesFinishedAt() throws {
        let created = Date(timeIntervalSince1970: 1_000)
        XCTAssertNil(CallHistoryRecord(
            snapshot: snapshot(state: .prompting, createdAt: created, finishedAt: nil),
            targetAgentName: "Agent A",
            usage: nil
        ))
        // 终态必须带结束时间：构造时缺失回退 updatedAt，保证“终态 ⇔ 有结束时间”不变量。
        let completed = snapshot(state: .completed, createdAt: created, finishedAt: nil)
        XCTAssertEqual(completed.finishedAt, created, "终态快照缺失结束时间时回退 updatedAt")
        let terminalSnapshot = snapshot(state: .failed, createdAt: created, finishedAt: nil)
        XCTAssertEqual(terminalSnapshot.finishedAt, created)
        let record = try XCTUnwrap(CallHistoryRecord(
            snapshot: terminalSnapshot,
            targetAgentName: "Agent A",
            usage: nil
        ))
        XCTAssertEqual(record.finishedAt, created)
        XCTAssertEqual(record.durationMilliseconds, 0)

        let started = snapshot(state: .starting, createdAt: created, finishedAt: created.addingTimeInterval(5))
        XCTAssertNil(started.finishedAt, "非终态快照忽略传入的 finishedAt")
    }

    func testNonTerminalOrNegativeDurationRecordDecodeIsRejected() throws {
        let created = Date(timeIntervalSince1970: 3_000)
        let record = try XCTUnwrap(CallHistoryRecord(
            snapshot: snapshot(state: .completed, createdAt: created, finishedAt: created.addingTimeInterval(1)),
            targetAgentName: "Agent A",
            usage: nil
        ))
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970
        let encoded = try encoder.encode(record)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970

        XCTAssertNoThrow(try decoder.decode(CallHistoryRecord.self, from: encoded))
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        var nonTerminal = object
        nonTerminal["state"] = InvocationState.prompting.rawValue
        let nonTerminalData = try JSONSerialization.data(withJSONObject: nonTerminal)
        XCTAssertThrowsError(try decoder.decode(CallHistoryRecord.self, from: nonTerminalData))

        var negativeDuration = object
        negativeDuration["durationMilliseconds"] = -5
        let negativeData = try JSONSerialization.data(withJSONObject: negativeDuration)
        XCTAssertThrowsError(try decoder.decode(CallHistoryRecord.self, from: negativeData))
    }

    func testCompletedSnapshotMapsAllFieldsAndDuration() throws {
        let created = Date(timeIntervalSince1970: 1_000)
        let finished = created.addingTimeInterval(1.5)
        let usage = ContextUsageSnapshot(
            used: 1200,
            size: 200_000,
            model: "model-x",
            costAmount: 0.01,
            currency: "USD"
        )
        let record = try XCTUnwrap(CallHistoryRecord(
            snapshot: snapshot(
                id: "inv-9",
                target: "agent-b",
                state: .completed,
                prompt: "ping prompt",
                output: "pong output",
                createdAt: created,
                finishedAt: finished
            ),
            targetAgentName: "Agent B",
            usage: usage
        ))
        XCTAssertEqual(record.schemaVersion, CallHistoryRecord.currentSchemaVersion)
        XCTAssertEqual(record.id, "inv-9")
        XCTAssertEqual(record.rootID, "inv-9")
        XCTAssertEqual(record.targetAgentID, "agent-b")
        XCTAssertEqual(record.targetAgentName, "Agent B")
        XCTAssertEqual(record.prompt, "ping prompt")
        XCTAssertEqual(record.output, "pong output")
        XCTAssertEqual(record.state, .completed)
        XCTAssertNil(record.error)
        XCTAssertEqual(record.stopReason, "end_turn")
        XCTAssertEqual(record.model, "model-x")
        XCTAssertEqual(record.createdAt, created)
        XCTAssertEqual(record.finishedAt, finished)
        XCTAssertEqual(record.durationMilliseconds, 1500)
        XCTAssertEqual(record.usage, usage)
    }

    func testFailedSnapshotPreservesErrorAndNegativeDurationClampsZero() throws {
        let created = Date(timeIntervalSince1970: 2_000)
        let finished = created.addingTimeInterval(-0.25)
        let error = GatewayError(code: .busy, message: "busy now")
        let record = try XCTUnwrap(CallHistoryRecord(
            snapshot: snapshot(
                state: .failed,
                output: "partial",
                error: error,
                createdAt: created,
                finishedAt: finished
            ),
            targetAgentName: "Agent A",
            usage: nil
        ))
        XCTAssertEqual(record.state, .failed)
        XCTAssertEqual(record.error, error)
        XCTAssertEqual(record.durationMilliseconds, 0)
        XCTAssertNil(record.usage)
    }

    func testAnalyticsAggregatesPerAgentAndSortsByCallsThenName() throws {
        let t0 = Date(timeIntervalSince1970: 10_000)
        func record(
            id: String,
            target: String,
            name: String,
            state: InvocationState,
            createdAt: Date,
            finishedAt: Date,
            error: GatewayError? = nil
        ) throws -> CallHistoryRecord {
            try XCTUnwrap(CallHistoryRecord(
                snapshot: snapshot(
                    id: id,
                    target: target,
                    state: state,
                    error: error,
                    createdAt: createdAt,
                    finishedAt: finishedAt
                ),
                targetAgentName: name,
                usage: nil
            ))
        }
        let e1 = GatewayError(code: .busy, message: "first")
        let e2 = GatewayError(code: .busy, message: "second")
        let records = [
            try record(id: "a1", target: "a", name: "Agent A", state: .completed, createdAt: t0, finishedAt: t0.addingTimeInterval(1)),
            try record(id: "a2", target: "a", name: "Agent A", state: .failed, createdAt: t0, finishedAt: t0.addingTimeInterval(3), error: e1),
            try record(id: "a3", target: "a", name: "Agent A", state: .cancelled, createdAt: t0, finishedAt: t0.addingTimeInterval(2)),
            try record(id: "b1", target: "b", name: "Beta", state: .completed, createdAt: t0, finishedAt: t0.addingTimeInterval(4)),
            try record(id: "b2", target: "b", name: "Beta", state: .failed, createdAt: t0, finishedAt: t0.addingTimeInterval(5), error: e2),
            try record(id: "c1", target: "c", name: "Alpha", state: .completed, createdAt: t0, finishedAt: t0.addingTimeInterval(4)),
            try record(id: "d1", target: "deleted", name: "Old Name", state: .completed, createdAt: t0, finishedAt: t0.addingTimeInterval(1)),
            try record(id: "e1", target: "unnamed", name: "", state: .completed, createdAt: t0, finishedAt: t0.addingTimeInterval(1))
        ]
        let summaries = CallHistoryAnalytics.agentSummaries(
            records: records,
            currentNames: ["a": "Renamed A"]
        )
        XCTAssertEqual(summaries.map(\.agentID), ["a", "b", "c", "deleted", "unnamed"])

        let a = try XCTUnwrap(summaries.first { $0.agentID == "a" })
        XCTAssertEqual(a.agentName, "Renamed A")
        XCTAssertEqual(a.calls, 3)
        XCTAssertEqual(a.succeeded, 1)
        XCTAssertEqual(a.failed, 1)
        XCTAssertEqual(a.cancelled, 1)
        XCTAssertEqual(a.successRate, 100.0 / 3.0, accuracy: 0.0001)
        XCTAssertEqual(a.totalDurationMilliseconds, 1000 + 3000 + 2000)
        XCTAssertEqual(a.averageDurationMilliseconds, 2000)
        XCTAssertEqual(a.lastCallAt, t0.addingTimeInterval(3))
        XCTAssertEqual(a.lastError, e1)
        XCTAssertEqual(a.id, "a")

        let b = try XCTUnwrap(summaries.first { $0.agentID == "b" })
        XCTAssertEqual(b.calls, 2)
        XCTAssertEqual(b.failed, 1)
        XCTAssertEqual(b.successRate, 50)
        XCTAssertEqual(b.lastError, e2)
        XCTAssertEqual(b.lastCallAt, t0.addingTimeInterval(5))

        let alpha = try XCTUnwrap(summaries.first { $0.agentID == "c" })
        XCTAssertEqual(alpha.agentName, "Alpha")
        let deleted = try XCTUnwrap(summaries.first { $0.agentID == "deleted" })
        XCTAssertEqual(deleted.agentName, "Old Name")
        let unnamed = try XCTUnwrap(summaries.first { $0.agentID == "unnamed" })
        XCTAssertEqual(unnamed.agentName, "unnamed")
    }
}
