import Foundation
import XCTest
@testable import PolyGateDomain

final class ToolCallDetailTests: XCTestCase {
    func testMergingNilKeepsOldValueAndEmptyValuesClear() {
        let base = ToolCallDetail(
            id: "tool-1",
            name: "read",
            title: "Read file",
            kind: "read",
            status: "running",
            rawInput: "{}",
            rawOutput: "out",
            contentText: "text",
            diffPath: "a.swift",
            diffOld: "old",
            diffNew: "new",
            locations: [ToolLocation(path: "a.swift", line: 1)]
        )
        let cleared = base.merging(
            name: nil,
            title: nil,
            kind: nil,
            status: "",
            rawInput: nil,
            rawOutput: "",
            contentText: "",
            diffPath: nil,
            diffOld: nil,
            diffNew: nil,
            locations: []
        )
        XCTAssertEqual(cleared.name, "read")
        XCTAssertEqual(cleared.title, "Read file")
        XCTAssertEqual(cleared.kind, "read")
        XCTAssertEqual(cleared.rawInput, "{}")
        XCTAssertEqual(cleared.diffPath, "a.swift")
        XCTAssertEqual(cleared.diffOld, "old")
        XCTAssertEqual(cleared.diffNew, "new")
        XCTAssertEqual(cleared.status, "")
        XCTAssertEqual(cleared.rawOutput, "")
        XCTAssertEqual(cleared.contentText, "")
        XCTAssertEqual(cleared.locations, [])

        let kept = base.merging(
            name: nil,
            title: nil,
            kind: nil,
            status: nil,
            rawInput: nil,
            rawOutput: nil,
            contentText: nil,
            diffPath: nil,
            diffOld: nil,
            diffNew: nil,
            locations: nil
        )
        XCTAssertEqual(kept, base)
    }
}
