import Foundation
import XCTest
@testable import PolyGateDomain

final class PluginInstallationTests: XCTestCase {
    private func makeInstallation(installedAt: Date) -> PluginInstallation {
        PluginInstallation(
            pluginID: "acp-example",
            version: "1.0.0",
            manifestDigest: String(repeating: "a", count: 64),
            entryRelativePath: "node_modules/@example/pkg/index.js",
            requiredRuntimeRange: ">=1.5.0 <2.0.0",
            installedAt: installedAt,
            source: .builtin
        )
    }

    func testInstalledAtIsFlooredToWholeSecondsAtConstruction() {
        let installation = makeInstallation(installedAt: Date(timeIntervalSince1970: 1_000.999))
        XCTAssertEqual(installation.installedAt, Date(timeIntervalSince1970: 1_000))
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        XCTAssertNoThrow(try {
            let data = try encoder.encode(installation)
            let decoded = try decoder.decode(PluginInstallation.self, from: data)
            XCTAssertEqual(decoded, installation)
        }())
    }

    func testDecodeToleratesMissingRuntimeRangeAndInvalidSource() throws {
        let original = makeInstallation(installedAt: Date(timeIntervalSince1970: 1_000.5))
        let data = try JSONEncoder().encode(original)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        object.removeValue(forKey: "requiredRuntimeRange")
        object["source"] = "unknown-source"
        let modified = try JSONSerialization.data(withJSONObject: object)
        let decoded = try JSONDecoder().decode(PluginInstallation.self, from: modified)
        XCTAssertEqual(decoded.pluginID, "acp-example")
        XCTAssertEqual(decoded.requiredRuntimeRange, "")
        XCTAssertEqual(decoded.source, .marketplace)
        XCTAssertEqual(decoded.installedAt.timeIntervalSince1970, 1_000, accuracy: 0.001)
    }
}
