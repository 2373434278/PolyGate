import XCTest
import PolyGateDomain

final class BuiltinPluginCatalogTests: XCTestCase {
    private func builtinIndexURL() -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Sources/PolyGateCore/Resources/Plugins/builtin.json")
    }

    func testBuiltinCatalogContainsFourValidatedACPPluginsInOrder() throws {
        let data = try Data(contentsOf: builtinIndexURL())
        let index = try JSONDecoder().decode(PluginCatalogIndex.self, from: data)
        try PluginCatalogValidator.validate(index)

        XCTAssertEqual(index.plugins.count, 4)
        let expected: [(id: String, version: String, entry: String)] = [
            (
                id: "claude-agent-acp",
                version: "0.120.1",
                entry: "node_modules/@agentclientprotocol/claude-agent-acp/dist/index.js"
            ),
            (
                id: "codex-acp",
                version: "2.18.0",
                entry: "node_modules/@agentclientprotocol/codex-acp/dist/index.js"
            ),
            (
                id: "pi-acp",
                version: "0.0.36",
                entry: "node_modules/pi-acp/dist/index.js"
            ),
            (
                id: "deepagents-acp",
                version: "0.1.7",
                entry: "node_modules/deepagents-acp/dist/cli.js"
            )
        ]

        XCTAssertEqual(index.plugins.map(\.id), expected.map(\.id))
        for (manifest, entry) in zip(index.plugins, expected) {
            XCTAssertEqual(manifest.distribution.version, entry.version, entry.id)
            XCTAssertEqual(manifest.entry, entry.entry, entry.id)
            // 清单 payload 自称的来源不被信任，解码恒为 marketplace；可信来源由内置加载器显式覆盖。
            XCTAssertEqual(manifest.source, .marketplace, entry.id)
        }
    }
}
