import Foundation
import PolyGateCore
import PolyGateDomain

extension AppModel {
    // MARK: - 派生值

    /// 网关是否处于运行状态。
    public var isGatewayRunning: Bool {
        if case .running = gatewayStatus { return true }
        return false
    }

    /// 运行中显示实际绑定端口；否则显示配置端口。
    public var displayPort: Int {
        if case .running(let port) = gatewayStatus { return port }
        return config?.port ?? GatewayConfig.defaultPort
    }

    /// 本地 MCP 端点 URL（使用 `displayPort`）。
    public var mcpURLString: String {
        "http://127.0.0.1:\(displayPort)/mcp"
    }

    /// 当前配置的 ingressToken；未配置时为空字符串。
    public var ingressToken: String {
        config?.ingressToken ?? ""
    }

    /// 设置页一键复制的 MCP 配置（固定格式，使用当前实际端口与 ingressToken；token 经 JSON 转义）。
    public var mcpConfigJSON: String {
        GatewayPreviewJSON.mcpConfigJSON(port: displayPort, token: ingressToken)
    }

    /// 隐藏 token 时用于界面展示的 MCP 配置预览（复制按钮仍使用真实值）。
    public var maskedMCPConfigJSON: String {
        GatewayPreviewJSON.maskedMCPConfigJSON(port: displayPort)
    }

    /// 尚未进入终态的调用数量。
    public var activeInvocationCount: Int {
        snapshots.values.filter { !$0.state.isTerminal }.count
    }

    /// 当前选中调用的快照；无选中或快照未到达时为 nil。
    public var selectedSnapshot: InvocationSnapshot? {
        guard let id = selectedInvocationID else { return nil }
        return snapshots[id]
    }

    /// 返回按当前可见输入缓存的拓扑图；`activeOnly` 为 `true` 时仅聚合未结束调用。
    func topologyGraph(activeOnly: Bool = false) -> TopologyGraph {
        topologyGraphCache.graph(rows: rows, model: self, activeOnly: activeOnly)
    }

    /// 返回按当前可见输入缓存的拓扑小窗模型；`activeOnly` 为 `true` 时仅聚合未结束调用。
    func topologyPipModel(activeOnly: Bool = false) -> TopologyPipModel {
        topologyPipModelCache.model(for: self, activeOnly: activeOnly)
    }

    /// 菜单栏状态项的无障碍摘要：仅聚合未结束调用，排序最靠前的主路由链路，多路由时追加剩余数量；无活跃调用时为 nil。
    public var menuBarTopologyText: String? {
        let routes = topologyGraph(activeOnly: true).routes
        guard let primary = routes.first else { return nil }
        var text = "\(primary.callerName) → PolyGate → \(primary.agentName)"
        if routes.count > 1 {
            text += " +\(routes.count - 1)"
        }
        return text
    }

    /// 状态栏网关胶囊文案（运行中端口 / 已停止 / 失败原因）。
    public var gatewayPillText: String {
        switch gatewayStatus {
        case .running(let port):
            return PGI18n.t("运行中 · 127.0.0.1:\(port)")
        case .stopped:
            return PGI18n.t("gateway_stopped")
        case .failed(let message):
            return PGI18n.t(message)
        }
    }

    /// 网关启停按钮标题。
    public var gatewayToggleTitle: String {
        isGatewayRunning ? PGI18n.t("stop_gateway") : PGI18n.t("start_gateway")
    }

    /// 按 id 查 Agent 显示名；未登记时回退为 id 本身。名称表按 `agents` 缓存，循环内调用为 O(1)。
    /// 缓存命中路径同样读取 `agents`，确保 SwiftUI 保持对 Agent 列表的 Observation 依赖。
    public func agentName(_ id: String) -> String {
        _ = agents
        if let cache = agentNameCache {
            return cache[id] ?? id
        }
        let map = Dictionary(agents.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
        agentNameCache = map
        return map[id] ?? id
    }

    /// 按 id 查 Agent 图标名；未登记或未设置时为 nil。
    public func agentIcon(_ id: String) -> String? {
        agents.first { $0.id == id }?.icon
    }

    /// 调用来源显示名：有调用方 Agent 时用其名称，否则视为用户外部发起。
    public func callerName(for snapshot: InvocationSnapshot) -> String {
        if let agentID = snapshot.callerAgentID {
            return agentName(agentID)
        }
        return PGI18n.t("your_agent")
    }

    /// 调用目标 Agent 的显示名。
    public func targetName(for snapshot: InvocationSnapshot) -> String {
        agentName(snapshot.targetAgentID)
    }

    /// 指定调用的时间线条目；不存在时为空数组。
    public func timeline(for invocationID: String) -> [TimelineEntry] {
        timelines[invocationID] ?? []
    }

    /// 指定调用尚未答复的权限请求。
    public func permissions(for invocationID: String) -> [PermissionRequest] {
        pendingPermissions.filter { $0.invocationID == invocationID }
    }

    /// 该 Agent 是否作为目标存在活动调用（用于阻止删除或修改启动命令）。
    public func hasActiveInvocation(agentID: String) -> Bool {
        snapshots.values.contains { $0.targetAgentID == agentID && !$0.state.isTerminal }
    }

    // MARK: - 派生计数与筛选

    /// 当前运行时限额；运行时未装配时回退默认值。
    public var limits: GatewayLimits { runtime?.limits ?? .default }

    /// 正在执行（不含等待权限）的调用数。
    public var runningCount: Int {
        snapshots.values.filter { $0.state.isActive && $0.state != .waitingForPermission }.count
    }

    /// 等待权限答复的调用数。
    public var waitingCount: Int {
        snapshots.values.filter { $0.state == .waitingForPermission }.count
    }

    /// 已成功完成的调用数。
    public var completedCount: Int {
        snapshots.values.filter { $0.state == .completed }.count
    }

    /// 失败或已取消的调用数。
    public var failedCount: Int {
        snapshots.values.filter { $0.state == .failed || $0.state == .cancelled }.count
    }

    /// 未答复权限请求总数。
    public var pendingPermissionCount: Int { pendingPermissions.count }

    /// 活动 token 记录数。
    public var activeTokenCount: Int { tokenAudits.filter(\.isActive).count }

    /// 按搜索词、状态、目标 Agent 筛选后的管道行；命中行的祖先行一并保留。
    /// 结果按 `rowsRevision` 缓存，筛选输入或 Agent 列表变化时失效。
    public var visibleRows: [PipelineRow] {
        if let revision = visibleRowsCacheRevision, revision == rowsRevision {
            return visibleRowsCacheValue
        }
        let result = computeVisibleRows()
        visibleRowsCacheRevision = rowsRevision
        visibleRowsCacheValue = result
        return result
    }

    /// 计算一次筛选结果（不做缓存），由 `visibleRows` 在缓存失效时调用。
    private func computeVisibleRows() -> [PipelineRow] {
        let query = pipeSearchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let hasFilter = !query.isEmpty || pipeStateFilter != .all || pipeAgentFilter != nil
        guard hasFilter else { return rows }
        let lowerAgentNames = Dictionary(uniqueKeysWithValues: agents.map { ($0.id, $0.name.lowercased()) })
        let externalCaller = PGI18n.t("your_agent").lowercased()
        var matched = Set<String>()
        for row in rows {
            let snapshot = row.snapshot
            if !pipeStateFilter.matches(snapshot.state) { continue }
            if let agentFilter = pipeAgentFilter, snapshot.targetAgentID != agentFilter { continue }
            if !query.isEmpty {
                let target = lowerAgentNames[snapshot.targetAgentID] ?? snapshot.targetAgentID.lowercased()
                let caller: String
                if let callerID = snapshot.callerAgentID {
                    caller = lowerAgentNames[callerID] ?? callerID.lowercased()
                } else {
                    caller = externalCaller
                }
                let pathNames = snapshot.path.map { lowerAgentNames[$0] ?? $0.lowercased() }.joined(separator: " ")
                let haystack = [target, caller, snapshot.prompt, snapshot.id, pathNames].joined(separator: " ").lowercased()
                if !haystack.contains(query) { continue }
            }
            matched.insert(row.id)
        }
        guard !matched.isEmpty else { return [] }
        let byID = Dictionary(uniqueKeysWithValues: rows.map { ($0.id, $0) })
        var included = matched
        for id in matched {
            var cursor = byID[id]
            while let parentID = cursor?.snapshot.parentID, let parent = byID[parentID] {
                included.insert(parent.id)
                cursor = parent
            }
        }
        return rows.filter { included.contains($0.id) }
    }

    /// 指定调用的会话条目流；不存在时为空数组。
    public func sessionItems(for invocationID: String) -> [SessionItem] {
        sessionItems[invocationID] ?? []
    }

    /// 指定调用根会话的会话条目流（排除子会话条目）；不存在时为空数组。
    public func rootSessionItems(for invocationID: String) -> [SessionItem] {
        sessionItems(for: invocationID).filter { $0.sessionID == nil }
    }

    /// 指定调用的子代理会话记录；不存在时为空数组。
    public func subagents(for invocationID: String) -> [SubagentSessionRecord] {
        subagents[invocationID] ?? []
    }

    /// 指定调用下某个子代理会话的会话流条目。
    public func subagentItems(for invocationID: String, sessionID: String) -> [SessionItem] {
        sessionItems(for: invocationID).filter { $0.sessionID == sessionID }
    }

    /// 指定调用的协议帧记录；不存在时为空数组。
    public func protocolFrames(for invocationID: String) -> [ProtocolFrame] {
        protocolFrames[invocationID] ?? []
    }

    /// 指定调用的上下文用量快照；不存在时为 nil。
    public func contextUsage(for invocationID: String) -> ContextUsageSnapshot? {
        contextUsage[invocationID]
    }

    /// 指定 Agent 的观测信息；尚未探测时为 nil。
    public func observedInfo(for agentID: String) -> AgentObservedInfo? {
        observedAgents[agentID]
    }

    /// 指定 Agent 的运行统计；无记录时返回空统计。
    public func stats(for agentID: String) -> AgentRunStats {
        agentStats[agentID] ?? AgentRunStats()
    }

    /// 「发起调用」弹窗可选的调用来源：外部客户端 + 当前活动（无活动子调用）的叶节点。
    public var invokeCallerChoices: [InvokeCallerChoice] {
        var choices: [InvokeCallerChoice] = [
            InvokeCallerChoice(
                id: "external",
                title: PGI18n.t("external_mcp_client_static_ingresstoken"),
                caller: .external,
                pathText: "[]"
            )
        ]
        let parentIDs = Set(rows.compactMap { $0.snapshot.isTerminal ? nil : $0.snapshot.parentID })
        for row in rows where !parentIDs.contains(row.id) && !row.snapshot.isTerminal {
            let snapshot = row.snapshot
            let path = snapshot.path.map { agentName($0) }.joined(separator: " → ")
            choices.append(InvokeCallerChoice(
                id: "parent:\(snapshot.id)",
                title: PGI18n.t("活动叶节点：\(targetName(for: snapshot)) · \(snapshot.id.prefix(8))（\(path)）"),
                caller: .parentInvocation(snapshot.id),
                pathText: "[\(path)]"
            ))
        }
        return choices
    }

    /// 完整 config.json 预览（含真实 ingressToken）。
    public var configJSONPreview: String {
        GatewayPreviewJSON.configJSON(config, maskingToken: false)
    }

    /// 隐藏 ingressToken 时用于展示的 config.json 预览。
    public var maskedConfigJSONPreview: String {
        GatewayPreviewJSON.configJSON(config, maskingToken: true)
    }

    /// 当前 agents 列表的格式化 JSON 预览（环境变量值脱敏）；编码失败时返回 `[]`。
    public var agentsJSONPreview: String {
        GatewayPreviewJSON.agentsJSON(agents, maskingEnvironment: true)
    }
}
