import Foundation
import XCTest
@testable import PolyGateDomain

final class AgentVersionTests: XCTestCase {
    func testNumericPrereleaseOrdersBelowAlphanumeric() {
        XCTAssertFalse(AgentVersion.meetsMinimum("2.0.0-1", minimumVersion: "2.0.0-alpha"))
        XCTAssertTrue(AgentVersion.meetsMinimum("2.0.0-alpha", minimumVersion: "2.0.0-1"))
    }

    func testMultiIdentifierPrereleaseOrdersNumericIdentifiersByValue() {
        XCTAssertFalse(AgentVersion.meetsMinimum("2.0.0-beta.2", minimumVersion: "2.0.0-beta.11"))
        XCTAssertTrue(AgentVersion.meetsMinimum("2.0.0-beta.11", minimumVersion: "2.0.0-beta.2"))
    }

    func testMalformedPrereleaseIdentifiersFailClosed() {
        for version in ["2.0.0-rc..1", "2.0.0-a.", "2.0.0-", "2.0.0-01", "2.0.0-rc.02", "2.0.0-beta!"] {
            XCTAssertFalse(AgentVersion.meetsMinimum(version, minimumVersion: "1.0.0"), version)
        }
        XCTAssertTrue(AgentVersion.meetsMinimum("2.0.0+build.7", minimumVersion: "2.0.0"))
        XCTAssertFalse(AgentVersion.meetsMinimum("2.0.0-beta.1", minimumVersion: "2.0.0"))
    }
}
