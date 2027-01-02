import Foundation
import XCTest
@testable import PolyGateDomain

final class UpdateStartupConfirmationErrorTests: XCTestCase {
    func testEmptyRequestedVersionRendersAsMissing() {
        let empty = UpdateStartupConfirmationError.versionMismatch(requested: "", current: "1.2.3")
        XCTAssertEqual(empty.errorDescription, "更新启动确认版本缺失（当前 1.2.3）")

        let whitespace = UpdateStartupConfirmationError.versionMismatch(requested: "   ", current: nil)
        XCTAssertEqual(whitespace.errorDescription, "更新启动确认版本缺失（当前 未知）")

        let missing = UpdateStartupConfirmationError.missingRequestedVersion(current: "1.2.3")
        XCTAssertEqual(missing.errorDescription, "更新启动确认版本缺失（当前 1.2.3）")

        let mismatch = UpdateStartupConfirmationError.versionMismatch(requested: "1.3.0", current: "1.2.3")
        XCTAssertEqual(mismatch.errorDescription, "更新启动确认版本不匹配（请求 1.3.0，当前 1.2.3）")
    }
}
