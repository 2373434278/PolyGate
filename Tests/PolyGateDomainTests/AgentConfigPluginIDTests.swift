import Foundation
import XCTest
@testable import PolyGateDomain

final class AgentConfigPluginIDTests: XCTestCase {
    func testLegacyAgentsJSONDecodesWithoutPluginID() throws {
        let json = """
        {
          "id": "11111111-1111-1111-1111-111111111111",
          "name": "Legacy",
          "command": "claude-agent-acp"
        }
        """
        let config = try JSONDecoder().decode(AgentConfig.self, from: Data(json.utf8))
        XCTAssertNil(config.pluginID)
        XCTAssertEqual(config.arguments, [])
        XCTAssertEqual(config.approvalMode, .manual)
        XCTAssertEqual(config.libraryId, nil)
    }

    func testPluginBoundAgentRoundTripsPluginID() throws {
        let config = AgentConfig(
            name: "Plugin Agent",
            command: AgentConfig.pluginCommandSentinel(for: "acp-example"),
            arguments: [],
            libraryId: "acp-example",
            pluginID: "acp-example"
        )
        XCTAssertEqual(config.command, "polygate-plugin:acp-example")
        let data = try JSONEncoder().encode(config)
        let decoded = try JSONDecoder().decode(AgentConfig.self, from: data)
        XCTAssertEqual(decoded, config)
        XCTAssertEqual(decoded.pluginID, "acp-example")
    }

    func testInvalidPluginIDFieldDecodesAsNilRatherThanCorruptingConfig() throws {
        let json = """
        {
          "id": "22222222-2222-2222-2222-222222222222",
          "name": "Bad Plugin Ref",
          "command": "polygate-plugin:acp-example",
          "pluginID": 42
        }
        """
        let config = try JSONDecoder().decode(AgentConfig.self, from: Data(json.utf8))
        XCTAssertNil(config.pluginID)
        XCTAssertEqual(config.command, "", "丢弃 pluginID 时哨兵命令必须同步清空，避免半绑定状态")
    }

    func testSentinelCommandWithoutPluginIDDecodesAsUnbound() throws {
        let json = """
        {
          "id": "33333333-3333-3333-3333-333333333333",
          "name": "Orphan Sentinel",
          "command": "polygate-plugin:acp-example"
        }
        """
        let config = try JSONDecoder().decode(AgentConfig.self, from: Data(json.utf8))
        XCTAssertNil(config.pluginID)
        XCTAssertEqual(config.command, "")
    }

    func testHostCommandWithoutPluginIDDecodesUnchanged() throws {
        let json = """
        {
          "id": "44444444-4444-4444-4444-444444444444",
          "name": "Host Agent",
          "command": "claude-agent-acp",
          "arguments": ["--acp"]
        }
        """
        let config = try JSONDecoder().decode(AgentConfig.self, from: Data(json.utf8))
        XCTAssertNil(config.pluginID)
        XCTAssertEqual(config.command, "claude-agent-acp")
        XCTAssertEqual(config.arguments, ["--acp"])
    }
}
