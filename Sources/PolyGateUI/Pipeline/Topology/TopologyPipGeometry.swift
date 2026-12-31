import CoreGraphics
import Foundation

/// 拓扑小窗的纯几何数据：曲线、节点与命中测试。
enum TopologyPipGeometry {
    /// 浮层大图空态尺寸。
    static let emptyPanelSize = CGSize(width: 316, height: 128)
    /// 浮层大图最多显示的调用者数量。
    static let panelCallerLimit = 5
    /// 浮层大图最多显示的 Agent 数量。
    static let panelAgentLimit = 5
}

/// 一个几何点。
struct TopologyPipPoint: Equatable {
    /// 横坐标。
    var x: CGFloat
    /// 纵坐标。
    var y: CGFloat

    /// 以点构造。
    init(_ x: CGFloat, _ y: CGFloat) {
        self.x = x
        self.y = y
    }
}

/// 一次三次贝塞尔曲线段。
struct TopologyPipCubic: Equatable {
    /// 起点。
    var start: TopologyPipPoint
    /// 第一控制点。
    var control1: TopologyPipPoint
    /// 第二控制点。
    var control2: TopologyPipPoint
    /// 终点。
    var end: TopologyPipPoint
}

/// 一条路由对应的两段连线（调用者 → 枢纽 → Agent）。
struct TopologyPipEdgeDrawing: Identifiable, Equatable {
    /// 路由键 `callerKey>agentID`。
    let id: String
    /// 进入枢纽的左段曲线。
    let left: TopologyPipCubic
    /// 离开枢纽的右段曲线。
    let right: TopologyPipCubic
    /// 调用者颜色索引。
    let callerColorIndex: Int
    /// 路由视觉分类。
    let edgeClass: TopologyPipModel.EdgeClass
}

/// 空态骨架连线。
struct TopologyPipGhostEdge: Equatable {
    /// 左段曲线。
    let left: TopologyPipCubic
    /// 右段曲线。
    let right: TopologyPipCubic
}

/// 几何层中的一个圆点节点。
struct TopologyPipDot: Identifiable, Equatable {
    /// 节点标识（调用者键或 Agent id；空态为行索引）。
    let id: String
    /// 圆心。
    let center: TopologyPipPoint
    /// 半径。
    let radius: CGFloat
    /// 调色板索引；Agent 状态点不使用调色板。
    let callerColorIndex: Int?
    /// 状态点分类；调用者点不使用状态色。
    let statusClass: TopologyPipModel.EdgeClass?
}

/// 浮层大图带文字的节点。
struct TopologyPipLabeledNode: Identifiable, Equatable {
    /// 节点标识。
    let id: String
    /// 展示名称。
    let name: String
    /// 圆点圆心。
    let dotCenter: TopologyPipPoint
    /// 圆点半径。
    let dotRadius: CGFloat
    /// 圆点颜色索引或状态分类；二者按角色二选一。
    let callerColorIndex: Int?
    /// Agent 状态点分类。
    let statusClass: TopologyPipModel.EdgeClass?
    /// 文字锚点位置。
    let labelPoint: TopologyPipPoint
    /// 文字是否靠右对齐（调用者在左，Agent 在右）。
    let labelIsTrailing: Bool
}

/// 浮层大图的绘制数据。
struct TopologyPipPanelDrawing: Equatable {
    /// 整体尺寸。
    let size: CGSize
    /// 实数据路由连线（已按可见节点过滤）。
    let edges: [TopologyPipEdgeDrawing]
    /// 空态骨架连线。
    let ghostEdges: [TopologyPipGhostEdge]
    /// 调用者节点（带文字）。
    let callerNodes: [TopologyPipLabeledNode]
    /// Agent 节点（带文字）。
    let agentNodes: [TopologyPipLabeledNode]
    /// 空态骨架圆点。
    let ghostDots: [TopologyPipDot]
    /// 枢纽矩形。
    let hubRect: CGRect
    /// 是否为空态。
    let isEmpty: Bool
}

/// 纯函数几何构造器：输出绘制数据，视图层只做路径渲染与排版。
enum TopologyPipGeometryBuilder {
    /// 构造浮层大图；空态高 128，实数据高度 `max(callers,agents,2)*30+40`，最多显示 5×5 节点。
    static func panel(model: TopologyPipModel) -> TopologyPipPanelDrawing {
        let width: CGFloat = 316
        let hubLeft: CGFloat = 140
        let hubRight: CGFloat = 176

        if model.total == 0 {
            let size = TopologyPipGeometry.emptyPanelSize
            let centerY: CGFloat = 64
            var ghostEdges: [TopologyPipGhostEdge] = []
            var ghostDots: [TopologyPipDot] = []
            for index in 0..<3 {
                let y = centerY + CGFloat(index - 1) * 30
                ghostEdges.append(
                    TopologyPipGhostEdge(
                        left: TopologyPipCubic(
                            start: TopologyPipPoint(34, y),
                            control1: TopologyPipPoint(70, y),
                            control2: TopologyPipPoint(100, centerY),
                            end: TopologyPipPoint(hubLeft, centerY)
                        ),
                        right: TopologyPipCubic(
                            start: TopologyPipPoint(hubRight, centerY),
                            control1: TopologyPipPoint(216, centerY),
                            control2: TopologyPipPoint(246, y),
                            end: TopologyPipPoint(282, y)
                        )
                    )
                )
                ghostDots.append(
                    TopologyPipDot(
                        id: "ghost-left-\(index)",
                        center: TopologyPipPoint(28, y),
                        radius: 4,
                        callerColorIndex: nil,
                        statusClass: nil
                    )
                )
                ghostDots.append(
                    TopologyPipDot(
                        id: "ghost-right-\(index)",
                        center: TopologyPipPoint(288, y),
                        radius: 4,
                        callerColorIndex: nil,
                        statusClass: nil
                    )
                )
            }
            return TopologyPipPanelDrawing(
                size: size,
                edges: [],
                ghostEdges: ghostEdges,
                callerNodes: [],
                agentNodes: [],
                ghostDots: ghostDots,
                hubRect: CGRect(x: 140, y: centerY - 18, width: 36, height: 36),
                isEmpty: true
            )
        }

        let callers = Array(model.callers.prefix(TopologyPipGeometry.panelCallerLimit))
        let agents = Array(model.agents.prefix(TopologyPipGeometry.panelAgentLimit))
        var callerIndices: [String: Int] = [:]
        for (index, caller) in callers.enumerated() {
            callerIndices[caller.id] = index
        }
        var agentIndices: [String: Int] = [:]
        for (index, agent) in agents.enumerated() {
            agentIndices[agent.id] = index
        }

        let rows = max(callers.count, agents.count, 2)
        let rowHeight: CGFloat = 30
        let paddingY: CGFloat = 20
        let height = CGFloat(rows) * rowHeight + paddingY * 2
        let centerY = height / 2
        let xCaller: CGFloat = 74
        let xAgent: CGFloat = 242

        var edges: [TopologyPipEdgeDrawing] = []
        for edge in model.edges {
            guard let callerIndex = callerIndices[edge.callerKey],
                  let agentIndex = agentIndices[edge.agentID] else { continue }
            let y1 = panelRowY(callerIndex, count: callers.count, centerY: centerY, rowHeight: rowHeight)
            let y2 = panelRowY(agentIndex, count: agents.count, centerY: centerY, rowHeight: rowHeight)
            edges.append(
                TopologyPipEdgeDrawing(
                    id: edge.id,
                    left: TopologyPipCubic(
                        start: TopologyPipPoint(xCaller + 5, y1),
                        control1: TopologyPipPoint(xCaller + 38, y1),
                        control2: TopologyPipPoint(hubLeft - 30, centerY),
                        end: TopologyPipPoint(hubLeft, centerY)
                    ),
                    right: TopologyPipCubic(
                        start: TopologyPipPoint(hubRight, centerY),
                        control1: TopologyPipPoint(hubRight + 30, centerY),
                        control2: TopologyPipPoint(xAgent - 38, y2),
                        end: TopologyPipPoint(xAgent - 5, y2)
                    ),
                    callerColorIndex: edge.callerColorIndex,
                    edgeClass: edge.edgeClass
                )
            )
        }

        let callerNodes = callers.enumerated().map { index, caller in
            let y = panelRowY(index, count: callers.count, centerY: centerY, rowHeight: rowHeight)
            return TopologyPipLabeledNode(
                id: caller.id,
                name: caller.name,
                dotCenter: TopologyPipPoint(xCaller, y),
                dotRadius: 3.6,
                callerColorIndex: caller.colorIndex,
                statusClass: nil,
                labelPoint: TopologyPipPoint(xCaller - 10, y + 3.6),
                labelIsTrailing: true
            )
        }
        let agentNodes = agents.enumerated().map { index, agent in
            let y = panelRowY(index, count: agents.count, centerY: centerY, rowHeight: rowHeight)
            return TopologyPipLabeledNode(
                id: agent.id,
                name: agent.name,
                dotCenter: TopologyPipPoint(xAgent, y),
                dotRadius: 3.8,
                callerColorIndex: nil,
                statusClass: agent.edgeClass,
                labelPoint: TopologyPipPoint(xAgent + 10, y + 3.6),
                labelIsTrailing: false
            )
        }

        return TopologyPipPanelDrawing(
            size: CGSize(width: width, height: height),
            edges: edges,
            ghostEdges: [],
            callerNodes: callerNodes,
            agentNodes: agentNodes,
            ghostDots: [],
            hubRect: CGRect(x: 140, y: centerY - 18, width: 36, height: 36),
            isEmpty: false
        )
    }

    /// 浮层大图的节点纵向位置：围绕中心按 30pt 行距对称展开。
    private static func panelRowY(
        _ index: Int,
        count: Int,
        centerY: CGFloat,
        rowHeight: CGFloat
    ) -> CGFloat {
        centerY + (CGFloat(index) - CGFloat(count - 1) / 2) * rowHeight
    }
}
