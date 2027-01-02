import Foundation
import SwiftUI

/// 实时调用拓扑：按调用者、PolyGate 中枢与目标 Agent 三列布局；左侧每个调用者单线汇入，
/// 右侧按目标 Agent 独立配色，圆形粒子沿调用路径循环流转。
struct PipelineTopologyView: View {
    /// 共享应用状态。
    @Bindable var model: AppModel

    /// 每行节点的垂直间距。
    static let rowHeight: CGFloat = 150
    /// 顶部与底部留白。
    static let verticalPadding: CGFloat = 56
    /// 画布水平外边距。
    static let horizontalPadding: CGFloat = 18
    /// 画布底部外边距。
    static let bottomPadding: CGFloat = 14
    /// 最小画布宽度：三列 216pt 卡片各保留 20pt 连线空间。
    static let minCanvasWidth: CGFloat = 760
    /// 顶部调用者列 x 坐标。
    static let callerX: CGFloat = 36
    /// 右侧 Agent 列宽度（卡片 216 + 右边距 36）。
    static let agentTrailingInset: CGFloat = 252
    /// 画布最小可见高度。
    static let minCanvasHeight: CGFloat = 380

    var body: some View {
        GeometryReader { proxy in
            let pipModel = model.topologyPipModel(activeOnly: true)
            let graph = model.topologyGraph(activeOnly: true)
            let hasAnyCalls = !model.rows.isEmpty
            let visibleHeight = max(proxy.size.height - Self.bottomPadding, Self.minCanvasHeight)
            let width = max(proxy.size.width - Self.horizontalPadding * 2, Self.minCanvasWidth)
            let height = max(Self.contentHeight(for: pipModel), visibleHeight)
            ScrollView([.horizontal, .vertical]) {
                TopologyCanvas(
                    model: model,
                    graph: graph,
                    pipModel: pipModel,
                    hasAnyCalls: hasAnyCalls,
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
    let hasAnyCalls: Bool
    let width: CGFloat
    let height: CGFloat

    /// 是否开启系统的“减弱动态效果”。
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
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

    /// 无调用或仅剩历史调用时居中展示的空态卡片。
    private var emptyState: some View {
        let titleKey = hasAnyCalls ? "topology_no_active_calls" : "no_calls_yet"
        let messageKey = hasAnyCalls
            ? "completed_calls_appear_in_the_call_list_and_inspector"
            : "after_a_call_starts_the_live_invocation_topology_centered"
        return PipelineEmptyCard(
            title: PGI18n.t(titleKey),
            message: PGI18n.t(messageKey)
        )
        .frame(width: width, height: height, alignment: .center)
    }

    // MARK: Flow edges

    /// 拓扑中一段可点击连线：每个调用者一条入口段，每个 Agent 一条出口段。
    private struct FlowSegment: Identifiable {
        let id: String
        let invocationID: String
        let geometry: TopoFlowGeometry
        let color: Color
        let edgeClass: TopologyPipModel.EdgeClass
        let direction: TopoFlowDirection
    }

    /// 聚合生成入口段与出口段：左侧按调用者汇总为单线，右侧按 Agent 独立配色。
    private func flowSegments() -> [FlowSegment] {
        guard let hubFrame = nodeFrames["hub"] else { return [] }
        let itemsByCaller = Dictionary(grouping: pipModel.items, by: \.callerKey)
        let itemsByAgent = Dictionary(grouping: pipModel.items, by: \.agentID)
        var segments: [FlowSegment] = []
        for caller in pipModel.callers {
            guard let callerFrame = nodeFrames["caller:\(caller.id)"],
                  let representative = representativeInvocation(
                      in: itemsByCaller[caller.id] ?? []
                  ) else {
                continue
            }
            segments.append(
                FlowSegment(
                    id: "caller:\(caller.id)>hub",
                    invocationID: representative.id,
                    geometry: geometry(from: callerFrame, to: hubFrame),
                    color: TopologyPipPalette.callerColor(caller.colorIndex),
                    edgeClass: caller.edgeClass,
                    direction: .inbound
                )
            )
        }
        for agent in pipModel.agents {
            guard let agentFrame = nodeFrames["agent:\(agent.id)"],
                  let representative = representativeInvocation(
                      in: itemsByAgent[agent.id] ?? []
                  ) else {
                continue
            }
            segments.append(
                FlowSegment(
                    id: "hub>agent:\(agent.id)",
                    invocationID: representative.id,
                    geometry: geometry(from: hubFrame, to: agentFrame),
                    color: TopologyPipPalette.agentColor(agent.order),
                    edgeClass: agent.edgeClass,
                    direction: .outbound
                )
            )
        }
        return segments
    }

    /// 按活跃优先、等待、失败、其余的顺序，以及同状态下编号更大者优先，选取代表调用。
    private func representativeInvocation(
        in items: [TopologyPipModel.Item]
    ) -> TopologyPipModel.Item? {
        items.min { lhs, rhs in
            let lhsPriority = lhs.category.representativePriority
            let rhsPriority = rhs.category.representativePriority
            if lhsPriority != rhsPriority { return lhsPriority < rhsPriority }
            return lhs.number > rhs.number
        }
    }

    /// 两个节点之间的水平三次贝塞尔几何，端点取节点垂直中心。
    private func geometry(from source: CGRect, to target: CGRect) -> TopoFlowGeometry {
        TopoFlowGeometry(
            x1: source.maxX,
            y1: source.midY,
            x2: target.minX,
            y2: target.midY
        )
    }

    /// 绘制全部聚合连线与沿路径滑动的圆点（不参与命中测试，由画布手势统一判定）。
    private var edgesLayer: some View {
        let segments = flowSegments()
        return ZStack(alignment: .topLeading) {
            ForEach(segments) { segment in
                TopoFlowSegmentView(
                    geometry: segment.geometry,
                    color: segment.color,
                    edgeClass: segment.edgeClass
                )
            }
            particleLayer(segments: segments)
        }
        .frame(width: width, height: height, alignment: .topLeading)
        .allowsHitTesting(false)
    }

    /// 绘制沿虚线路径流转的圆形粒子；减弱动态效果时固定显示在各段中点。
    @ViewBuilder
    private func particleLayer(segments: [FlowSegment]) -> some View {
        if segments.isEmpty {
            EmptyView()
        } else if reduceMotion {
            Canvas { context, _ in
                for segment in segments {
                    TopologyPipCanvasSupport.drawParticle(
                        at: segment.geometry.cubic.point(at: 0.5),
                        color: segment.color,
                        context: &context
                    )
                }
            }
            .frame(width: width, height: height, alignment: .topLeading)
        } else {
            TimelineView(.animation(minimumInterval: TopoFlowMotion.frameInterval)) { timeline in
                let phase = TopoFlowMotion.phase(at: timeline.date)
                Canvas { context, _ in
                    for segment in segments {
                        guard let point = TopoFlowMotion.point(
                            on: segment.geometry.cubic,
                            direction: segment.direction,
                            phase: phase
                        ) else {
                            continue
                        }
                        TopologyPipCanvasSupport.drawParticle(
                            at: point,
                            color: segment.color,
                            context: &context
                        )
                    }
                }
            }
            .frame(width: width, height: height, alignment: .topLeading)
        }
    }

    // MARK: Tap handling

    /// 先排除节点区域，再命中距离最近的连线（阈值 10pt）。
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
                .position(
                    x: PipelineTopologyView.callerX + TopoNodeMetrics.cardWidth / 2,
                    y: centeredY(index: index, count: pipModel.callers.count)
                )
            }
            TopoHubNode(port: model.displayPort)
                .background(TopoNodeFrameReader(nodeKey: "hub"))
                .position(x: hubX + TopoNodeMetrics.cardWidth / 2, y: height / 2)
            ForEach(Array(pipModel.agents.enumerated()), id: \.element.id) { index, agent in
                if let graphAgent = graph.agents.first(where: { $0.id == agent.id }) {
                    TopoAgentNode(
                        agent: graphAgent,
                        maxDepth: model.limits.maxDepth,
                        modelExplicit: pipModel.items.contains { $0.agentID == agent.id && $0.modelExplicit }
                    ) {
                        if let invocationID = graphAgent.firstInvocationID {
                            model.selectInvocation(invocationID)
                        }
                    }
                    .background(TopoNodeFrameReader(nodeKey: "agent:\(agent.id)"))
                    .position(
                        x: width - PipelineTopologyView.agentTrailingInset + TopoNodeMetrics.cardWidth / 2,
                        y: centeredY(index: index, count: pipModel.agents.count)
                    )
                }
            }
        }
        .frame(width: width, height: height, alignment: .topLeading)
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
            Text(PGI18n.t("topology_legend_hint"))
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
