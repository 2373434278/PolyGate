import Foundation
import XCTest
@testable import PolyGateDomain

final class AgentObservedInfoTests: XCTestCase {
    func testObservedEmptyListsOverwriteStaleObservations() {
        let first = AgentObservedInfo(
            models: ["m1"],
            modelOptions: [ModelInfo(id: "m1")],
            modes: ["ask"],
            modeOptions: [ApprovalModeOption(id: "ask")],
            updatedAt: Date(timeIntervalSince1970: 10)
        )
        let reset = AgentObservedInfo(
            models: [],
            modelOptions: [],
            modes: [],
            modeOptions: [],
            updatedAt: Date(timeIntervalSince1970: 20)
        )
        let merged = first.merging(reset)
        XCTAssertEqual(merged.models, [], "已观测到空列表应清空旧模型列表")
        XCTAssertEqual(merged.modelOptions, [])
        XCTAssertEqual(merged.modes, [])
        XCTAssertEqual(merged.modeOptions, [])
        XCTAssertEqual(merged.updatedAt, reset.updatedAt)
    }

    func testObservationWithoutFieldChangeKeepsExistingLists() {
        let first = AgentObservedInfo(models: ["m1"], updatedAt: Date(timeIntervalSince1970: 10))
        let identityOnly = AgentObservedInfo(supportsHTTPMCP: true, updatedAt: Date(timeIntervalSince1970: 20))
        let merged = first.merging(identityOnly)
        XCTAssertEqual(merged.models, ["m1"])
        XCTAssertEqual(merged.supportsHTTPMCP, true)
        XCTAssertEqual(merged.updatedAt, identityOnly.updatedAt)
    }

    func testStaleObservationIsIgnored() {
        let newer = AgentObservedInfo(models: ["m2"], updatedAt: Date(timeIntervalSince1970: 20))
        let older = AgentObservedInfo(models: ["m1"], updatedAt: Date(timeIntervalSince1970: 10))
        XCTAssertEqual(newer.merging(older), newer)
    }
}
