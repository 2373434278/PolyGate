import Foundation
import PolyGateDomain

/// 菜单栏“小窗拓扑图”的数据模型：按调用者、目标 Agent 与路由聚合实时调用快照。
///
/// 保持与 OpenDesign 原型 `topoPipModel()` 相同的聚合与排序语义：调用者与 Agent 按首次出现顺序
/// 分配稳定颜色，活跃调用优先，列表按编号排序，每条路由以活跃/等待/失败的代表调用作为提示来源。
struct TopologyPipModel: Equatable {
    /// 调用阶段分类，决定状态点颜色与文案。
    enum StatusCategory: String, Equatable {
        case running
        case waiting
        case completed
        case cancelled
        case failed

        /// 失败或取消统一按失败态展示。
        var isFailed: Bool { self == .failed || self == .cancelled }
        /// 进行中或等待授权都属于活跃调用。
        var isActive: Bool { self == .running || self == .waiting }
        /// 路由代表调用的优先级：进行中 > 等待 > 失败 > 其余。
        var representativePriority: Int {
            switch self {
            case .running: 0
            case .waiting: 1
            case .failed, .cancelled: 2
            case .completed: 3
            }
        }
    }

    /// 路由与状态点的视觉分类。
    enum EdgeClass: Equatable {
        case running
        case waiting
        case failed
        case rest

        /// 按 进行中 > 等待 > 失败 > 其余 的优先级归并计数。
        init(running: Int, waiting: Int, failed: Int) {
            if running > 0 {
                self = .running
            } else if waiting > 0 {
                self = .waiting
            } else if failed > 0 {
                self = .failed
            } else {
                self = .rest
            }
        }
    }

    /// 调用来源聚合项。
    struct Caller: Identifiable, Equatable {
        /// 调用来源键：外部调用方为 `external`，Agent 调用方为 `agent:<id>`。
        let id: String
        /// 展示名称。
        let name: String
        /// 是否为 Agent 调用方。
        let isAgent: Bool
        /// 颜色调色板索引，按首次出现顺序分配。
        let colorIndex: Int
        /// 首次出现顺序。
        let order: Int
        /// 调用总数。
        var count: Int
        /// 活跃调用数（进行中 + 等待授权）。
        var active: Int
        /// 等待授权数。
        var waiting: Int
        /// 失败数（失败 + 取消）。
        var failed: Int

        /// 调用者入口线的聚合状态：进行中优先，其次等待、失败，否则为空闲。
        var edgeClass: EdgeClass {
            EdgeClass(running: active - waiting, waiting: waiting, failed: failed)
        }
    }

    /// 目标 Agent 聚合项。
    struct Agent: Identifiable, Equatable {
        /// 目标 Agent id。
        let id: String
        /// 展示名称。
        let name: String
        /// 首次出现顺序。
        let order: Int
        /// 调用总数。
        var count: Int
        /// 进行中数。
        var running: Int
        /// 等待授权数。
        var waiting: Int
        /// 失败数（失败 + 取消）。
        var failed: Int
        /// 已完成数。
        var completed: Int

        /// 节点状态分类：存在进行中优先，其次等待、失败，否则为其余。
        var edgeClass: EdgeClass {
            EdgeClass(running: running, waiting: waiting, failed: failed)
        }
    }

    /// 单次调用的展示项。
    struct Item: Identifiable, Equatable {
        /// 调用 id。
        let id: String
        /// 从 1 开始、按创建顺序编号。
        let number: Int
        /// 调用来源键。
        let callerKey: String
        /// 调用来源展示名。
        let callerName: String
        /// 调用来源颜色索引。
        let callerColorIndex: Int
        /// 目标 Agent id。
        let agentID: String
        /// 目标 Agent 展示名。
        let agentName: String
        /// 会话上报的模型 id；未上报或为 `unknown` 时为 nil。
        let model: String?
        /// 模型是否由调用方显式切换。
        let modelExplicit: Bool
        /// 调用阶段分类。
        let category: StatusCategory
        /// 是否为活跃调用。
        let active: Bool
        /// 是否为失败/取消调用。
        let failed: Bool

        /// 状态点与状态文字颜色分类。
        var statusClass: EdgeClass {
            switch category {
            case .running: .running
            case .waiting: .waiting
            case .failed, .cancelled: .failed
            case .completed: .rest
            }
        }

        /// 状态文案（中英文随目录切换）；复用通用状态词条，避免重复翻译键破坏中文反查。
        var phaseLabel: String {
            let key: String
            switch category {
            case .running: key = "running_2"
            case .waiting: key = "waiting_approval"
            case .completed: key = "completed"
            case .cancelled: key = "cancelled"
            case .failed: key = "failed"
            }
            return PGI18n.t(key)
        }
    }

    /// 调用者到 Agent 的路由聚合项。
    struct Edge: Identifiable, Equatable {
        /// 路由键：`callerKey>agentID`。
        let id: String
        /// 调用来源键。
        let callerKey: String
        /// 调用来源颜色索引。
        let callerColorIndex: Int
        /// 目标 Agent id。
        let agentID: String
        /// 路由调用总数。
        let count: Int
        /// 进行中数。
        let running: Int
        /// 等待授权数。
        let waiting: Int
        /// 失败数（失败 + 取消）。
        let failed: Int
        /// 其余（已完成）数。
        let rest: Int
        /// 代表调用：进行中 > 等待 > 失败 > 其余，同级编号大者优先。
        let representative: Item

        /// 路由视觉分类。
        var edgeClass: EdgeClass {
            EdgeClass(running: running, waiting: waiting, failed: failed)
        }
    }

    /// 调用者列表（活跃调用者在前，再按首次出现顺序）。
    let callers: [Caller]
    /// 目标 Agent 列表（存在进行中/等待调用者在先，再按首次出现顺序）。
    let agents: [Agent]
    /// 路由列表（按首次出现顺序）。
    let edges: [Edge]
    /// 全部调用项（创建顺序）。
    let items: [Item]
    /// 列表展示顺序：活跃调用在前按编号升序，非活跃在后按编号降序。
    let rows: [Item]
    /// 调用总数。
    let total: Int
    /// 活跃调用数（进行中 + 等待授权）。
    let active: Int

    /// 没有调用时为空模型。
    var isEmpty: Bool { total == 0 }

    /// 从当前应用模型的快照构建拓扑小窗模型；按 `createdAt` 升序稳定编号。
    ///
    /// 调用者与 Agent 的颜色、排序及调用编号始终按完整快照集计算，`activeOnly` 只过滤输出项，
    /// 避免调用结束导致剩余节点的颜色或编号漂移。
    ///
    /// - Parameters:
    ///   - model: 共享应用状态。
    ///   - activeOnly: 为 `true` 时仅聚合未进入终态的调用，用于全拓扑实时画布与缩略拓扑。
    @MainActor
    init(model: AppModel, activeOnly: Bool = false) {
        let ordered = model.snapshots.values.sorted { lhs, rhs in
            if lhs.createdAt != rhs.createdAt {
                return lhs.createdAt < rhs.createdAt
            }
            return lhs.id < rhs.id
        }

        var callerFirstOrder: [String: Int] = [:]
        var agentFirstOrder: [String: Int] = [:]
        for snapshot in ordered {
            let callerKey = Self.callerKey(for: snapshot)
            if callerFirstOrder[callerKey] == nil {
                let nextOrder = callerFirstOrder.count
                callerFirstOrder[callerKey] = nextOrder
            }
            if agentFirstOrder[snapshot.targetAgentID] == nil {
                let nextOrder = agentFirstOrder.count
                agentFirstOrder[snapshot.targetAgentID] = nextOrder
            }
        }

        var callerAccumulators: [String: CallerAccumulator] = [:]
        var agentAccumulators: [String: AgentAccumulator] = [:]
        var pairAccumulators: [String: PairAccumulator] = [:]
        var callerKeys: [String] = []
        var agentIDs: [String] = []
        var pairKeys: [String] = []
        var items: [Item] = []

        for (offset, snapshot) in ordered.enumerated() {
            guard !activeOnly || snapshot.state.isActive else { continue }
            let callerKey = Self.callerKey(for: snapshot)
            let callerIsAgent = snapshot.callerAgentID != nil
            let callerName = model.callerName(for: snapshot)
            let agentID = snapshot.targetAgentID
            let agentName = model.targetName(for: snapshot)
            let category = Self.category(for: snapshot.state)
            guard let colorIndex = callerFirstOrder[callerKey],
                  let agentOrder = agentFirstOrder[agentID] else { continue }

            let callerAccumulator: CallerAccumulator
            if let existing = callerAccumulators[callerKey] {
                callerAccumulator = existing
            } else {
                let created = CallerAccumulator(
                    id: callerKey,
                    name: callerName,
                    isAgent: callerIsAgent,
                    colorIndex: colorIndex,
                    order: colorIndex
                )
                callerAccumulators[callerKey] = created
                callerKeys.append(callerKey)
                callerAccumulator = created
            }
            callerAccumulator.record(category)

            let agentAccumulator: AgentAccumulator
            if let existing = agentAccumulators[agentID] {
                agentAccumulator = existing
            } else {
                let created = AgentAccumulator(
                    id: agentID,
                    name: agentName,
                    order: agentOrder
                )
                agentAccumulators[agentID] = created
                agentIDs.append(agentID)
                agentAccumulator = created
            }
            agentAccumulator.record(category)

            let modelName: String? = {
                guard let raw = snapshot.model?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !raw.isEmpty,
                      raw != "unknown" else {
                    return nil
                }
                return raw
            }()

            let item = Item(
                id: snapshot.id,
                number: offset + 1,
                callerKey: callerKey,
                callerName: callerName,
                callerColorIndex: colorIndex,
                agentID: agentID,
                agentName: agentName,
                model: modelName,
                modelExplicit: snapshot.modelExplicit,
                category: category,
                active: category.isActive,
                failed: category.isFailed
            )
            items.append(item)

            let pairKey = "\(callerKey)>\(agentID)"
            let pairAccumulator: PairAccumulator
            if let existing = pairAccumulators[pairKey] {
                pairAccumulator = existing
            } else {
                let created = PairAccumulator(
                    id: pairKey,
                    callerKey: callerKey,
                    callerColorIndex: colorIndex,
                    agentID: agentID,
                    representative: item
                )
                pairAccumulators[pairKey] = created
                pairKeys.append(pairKey)
                pairAccumulator = created
            }
            pairAccumulator.record(item)
        }

        let callerValues = callerKeys.compactMap { callerAccumulators[$0]?.value }
        let agentValues = agentIDs.compactMap { agentAccumulators[$0]?.value }
        let edges = pairKeys.compactMap { pairAccumulators[$0]?.value }

        callers = callerValues.sorted { lhs, rhs in
            let lhsActive = lhs.active > 0
            let rhsActive = rhs.active > 0
            if lhsActive != rhsActive { return lhsActive }
            return lhs.order < rhs.order
        }
        agents = agentValues.sorted { lhs, rhs in
            let lhsActive = lhs.running + lhs.waiting > 0
            let rhsActive = rhs.running + rhs.waiting > 0
            if lhsActive != rhsActive { return lhsActive }
            return lhs.order < rhs.order
        }
        self.edges = edges
        self.items = items
        rows = items.sorted { lhs, rhs in
            if lhs.active != rhs.active { return lhs.active }
            if lhs.number != rhs.number {
                return lhs.active ? lhs.number < rhs.number : lhs.number > rhs.number
            }
            return lhs.id < rhs.id
        }
        total = items.count
        active = items.filter(\.active).count
    }

    /// 浮层头部的汇总文案。
    var summaryText: String {
        if total == 0 {
            return PGI18n.t("topology_pip_no_calls")
        }
        if active > 0 {
            return PGI18n.t("\(total) 个调用 · \(active) 个进行中")
        }
        return PGI18n.t("\(total) 个调用")
    }

    /// 仅实时拓扑（`activeOnly` 模型）的头部摘要：区分从未调用、历史调用已结束与进行中的调用数。
    func liveSummaryText(hasAnyCalls: Bool) -> String {
        if active == 0 {
            return PGI18n.t(hasAnyCalls ? "topology_no_active_calls" : "topology_pip_no_calls")
        }
        return PGI18n.pick(
            "\(active) 个调用进行中",
            active == 1 ? "1 active call" : "\(active) active calls"
        )
    }

    /// 调用行的悬停提示。
    func tooltip(for item: Item) -> String {
        var text = "调用 #\(item.number) · \(item.callerName) → \(item.agentName)"
        if let modelName = item.model {
            text += " · 模型 \(modelName)"
            if item.modelExplicit {
                text += "（调用方切换）"
            }
        }
        return PGI18n.t(text)
    }

    /// 路由代表调用的悬停提示。
    func tooltip(for edge: Edge) -> String {
        tooltip(for: edge.representative)
    }

    /// 由快照解析调用来源键：外部调用方为 `external`，Agent 调用方为 `agent:<id>`。
    private static func callerKey(for snapshot: InvocationSnapshot) -> String {
        snapshot.callerAgentID.map { "agent:\($0)" } ?? "external"
    }

    /// 将调用状态映射为展示分类。
    private static func category(for state: InvocationState) -> StatusCategory {
        switch state {
        case .starting, .initializing, .creatingSession, .prompting:
            return .running
        case .waitingForPermission:
            return .waiting
        case .completed:
            return .completed
        case .cancelled:
            return .cancelled
        case .failed:
            return .failed
        }
    }

    /// 调用者聚合的可变累加器。
    private final class CallerAccumulator {
        let id: String
        let name: String
        let isAgent: Bool
        let colorIndex: Int
        let order: Int
        var count = 0
        var active = 0
        var waiting = 0
        var failed = 0

        init(id: String, name: String, isAgent: Bool, colorIndex: Int, order: Int) {
            self.id = id
            self.name = name
            self.isAgent = isAgent
            self.colorIndex = colorIndex
            self.order = order
        }

        func record(_ category: StatusCategory) {
            count += 1
            if category == .running {
                active += 1
            } else if category == .waiting {
                active += 1
                waiting += 1
            }
            if category.isFailed {
                failed += 1
            }
        }

        var value: Caller {
            Caller(
                id: id,
                name: name,
                isAgent: isAgent,
                colorIndex: colorIndex,
                order: order,
                count: count,
                active: active,
                waiting: waiting,
                failed: failed
            )
        }
    }

    /// Agent 聚合的可变累加器。
    private final class AgentAccumulator {
        let id: String
        let name: String
        let order: Int
        var count = 0
        var running = 0
        var waiting = 0
        var failed = 0
        var completed = 0

        init(id: String, name: String, order: Int) {
            self.id = id
            self.name = name
            self.order = order
        }

        func record(_ category: StatusCategory) {
            count += 1
            switch category {
            case .running: running += 1
            case .waiting: waiting += 1
            case .completed: completed += 1
            case .failed, .cancelled: failed += 1
            }
        }

        var value: Agent {
            Agent(
                id: id,
                name: name,
                order: order,
                count: count,
                running: running,
                waiting: waiting,
                failed: failed,
                completed: completed
            )
        }
    }

    /// 路由聚合的可变累加器。
    private final class PairAccumulator {
        let id: String
        let callerKey: String
        let callerColorIndex: Int
        let agentID: String
        var count = 0
        var running = 0
        var waiting = 0
        var failed = 0
        var rest = 0
        var representative: Item

        init(
            id: String,
            callerKey: String,
            callerColorIndex: Int,
            agentID: String,
            representative: Item
        ) {
            self.id = id
            self.callerKey = callerKey
            self.callerColorIndex = callerColorIndex
            self.agentID = agentID
            self.representative = representative
        }

        func record(_ item: Item) {
            count += 1
            switch item.category {
            case .running:
                running += 1
            case .waiting:
                waiting += 1
            case .failed, .cancelled:
                failed += 1
            case .completed:
                rest += 1
            }
            let currentPriority = representative.category.representativePriority
            let candidatePriority = item.category.representativePriority
            if candidatePriority < currentPriority
                || (candidatePriority == currentPriority && item.number > representative.number) {
                representative = item
            }
        }

        var value: Edge {
            Edge(
                id: id,
                callerKey: callerKey,
                callerColorIndex: callerColorIndex,
                agentID: agentID,
                count: count,
                running: running,
                waiting: waiting,
                failed: failed,
                rest: rest,
                representative: representative
            )
        }
    }
}
