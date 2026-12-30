
import PolyGateDomain
import SwiftUI

/// 流水线空状态：以「调用方 → PolyGate → 目标 Agent」示意链路，并引导用户通过按钮新建调用。
struct EmptyPipelineView: View {
    /// 应用模型：读取展示端口并响应打开调用草稿操作。
    @Bindable var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .center, spacing: 0) {
                PipelineEmptyCard(role: PGI18n.t("caller"), icon: "person.fill", title: PGI18n.t("your_agent"), subtitle: PGI18n.t("external_mcp_client"), caption: PGI18n.t("call_local_agents_through_mcp"))
                ConnectorArrow()
                PipelineEmptyCard(role: PGI18n.t("gateway"), icon: "server.rack", title: "PolyGate", subtitle: "127.0.0.1:\(model.displayPort)", caption: "ACP v1 ↔ MCP Streamable HTTP")
                ConnectorArrow()
                placeholderCard
            }
            Text(PGI18n.t("your_agent_polygate_target_agent_no_invocations_yet"))
                .font(.system(size: 11.5))
                .foregroundStyle(PGTheme.faint)
        }
        .padding(.leading, 34)
        .padding(.top, 34)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(DotPatternBackground())
    }

    private var placeholderCard: some View {
        VStack(spacing: 6) {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(PGTheme.runningSoft)
                .frame(width: 32, height: 32)
                .overlay(
                    Image(systemName: "sparkles")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(PGTheme.accent)
                )
            Text(PGI18n.t("no_requests_yet"))
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(PGTheme.ink)
            Text(PGI18n.t("will_appear_here_live_after_an_invocation_starts"))
                .font(.system(size: 11))
                .foregroundStyle(PGTheme.faint)
            Button {
                model.openInvokeDraft()
            } label: {
                Label(PGI18n.t("new_call"), systemImage: "plus")
                    .font(.system(size: 11.5, weight: .semibold))
            }
            .buttonStyle(PGSoftButtonStyle(compact: true, tint: PGTheme.accent))
            .disabled(model.fatalBanner != nil)
        }
        .frame(width: 210, height: 118)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(PGTheme.card.opacity(0.86))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(PGTheme.edge, style: StrokeStyle(lineWidth: 1.5, dash: [6, 4]))
        )
        .pgHoverLift(radius: 12, scale: 1.01, lift: 3)
    }
}

/// 空状态链路中的角色卡片，展示角色名、图标、标题、副标题与说明。
private struct PipelineEmptyCard: View {
    let role: String
    let icon: String
    let title: String
    let subtitle: String
    let caption: String

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(PGTheme.runningSoft)
                    .frame(width: 22, height: 22)
                    .overlay(
                        Image(systemName: icon)
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(PGTheme.accent)
                    )
                Text(role)
                    .font(.system(size: 10, weight: .semibold))
                    .tracking(0.4)
                    .foregroundStyle(PGTheme.muted)
            }
            Text(title)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(PGTheme.ink)
            Text(subtitle)
                .font(.system(size: 11))
                .foregroundStyle(PGTheme.muted)
                .lineLimit(1)
            Text(caption)
                .font(.system(size: 10.5))
                .foregroundStyle(PGTheme.faint)
                .lineLimit(2)
        }
        .padding(.horizontal, 13)
        .padding(.vertical, 11)
        .frame(width: 196, height: 118, alignment: .topLeading)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(PGTheme.card)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(PGTheme.border, lineWidth: 1)
        )
        .shadow(color: Color.black.opacity(0.05), radius: 8, x: 0, y: 2)
    }
}

/// 空状态链路中连接两张卡片的右向箭头装饰。
struct ConnectorArrow: View {
    var body: some View {
        HStack(spacing: 0) {
            Rectangle()
                .fill(
                    LinearGradient(
                        colors: [PGTheme.edge.opacity(0.3), PGTheme.edge],
                        startPoint: .leading,
                        endPoint: .trailing
                    )
                )
                .frame(width: 44, height: 1.8)
            Image(systemName: "arrowtriangle.right.fill")
                .font(.system(size: 7))
                .foregroundStyle(PGTheme.edge)
        }
        .frame(width: 52)
    }
}

/// 点阵背景装饰：按 18pt 间距绘制低透明度圆点，不拦截点击事件。
struct DotPatternBackground: View {
    var body: some View {
        Canvas { context, size in
            let spacing: CGFloat = 18
            let dot = Path(ellipseIn: CGRect(x: 0, y: 0, width: 1.5, height: 1.5))
            var y: CGFloat = 9
            while y < size.height {
                var x: CGFloat = 9
                while x < size.width {
                    context.fill(dot.offsetBy(dx: x, dy: y), with: .color(PGTheme.edge.opacity(0.45)))
                    x += spacing
                }
                y += spacing
            }
        }
        .allowsHitTesting(false)
    }
}

// MARK: - List view

/// 调用列表视图：按调用方传入的筛选结果惰性渲染行，每行可点击以选中对应调用。
struct PipelineListView: View {
    /// 应用模型：响应行选中。
    @Bindable var model: AppModel
    /// 已按当前筛选条件过滤并排序的可见行。
    let rows: [PipelineRow]

    var body: some View {
        ScrollView {
            LazyVStack(spacing: 8) {
                ForEach(rows) { row in
                    PipelineListRow(model: model, row: row)
                        .transition(.opacity.combined(with: .scale(scale: 0.985, anchor: .top)))
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .animation(PGMotion.standard, value: rows.map(\.id))
        }
        .background(PGTheme.canvas)
    }
}

/// 调用列表行：显示调用方 → 目标、状态徽章、深度、prompt 与输出摘要、耗时及调用路径，点击选中该调用。
private struct PipelineListRow: View {
    @Bindable var model: AppModel
    /// 当前行对应的流水线行数据，其快照用于所有展示与选中状态比较。
    let row: PipelineRow

    var body: some View {
        let snapshot = row.snapshot
        let selected = model.selectedInvocationID == snapshot.id
        let statusColor = pipelineStatusColor(snapshot.state)
        Button {
            model.selectInvocation(snapshot.id)
        } label: {
            HStack(alignment: .center, spacing: 11) {
                Circle()
                    .fill(statusColor)
                    .frame(width: 8, height: 8)
                    .shadow(color: statusColor.opacity(0.5), radius: 3)

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(model.callerName(for: snapshot))
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(PGTheme.ink)
                        Image(systemName: "arrow.right")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundStyle(PGTheme.faint)
                        Text(model.targetName(for: snapshot))
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(PGTheme.ink)
                        StatusBadge(state: snapshot.state, compact: true)
                        PGKeyValuePill(text: PGI18n.t("深度 \(snapshot.path.count)"))
                    }
                    Text(snapshot.prompt)
                        .font(.system(size: 11.5))
                        .foregroundStyle(PGTheme.softCaption)
                        .lineLimit(2)
                    Text(preview)
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(PGTheme.faint)
                        .lineLimit(1)
                }
                Spacer(minLength: 6)
                VStack(alignment: .trailing, spacing: 3) {
                    if snapshot.state.isActive {
                        TimelineView(.periodic(from: .now, by: 1)) { _ in
                            durationText(snapshot)
                        }
                    } else {
                        durationText(snapshot)
                    }
                    Text("path [\(snapshot.path.map { model.agentName($0) }.joined(separator: " → "))]")
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(PGTheme.faint)
                        .lineLimit(1)
                }
                Image(systemName: "chevron.right")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(PGTheme.faint)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(selected ? PGTheme.runningSoft : PGTheme.card)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(selected ? PGTheme.accent.opacity(0.55) : PGTheme.border, lineWidth: selected ? 1.5 : 1)
            )
            .overlay(alignment: .leading) {
                RoundedRectangle(cornerRadius: 2)
                    .fill(statusColor)
                    .frame(width: 3)
                    .padding(.vertical, 8)
            }
            .shadow(color: Color.black.opacity(selected ? 0.04 : 0), radius: 6, x: 0, y: 2)
            .animation(PGMotion.quick, value: selected)
            .animation(PGMotion.fade, value: statusColor)
        }
        .buttonStyle(.plain)
        .pgHoverLift(radius: 10, scale: 1.004, lift: 2)
    }

    private func durationText(_ snapshot: InvocationSnapshot) -> some View {
        Text(durationLabel((snapshot.finishedAt ?? Date()).timeIntervalSince(snapshot.createdAt)))
            .font(.system(size: 10.5, design: .monospaced))
            .foregroundStyle(PGTheme.muted)
    }

    /// 列表行摘要：优先取输出末尾 80 个字符；无输出时按状态显示等待授权、错误码与消息、取消或停止原因。
    private var preview: String {
        let snapshot = row.snapshot
        if !snapshot.output.isEmpty { return String(snapshot.output.suffix(80)) }
        switch snapshot.state {
        case .waitingForPermission:
            return PGI18n.t("waiting_for_approval")
        case .failed:
            if let error = snapshot.error { return "\(error.code.rawValue)：\(error.message)" }
            return PGI18n.t("failed")
        case .cancelled:
            return PGI18n.t("cancelled")
        case .completed:
            return "(no text output; stopReason: \(snapshot.stopReason ?? "end_turn"))"
        default:
            return PGI18n.t("waiting_for_first_text_chunk")
        }
    }
}
