import Foundation
import XCTest
@testable import PolyGateDomain

final class ContextUsageSnapshotTests: XCTestCase {
    func testNegativeUsageSizeAndCostAreNormalized() throws {
        let snapshot = ContextUsageSnapshot(used: -500, size: -10, costAmount: -2.5)
        XCTAssertEqual(snapshot.used, 0)
        XCTAssertEqual(snapshot.size, 0)
        XCTAssertEqual(snapshot.costAmount, 0)

        let infinite = ContextUsageSnapshot(used: 1, size: 10, costAmount: .infinity)
        XCTAssertNil(infinite.costAmount)

        let encoded = try JSONEncoder().encode(ContextUsageSnapshot(used: -3, size: 10, costAmount: -1, currency: "USD"))
        let decoded = try JSONDecoder().decode(ContextUsageSnapshot.self, from: encoded)
        XCTAssertEqual(decoded.used, 0)
        XCTAssertEqual(decoded.size, 10)
        XCTAssertEqual(decoded.costAmount, 0)
        XCTAssertEqual(decoded.currency, "USD")
    }
}
