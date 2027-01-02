import Foundation
import XCTest
@testable import PolyGateDomain

final class PermissionDomainTests: XCTestCase {
    func testApprovalModeEncodeNormalizesModeIDAndRejectsEmptyID() throws {
        let encoded = try JSONEncoder().encode(ApprovalMode.mode(" ask "))
        XCTAssertEqual(String(data: encoded, encoding: .utf8), "\"mode:ask\"")
        let decoded = try JSONDecoder().decode(ApprovalMode.self, from: encoded)
        XCTAssertEqual(decoded, .mode("ask"))

        for invalid in [ApprovalMode.mode(" "), .mode("")] {
            XCTAssertThrowsError(try JSONEncoder().encode(invalid))
        }
        XCTAssertNoThrow(try JSONEncoder().encode(ApprovalMode.manual))
    }

    func testApprovalModeOptionTrimsIDAndNameFallbacks() {
        let option = ApprovalModeOption(id: "  ask  ", name: " Ask ")
        XCTAssertEqual(option.id, "ask")
        XCTAssertEqual(option.name, "Ask")

        let blankID = ApprovalModeOption(id: "  ", name: "Auto")
        XCTAssertEqual(blankID.id, "Auto")
        XCTAssertEqual(blankID.name, "Auto")

        let nameFallback = ApprovalModeOption(id: " ask ")
        XCTAssertEqual(nameFallback.name, "ask")
    }

    func testPermissionRequestDeduplicatesAndDropsEmptyOptionIDs() throws {
        let request = PermissionRequest(
            id: "p",
            invocationID: "i",
            toolCallTitle: "t",
            options: [
                PermissionOption(optionId: "allow", name: "Allow"),
                PermissionOption(optionId: "allow", name: "Allow again"),
                PermissionOption(optionId: "", name: "Empty")
            ]
        )
        XCTAssertEqual(request.options.map(\.optionId), ["allow"])
        XCTAssertEqual(request.resolution(forOptionID: "allow"), .selected("allow"))
        XCTAssertNil(request.resolution(forOptionID: "allow again"))

        let decoded = try JSONDecoder().decode(PermissionRequest.self, from: try JSONEncoder().encode(request))
        XCTAssertEqual(decoded, request)
    }
}
