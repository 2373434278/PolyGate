import Foundation
import XCTest
@testable import PolyGateDomain

final class AppVersionTests: XCTestCase {
    private func infoPlistURL() -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Support/Info.plist")
    }

    func testFallbackVersionStringMatchesInfoPlistVersion() throws {
        let data = try Data(contentsOf: infoPlistURL())
        let plist = try PropertyListSerialization.propertyList(from: data, options: [], format: nil)
        guard let dictionary = plist as? [String: Any] else {
            XCTFail("Support/Info.plist 不是字典")
            return
        }
        XCTAssertEqual(dictionary["CFBundleShortVersionString"] as? String, AppVersion.resolvedVersionString(plistVersion: nil))
    }

    func testResolvedVersionStringCanonicalizesPlistVersion() {
        XCTAssertEqual(AppVersion.resolvedVersionString(plistVersion: "v0.1.3"), "0.1.3")
        XCTAssertEqual(AppVersion.resolvedVersionString(plistVersion: " 0.1.3 "), "0.1.3")
        // 存在但无法解析的 plist 原文保留下来以便诊断，不静默伪装成编译期默认版本。
        XCTAssertEqual(AppVersion.resolvedVersionString(plistVersion: "not-a-version"), "not-a-version")
        XCTAssertEqual(AppVersion.resolvedVersionString(plistVersion: ""), "0.1.3")
        XCTAssertEqual(AppVersion.resolvedVersionString(plistVersion: "   "), "0.1.3")
    }

    func testVersionComparisonOrdersComponentsNumerically() {
        let older = AppVersion("v0.9.9")
        let newer = AppVersion("v0.10.0")
        XCTAssertNotNil(older)
        XCTAssertNotNil(newer)
        guard let older, let newer else { return }
        XCTAssertTrue(newer > older)
        XCTAssertFalse(newer == older)
        XCTAssertEqual(AppVersion("v1.2.3"), AppVersion("1.2.3"))
        XCTAssertEqual(AppVersion("  V1.2.3 ")?.description, "1.2.3")
    }

    func testVersionRejectsInvalidForms() {
        XCTAssertNil(AppVersion("1.2"))
        XCTAssertNil(AppVersion("1.2.3-beta.1"))
        XCTAssertNil(AppVersion("1.2.x"))
        XCTAssertNil(AppVersion("1.2.3.4"))
        XCTAssertNil(AppVersion("1.02.3"))
        XCTAssertNil(AppVersion("01.2.3"))
        XCTAssertNil(AppVersion("v"))
        XCTAssertNil(AppVersion(""))
        XCTAssertNotNil(AppVersion("0.0.0"))
        XCTAssertEqual(AppVersion("0.1.0")?.description, "0.1.0")
    }
}
