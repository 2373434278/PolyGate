import PolyGateDomain
import SwiftUI

/// 管道图视图：按调用链（rootID）分组，每行展示 调用者 → PolyGate → 各目标 Agent 的链路。
/// 内容超出视口时支持横向与纵向滚动；空调用或无匹配筛选结果时显示对应空态。
struct PipelineGraphView: View {
    @Bindable var model: AppModel
    let rows: [PipelineRow]
    let allRowsEmpty: Bool

    var body: some View {
        if allRowsEmpty {
            graphCanvas {
                GraphEmptyFlowView(model: model)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        } else if rows.isEmpty {
            graphCanvas {
                PipelineFilteredEmptyView(isGraph: true, onReset: resetFilters)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        } else {
            let pipModel = model.topologyPipModel()
            let graph = model.topologyGraph()
            let lookup = GraphLookup(pipModel: pipModel, graph: graph)
            graphCanvas {
                ScrollView([.horizontal, .vertical]) {
                    VStack(alignment: .leading, spacing: 12) {
                        ForEach(chains) { chain in
                            GraphChainRow(
                                model: model,
                                chain: chain,
                                lookup: lookup
                            )
                        }
                    }
                    .padding(.horizontal, 18)
                    .padding(.top, 18)
                    .padding(.bottom, 6)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
    }

    /// 画布容器：12pt 圆角、点阵背景、边框，最小高度 380 与模块边距。
    private func graphCanvas<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        ZStack {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(PGTheme.topoCanvas)
            TopoDotGrid()
            content()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .frame(minHeight: 380)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(PGTheme.border, lineWidth: 1)
        )
        .padding(.horizontal, 18)
        .padding(.bottom, 14)
    }

    /// 按 rootID 分组，保持根调用首次出现顺序；组内按深度、创建时间升序排列。
    private var chains: [GraphChain] {
        var order: [String] = []
        var seen = Set<String>()
        for row in rows where seen.insert(row.rootID).inserted {
            order.append(row.rootID)
        }
        let grouped = Dictionary(grouping: rows, by: \.rootID)
        return order.compactMap { rootID in
            guard let group = grouped[rootID], let first = group.first else { return nil }
            let sorted = group.sorted { lhs, rhs in
                if lhs.depth != rhs.depth { return lhs.depth < rhs.depth }
                if lhs.snapshot.createdAt != rhs.snapshot.createdAt {
                    return lhs.snapshot.createdAt < rhs.snapshot.createdAt
                }
                return lhs.id < rhs.id
            }
            return GraphChain(rootID: rootID, rootSnapshot: first.snapshot, rows: sorted)
        }
    }

    private func resetFilters() {
        model.pipeSearchText = ""
        model.pipeStateFilter = .all
        model.pipeAgentFilter = nil
    }
}

/// 一条调用链分组。
private struct GraphChain: Identifiable {
    let rootID: String
    let rootSnapshot: InvocationSnapshot
    let rows: [PipelineRow]
    var id: String { rootID }
}

/// 单次渲染共享的 id 索引：把行内对 pip 条目、调用方与图 Agent 的线性扫描降为 O(1) 查表。
private struct GraphLookup {
    let pipItems: [String: TopologyPipModel.Item]
    let pipCallers: [String: TopologyPipModel.Caller]
    let graphAgents: [String: TopologyGraph.Agent]

    init(pipModel: TopologyPipModel, graph: TopologyGraph) {
        pipItems = Dictionary(pipModel.items.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
        pipCallers = Dictionary(pipModel.callers.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
        graphAgents = Dictionary(graph.agents.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
    }
}

/// 单条链路行：调用者节点、网关节点与每个目标节点之间由流动连线连接。
private struct GraphChainRow: View {
    @Bindable var model: AppModel
    let chain: GraphChain
    let lookup: GraphLookup
    @State private var hovering = false

    private var isSelectedRow: Bool {
        chain.rows.contains { model.selectedInvocationID == $0.snapshot.id }
    }

    private var isLive: Bool {
        chain.rows.contains { $0.snapshot.state.isActive }
    }

    private var rootRow: PipelineRow {
        chain.rows.first ?? PipelineRow(
            id: chain.rootID,
            snapshot: chain.rootSnapshot,
            depth: 1
        )
    }

    private var caller: GraphCallerInfo {
        let root = rootRow
        let item: TopologyPipModel.Item? = lookup.pipItems[root.snapshot.id]
        let fallbackKey: String
        if let agentID = root.snapshot.callerAgentID {
            fallbackKey = "agent:\(agentID)"
        } else {
            fallbackKey = "external"
        }
        let callerKey: String = item?.callerKey ?? fallbackKey
        let pipCaller: TopologyPipModel.Caller? = lookup.pipCallers[callerKey]
        let isAgent: Bool = pipCaller?.isAgent ?? (root.snapshot.callerAgentID != nil)
        let fallbackName: String = model.callerName(for: root.snapshot)
        let name: String = item?.callerName ?? fallbackName
        let colorIndex: Int = item?.callerColorIndex ?? pipCaller?.colorIndex ?? 0
        return GraphCallerInfo(id: callerKey, name: name, isAgent: isAgent, colorIndex: colorIndex)
    }

    var body: some View {
        HStack(alignment: .center, spacing: 0) {
            GraphCallerNode(info: caller, pipCaller: lookup.pipCallers[caller.id])
            PipeLinkView(live: isLive)
            GraphGatewayNode(port: model.displayPort, isLive: isLive)
            ForEach(chain.rows) { row in
                PipeLinkView(live: row.snapshot.state.isActive)
                GraphTargetNode(
                    model: model,
                    row: row,
                    pipItem: lookup.pipItems[row.snapshot.id],
                    graphAgent: lookup.graphAgents[row.snapshot.targetAgentID]
                )
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 7)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(isSelectedRow ? PGTheme.topoAccentSoft2 : (hovering ? PGTheme.topoFill2 : Color.clear))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(isSelectedRow ? PGTheme.topoAccentLine : Color.clear, lineWidth: 1)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(isSelectedRow ? PGTheme.accent.opacity(0.2) : Color.clear, lineWidth: 3)
                .padding(-3)
        )
        .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .onHover { hovering = $0 }
        .animation(PGMotion.quick, value: hovering)
        .animation(PGMotion.quick, value: isSelectedRow)
    }
}

/// 调用者展示信息。
private struct GraphCallerInfo {
    let id: String
    let name: String
    let isAgent: Bool
    let colorIndex: Int
}

// MARK: - Nodes

/// 调用者节点：Agent 调用方使用 cpu 图标，外部客户端使用 person 图标。
private struct GraphCallerNode: View {
    let info: GraphCallerInfo
    let pipCaller: TopologyPipModel.Caller?

    var body: some View {
        VStack(spacing: 3) {
            Image(systemName: info.isAgent ? "cpu" : "person.fill")
                .font(.system(size: 19, weight: .medium))
                .foregroundStyle(PGTheme.muted)
            Text(info.name)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(PGTheme.ink)
                .lineLimit(1)
            Text(info.isAgent
                ? (pipCaller.map { PGI18n.t("Agent 调用方 · \($0.count)") } ?? PGI18n.t("agent_caller"))
                : PGI18n.t("external_mcp_client"))
                .font(.system(size: 11))
                .foregroundStyle(PGTheme.muted)
                .lineLimit(1)
        }
        .multilineTextAlignment(.center)
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
        .frame(width: 138)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(PGTheme.surface)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(PGTheme.border, lineWidth: 1)
        )
        .shadow(color: PGTheme.topoShadowXS, radius: 1.5, x: 0, y: 1)
    }
}

/// 网关节点：accent 柔底与边框，展示 PolyGate 与监听端口。
private struct GraphGatewayNode: View {
    let port: Int
    let isLive: Bool

    var body: some View {
        VStack(spacing: 3) {
            Image(systemName: "server.rack")
                .font(.system(size: 19, weight: .medium))
                .foregroundStyle(PGTheme.accent)
            Text("PolyGate")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(PGTheme.ink)
            Text("127.0.0.1:\(port)")
                .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                .foregroundStyle(PGTheme.topoAccentInk.opacity(0.82))
        }
        .multilineTextAlignment(.center)
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
        .frame(width: 148)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(PGTheme.topoAccentSoft2)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(PGTheme.topoAccentLine, lineWidth: 1)
        )
        .shadow(color: PGTheme.topoShadowXS, radius: 1.5, x: 0, y: 1)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(isLive ? PGTheme.accent.opacity(0.08) : Color.clear)
                .padding(-3)
        )
    }
}

/// 目标 Agent 节点：点击选中对应调用，展示状态、深度、sub 文本、输出摘要与上下文用量。
private struct GraphTargetNode: View {
    @Bindable var model: AppModel
    let row: PipelineRow
    let pipItem: TopologyPipModel.Item?
    let graphAgent: TopologyGraph.Agent?
    @State private var hovering = false

    private var snapshot: InvocationSnapshot { row.snapshot }
    private var isSelected: Bool { model.selectedInvocationID == snapshot.id }

    var body: some View {
        Button {
            model.selectInvocation(snapshot.id)
        } label: {
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 6) {
                    Circle()
                        .fill(pipelineStatusColor(snapshot.state))
                        .frame(width: 8, height: 8)
                    Image(systemName: "cpu")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(PGTheme.muted)
                    Text(model.agentName(snapshot.targetAgentID))
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(PGTheme.ink)
                        .lineLimit(1)
                    StatusBadge(state: snapshot.state, compact: true)
                    Spacer(minLength: 4)
                    Text(PGI18n.t("深度 \(snapshot.path.count)/\(model.limits.maxDepth)"))
                        .font(.system(size: 10, weight: .medium, design: .monospaced))
                        .foregroundStyle(PGTheme.faint)
                        .lineLimit(1)
                }
                Text(subtitleText)
                    .font(.system(size: 11.5))
                    .foregroundStyle(PGTheme.muted)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Text(tailText)
                    .font(.system(size: 11.5))
                    .foregroundStyle(PGTheme.inkSoft)
                    .lineLimit(1)
                    .truncationMode(.tail)
                if let usage = contextUsage {
                    GraphContextBar(percent: usage.percent, caption: usage.caption)
                }
            }
            .padding(.horizontal, 13)
            .padding(.top, 11)
            .padding(.bottom, 10)
            .frame(width: 290, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(nodeBackground)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(borderColor, lineWidth: isSelected ? 1.5 : 1)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 17, style: .continuous)
                    .strokeBorder(isSelected ? PGTheme.accent.opacity(0.22) : .clear, lineWidth: 3)
                    .padding(-3)
            )
            .shadow(color: hovering || isSelected ? PGTheme.topoShadowHover : PGTheme.topoShadowXS, radius: hovering ? 6 : 1.5, x: 0, y: hovering ? 2 : 1)
            .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
        .buttonStyle(.plain)
        .offset(y: hovering && !isSelected ? -1 : 0)
        .onHover { hovering = $0 }
        .animation(PGMotion.quick, value: hovering)
        .animation(PGMotion.quick, value: isSelected)
    }

    /// 等待授权时显示授权提示，否则显示协议与工作目录。
    private var subtitleText: String {
        if snapshot.state == .waitingForPermission {
            return PGI18n.t("waiting_for_approval")
        }
        let protocolLabel = graphAgent?.supportsHTTPMCP == true ? "MCP" : "ACP v1"
        if snapshot.cwd.isEmpty {
            return protocolLabel
        }
        return "\(protocolLabel) · \(snapshot.cwd)"
    }

    /// 输出尾部摘要，无输出时按状态给出占位文本。
    private var tailText: String {
        if !snapshot.output.isEmpty {
            return String(snapshot.output.suffix(80))
        }
        switch snapshot.state {
        case .waitingForPermission:
            return PGI18n.t("waiting_for_approval")
        case .failed:
            if let error = snapshot.error {
                return "\(error.code.rawValue): \(SensitiveText.singleLineRedacted(PGI18n.t(error.message)))"
            }
            return PGI18n.t("failed")
        case .cancelled:
            return PGI18n.t("cancelled")
        case .completed:
            return PGI18n.t("(no text output; stopReason: \(snapshot.stopReason ?? "none"))")
        default:
            return PGI18n.t("waiting_for_first_text_chunk")
        }
    }

    private var nodeBackground: Color {
        if isSelected { return PGTheme.topoAccentSoft2 }
        if snapshot.state == .waitingForPermission { return PGTheme.topoWaitingSoft.opacity(0.5) }
        return PGTheme.surface
    }

    private var borderColor: Color {
        if isSelected { return PGTheme.accent }
        switch snapshot.state {
        case .starting, .initializing, .creatingSession, .prompting:
            return PGTheme.topoRunningLine.opacity(0.7)
        case .waitingForPermission: return PGTheme.topoWaitingLine
        case .completed: return PGTheme.topoSuccessInk.opacity(0.35)
        case .failed: return PGTheme.topoDangerLine.opacity(0.8)
        case .cancelled: return PGTheme.borderStrong
        }
    }

    private var contextUsage: (percent: Int, caption: String)? {
        guard let usage = model.contextUsage(for: snapshot.id), let fraction = usage.fraction else {
            return nil
        }
        let percent = Int((fraction * 100).rounded())
        return (percent, PGI18n.t("上下文 \(percent)% · 剩余 \(max(0, 100 - percent))%"))
    }
}

/// 目标节点底部上下文用量条。
private struct GraphContextBar: View {
    let percent: Int
    let caption: String

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(PGTheme.topoFill2)
                    Capsule()
                        .fill(percent >= 85 ? PGTheme.danger : PGTheme.accent)
                        .frame(width: geo.size.width * min(1, max(0, CGFloat(percent) / 100)))
                }
            }
            .frame(height: 4)
            Text(caption)
                .font(.system(size: 10))
                .foregroundStyle(PGTheme.faint)
                .lineLimit(1)
        }
        .padding(.top, 2)
    }
}

// MARK: - Links & empty flow

/// 水平连线：38pt 宽、2pt 高；进行中时叠加强调光晕并让脉冲圆点沿连线移动。
struct PipeLinkView: View {
    let live: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack(alignment: .leading) {
            if live {
                Capsule()
                    .fill(PGTheme.topoRunningSoft)
                    .frame(width: 38, height: 8)
            }
            Capsule()
                .fill(live ? PGTheme.topoRunningLine : PGTheme.topoLine)
                .frame(width: 38, height: 2)
            if live {
                TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: reduceMotion)) { context in
                    let phase = context.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1.2) / 1.2
                    Circle()
                        .fill(PGTheme.running)
                        .frame(width: 7, height: 7)
                        .offset(x: CGFloat(phase) * 31)
                }
            }
        }
        .frame(width: 38, height: 10)
        .padding(.horizontal, 8)
        .allowsHitTesting(false)
    }
}

/// 管道图空态：调用者 → PolyGate → 待发起占位卡，提示点击按钮发起首个调用。
private struct GraphEmptyFlowView: View {
    @Bindable var model: AppModel

    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .center, spacing: 0) {
                GraphCallerNode(
                    info: GraphCallerInfo(
                        id: "external",
                        name: PGI18n.t("your_agent"),
                        isAgent: false,
                        colorIndex: 0
                    ),
                    pipCaller: nil
                )
                PipeLinkView(live: false)
                GraphGatewayNode(port: model.displayPort, isLive: false)
                PipeLinkView(live: false)
                placeholderCard
            }
            Text(PGI18n.t("your_agent_polygate_target_agent_no_invocations_yet"))
                .font(.system(size: 12))
                .foregroundStyle(PGTheme.muted)
                .padding(.top, 16)
        }
        .padding(30)
    }

    /// 待发起调用占位卡：虚线边框、sparkles 图标、标题/说明与发起调用按钮。
    private var placeholderCard: some View {
        VStack(spacing: 6) {
            Image(systemName: "sparkles")
                .font(.system(size: 18, weight: .medium))
                .foregroundStyle(PGTheme.accent)
            Text(PGI18n.t("no_requests_yet"))
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(PGTheme.inkSoft)
            Text(PGI18n.t("will_appear_here_live_after_an_invocation_starts"))
                .font(.system(size: 11))
                .foregroundStyle(PGTheme.muted)
                .multilineTextAlignment(.center)
                .lineLimit(2)
            Button {
                model.openInvokeDraft()
            } label: {
                Label(PGI18n.t("new_call"), systemImage: "plus")
                    .font(.system(size: 12, weight: .semibold))
            }
            .buttonStyle(PGPrimaryButtonStyle(compact: true))
            .padding(.top, 4)
            .disabled(model.fatalBanner != nil)
        }
        .padding(.horizontal, 22)
        .padding(.vertical, 18)
        .frame(width: 230)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(PGTheme.surface.opacity(0.7))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(PGTheme.borderStrong, style: StrokeStyle(lineWidth: 1, dash: [5, 4]))
        )
    }
}
