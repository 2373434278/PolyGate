import Foundation

/// MCP 工具名称、描述与输入 schema 的单一事实源：Adapter 用它注册工具，Settings 用它展示只读说明。
public enum MCPToolContracts {
    /// 列出调用方可见的 Agent 列表的工具名。
    public static let listAgentsName = "polygate_list_agents"
    /// 列出调用方可见的 Agent 列表的工具描述。
    public static let listAgentsDescription = "List enabled PolyGate agents available to this caller. Excludes the calling agent itself. Returns a JSON array of {id, name, model, models, approvalMode, modes, modeOptions, currentMode} objects sorted by name then id. model is the last observed current model id for the agent (nullable; null when unknown); models lists model ids accepted by polygate_call_agent.model (empty array when unknown). approvalMode is the target agent's configured approval mode (manual, agent-default, or mode:<id>); modes lists the mode id strings observed from the agent ACP session and modeOptions lists the corresponding {id, name} option objects (empty arrays when unknown); currentMode is the last observed current mode id (nullable)."
    /// 列出 Agent 工具的输入 schema（JSON 文本）。
    public static let listAgentsInputSchemaJSON = #"{"type":"object","properties":{},"additionalProperties":false}"#

    /// 调用目标 Agent 的工具名。
    public static let callAgentName = "polygate_call_agent"
    /// 调用目标 Agent 的工具描述。
    public static let callAgentDescription = "Call another registered PolyGate agent with a text prompt and return its final response. approval_mode selects how tool permissions are handled for this call: manual switches policy-supported agents to manual approval, agent-default keeps the session default, and mode:<id> selects an advertised mode id; omit it to inherit the target agent's configured approval mode. For agents under a manual approval policy, MCP callers may only use manual or the policy mode (mode:<id>) and cannot weaken approval with agent-default or other modes."
    /// 调用 Agent 工具的输入 schema（JSON 文本）。
    public static let callAgentInputSchemaJSON = """
    {
      "type": "object",
      "properties": {
        "agent": { "type": "string", "description": "Agent id returned by polygate_list_agents" },
        "prompt": { "type": "string", "minLength": 1, "description": "Task for the target agent" },
        "cwd": { "type": "string", "description": "Optional absolute directory; defaults to the calling invocation cwd, or the user home directory when the caller has no invocation cwd" },
        "model": {
          "type": "string",
          "description": "Optional model id advertised by the target agent; defaults to the target agent default model"
        },
        "approval_mode": {
          "type": "string",
          "description": "Optional approval mode override for this call: manual switches policy-supported agents to manual approval, agent-default keeps the session default, or mode:<id> selects an advertised mode id from modes/modeOptions; omit to inherit the target agent approval mode. For manual-policy agents only manual or the policy mode is accepted"
        }
      },
      "required": ["agent", "prompt"],
      "additionalProperties": false
    }
    """
}
