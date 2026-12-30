import Foundation
import PolyGateDomain
import SwiftUI

// MARK: - Workbench topology view

/// 工作台拓扑视图：将 AppModel 的调用行投影为可滚动、可点选的 SwiftFlow 画布。
struct PipelineTopologyView: View {
    /// 驱动拓扑聚合与导航的应用模型。
    @Bindable var model: AppModel
    /// 缓存上次聚合结果，避免 SwiftUI 重绘时重复构建整个拓扑图。
    @State private var graphCache = TopologyGraphCache()

    /// 画布左右留白。
    static let horizontalPadding: CGFloat = 22
    /// 画布底部留白。
    static let bottomPadding: CGFloat = 22
    /// 画布最小宽度，窄窗口下仍保证三列节点不重叠。
    static let minCanvasWidth: CGFloat = 760
    /// 每行节点占用的垂直高度。
    static let rowHeight: CGFloat = 150

    /// 取调用方与 Agent 数量的较大者作为行数，计算画布高度（至少 300pt）。
    static func canvasHeight(for graph: TopologyGraph) -> CGFloat {
        let rows = max(graph.callers.count, graph.agents.count, 1)
        return max(CGFloat(rows) * rowHeight + 112, 300)
    }

    var body: some View {
        let rows = model.rows
        let graph = graphCache.graph(rows: rows, model: model)
        GeometryReader { proxy in
            let canvasWidth = max(proxy.size.width - Self.horizontalPadding * 2, Self.minCanvasWidth)
            let canvasHeight = Self.canvasHeight(for: graph)
            ScrollView([.horizontal, .vertical]) {
                TopologyCanvas(model: model, graph: graph, width: canvasWidth, height: canvasHeight)
                    .frame(width: canvasWidth, height: canvasHeight)
                    .padding(.horizontal, Self.horizontalPadding)
                    .padding(.bottom, Self.bottomPadding)
            }
            .background(PGTheme.canvas)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// 拓扑图缓存：仅在行快照、上下文用量或 Agent 展示配置变化时重建聚合。
private final class TopologyGraphCache {
    private struct SnapshotSignature: Hashable {
        let id: String
        let targetAgentID: String
        let callerAgentID: String?
        let depth: Int
        let state: String
        let createdAt: Date
    }

    private struct ContextSignature: Hashable {
        let invocationID: String
        let used: Int?
        let size: Int?
        let model: String?
    }

    private struct AgentSignature: Hashable {
        let id: String
        let name: String
        let enabled: Bool
        let supportsHTTPMCP: Bool
        let currentModel: String
        let isLoading: Bool
    }

    private struct Key: Hashable {
        let snapshots: [SnapshotSignature]
        let contexts: [ContextSignature]
        let agents: [AgentSignature]
    }

    private var cachedKey: Key?
    private var cachedGraph: TopologyGraph?

    /// 返回按当前可见输入缓存的拓扑图；输入未变化时复用上次聚合结果。
    @MainActor
    func graph(rows: [PipelineRow], model: AppModel) -> TopologyGraph {
        let snapshots = rows.map { row in
            let snapshot = row.snapshot
            return SnapshotSignature(
                id: snapshot.id,
                targetAgentID: snapshot.targetAgentID,
                callerAgentID: snapshot.callerAgentID,
                depth: snapshot.path.count,
                state: snapshot.state.rawValue,
                createdAt: snapshot.createdAt
            )
        }
        let contexts = rows.map { row in
            let usage = model.contextUsage(for: row.snapshot.id)
            return ContextSignature(
                invocationID: row.snapshot.id,
                used: usage?.used,
                size: usage?.size,
                model: usage?.model
            )
        }
        let agents = model.agents.map { agent in
            AgentSignature(
                id: agent.id,
                name: agent.name,
                enabled: agent.enabled,
                supportsHTTPMCP: model.observedInfo(for: agent.id)?.supportsHTTPMCP == true,
                currentModel: model.currentModel(forAgentID: agent.id),
                isLoading: model.isLoadingModels(forAgentID: agent.id)
            )
        }
        let key = Key(snapshots: snapshots, contexts: contexts, agents: agents)
        if key == cachedKey, let cachedGraph {
            return cachedGraph
        }
        let graph = TopologyGraph(rows: rows, model: model)
        cachedKey = key
        cachedGraph = graph
        return graph
    }
}

/// 拓扑画布底层视图：负责三列节点定位、连线绘制、边缘命中测试与节点 frame 采集。
private struct TopologyCanvas: View {
    /// 应用模型，用于端口显示与连线点击导航。
    @Bindable var model: AppModel
    /// 待渲染的聚合拓扑。
    let graph: TopologyGraph
    /// 画布逻辑宽度。
    let width: CGFloat
    /// 画布逻辑高度。
    let height: CGFloat

    /// 画布命名坐标系中各节点（caller:/hub/agent:）的当前 frame，用于计算连线几何。
    @State private var nodeFrames: [String: CGRect] = [:]

    /// 节点卡片固定宽度。
    private let nodeWidth: CGFloat = TopoNodeMetrics.cardWidth
    /// 节点列顶部内边距。
    private let padY: CGFloat = 56
    /// 节点行高。
    private let rowHeight: CGFloat = PipelineTopologyView.rowHeight

    /// 左右两列节点所需的最大行数（至少 1）。
    private var rows: Int {
        max(graph.callers.count, graph.agents.count, 1)
    }

    /// 原型 xHub = width/2 - 60；窗口较窄时向左收拢，避免三列节点重叠。
    private var hubX: CGFloat {
        let preferred = width / 2 - 60
        let maxX = width - 232 - nodeWidth - 24
        return max(36 + nodeWidth + 24, min(preferred, maxX))
    }

    /// 中枢节点的顶部 Y，略高于画布垂直中线。
    private var hubY: CGFloat {
        height / 2 - 40
    }

    var body: some View {
        ZStack(alignment: .topLeading) {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(PGTheme.topoCanvas)
            TopoDotGrid()
                .frame(width: width, height: height)
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))

            if graph.isEmpty {
                emptyCard
            } else {
                edgeLayer
                callerNodes
                hubNode
                agentNodes
            }
        }
        .frame(width: width, height: height, alignment: .topLeading)
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(PGTheme.border, lineWidth: 1)
        )
        .overlay(alignment: .topTrailing) {
            if !graph.isEmpty {
                legend
                    .padding(.top, 12)
                    .padding(.trailing, 14)
            }
        }
        .coordinateSpace(name: "topoCanvas")
        .simultaneousGesture(
            SpatialTapGesture(coordinateSpace: .named("topoCanvas"))
                .onEnded { value in
                    guard !graph.isEmpty else { return }
                    let point = value.location
                    if nodeFrames.values.contains(where: { $0.contains(point) }) { return }
                    if let edge = edgeHit(at: point), let invocationID = edge.invocationID {
                        model.selectInvocation(invocationID)
                    }
                }
        )
        .onPreferenceChange(TopoNodeFramePreferenceKey.self) { newFrames in
            if nodeFrames != newFrames {
                nodeFrames = newFrames
            }
        }
    }

    // MARK: Background / empty state

    /// 无调用数据时居中展示的空态卡片，提示调用开始后会出现实时拓扑。
    @ViewBuilder
    private var emptyCard: some View {
        VStack(spacing: 4) {
            Text(PGI18n.t("no_calls_yet"))
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(PGTheme.inkSoft)
            Text(PGI18n.t("after_a_call_starts_the_live_invocation_topology_centered"))
                .font(.system(size: 12))
                .foregroundStyle(PGTheme.muted)
                .multilineTextAlignment(.center)
                .lineSpacing(3)
                .frame(maxWidth: 360)
        }
        .padding(.vertical, 30)
        .padding(.horizontal, 24)
        .frame(maxWidth: .infinity)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(PGTheme.surface)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(PGTheme.topoBorderStrong, style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
        )
        .padding(.horizontal, 18)
        .padding(.top, 62)
        .frame(maxWidth: .infinity, alignment: .topLeading)
    }

    // MARK: Legend

    /// 图例最大宽度：占画布 68%，同时为右侧 Agent 列预留空间。
    private var legendMaxWidth: CGFloat {
        min(width * 0.68, max(160, width - 330))
    }

    /// 右上角图例：状态颜色说明与连线读法提示，自动换行。
    private var legend: some View {
        let contentWidth = max(0, legendMaxWidth - 22)
        return VStack(alignment: .leading, spacing: 4) {
            TopoFlowLayout(maxWidth: contentWidth, horizontalSpacing: 10, verticalSpacing: 4) {
                legendItem(color: PGTheme.running, text: PGI18n.t("calling"))
                legendItem(color: PGTheme.waiting, text: PGI18n.t("waiting_approval"))
                legendItem(color: PGTheme.success, text: PGI18n.t("completed"))
                legendItem(color: PGTheme.danger, text: PGI18n.t("failed"))
                legendItem(color: PGTheme.faint, text: PGI18n.t("idle"))
            }
            Text(PGI18n.t("color_caller_flow_in_progress_numbers_call_order_click_a_l"))
                .font(.system(size: 11))
                .foregroundStyle(PGTheme.faint)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: contentWidth, alignment: .leading)
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 5)
        .background(Capsule().fill(PGTheme.surface))
        .overlay(Capsule().strokeBorder(PGTheme.border, lineWidth: 1))
        .shadow(color: PGTheme.topoShadowXS, radius: 1, x: 0, y: 0.5)
    }

    /// 单个图例项：彩色圆点加说明文字。
    private func legendItem(color: Color, text: String) -> some View {
        HStack(spacing: 5) {
            Circle()
                .fill(color)
                .frame(width: 8, height: 8)
            Text(text)
                .font(.system(size: 11))
                .foregroundStyle(PGTheme.muted)
                .fixedSize()
        }
    }

    // MARK: Nodes

    /// 将 count 个节点在 rows 行的画布中垂直居中，返回第 index 个节点的中心 Y。
    private func centeredY(index: Int, count: Int) -> CGFloat {
        let offset = (CGFloat(rows) * rowHeight - CGFloat(count) * rowHeight) / 2
        return padY + offset + CGFloat(index) * rowHeight + rowHeight / 2
    }

    /// 左侧调用方节点列，固定距画布左缘 36pt。
    private var callerNodes: some View {
        ForEach(Array(graph.callers.enumerated()), id: \.element.id) { item in
            let caller = item.element
            TopoCallerNode(caller: caller)
                .background(TopoNodeFrameReader(nodeKey: "caller:\(caller.id)"))
                .offset(x: 36, y: centeredY(index: item.offset, count: graph.callers.count) - 34)
        }
    }

    /// 中央 PolyGate 中枢节点，显示当前监听端口。
    private var hubNode: some View {
        TopoHubNode(port: model.displayPort)
            .background(TopoNodeFrameReader(nodeKey: "hub"))
            .offset(x: hubX, y: hubY)
    }

    /// 右侧目标 Agent 节点列，固定贴右缘内缩 232pt；点击节点导航到其首次调用。
    private var agentNodes: some View {
        ForEach(Array(graph.agents.enumerated()), id: \.element.id) { item in
            let agent = item.element
            TopoAgentNode(agent: agent, maxDepth: model.limits.maxDepth) {
                model.selectInvocation(agent.firstInvocationID)
            }
            .background(TopoNodeFrameReader(nodeKey: "agent:\(agent.id)"))
            .offset(x: width - 232, y: centeredY(index: item.offset, count: graph.agents.count) - 55)
        }
    }

    // MARK: Edges

    /// 连线与调用数标签层；自身不参与命中测试，由画布空间手势统一判定。
    private var edgeLayer: some View {
        ZStack(alignment: .topLeading) {
            ForEach(graph.edges) { edge in
                if let geometry = edgeGeometry(for: edge) {
                    TopoEdgeView(edge: edge, geometry: geometry)
                        .frame(width: width, height: height)
                }
            }
            ForEach(graph.edges) { edge in
                if let geometry = edgeGeometry(for: edge), edge.total > 1 {
                    Text(verbatim: "\(edge.total)")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(PGTheme.muted)
                        .position(x: geometry.midX, y: geometry.labelY)
                }
            }
        }
        .frame(width: width, height: height, alignment: .topLeading)
        .allowsHitTesting(false)
    }

    /// 根据两端节点 frame 计算连线几何；节点尚未布局时返回 nil。
    private func edgeGeometry(for edge: TopologyGraph.Edge) -> TopoEdgeGeometry? {
        guard let from = nodeFrames[edge.from], let to = nodeFrames[edge.to] else { return nil }
        return TopoEdgeGeometry(from: from, to: to)
    }

    /// 命中测试：点选连线（三次贝塞尔中心曲线，容差 9pt），对应原型 `[data-tp-edge-inv]`。
    private func edgeHit(at point: CGPoint) -> TopologyGraph.Edge? {
        var best: (edge: TopologyGraph.Edge, distance: CGFloat)?
        for edge in graph.edges {
            guard let geometry = edgeGeometry(for: edge) else { continue }
            let distance = Self.distanceToCurve(point, geometry: geometry)
            if distance <= 9, best == nil || distance < best!.distance {
                best = (edge, distance)
            }
        }
        return best?.edge
    }

    /// 对三次贝塞尔曲线按约每 4pt 一段采样（32...256 段），返回点到曲线的最近距离。
    private static func distanceToCurve(_ point: CGPoint, geometry: TopoEdgeGeometry) -> CGFloat {
        let p0 = CGPoint(x: geometry.x1, y: geometry.y1)
        let p3 = CGPoint(x: geometry.x2, y: geometry.y2)
        let c1 = CGPoint(x: geometry.midX, y: geometry.y1)
        let c2 = CGPoint(x: geometry.midX, y: geometry.y2)
        var minimum = CGFloat.greatestFiniteMagnitude
        let chord = hypot(c1.x - p0.x, c1.y - p0.y)
            + hypot(c2.x - c1.x, c2.y - c1.y)
            + hypot(p3.x - c2.x, p3.y - c2.y)
        let steps = max(32, min(256, Int(ceil(chord / 4))))
        for index in 0...steps {
            let t = CGFloat(index) / CGFloat(steps)
            let u = 1 - t
            let x = u * u * u * p0.x + 3 * u * u * t * c1.x + 3 * u * t * t * c2.x + t * t * t * p3.x
            let y = u * u * u * p0.y + 3 * u * u * t * c1.y + 3 * u * t * t * c2.y + t * t * t * p3.y
            let dx = point.x - x
            let dy = point.y - y
            minimum = min(minimum, (dx * dx + dy * dy).squareRoot())
        }
        return minimum
    }
}
