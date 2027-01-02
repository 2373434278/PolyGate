import Foundation
import PolyGateDomain
import SwiftUI

// MARK: - Topology aggregation

/// 由当前所有调用快照聚合得到的实时拓扑图，供画布渲染调用方、PolyGate 中枢与目标 Agent 三列及连线。
struct TopologyGraph: Equatable {
    /// 连线视觉色调，按运行/等待/失败/空闲优先级归并多个调用的整体状态。
    enum Tone: Equatable {
        /// 无活动调用。
        case idle
        /// 至少一个调用正在运行。
        case running
        /// 至少一个调用在等待授权。
        case waiting
        /// 至少一个调用失败（含取消）。
        case failed
    }

    /// 节点卡片与状态点使用的状态分类。
    enum Status: Equatable {
        /// 无活动调用。
        case idle
        /// 存在运行中调用。
        case running
        /// 存在等待授权调用。
        case waiting
        /// 存在失败调用。
        case failed
    }

    /// 调用方聚合项：外部 MCP 客户端或某个父 Agent。
    struct Caller: Identifiable, Equatable {
        /// 聚合键：外部调用为 "external"，Agent 调用为 "agent:<agentID>"。
        let id: String
        /// 首个快照解析出的调用方展示名称，不随后续快照漂移。
        let name: String
        /// 是否由 Agent 发起的子调用。
        let isAgent: Bool
        /// 该调用方发起的调用总数。
        let count: Int
    }

    /// 目标 Agent 聚合项，包含状态计数、路径深度、模型与上下文用量。
    struct Agent: Identifiable, Equatable {
        /// 目标 Agent ID。
        let id: String
        /// 首个快照解析出的目标 Agent 展示名称，不随后续快照漂移。
        let name: String
        /// 该 Agent 被调用的总次数。
        let count: Int
        /// 运行中调用数。
        let running: Int
        /// 等待授权调用数。
        let waiting: Int
        /// 已完成调用数。
        let completed: Int
        /// 失败或取消调用数。
        let failed: Int
        /// 解析后的模型名：已加载模型 > 上下文上报模型 > 加载占位 > "unknown"。
        let model: String
        /// Agent 是否声明支持 HTTP MCP 网关。
        let supportsHTTPMCP: Bool
        /// 首次调用路径中的深度（至少为 1）。
        let depth: Int
        /// 首次被调用时的调用 ID，用于点击节点导航。
        let firstInvocationID: String?
        /// 最高占用比例采样中的上下文已用 token 数。
        let contextUsed: Int?
        /// 最高占用比例采样中的上下文窗口大小。
        let contextLimit: Int

        /// 卡片边框/底色语义：失败 > 等待 > 运行中 > 空闲（与原型一致）。
        var dominantStatus: Status {
            if failed > 0 { return .failed }
            if waiting > 0 { return .waiting }
            if running > 0 { return .running }
            return .idle
        }

        /// 右上角状态点：运行中 > 等待 > 失败 > 空闲（与原型一致）。
        var dotStatus: Status {
            if running > 0 { return .running }
            if waiting > 0 { return .waiting }
            if failed > 0 { return .failed }
            return .idle
        }

        /// 上下文占用百分比（四舍五入）；无用量或窗口非正时返回 nil。
        var contextRawPercent: Int? {
            guard let used = contextUsed, contextLimit > 0 else { return nil }
            return Int((Double(used) / Double(contextLimit) * 100).rounded())
        }
    }

    /// 两个节点间的聚合连线（调用方→hub 或 hub→目标 Agent）。
    struct Edge: Identifiable, Equatable {
        /// 连线标识，形如 "from->to"。
        let id: String
        /// 起点节点键。
        let from: String
        /// 终点节点键。
        let to: String
        /// 经过该连线的调用总数。
        let total: Int
        /// 运行中调用数。
        let running: Int
        /// 等待授权调用数。
        let waiting: Int
        /// 失败或取消调用数。
        let failed: Int
        /// 点击聚合连线时优先选中的活动调用（否则为最近一次调用）。
        let invocationID: String?

        /// 连线色调：运行 > 等待 > 失败 > 空闲。
        var tone: Tone {
            if running > 0 { return .running }
            if waiting > 0 { return .waiting }
            if failed > 0 { return .failed }
            return .idle
        }
    }

    /// 调用方聚合列表：外部调用方置顶，其余按名称排序。
    let callers: [Caller]
    /// 目标 Agent 聚合列表，按名称排序。
    let agents: [Agent]
    /// 连线列表：先各调用方到 hub 的连线，再 hub 到各 Agent 的连线。
    let edges: [Edge]

    /// 单条调用路由（调用方 → 目标 Agent）的聚合项，供顶部状态栏紧凑拓扑链渲染。
    struct Route: Identifiable, Equatable {
        /// 路由标识，形如 "<callerID>-><agentID>"。
        let id: String
        /// 调用方聚合键：外部调用为 "external"，Agent 调用为 "agent:<agentID>"。
        let callerID: String
        /// 首个快照解析出的调用方展示名称，不随后续快照漂移。
        let callerName: String
        /// 是否由 Agent 发起的子调用。
        let callerIsAgent: Bool
        /// 目标 Agent ID。
        let agentID: String
        /// 首个快照解析出的目标 Agent 展示名称，不随后续快照漂移。
        let agentName: String
        /// 经过该路由的调用总数。
        let total: Int
        /// 运行中调用数。
        let running: Int
        /// 等待授权调用数。
        let waiting: Int
        /// 失败或取消调用数。
        let failed: Int
        /// 点击路由时优先选中的活动调用（否则为最近一次调用）；路由由至少一次调用聚合而来，始终存在。
        let invocationID: String

        /// 路由色调：运行 > 等待 > 失败 > 空闲（与 `Edge.tone` 一致）。
        var tone: Tone {
            if running > 0 { return .running }
            if waiting > 0 { return .waiting }
            if failed > 0 { return .failed }
            return .idle
        }
    }

    /// 路由聚合列表：按运行/等待/失败/空闲分组，同组按调用方、目标 Agent 名称与标识升序。
    let routes: [Route]

    /// 是否既无调用方也无目标 Agent（画布应显示空态）。
    var isEmpty: Bool {
        callers.isEmpty && agents.isEmpty
    }

    /// 从模型当前行快照聚合出完整拓扑；按创建时间顺序处理，避免活动根置顶导致深度与首个调用选择漂移。
    @MainActor
    init(model: AppModel) {
        self.init(rows: model.rows, model: model)
    }

    /// 从调用方传入的行快照聚合出完整拓扑；按创建时间顺序处理，避免活动根置顶导致深度与首个调用选择漂移。
    @MainActor
    init(rows: [PipelineRow], model: AppModel) {
        var callerAccs: [String: TopoCallerAcc] = [:]
        var agentAccs: [String: TopoAgentAcc] = [:]
        var edgeAccs: [String: TopoEdgeAcc] = [:]
        var routeAccs: [String: TopoRouteAcc] = [:]

        func statusBucket(_ state: InvocationState) -> TopoStatusBucket {
            switch state {
            case .starting, .initializing, .creatingSession, .prompting: return .running
            case .waitingForPermission: return .waiting
            case .completed: return .completed
            case .failed, .cancelled: return .failed
            }
        }

        func recordEdge(from: String, to: String, snapshot: InvocationSnapshot) {
            let edge = edgeAccs["\(from)->\(to)"] ?? {
                let created = TopoEdgeAcc(from: from, to: to)
                edgeAccs["\(from)->\(to)"] = created
                return created
            }()
            edge.record(statusBucket(snapshot.state), invocationID: snapshot.id, isActive: snapshot.state.isActive)
        }

        // 按创建顺序聚合，避免活动根置顶导致深度/首个调用的选择漂移。
        let orderedSnapshots = rows.map(\.snapshot).enumerated().sorted { lhs, rhs in
            if lhs.element.createdAt != rhs.element.createdAt {
                return lhs.element.createdAt < rhs.element.createdAt
            }
            return lhs.offset < rhs.offset
        }.map(\.element)

        for snapshot in orderedSnapshots {
            let agentID = snapshot.targetAgentID
            let bucket = statusBucket(snapshot.state)

            // Caller aggregation. `external` is reserved for direct MCP callers.
            let callerID: String
            let callerIsAgent: Bool
            if let callerAgentID = snapshot.callerAgentID, !callerAgentID.isEmpty {
                callerID = "agent:\(callerAgentID)"
                callerIsAgent = true
            } else {
                callerID = "external"
                callerIsAgent = false
            }
            let caller = callerAccs[callerID] ?? {
                // 与 callerIsAgent 判据保持一致：仅非空 callerAgentID 视为 Agent 调用方，
                // 其余统一使用本地化的外部调用方名称，避免空串被当成 Agent id 解析出空名称。
                let resolvedName: String = callerIsAgent
                    ? model.agentName(String(callerID.dropFirst("agent:".count)))
                    : PGI18n.t("your_agent")
                let created = TopoCallerAcc(id: callerID, name: resolvedName, isAgent: callerIsAgent)
                callerAccs[callerID] = created
                return created
            }()
            caller.count += 1

            // Target agent aggregation.
            let agent = agentAccs[agentID] ?? {
                let created = TopoAgentAcc(
                    id: agentID,
                    name: model.targetName(for: snapshot),
                    depth: max(snapshot.path.count, 1),
                    firstInvocationID: snapshot.id
                )
                agentAccs[agentID] = created
                return created
            }()
            agent.count += 1
            agent.record(bucket)

            if let usage = model.contextUsage(for: snapshot.id), usage.size > 0 {
                let ratio = Double(usage.used) / Double(usage.size)
                if agent.contextRatio == nil || ratio >= (agent.contextRatio ?? -1) {
                    agent.contextRatio = ratio
                    agent.contextUsed = usage.used
                    agent.contextLimit = usage.size
                }
                if agent.contextModel == nil, let contextModel = usage.model, !contextModel.isEmpty {
                    agent.contextModel = contextModel
                }
            }

            recordEdge(from: "caller:\(callerID)", to: "hub", snapshot: snapshot)
            recordEdge(from: "hub", to: "agent:\(agentID)", snapshot: snapshot)

            let routeKey = "\(callerID)->\(agentID)"
            let route = routeAccs[routeKey] ?? {
                let created = TopoRouteAcc(
                    callerID: callerID,
                    callerName: caller.name,
                    callerIsAgent: callerIsAgent,
                    agentID: agentID,
                    agentName: agent.name,
                    firstInvocationID: snapshot.id
                )
                routeAccs[routeKey] = created
                return created
            }()
            route.record(bucket, invocationID: snapshot.id, isActive: snapshot.state.isActive)
        }

        let callerList = callerAccs.values.map {
            Caller(id: $0.id, name: $0.name, isAgent: $0.isAgent, count: $0.count)
        }
        .sorted { lhs, rhs in
            if lhs.id == "external" { return rhs.id != "external" }
            if rhs.id == "external" { return false }
            let ordered = lhs.name.localizedStandardCompare(rhs.name)
            if ordered != .orderedSame { return ordered == .orderedAscending }
            return lhs.id < rhs.id
        }

        let agentList = agentAccs.values.map { acc -> Agent in
            let observed = model.observedInfo(for: acc.id)
            let loadedModel = model.currentModel(forAgentID: acc.id)
            let resolvedModel: String
            if !loadedModel.isEmpty {
                resolvedModel = loadedModel
            } else if let contextModel = acc.contextModel, !contextModel.isEmpty {
                resolvedModel = contextModel
            } else if model.isLoadingModels(forAgentID: acc.id) {
                resolvedModel = PGI18n.t("models_loading")
            } else {
                resolvedModel = "unknown"
            }
            return Agent(
                id: acc.id,
                name: acc.name,
                count: acc.count,
                running: acc.running,
                waiting: acc.waiting,
                completed: acc.completed,
                failed: acc.failed,
                model: resolvedModel,
                supportsHTTPMCP: observed?.supportsHTTPMCP == true,
                depth: acc.depth,
                firstInvocationID: acc.firstInvocationID,
                contextUsed: acc.contextUsed,
                contextLimit: acc.contextLimit
            )
        }
        .sorted { lhs, rhs in
            let ordered = lhs.name.localizedStandardCompare(rhs.name)
            if ordered != .orderedSame { return ordered == .orderedAscending }
            return lhs.id < rhs.id
        }

        var edgeList: [Edge] = []
        for caller in callerList {
            let from = "caller:\(caller.id)"
            if let acc = edgeAccs["\(from)->hub"] {
                edgeList.append(acc.edge)
            }
        }
        for agent in agentList {
            let to = "agent:\(agent.id)"
            if let acc = edgeAccs["hub->\(to)"] {
                edgeList.append(acc.edge)
            }
        }

        func routePriority(_ tone: TopologyGraph.Tone) -> Int {
            switch tone {
            case .running: return 0
            case .waiting: return 1
            case .failed: return 2
            case .idle: return 3
            }
        }

        let routeList = routeAccs.values.map(\.route).sorted { lhs, rhs in
            let lhsPriority = routePriority(lhs.tone)
            let rhsPriority = routePriority(rhs.tone)
            if lhsPriority != rhsPriority { return lhsPriority < rhsPriority }
            let callerOrder = lhs.callerName.localizedStandardCompare(rhs.callerName)
            if callerOrder != .orderedSame { return callerOrder == .orderedAscending }
            if lhs.callerID != rhs.callerID { return lhs.callerID < rhs.callerID }
            let agentOrder = lhs.agentName.localizedStandardCompare(rhs.agentName)
            if agentOrder != .orderedSame { return agentOrder == .orderedAscending }
            if lhs.agentID != rhs.agentID { return lhs.agentID < rhs.agentID }
            return lhs.id < rhs.id
        }

        self.callers = callerList
        self.agents = agentList
        self.edges = edgeList
        self.routes = routeList
    }
}

/// 聚合计数使用的状态桶。
private enum TopoStatusBucket {
    /// 运行中（除等待/完成/失败外的其他活跃状态）。
    case running
    /// 等待授权。
    case waiting
    /// 已完成。
    case completed
    /// 失败或取消。
    case failed
}

/// 构建拓扑期间可变累加的调用方聚合器。
private final class TopoCallerAcc {
    /// 聚合键。
    let id: String
    /// 首个快照解析出的展示名称。
    let name: String
    /// 是否 Agent 调用方。
    let isAgent: Bool
    /// 调用计数。
    var count = 0

    /// 创建聚合器并初始化首个快照的名称。
    init(id: String, name: String, isAgent: Bool) {
        self.id = id
        self.name = name
        self.isAgent = isAgent
    }
}

/// 构建拓扑期间可变累加的目标 Agent 聚合器。
private final class TopoAgentAcc {
    /// 目标 Agent ID。
    let id: String
    /// 首个快照解析出的展示名称。
    let name: String
    /// 调用计数。
    var count = 0
    /// 运行中计数。
    var running = 0
    /// 等待授权计数。
    var waiting = 0
    /// 已完成计数。
    var completed = 0
    /// 失败或取消计数。
    var failed = 0
    /// 上下文用量快照中上报的模型名（仅取首个非空值）。
    var contextModel: String?
    /// 已采纳的最高上下文占用比例及对应 used/limit。
    var contextRatio: Double?
    /// 对应最高比例时的已用 token 数。
    var contextUsed: Int?
    /// 对应最高比例时的窗口大小。
    var contextLimit = 0
    /// 首次出现该 Agent 的调用路径深度。
    let depth: Int
    /// 首次调用 ID，点击节点时选中。
    let firstInvocationID: String

    /// 创建聚合器并记录首个快照的名称、深度与调用 ID。
    init(id: String, name: String, depth: Int, firstInvocationID: String) {
        self.id = id
        self.name = name
        self.depth = depth
        self.firstInvocationID = firstInvocationID
    }

    /// 将一次调用按状态桶累加到对应计数。
    func record(_ bucket: TopoStatusBucket) {
        switch bucket {
        case .running: running += 1
        case .waiting: waiting += 1
        case .completed: completed += 1
        case .failed: failed += 1
        }
    }
}

/// 构建拓扑期间可变累加的路由聚合器。
private final class TopoRouteAcc {
    /// 调用方聚合键。
    let callerID: String
    /// 首个快照解析出的调用方名称。
    let callerName: String
    /// 调用方是否为 Agent。
    let callerIsAgent: Bool
    /// 目标 Agent ID。
    let agentID: String
    /// 首个快照解析出的目标 Agent 名称。
    let agentName: String
    /// 首次创建该路由时的调用 ID，作为尚无活跃/最近记录时的回退导航目标。
    let firstInvocationID: String
    /// 复用连线聚合器维护计数与活跃调用优先逻辑。
    private let edge: TopoEdgeAcc

    /// 创建路由聚合器并初始化首个快照的端点名称与调用 ID。
    init(
        callerID: String,
        callerName: String,
        callerIsAgent: Bool,
        agentID: String,
        agentName: String,
        firstInvocationID: String
    ) {
        self.callerID = callerID
        self.callerName = callerName
        self.callerIsAgent = callerIsAgent
        self.agentID = agentID
        self.agentName = agentName
        self.firstInvocationID = firstInvocationID
        self.edge = TopoEdgeAcc(from: callerID, to: agentID)
    }

    /// 记录一次经过该路由的调用。
    func record(_ bucket: TopoStatusBucket, invocationID: String, isActive: Bool) {
        edge.record(bucket, invocationID: invocationID, isActive: isActive)
    }

    /// 转为不可变路由，点击目标优先取活跃调用 ID，否则取最近调用 ID。
    var route: TopologyGraph.Route {
        TopologyGraph.Route(
            id: "\(callerID)->\(agentID)",
            callerID: callerID,
            callerName: callerName,
            callerIsAgent: callerIsAgent,
            agentID: agentID,
            agentName: agentName,
            total: edge.total,
            running: edge.running,
            waiting: edge.waiting,
            failed: edge.failed,
            invocationID: edge.activeInvocationID ?? edge.lastInvocationID ?? firstInvocationID
        )
    }
}

/// 构建拓扑期间可变累加的连线聚合器。
private final class TopoEdgeAcc {
    /// 起点节点键。
    let from: String
    /// 终点节点键。
    let to: String
    /// 经过该连线的调用总数。
    var total = 0
    /// 运行中计数。
    var running = 0
    /// 等待授权计数。
    var waiting = 0
    /// 失败或取消计数。
    var failed = 0
    /// 最近一次经过该连线的调用 ID。
    var lastInvocationID: String?
    /// 最近一次活跃调用 ID，优先于 lastInvocationID 用于点击导航。
    var activeInvocationID: String?

    /// 创建以 from/to 节点键标识的连线聚合器。
    init(from: String, to: String) {
        self.from = from
        self.to = to
    }

    /// 记录一次经过该连线的调用：更新总数、最近调用，并在活跃时刷新 activeInvocationID。
    func record(_ bucket: TopoStatusBucket, invocationID: String, isActive: Bool) {
        total += 1
        lastInvocationID = invocationID
        if isActive { activeInvocationID = invocationID }
        switch bucket {
        case .running: running += 1
        case .waiting: waiting += 1
        case .completed: break
        case .failed: failed += 1
        }
    }

    /// 转为不可变连线，点击目标优先取活跃调用 ID，否则取最近调用 ID。
    var edge: TopologyGraph.Edge {
        TopologyGraph.Edge(
            id: "\(from)->\(to)",
            from: from,
            to: to,
            total: total,
            running: running,
            waiting: waiting,
            failed: failed,
            invocationID: activeInvocationID ?? lastInvocationID
        )
    }
}
