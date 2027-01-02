import Foundation
import XCTest
@testable import PolyGateDomain

final class SemVerTests: XCTestCase {
    func testParsesStrictVersionsAndRejectsInvalidForms() {
        XCTAssertEqual(SemVer("1.5.0")?.description, "1.5.0")
        XCTAssertEqual(SemVer("1.5.0-beta.1")?.description, "1.5.0-beta.1")
        XCTAssertEqual(SemVer("1.5.0+meta")?.description, "1.5.0")
        XCTAssertNil(SemVer("1.2"))
        XCTAssertNil(SemVer("v1.5.0"))
        XCTAssertNil(SemVer("01.5.0"))
        XCTAssertNil(SemVer("1.5.0-beta.01"))
        XCTAssertNil(SemVer("1.5.0 "))
        XCTAssertNil(SemVer("1.5.0-"))
        XCTAssertNil(SemVer("1.5.x"))
        XCTAssertNil(SemVer("999999999999999999999999.0.0"))
    }

    func testPrereleaseOrdersBelowReleaseAndByNumericThenLexicalRules() {
        let release = SemVer("1.5.0")
        let alpha = SemVer("1.5.0-alpha")
        let alphaOne = SemVer("1.5.0-alpha.1")
        let beta = SemVer("1.5.0-beta")
        let nextPatch = SemVer("1.5.1")
        XCTAssertNotNil(release)
        XCTAssertNotNil(alpha)
        XCTAssertNotNil(alphaOne)
        XCTAssertNotNil(beta)
        XCTAssertNotNil(nextPatch)
        guard let release, let alpha, let alphaOne, let beta, let nextPatch else { return }
        XCTAssertTrue(alpha < alphaOne)
        XCTAssertTrue(alphaOne < beta)
        XCTAssertTrue(beta < release)
        XCTAssertTrue(release < nextPatch)
    }

    func testConstraintParsesCombinedComparators() throws {
        let constraint = try VersionConstraint(">=1.5.0 <2.0.0")
        XCTAssertTrue(constraint.isSatisfied(by: "1.5.0"))
        XCTAssertTrue(constraint.isSatisfied(by: "1.9.9"))
        XCTAssertFalse(constraint.isSatisfied(by: "2.0.0"))
        XCTAssertFalse(constraint.isSatisfied(by: "1.4.9"))
        let joined = try VersionConstraint(">= 1.5.0&&< 2.0.0")
        XCTAssertEqual(joined, constraint)
        let exact = try VersionConstraint("=1.5.0")
        XCTAssertTrue(exact.isSatisfied(by: "1.5.0"))
        XCTAssertFalse(exact.isSatisfied(by: "1.5.1"))
        let bare = try VersionConstraint("1.5.0")
        XCTAssertTrue(bare.isSatisfied(by: "1.5.0"))
    }

    func testConstraintRejectsUnsupportedSyntaxAndMalformedVersions() {
        XCTAssertThrowsError(try VersionConstraint(""))
        XCTAssertThrowsError(try VersionConstraint("   "))
        XCTAssertThrowsError(try VersionConstraint("^1.5.0"))
        XCTAssertThrowsError(try VersionConstraint("~1.5.0"))
        XCTAssertThrowsError(try VersionConstraint(">=1.5.0 || <2.0.0"))
        XCTAssertThrowsError(try VersionConstraint(">=1.5.0 &&"))
        XCTAssertThrowsError(try VersionConstraint(">=1.5"))
        XCTAssertThrowsError(try VersionConstraint(">=1.5.0<2.0.0"))
        XCTAssertThrowsError(try VersionConstraint(Array(repeating: ">=1.0.0", count: 17).joined(separator: " ")))
    }

    func testConstraintSplitsOnCarriageReturnAndUnicodeWhitespace() throws {
        let crlf = try VersionConstraint(">=1.5.0\r\n<2.0.0")
        XCTAssertEqual(crlf.terms.count, 2)
        XCTAssertTrue(crlf.isSatisfied(by: "1.7.0"))
        XCTAssertFalse(crlf.isSatisfied(by: "2.0.0"))
        let nbsp = try VersionConstraint(">=1.5.0\u{00A0}<2.0.0")
        XCTAssertEqual(nbsp, crlf)
    }

    func testConstraintPrereleaseAndVersionStringEvaluation() throws {
        let constraint = try VersionConstraint(">=1.5.0")
        let stable = try XCTUnwrap(SemVer("1.5.0"))
        let prerelease = try XCTUnwrap(SemVer("1.5.0-beta.1"))
        XCTAssertTrue(constraint.isSatisfied(by: stable))
        XCTAssertFalse(constraint.isSatisfied(by: prerelease))
        XCTAssertFalse(constraint.isSatisfied(by: "not-a-version"))
        XCTAssertTrue(constraint.isSatisfied(by: "1.6.0"))
    }
}
