import XCTest
@testable import PolyGateDomain

final class InvocationStateMachineTests: XCTestCase {
    private let allStates = InvocationState.allCases

    /// 计划中的唯一合法迁移表。
    private let expectedTable: [InvocationState: [InvocationState]] = [
        .starting: [.initializing, .failed, .cancelled],
        .initializing: [.creatingSession, .failed, .cancelled],
        .creatingSession: [.prompting, .failed, .cancelled],
        .prompting: [.waitingForPermission, .completed, .failed, .cancelled],
        .waitingForPermission: [.prompting, .failed, .cancelled],
        .completed: [],
        .failed: [],
        .cancelled: []
    ]

    func testEveryAllowedTransitionSucceeds() throws {
        for from in allStates {
            let allowed = try XCTUnwrap(expectedTable[from])
            XCTAssertFalse(allowed.contains(from), "\(from) 不应允许自迁移")
            for to in allowed {
                var machine = InvocationStateMachine(initial: from)
                XCTAssertTrue(InvocationStateMachine.allows(from: from, to: to))
                XCTAssertNoThrow(try machine.transition(to: to))
                XCTAssertEqual(machine.state, to)
            }
        }
    }

    func testTerminalStatesRejectAllTransitions() {
        for terminal in [InvocationState.completed, .failed, .cancelled] {
            XCTAssertTrue(terminal.isTerminal)
            XCTAssertFalse(terminal.isActive)
            for to in allStates {
                var machine = InvocationStateMachine(initial: terminal)
                XCTAssertThrowsError(try machine.transition(to: to)) { error in
                    XCTAssertEqual(error as? InvalidStateTransition, InvalidStateTransition(from: terminal, to: to))
                }
                XCTAssertEqual(machine.state, terminal, "终态 \(terminal) 失败后不得改变状态")
            }
        }
        for active in [InvocationState.starting, .initializing, .creatingSession, .prompting, .waitingForPermission] {
            XCTAssertFalse(active.isTerminal)
            XCTAssertTrue(active.isActive)
        }
    }

    func testSkipTransitionsRejected() {
        let skips: [(InvocationState, InvocationState)] = [
            (.starting, .creatingSession),
            (.starting, .prompting),
            (.starting, .waitingForPermission),
            (.starting, .completed),
            (.initializing, .prompting),
            (.initializing, .completed),
            (.creatingSession, .completed),
            (.creatingSession, .waitingForPermission),
            (.prompting, .initializing),
            (.prompting, .creatingSession),
            (.prompting, .starting),
            (.waitingForPermission, .completed),
            (.waitingForPermission, .creatingSession),
            (.waitingForPermission, .initializing)
        ]
        for (from, to) in skips {
            var machine = InvocationStateMachine(initial: from)
            XCTAssertThrowsError(try machine.transition(to: to), "\(from) → \(to) 应被拒绝") { error in
                XCTAssertEqual(error as? InvalidStateTransition, InvalidStateTransition(from: from, to: to))
                XCTAssertTrue(error.localizedDescription.contains("非法状态迁移"))
            }
            XCTAssertEqual(machine.state, from)
        }
    }

    func testAllPairsMatchTransitionTable() {
        for from in allStates {
            XCTAssertEqual(
                Set(InvocationStateMachine.allowedTransitions(from: from)),
                Set(expectedTable[from] ?? []),
                "allowedTransitions(\(from)) 与计划表不一致"
            )
            for to in allStates {
                let expected = expectedTable[from]?.contains(to) ?? false
                XCTAssertEqual(
                    InvocationStateMachine.allows(from: from, to: to),
                    expected,
                    "\(from) → \(to)"
                )
            }
        }
    }

    func testWaitingForPermissionReturnsToPromptingOnly() throws {
        var machine = InvocationStateMachine(initial: .waitingForPermission)
        try machine.transition(to: .prompting)
        XCTAssertEqual(machine.state, .prompting)
        try machine.transition(to: .completed)
        XCTAssertEqual(machine.state, .completed)
        XCTAssertThrowsError(try machine.transition(to: .prompting))
    }

    func testInitialStateIsStarting() {
        let machine = InvocationStateMachine()
        XCTAssertEqual(machine.state, .starting)
    }
}

final class OutputBufferTests: XCTestCase {
    func testAccumulatesUnderLimit() {
        var buffer = OutputBuffer(limit: 10)
        XCTAssertTrue(buffer.append("hello"))
        XCTAssertTrue(buffer.append(" world"))
        XCTAssertTrue(buffer.isTruncated)
        XCTAssertEqual(buffer.text, "hello worl\n\n[PolyGate truncated output at 10 characters]")
    }

    func testExactLimitNotTruncatedUntilMoreArrives() {
        var buffer = OutputBuffer(limit: 5)
        buffer.append("abcde")
        XCTAssertFalse(buffer.isTruncated)
        XCTAssertEqual(buffer.text, "abcde")
        XCTAssertTrue(buffer.append("f"))
        XCTAssertTrue(buffer.isTruncated)
        XCTAssertEqual(buffer.text, "abcde\n\n[PolyGate truncated output at 5 characters]")
    }

    func testIgnoresFurtherTextAfterTruncation() {
        var buffer = OutputBuffer(limit: 3)
        buffer.append("abcdef")
        XCTAssertEqual(buffer.text, "abc\n\n[PolyGate truncated output at 3 characters]")
        XCTAssertFalse(buffer.append("more"))
        XCTAssertEqual(buffer.text, "abc\n\n[PolyGate truncated output at 3 characters]")
    }

    func testDefaultMarkerUses32000Characters() {
        var buffer = OutputBuffer()
        buffer.append(String(repeating: "x", count: 32_001))
        XCTAssertTrue(buffer.isTruncated)
        XCTAssertTrue(buffer.text.hasSuffix("\n\n[PolyGate truncated output at 32000 characters]"))
        XCTAssertEqual(buffer.text.count, 32_000 + "\n\n[PolyGate truncated output at 32000 characters]".count)
    }

    func testGraphemeMergedBoundaryStillFitsWithoutTruncation() {
        var buffer = OutputBuffer(limit: 2)
        XCTAssertTrue(buffer.append("e"))
        XCTAssertTrue(buffer.append("\u{0301}b"))
        XCTAssertFalse(buffer.isTruncated, "合并后的 \"éb\" 只有 2 个 Character，不应截断")
        XCTAssertEqual(buffer.text, "e\u{0301}b")
    }

    func testTruncationKeepsExactlyLimitCharactersAfterBoundaryMerge() {
        var buffer = OutputBuffer(limit: 2)
        XCTAssertTrue(buffer.append("e"))
        XCTAssertTrue(buffer.append("\u{0301}bc"))
        XCTAssertTrue(buffer.isTruncated)
        XCTAssertEqual(buffer.text, "e\u{0301}b\n\n[PolyGate truncated output at 2 characters]")
    }
}

final class GatewayErrorTests: XCTestCase {
    func testAllFixedCodesPresent() {
        let codes = GatewayErrorCode.allCases.map(\.rawValue)
        XCTAssertEqual(codes, [
            "UNAUTHORIZED", "AGENT_NOT_FOUND", "AGENT_DISABLED", "MODEL_UNAVAILABLE",
            "PERMISSION_MODE_UNAVAILABLE",
            "SELF_CALL_REJECTED", "RECURSION_REJECTED", "DEPTH_EXCEEDED", "BUSY",
            "INVALID_ARGUMENT", "INVALID_CWD", "PROMPT_TOO_LARGE", "TIMEOUT",
            "CANCELLED", "TARGET_EXITED", "PROTOCOL_ERROR", "AGENT_ERROR",
            "RUNTIME_NOT_INSTALLED", "PLUGIN_NOT_INSTALLED", "PLUGIN_INTEGRITY_FAILED",
            "PLUGIN_INCOMPATIBLE"
        ])
    }

    func testMCPMessageFormat() {
        let error = GatewayError(code: .agentNotFound, message: "未知 Agent")
        XCTAssertEqual(error.mcpMessage, "AGENT_NOT_FOUND: 未知 Agent")
    }
}
