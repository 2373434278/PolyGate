import Foundation
import MCP
import XCTest
@testable import PolyGateAdapters
import PolyGateDomain

/// 捆绑 MCP 工具定义的名称、描述与 schema 校验。
final class MCPToolsTests: XCTestCase {
    /// 工具列表必须与 Domain 契约一致，且 schema 可解码为期望对象。
    func testToolsMatchContractsAndSchema() throws {
        let tools = MCPTools.tools
        XCTAssertEqual(tools.map(\.name), [MCPToolContracts.listAgentsName, MCPToolContracts.callAgentName])
        XCTAssertEqual(tools.map(\.description), [MCPToolContracts.listAgentsDescription, MCPToolContracts.callAgentDescription])

        let encoded = try JSONEncoder().encode(tools)
        let objects = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [[String: Any]])
        XCTAssertEqual(objects.count, 2)

        let listSchema = try XCTUnwrap(objects[0]["inputSchema"] as? [String: Any])
        XCTAssertEqual(listSchema["type"] as? String, "object")
        XCTAssertEqual(listSchema["additionalProperties"] as? Bool, false)
        XCTAssertEqual((listSchema["properties"] as? [String: Any])?.count, 0)

        let callSchema = try XCTUnwrap(objects[1]["inputSchema"] as? [String: Any])
        XCTAssertEqual(callSchema["type"] as? String, "object")
        XCTAssertEqual(callSchema["additionalProperties"] as? Bool, false)
        let properties = try XCTUnwrap(callSchema["properties"] as? [String: Any])
        XCTAssertEqual(Set(properties.keys), ["agent", "prompt", "cwd", "model", "approval_mode"])
        XCTAssertEqual(callSchema["required"] as? [String], ["agent", "prompt"])
    }
}
