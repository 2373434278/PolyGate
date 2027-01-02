import XCTest
import PolyGateDomain
@testable import PolyGateUI

final class PermissionOptionStyleTests: XCTestCase {
    func testRejectAlwaysKindResolvesToDangerNotAccent() {
        let option = PermissionOption(optionId: "reject_always", name: "Always reject", kind: "reject_always")
        XCTAssertEqual(permissionOptionStyleIntent(option, index: 1), .danger)
    }

    func testAllowAlwaysKindResolvesToAccent() {
        let option = PermissionOption(optionId: "allow_always", name: "Always allow", kind: "allow_always")
        XCTAssertEqual(permissionOptionStyleIntent(option, index: 1), .accent)
    }

    func testAllowOnceKindResolvesToPrimary() {
        let option = PermissionOption(optionId: "allow_once", name: "Allow once", kind: "allow_once")
        XCTAssertEqual(permissionOptionStyleIntent(option, index: 1), .primary)
    }

    func testUnknownKindFallsBackByOptionIndex() {
        let first = PermissionOption(optionId: "custom-1", name: "Custom 1")
        let second = PermissionOption(optionId: "custom-2", name: "Custom 2")
        XCTAssertEqual(permissionOptionStyleIntent(first, index: 0), .primary)
        XCTAssertEqual(permissionOptionStyleIntent(second, index: 1), .danger)
    }
}
