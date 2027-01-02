import Foundation
import XCTest
@testable import PolyGateDomain

final class GatewayLimitsTests: XCTestCase {
    func testSettingsInitializerClampsOutOfRangeValues() {
        let invalid = GatewayLimitSettings(
            maxConcurrent: 0,
            maxDepth: 100,
            invocationTimeoutSeconds: -5,
            permissionTimeoutSeconds: 0,
            maxPromptBytes: 1,
            maxOutputCharacters: 999
        )
        let limits = GatewayLimits(settings: invalid)
        XCTAssertEqual(limits.maxConcurrent, 1)
        XCTAssertEqual(limits.maxDepth, 32)
        XCTAssertEqual(limits.invocationTimeout, .seconds(1))
        XCTAssertEqual(limits.permissionTimeout, .seconds(1))
        XCTAssertEqual(limits.maxPromptBytes, 1_024)
        XCTAssertEqual(limits.maxOutputCharacters, 1_000)

        let upper = GatewayLimits(settings: GatewayLimitSettings(maxConcurrent: 1_000, maxDepth: 500))
        XCTAssertEqual(upper.maxConcurrent, 256)
        XCTAssertEqual(upper.maxDepth, 32)
    }

    func testValidationErrorMessagesUseActualJSONKeysAndDerivedBounds() {
        let timeout = GatewayLimitSettingsValidationError.invocationTimeoutOutOfRange(0)
        XCTAssertEqual(timeout.errorDescription, "invocationTimeoutSeconds 必须在 1–86400 秒之间（当前 0）")
        let permission = GatewayLimitSettingsValidationError.permissionTimeoutOutOfRange(0)
        XCTAssertEqual(permission.errorDescription, "permissionTimeoutSeconds 必须在 1–86400 秒之间（当前 0）")
        let concurrent = GatewayLimitSettingsValidationError.maxConcurrentOutOfRange(999)
        XCTAssertEqual(concurrent.errorDescription, "maxConcurrent 必须在 1–256 之间（当前 999）")
        let prompt = GatewayLimitSettingsValidationError.maxPromptBytesOutOfRange(0)
        XCTAssertTrue((prompt.errorDescription ?? "").contains("1024–16777216"))
        let output = GatewayLimitSettingsValidationError.maxOutputCharactersOutOfRange(0)
        XCTAssertTrue((output.errorDescription ?? "").contains("1000–10000000"))
    }

    func testTeardownBudgetStrictlyExceedsAllPhaseWaits() {
        let phaseSeconds = Double(
            GatewayTeardown.cancelWaitSeconds
                + GatewayTeardown.stdinCloseWaitSeconds
                + GatewayTeardown.terminateWaitSeconds
        ) + Double(GatewayTeardown.sigkillWaitMilliseconds) / 1_000
        XCTAssertGreaterThan(Double(GatewayTeardown.appShutdownSeconds), phaseSeconds)
    }
}
