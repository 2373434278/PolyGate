import Foundation
import SwiftUI

/// 实时调用拓扑：按调用者、PolyGate 中枢与目标 Agent 三列布局，每次调用绘制两条独立流动连线。
struct PipelineTopologyView: View {
    /// 共享应用状态。
    @Bindable var model: AppModel

    /// 画布背景点阵间距。
    static let rowHeight: CGFloat = 150
    /// 顶部与底部留白。
    static let verticalPadding: CGFloat = 56
    /// 画布水平外边距。
    static let horizontalPadding: CGFloat = 18
    /// 画布底部外边距。
    static let bottomPadding: CGFloat = 14
    /// 最小画布宽度。
    static let minCanvasWidth: CGFloat = 800
    /// 顶部调用者列 x 坐标。
    static let callerX: CGFloat = 36
    /// 右侧 Agent 列宽度（卡片 216 + 右边距 36）。
    static let agentTrailingInset: CGFloat = 252
    /// 画布最小可见高度。
    static let minCanvasHeight: CGFloat = 380

    var body: some View {
        GeometryReader { proxy in
            let pipModel = model.topologyPipModel()
            let graph = model.topologyGraph()
            let visibleHeight = max(proxy.size.height - Self.bottomPadding, Self.minCanvasHeight)
            let width = max(proxy.size.width - Self.horizontalPadding * 2, Self.minCanvasWidth)
            let height = max(Self.contentHeight(for: pipModel), visibleHeight)
            ScrollView([.horizontal, .vertical]) {
                TopologyCanvas(
                    model: model,
                    graph: graph,
                    pipModel: pipModel,
                    width: width,
                    height: height
                )
                .frame(width: width, height: height)
                .padding(.horizontal, Self.horizontalPadding)
                .padding(.bottom, Self.bottomPadding)
            }
            .background(PGTheme.canvas)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// 按行数计算拓扑所需的最小内容高度（与原型 rows * 150 + 112 对齐）。
    static func contentHeight(for pipModel: TopologyPipModel) -> CGFloat {
        let rows = max(pipModel.callers.count, pipModel.agents.count, 1)
        return max(CGFloat(rows) * rowHeight + verticalPadding * 2, 300)
    }
}

// MARK: - Canvas

/// 画布内部绘制：点阵、逐调用流动连线、三列节点、调用者图例与空态。
private struct TopologyCanvas: View {
    @Bindable var model: AppModel
    let graph: TopologyGraph
    let pipModel: TopologyPipModel
    let width: CGFloat
    let height: CGFloat

    /// 节点在 "topoCanvas" 命名坐标系中的 frame，用于连线起止与点击命中。
    @State private var nodeFrames: [String: CGRect] = [:]
    /// 画布命名坐标系。
    private let canvasSpace = "topoCanvas"

    var body: some View {
        ZStack(alignment: .topLeading) {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(PGTheme.topoCanvas)
            TopoDotGrid()
            if pipModel.isEmpty {
                emptyState
            } else {
                edgesLayer
                nodesLayer
            }
        }
        .frame(width: width, height: height)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(PGTheme.border, lineWidth: 1)
        )
        .overlay(alignment: .topTrailing) {
            if !pipModel.isEmpty {
                legend
                    .padding(.top, 12)
                    .padding(.trailing, 14)
                    .allowsHitTesting(false)
            }
        }
        .coordinateSpace(name: canvasSpace)
        .contentShape(Rectangle())
        .simultaneousGesture(
            SpatialTapGesture(coordinateSpace: .named(canvasSpace))
                .onEnded { value in
                    handleTap(at: value.location)
                }
        )
        .onPreferenceChange(TopoNodeFramePreferenceKey.self) { newFrames in
            if nodeFrames != newFrames {
                nodeFrames = newFrames
            }
        }
    }

    // MARK: Empty state

    /// 无调用时居中展示的空态卡片。
    private var emptyState: some View {
        PipelineEmptyCard(
            title: PGI18n.t("no_calls_yet"),
            message: PGI18n.t("after_a_call_starts_the_live_invocation_topology_centered")
        )
        .frame(width: width, height: height, alignment: .center)
        .padding(.horizontal, 18)
    }

    // MARK: Flow edges

    /// 单次调用的一段可点击连线。
    private struct FlowSegment: Identifiable {
        let id: String
        let invocationID: String
        let geometry: TopoFlowGeometry
        let color: Color
        let edgeClass: TopologyPipModel.EdgeClass
        let number: Int
    }

    /// 计算全部调用的入口段与出口段：同节点对按首次出现顺序分配轨道偏移。
    private func flowSegments() -> [FlowSegment] {
        let items = pipModel.items
        var inboundGroups: [String: [Int]] = [:]
        var outboundGroups: [String: [Int]] = [:]
        for (index, item) in items.enumerated() {
            inboundGroups["caller:\(item.callerKey)>hub", default: []].append(index)
            outboundGroups["hub>agent:\(item.agentID)", default: []].append(index)
        }
        var inboundLanes: [String: (index: Int, count: Int)] = [:]
        for (_, indices) in inboundGroups {
            for (lane, itemIndex) in indices.enumerated() {
                inboundLanes[items[itemIndex].id] = (lane, indices.count)
            }
        }
        var outboundLanes: [String: (index: Int, count: Int)] = [:]
        for (_, indices) in outboundGroups {
            for (lane, itemIndex) in indices.enumerated() {
                outboundLanes[items[itemIndex].id] = (lane, indices.count)
            }
        }

        guard let hubFrame = nodeFrames["hub"] else { return [] }
        var segments: [FlowSegment] = []
        for item in items {
            guard let callerFrame = nodeFrames["caller:\(item.callerKey)"],
                  let agentFrame = nodeFrames["agent:\(item.agentID)"] else {
                continue
            }
            let color = TopologyPipPalette.callerColor(item.callerColorIndex)
            let edgeClass = item.statusClass
            let inLane = inboundLanes[item.id] ?? (0, 1)
            let outLane = outboundLanes[item.id] ?? (0, 1)
            let inbound = geometry(
                from: callerFrame,
                to: hubFrame,
                laneIndex: inLane.index,
                laneCount: inLane.count
            )
            let outbound = geometry(
                from: hubFrame,
                to: agentFrame,
                laneIndex: outLane.index,
                laneCount: outLane.count
            )
            segments.append(
                FlowSegment(
                    id: "\(item.id)-in",
                    invocationID: item.id,
                    geometry: inbound,
                    color: color,
                    edgeClass: edgeClass,
                    number: item.number
                )
            )
            segments.append(
                FlowSegment(
                    id: "\(item.id)-out",
                    invocationID: item.id,
                    geometry: outbound,
                    color: color,
                    edgeClass: edgeClass,
                    number: item.number
                )
            )
        }
        return segments
    }

    /// 两个节点之间的水平三次贝塞尔几何；端点按同组轨道数上下错开。
    private func geometry(
        from source: CGRect,
        to target: CGRect,
        laneIndex: Int,
        laneCount: Int
    ) -> TopoFlowGeometry {
        TopoFlowGeometry(
            x1: source.maxX,
            y1: laneY(in: source, laneIndex: laneIndex, laneCount: laneCount),
            x2: target.minX,
            y2: laneY(in: target, laneIndex: laneIndex, laneCount: laneCount)
        )
    }

    /// 在同一节点侧边按轨道序号偏移：最大跨度 8pt 间隔，总跨度不超过节点高度减 22。
    private func laneY(in rect: CGRect, laneIndex: Int, laneCount: Int) -> CGFloat {
        let center = rect.midY
        guard laneCount > 1 else { return center }
        let maxSpan = max(8, rect.height - 22)
        let step = min(8, maxSpan / CGFloat(laneCount - 1))
        return center + (CGFloat(laneIndex) - CGFloat(laneCount - 1) / 2) * step
    }

    /// 绘制全部流动连线和调用编号徽标（不参与命中测试，由画布手势统一判定）。
    private var edgesLayer: some View {
        let segments = flowSegments()
        return ZStack(alignment: .topLeading) {
            ForEach(segments) { segment in
                TopoFlowSegmentView(
                    invocationID: segment.invocationID,
                    geometry: segment.geometry,
                    color: segment.color,
                    edgeClass: segment.edgeClass,
                    number: segment.number
                )
            }
        }
        .frame(width: width, height: height, alignment: .topLeading)
        .allowsHitTesting(false)
    }

    // MARK: Tap handling

    /// 先排除节点区域，再命中距离最近的连线（阈值 10pt，覆盖编号圆徽与曲线）。
    private func handleTap(at location: CGPoint) {
        guard !nodeFrames.values.contains(where: { $0.contains(location) }) else { return }
        let hit = flowSegments()
            .map { ($0, $0.geometry.distance(to: location)) }
            .filter { $0.1 <= 10 }
            .min { $0.1 < $1.1 }
        guard let invocationID = hit?.0.invocationID else { return }
        model.selectInvocation(invocationID)
    }

    // MARK: Nodes

    /// 最大行数：调用者、Agent 与 1 的较大值。
    private var rows: Int {
        max(pipModel.callers.count, pipModel.agents.count, 1)
    }

    /// 节点区域的顶部起点：内容不足时垂直居中，但至少保留 56pt 上边距。
    private var blockTop: CGFloat {
        let blockHeight = CGFloat(rows) * PipelineTopologyView.rowHeight
        return max(PipelineTopologyView.verticalPadding, (height - blockHeight) / 2)
    }

    /// 某列 count 个节点中第 index 个节点的中心 Y（列在行高块内垂直居中）。
    private func centeredY(index: Int, count: Int) -> CGFloat {
        let blockHeight = CGFloat(rows) * PipelineTopologyView.rowHeight
        let columnHeight = CGFloat(count) * PipelineTopologyView.rowHeight
        let offset = (blockHeight - columnHeight) / 2
        return blockTop + offset + CGFloat(index) * PipelineTopologyView.rowHeight
            + PipelineTopologyView.rowHeight / 2
    }

    /// 画布中央的 PolyGate 中枢 x 坐标。
    private var hubX: CGFloat {
        (width - TopoNodeMetrics.cardWidth) / 2
    }

    /// 三列节点：调用者、中枢、目标 Agent。
    private var nodesLayer: some View {
        ZStack(alignment: .topLeading) {
            ForEach(Array(pipModel.callers.enumerated()), id: \.element.id) { index, caller in
                let graphCaller = TopologyGraph.Caller(
                    id: caller.id,
                    name: caller.name,
                    isAgent: caller.isAgent,
                    count: caller.count
                )
                TopoCallerNode(
                    caller: graphCaller,
                    color: TopologyPipPalette.callerColor(caller.colorIndex)
                )
                .background(TopoNodeFrameReader(nodeKey: "caller:\(caller.id)"))
                .offset(
                    x: PipelineTopologyView.callerX,
                    y: centeredY(index: index, count: pipModel.callers.count) - 34
                )
            }
            TopoHubNode(port: model.displayPort)
                .background(TopoNodeFrameReader(nodeKey: "hub"))
                .offset(x: hubX, y: height / 2 - 40)
            ForEach(Array(pipModel.agents.enumerated()), id: \.element.id) { index, agent in
                if let graphAgent = graph.agents.first(where: { $0.id == agent.id }) {
                    TopoAgentNode(
                        agent: graphAgent,
                        maxDepth: model.limits.maxDepth,
                        modelExplicit: pipModel.items.contains { $0.agentID == agent.id && $0.modelExplicit },
                        isCycle: isCycle(agentID: agent.id)
                    ) {
                        if let invocationID = graphAgent.firstInvocationID {
                            model.selectInvocation(invocationID)
                        }
                    }
                    .background(TopoNodeFrameReader(nodeKey: "agent:\(agent.id)"))
                    .offset(
                        x: width - PipelineTopologyView.agentTrailingInset,
                        y: centeredY(index: index, count: pipModel.agents.count) - 55
                    )
                }
            }
        }
        .frame(width: width, height: height, alignment: .topLeading)
    }

    /// 判断该 Agent 是否在任一调用路径中重复出现（回路）。
    private func isCycle(agentID: String) -> Bool {
        model.rows.contains { row in
            row.snapshot.targetAgentID == agentID
                && row.snapshot.path.filter { $0 == agentID }.count > 1
        }
    }

    // MARK: Legend

    /// 右上角图例：最多展示 6 个调用者及其颜色，超出部分折叠为 +N。
    private var legend: some View {
        let shown = Array(pipModel.callers.prefix(6))
        let hidden = pipModel.callers.dropFirst(6)
        let maxWidth = min(width * 0.76, 660)
        let contentWidth = max(180, maxWidth - 22)
        return VStack(alignment: .leading, spacing: 4) {
            TopoFlowLayout(maxWidth: contentWidth, horizontalSpacing: 10, verticalSpacing: 4) {
                Text(PGI18n.t("callers"))
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(PGTheme.inkSoft)
                ForEach(shown, id: \.id) { caller in
                    callerLegendItem(caller)
                }
                if !hidden.isEmpty {
                    Text(verbatim: "+\(hidden.count)")
                        .font(.system(size: 11))
                        .foregroundStyle(PGTheme.faint)
                        .fixedSize()
                        .help(hidden.map(\.name).joined(separator: ", "))
                }
            }
            Text(PGI18n.t("color_caller_flow_in_progress_numbers_call_order_click_a_l"))
                .font(.system(size: 11))
                .foregroundStyle(PGTheme.faint)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: contentWidth, alignment: .leading)
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 5)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(PGTheme.surface)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(PGTheme.border, lineWidth: 1)
        )
        .shadow(color: PGTheme.topoShadowXS, radius: 1, x: 0, y: 0.5)
    }

    /// 单个调用者图例：分配色圆点 + 截断到 104pt 的名称。
    private func callerLegendItem(_ caller: TopologyPipModel.Caller) -> some View {
        HStack(spacing: 5) {
            Circle()
                .fill(TopologyPipPalette.callerColor(caller.colorIndex))
                .frame(width: 8, height: 8)
            Text(caller.name)
                .font(.system(size: 11))
                .foregroundStyle(PGTheme.inkSoft)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: 104, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
        }
        .fixedSize(horizontal: false, vertical: true)
    }
}
