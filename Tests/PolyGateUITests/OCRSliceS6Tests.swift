import XCTest
@testable import PolyGateUI
import PolyGateDomain

final class OCRSliceS6Tests: XCTestCase {
    @MainActor
    func testGatewayLimitsApplyFailureRestoresInMemoryConfigAndKeepsDiskSave() async {
        let config = GatewayConfig(port: 7432, ingressToken: "test-ingress-token")
        let harness = await makeUIHarness(config: config)
        let model = harness.model
        let originalLimit = config.limits.maxConcurrent
        let targetLimit = originalLimit == 8 ? 9 : 8

        model.limitsDraft.maxConcurrent = String(targetLimit)
        model.limitsApplyHandler = { "apply failed" }
        await model.saveGatewayLimits()

        XCTAssertEqual(harness.configProvider.saved().limits.maxConcurrent, targetLimit)
        XCTAssertEqual(model.config?.limits.maxConcurrent, originalLimit)
        XCTAssertEqual(model.runtime?.config.limits.maxConcurrent, originalLimit)
        XCTAssertNotNil(model.errorBanner)
    }

    func testLimitsDraftReportsFieldForNonIntegerAndOverflow() {
        var draft = GatewayLimitsDraft()
        draft.maxConcurrent = "abc"
        XCTAssertThrowsError(try draft.makeSettings()) { error in
            XCTAssertEqual(error as? GatewayLimitsDraftError, .notAnInteger(field: .maxConcurrent))
        }

        draft = GatewayLimitsDraft()
        draft.maxOutputCharacters = "99999999999999999999"
        XCTAssertThrowsError(try draft.makeSettings()) { error in
            XCTAssertEqual(error as? GatewayLimitsDraftError, .integerOverflow(field: .maxOutputCharacters))
        }
    }

    func testInvokeDraftReplayCopyGeneratesNewIdentityAndClearsPrecheck() {
        let original = InvokeDraft(targetAgentID: "agent-1", prompt: "hello", cwd: "/tmp")
        let copy = original.replayCopy()

        XCTAssertNotEqual(copy.id, original.id)
        XCTAssertNil(copy.precheck)
        XCTAssertEqual(copy.targetAgentID, original.targetAgentID)
        XCTAssertEqual(copy.prompt, original.prompt)
        XCTAssertEqual(copy.cwd, original.cwd)
    }
}
