import Foundation
import MCP
import PolyGateDomain

/// MCP 工具定义（名称、描述与 schema 固定）。
enum MCPTools {
    /// 把 Domain 中的 schema JSON 文本解码为 MCP 协议值；常量由测试保证合法。
    private static func decodedSchema(_ json: String) -> Value {
        do {
            return try JSONDecoder().decode(Value.self, from: Data(json.utf8))
        } catch {
            preconditionFailure("Invalid bundled MCP tool schema: \(error)")
        }
    }

    /// `polygate_list_agents` 工具定义：返回调用方可见的已启用 Agent 列表（不含自身）。
    static let listAgentsTool = Tool(
        name: MCPToolContracts.listAgentsName,
        description: MCPToolContracts.listAgentsDescription,
        inputSchema: decodedSchema(MCPToolContracts.listAgentsInputSchemaJSON)
    )

    /// `polygate_call_agent` 工具定义：向目标 Agent 发送 prompt 并返回最终文本。
    static let callAgentTool = Tool(
        name: MCPToolContracts.callAgentName,
        description: MCPToolContracts.callAgentDescription,
        inputSchema: decodedSchema(MCPToolContracts.callAgentInputSchemaJSON)
    )

    /// 暴露给 MCP 客户端的全部工具定义。
    static var tools: [Tool] { [listAgentsTool, callAgentTool] }
}
