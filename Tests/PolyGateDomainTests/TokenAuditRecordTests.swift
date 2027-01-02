import Foundation
import XCTest
@testable import PolyGateDomain

final class TokenAuditRecordTests: XCTestCase {
    func testEqualityDetectsRemeintedTokenAndMemoryFlag() throws {
        let created = Date(timeIntervalSince1970: 100)
        let first = TokenAuditRecord(
            id: "inv",
            token: "token-a",
            agentID: "a",
            path: ["a"],
            invocationID: "inv",
            createdAt: created
        )
        let second = TokenAuditRecord(
            id: "inv",
            token: "token-b",
            agentID: "a",
            path: ["a"],
            invocationID: "inv",
            createdAt: created
        )
        XCTAssertNotEqual(first, second, "同一 id 重铸新 token 应被相等性判为变化")
        XCTAssertTrue(first.hasTokenInMemory)

        let decoded = try JSONDecoder().decode(TokenAuditRecord.self, from: try JSONEncoder().encode(first))
        XCTAssertEqual(decoded.token, "")
        XCTAssertFalse(decoded.hasTokenInMemory)
        XCTAssertNotEqual(decoded, first)
    }
}
