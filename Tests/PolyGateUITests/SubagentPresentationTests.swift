import Foundation
import XCTest
@testable import PolyGateUI
import PolyGateDomain

@MainActor
final class SubagentPresentationTests: XCTestCase {
    private func record(
        id: String,
        parent: String = "root",
        capabilities: SubagentCapabilities? = nil,
        state: SubagentState? = nil
    ) -> SubagentSessionRecord {
        SubagentSessionRecord(
            id: id,
            invocationID: "inv-1",
            parentSessionID: parent,
            capabilities: capabilities,
            state: state
        )
    }

    func testRowsBuildStableDepthOrderForNestedChildren() {
        let records = [
            record(id: "child-2", parent: "root"),
            record(id: "grand-1", parent: "child-1"),
            record(id: "child-1", parent: "root"),
            record(id: "great-1", parent: "grand-1"),
            record(id: "child-2-b", parent: "child-2"),
        ]
        let rows = SubagentPresentation.rows(from: records)
        XCTAssertEqual(rows.map(\.id), ["child-2", "child-2-b", "child-1", "grand-1", "great-1"])
        XCTAssertEqual(rows.map(\.depth), [0, 1, 0, 1, 2])
    }

    func testRowsHandleCyclesAndSelfParentsWithoutHangingOrDropping() {
        let cyc = [
            record(id: "a", parent: "b"),
            record(id: "b", parent: "a"),
            record(id: "self", parent: "self"),
        ]
        let rows = SubagentPresentation.rows(from: cyc)
        XCTAssertEqual(rows.count, 3)
        XCTAssertEqual(Set(rows.map(\.id)), Set(["a", "b", "self"]))
        XCTAssertEqual(rows.first?.id, "a")
        XCTAssertEqual(rows.first?.depth, 0)

        let selfOnly = [record(id: "solo", parent: "solo")]
        let selfRows = SubagentPresentation.rows(from: selfOnly)
        XCTAssertEqual(selfRows.map(\.id), ["solo"])
        XCTAssertEqual(selfRows.map(\.depth), [0])
    }

    func testStateTextDistinguishesTerminalAndActiveStates() {
        let previous = PGI18n.language
        defer { PGI18n.language = previous }
        PGI18n.language = .zhCN

        let disconnected = "连接已断开"
        let unconfirmed = "状态未确认"
        let terminalStates: [SubagentState?] = [
            .running,
            .requiresAction,
            .unobservable,
            .other(state: "paused", raw: "{\"state\":\"paused\"}"),
            nil,
        ]
        for state in terminalStates {
            let text = SubagentPresentation.stateText(
                for: record(id: "c", state: state),
                invocationIsTerminal: true
            )
            XCTAssertEqual(text, "\(disconnected) · \(unconfirmed)")
            XCTAssertTrue(text.hasPrefix("\(disconnected) · "))
            XCTAssertTrue(text.hasSuffix(unconfirmed))
            XCTAssertFalse(text.contains("运行中"))
            XCTAssertFalse(text.contains("需要操作"))
            XCTAssertFalse(text.contains("状态不可观测"))
            XCTAssertFalse(text.contains("未知状态"))
        }

        let terminalIdle = SubagentPresentation.stateText(
            for: record(id: "c", state: .idle(stopReason: "end_turn", error: nil)),
            invocationIsTerminal: true
        )
        XCTAssertEqual(terminalIdle, "\(disconnected) · 最后状态：空闲 (end_turn)")

        let terminalIdleWithError = SubagentPresentation.stateText(
            for: record(id: "c", state: .idle(stopReason: "cancelled", error: SubagentError(code: 9, message: "boom"))),
            invocationIsTerminal: true
        )
        XCTAssertEqual(terminalIdleWithError, "\(disconnected) · 最后状态：空闲 (cancelled) [9: boom]")

        XCTAssertEqual(
            SubagentPresentation.stateText(for: record(id: "c", state: nil), invocationIsTerminal: false),
            "状态未确认"
        )
        XCTAssertEqual(
            SubagentPresentation.stateText(for: record(id: "c", state: .running), invocationIsTerminal: false),
            "运行中"
        )
        XCTAssertEqual(
            SubagentPresentation.stateText(for: record(id: "c", state: .requiresAction), invocationIsTerminal: false),
            "需要操作"
        )
        XCTAssertEqual(
            SubagentPresentation.stateText(for: record(id: "c", state: .unobservable), invocationIsTerminal: false),
            "状态不可观测"
        )
        XCTAssertEqual(
            SubagentPresentation.stateText(for: record(id: "c", state: .other(state: "paused", raw: "{}")), invocationIsTerminal: false),
            "未知状态 (paused)"
        )
        XCTAssertEqual(
            SubagentPresentation.stateText(
                for: record(id: "c", state: .idle(stopReason: nil, error: SubagentError(code: 3, message: "bad"))),
                invocationIsTerminal: false
            ),
            "空闲 [3: bad]"
        )
    }

    func testCanCancelRequiresActiveInvocationAndCapability() {
        let cancelable = record(id: "c", capabilities: SubagentCapabilities(canCancel: true), state: .running)
        let nonCancelable = record(id: "c", capabilities: SubagentCapabilities(canCancel: false), state: .running)
        let unknown = record(id: "c", state: .running)

        XCTAssertTrue(SubagentPresentation.canCancel(cancelable, invocationIsTerminal: false))
        XCTAssertFalse(SubagentPresentation.canCancel(cancelable, invocationIsTerminal: true))
        XCTAssertFalse(SubagentPresentation.canCancel(nonCancelable, invocationIsTerminal: false))
        XCTAssertFalse(SubagentPresentation.canCancel(nonCancelable, invocationIsTerminal: true))
        XCTAssertFalse(SubagentPresentation.canCancel(unknown, invocationIsTerminal: false))
        XCTAssertFalse(SubagentPresentation.canCancel(unknown, invocationIsTerminal: true))
    }

    func testEnglishTerminalIdleKeepsSpaceAfterColon() {
        let previous = PGI18n.language
        defer { PGI18n.language = previous }
        PGI18n.language = .en

        let text = SubagentPresentation.stateText(
            for: record(id: "c", state: .idle(stopReason: "end_turn", error: nil)),
            invocationIsTerminal: true
        )
        XCTAssertEqual(text, "Disconnected · Last state: Idle (end_turn)")
        XCTAssertEqual(
            SubagentPresentation.stateText(for: record(id: "c", state: .running), invocationIsTerminal: true),
            "Disconnected · Status unconfirmed"
        )
    }
}
