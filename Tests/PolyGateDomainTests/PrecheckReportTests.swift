import Foundation
import XCTest
@testable import PolyGateDomain

final class PrecheckReportTests: XCTestCase {
    func testFailureCodeCannotBeSilentlyClearedByMarkingPassed() {
        var step = PrecheckStep(key: "target", title: "Target", subtitle: "sub", passed: false)
        step.code = .busy
        step.passed = true
        XCTAssertFalse(step.passed, "失败步骤不应被静默改为通过")
        XCTAssertEqual(step.code, .busy)

        let report = InvokePrecheckReport(ok: true, steps: [step], message: "x")
        XCTAssertFalse(report.ok)
        XCTAssertEqual(report.code, .busy)
    }

    func testFailureAndPassTransitionsAreOrderIndependent() {
        var failureFirst = PrecheckStep(key: "a", title: "A", subtitle: "", passed: false)
        failureFirst.passed = false
        failureFirst.code = .invalidArgument
        XCTAssertFalse(failureFirst.passed)
        XCTAssertEqual(failureFirst.code, .invalidArgument)

        var pending = PrecheckStep(key: "b", title: "B", subtitle: "", passed: false)
        pending.passed = true
        XCTAssertTrue(pending.passed)
        XCTAssertNil(pending.code)
        pending.code = .timeout
        XCTAssertFalse(pending.passed)
        XCTAssertEqual(pending.code, .timeout)
    }

    func testDecodeRejectsPassedStepWithErrorCodeAndPreservesJSONShape() throws {
        let step = PrecheckStep(key: "target", title: "Target", subtitle: "sub", passed: false, code: .busy, detail: "d")
        let data = try JSONEncoder().encode(step)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(object["passed"] as? Bool, false)
        XCTAssertEqual(object["code"] as? String, "BUSY")
        let decoded = try JSONDecoder().decode(PrecheckStep.self, from: data)
        XCTAssertEqual(decoded, step)

        var contradictory = object
        contradictory["passed"] = true
        let bad = try JSONSerialization.data(withJSONObject: contradictory)
        XCTAssertThrowsError(try JSONDecoder().decode(PrecheckStep.self, from: bad))
    }
}
