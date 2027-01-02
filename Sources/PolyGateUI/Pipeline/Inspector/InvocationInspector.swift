import PolyGateDomain
import SwiftUI

/// 检查器展示位置：右侧内嵌面板或独立聚焦窗口。两者复用同一主体，但标签页状态分别存储。
enum InspectorScope: Equatable {
    /// 右侧内嵌检查器，与主屏共享模型的 `inspectorTab`。
    case inspector
    /// 独立聚焦窗口，使用该视图本地的 `focusTab`，关闭时通过 `closeFocus()` 返回。
    case focus
}

/// 调用检查器 / 聚焦窗口共用主体：头部、错误、权限、操作、四个标签页（会话/时间线/协议/上下文）。
struct InvocationInspector: View {
    /// 应用模型：提供快照、权限请求、模型与标签页数据，并承接取消调用、切换模型、复制 ID 等操作。
    @Bindable var model: AppModel
    /// 要检查的调用 ID；快照被清理后界面显示占位空态。
    let invocationID: String
    /// 当前展示位置，决定标题、关闭行为以及标签页状态归属。
    let scope: InspectorScope

    @State private var focusTab: InspectorTab = .session
    @State private var pendingModelID: String?
    @State private var modelSwitchTask: Task<Void, Never>?

    /// 实时读取指定调用的最新快照；调用被清理后为 nil。
    private var snapshot: InvocationSnapshot? {
        model.snapshots[invocationID]
    }

    /// 当前生效标签页：聚焦模式用本地状态，内嵌模式用模型共享的 `inspectorTab`。
    private var activeTab: InspectorTab {
        scope == .focus ? focusTab : model.inspectorTab
    }

    /// 标签页选择绑定，与 `activeTab` 对应同一存储位置。
    private var tabBinding: Binding<InspectorTab> {
        if scope == .focus {
            return $focusTab
        }
        return $model.inspectorTab
    }

    var body: some View {
        if let snapshot {
            inspectorBody(snapshot)
        } else {
            VStack(spacing: 10) {
                ZStack {
                    Circle()
                        .fill(PGTheme.neutralSoft)
                        .frame(width: 44, height: 44)
                    Image(systemName: "tray")
                        .font(.system(size: 18, weight: .medium))
                        .foregroundStyle(PGTheme.faint)
                }
                Text(PGI18n.t("invocation_cleared"))
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(PGTheme.muted)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(PGTheme.surface)
        }
    }

    @ViewBuilder
    private func inspectorBody(_ snapshot: InvocationSnapshot) -> some View {
        VStack(spacing: 0) {
            header(snapshot)
            metaBadges(snapshot)
            if let error = snapshot.error {
                errorBox(error)
                    .padding(.horizontal, 14)
                    .padding(.bottom, 8)
                    .transition(.opacity.combined(with: .move(edge: .top)))
            }
            let requests = model.permissions(for: snapshot.id)
            if !requests.isEmpty && snapshot.state == .waitingForPermission {
                ScrollView {
                    VStack(spacing: 8) {
                        ForEach(requests) { request in
                            PGPermissionBox(
                                request: request,
                                onResolve: { optionId in
                                    await model.resolvePermission(permissionID: request.id, optionId: optionId)
                                },
                                onCancel: {
                                    await model.cancelInvocation(id: snapshot.id)
                                }
                            )
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.bottom, 8)
                }
                .frame(maxHeight: 250)
            }
            actionsRow(snapshot)
            tabsBar(snapshot)
            Rectangle().fill(PGTheme.border).frame(height: 1)
            tabContent(snapshot)
                .id(activeTab)
                .transition(.opacity)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            footerBar(snapshot)
        }
        .background(PGTheme.surface)
        .id("\(scope)-\(invocationID)")
        .animation(PGMotion.standard, value: snapshot.error?.code)
        .animation(PGMotion.fade, value: activeTab)
        .animation(PGMotion.fade, value: snapshot.state)
        .onAppear {
            if scope == .focus {
                focusTab = model.inspectorTab
            }
        }
        .onDisappear {
            modelSwitchTask?.cancel()
            modelSwitchTask = nil
            pendingModelID = nil
        }
    }

    // MARK: - Header

    private func header(_ snapshot: InvocationSnapshot) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .center, spacing: 8) {
                HStack(spacing: 5) {
                    Image(systemName: scope == .focus ? "rectangle.expand.vertical" : "sidebar.right")
                        .font(.system(size: 10, weight: .semibold))
                    Text(scope == .focus ? PGI18n.t("focus_window_live_session") : PGI18n.t("call_inspector"))
                        .font(.system(size: 11, weight: .semibold))
                        .tracking(0.3)
                }
                .foregroundStyle(PGTheme.muted)
                Spacer()
                if scope == .focus {
                    Button(PGI18n.t("back_to_panel")) {
                        model.closeFocus()
                    }
                    .buttonStyle(PGSoftButtonStyle(compact: true))
                }
                Button {
                    if scope == .focus {
                        model.closeFocus()
                    } else {
                        model.closeInspector()
                    }
                } label: {
                    Image(systemName: "xmark")
                }
                .buttonStyle(PGIconButtonStyle())
            }

            HStack(alignment: .center, spacing: 10) {
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(PGTheme.accentGradient)
                    .frame(width: 34, height: 34)
                    .overlay(
                        Text(String(model.targetName(for: snapshot).prefix(1)).uppercased())
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(Color.white)
                    )
                    .shadow(color: PGTheme.accent.opacity(0.24), radius: 4, x: 0, y: 2)
                VStack(alignment: .leading, spacing: 2) {
                    Text(model.targetName(for: snapshot))
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(PGTheme.ink)
                        .lineLimit(1)
                        .contentTransition(.opacity)
                        .animation(PGMotion.fade, value: snapshot.targetAgentID)
                    Text(PGI18n.t("path [\(snapshot.path.map { model.agentName($0) }.joined(separator: " → "))]"))
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(PGTheme.muted)
                        .lineLimit(2)
                }
                Spacer(minLength: 4)
            }
        }
        .padding(.horizontal, 14)
        .padding(.top, 12)
        .padding(.bottom, 8)
    }

    private func metaBadges(_ snapshot: InvocationSnapshot) -> some View {
        let observed = model.observedInfo(for: snapshot.targetAgentID)
        return PGFlowLayout(spacing: 6) {
            StatusBadge(state: snapshot.state)
            PGKeyValuePill(text: PGI18n.t("深度 \(snapshot.path.count)/\(model.limits.maxDepth)"))
            durationBadge(snapshot)
            modelBadge(snapshot)
            if observed?.supportsHTTPMCP == true {
                PGBadge(text: "mcp.http", tone: .violet)
            } else if observed != nil {
                PGBadge(text: PGI18n.t("leaf_agent"), tone: .cyan)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 14)
        .padding(.bottom, 8)
    }

    /// 终态显示固定耗时；活动调用按秒刷新，避免等待权限/长工具调用时耗时徽标冻结。
    @ViewBuilder
    private func durationBadge(_ snapshot: InvocationSnapshot) -> some View {
        if snapshot.isTerminal {
            let end = snapshot.finishedAt ?? snapshot.updatedAt
            PGKeyValuePill(text: durationLabel(end.timeIntervalSince(snapshot.createdAt)))
        } else {
            TimelineView(.periodic(from: .now, by: 1)) { context in
                PGKeyValuePill(text: durationLabel(context.date.timeIntervalSince(snapshot.createdAt)))
            }
        }
    }

    // MARK: - 模型（调用方切换 · 仅本次调用生效）

    /// 模型徽章：当目标 Agent 有多个可选模型、模型已知且调用处于会话可切换阶段（`prompting`/`waitingForPermission`）时
    /// 展示可切换选择器；切换按调用即时生效并取消前一次未完成的切换任务，选中值在任务完成前以本地状态先行显示。
    /// 其他阶段仅显示当前模型与原因提示（终态、单模型或会话尚未建立）。
    @ViewBuilder
    private func modelBadge(_ snapshot: InvocationSnapshot) -> some View {
        let options = model.modelOptions(forAgentID: snapshot.targetAgentID)
        let current = snapshot.model ?? ""
        let sessionReady = snapshot.state == .prompting || snapshot.state == .waitingForPermission
        if options.count > 1, !current.isEmpty, !snapshot.isTerminal, sessionReady {
            HStack(spacing: 4) {
                Text(PGI18n.t("model"))
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(PGTheme.muted)
                Picker("", selection: Binding(
                    get: { pendingModelID ?? current },
                    set: { newValue in
                        guard newValue != (pendingModelID ?? snapshot.model) else { return }
                        let previous = modelSwitchTask
                        previous?.cancel()
                        pendingModelID = newValue
                        modelSwitchTask = Task { @MainActor in
                            if let previous {
                                await previous.value
                            }
                            guard !Task.isCancelled else { return }
                            await model.switchInvocationModel(invocationID: snapshot.id, modelID: newValue)
                            guard !Task.isCancelled else { return }
                            if pendingModelID == newValue {
                                pendingModelID = nil
                            }
                        }
                    }
                )) {
                    ForEach(options) { option in
                        Text(PGI18n.t(option.name)).tag(option.id)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .controlSize(.mini)
                .font(.system(size: 11, weight: .medium, design: .monospaced))
                .frame(maxWidth: 188, alignment: .leading)
                .help(PGI18n.t("switch_model_for_this_call_session_set_config_option"))
                if snapshot.modelExplicit {
                    Text(PGI18n.t("switched_by_caller"))
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(PGTheme.violet)
                        .padding(.horizontal, 5)
                        .frame(height: 14)
                        .background(Capsule().fill(PGTheme.violetSoft))
                }
            }
            .padding(.leading, 7)
            .padding(.trailing, 4)
            .frame(height: 20)
            .background(
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .fill(PGTheme.neutralSoft)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .strokeBorder(PGTheme.border, lineWidth: 1)
            )
            .animation(PGMotion.fade, value: snapshot.model)
            .animation(PGMotion.fade, value: snapshot.modelExplicit)
        } else {
            Text(PGI18n.t("模型 \(current.isEmpty ? "未上报" : current)"))
                .font(.system(size: 10.5, design: .monospaced))
                .foregroundStyle(PGTheme.muted)
                .padding(.horizontal, 6)
                .frame(height: 20)
                .background(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(PGTheme.neutralSoft)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .strokeBorder(PGTheme.border, lineWidth: 1)
                )
                .help(PGI18n.t(modelBadgeTip(snapshot, optionsCount: options.count, sessionReady: sessionReady)))
        }
    }

    private func modelBadgeTip(_ snapshot: InvocationSnapshot, optionsCount: Int, sessionReady: Bool) -> String {
        if snapshot.isTerminal {
            return PGI18n.t("model_used_for_this_invocation_call_finished_cannot_switch")
        }
        if optionsCount == 1 {
            return PGI18n.t("model_used_for_this_invocation_only_1_model_available")
        }
        if optionsCount > 1 && !sessionReady {
            return PGI18n.t("model_used_for_this_invocation_session_not_established_yet")
        }
        return PGI18n.t("model_used_for_this_invocation")
    }

    // MARK: - Error

    private func errorBox(_ error: GatewayError) -> some View {
        let safe = SensitiveText.redacted(error)
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 7) {
                Text(error.code.rawValue)
                    .font(.system(size: 11, weight: .bold, design: .monospaced))
                    .foregroundStyle(PGTheme.danger)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(RoundedRectangle(cornerRadius: 6).fill(PGTheme.card))
                    .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(PGTheme.danger.opacity(0.3), lineWidth: 1))
                Text(localizedErrorTitle(error.code))
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(PGTheme.danger)
                Spacer(minLength: 0)
            }
            Text(PGI18n.t(safe.message))
                .font(.system(size: 11.5))
                .foregroundStyle(PGTheme.softCaption)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            if let stderrTail = safe.stderrTail, !stderrTail.isEmpty {
                Text(stderrTail)
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(PGTheme.softCaption)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(8)
                    .background(RoundedRectangle(cornerRadius: 7).fill(PGTheme.card))
            }
        }
        .padding(11)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(PGTheme.dangerSoft)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(PGTheme.danger.opacity(0.28), lineWidth: 1)
        )
    }

    // MARK: - Actions

    private func actionsRow(_ snapshot: InvocationSnapshot) -> some View {
        PGFlowLayout(spacing: 6) {
            if scope == .inspector {
                Button {
                    model.openFocus(snapshot.id)
                } label: {
                    Label(PGI18n.t("focus_window"), systemImage: "arrow.up.left.and.arrow.down.right")
                }
                .buttonStyle(PGSoftButtonStyle(compact: true))
            }
            if snapshot.state.isActive {
                Button {
                    Task { await model.cancelInvocation(id: snapshot.id) }
                } label: {
                    Label(PGI18n.t("cancel_call"), systemImage: "stop.fill")
                }
                .buttonStyle(PGDangerButtonStyle(compact: true))
            }
            Button {
                copyToPasteboard(snapshot.id)
                model.showToast(PGI18n.t("invocation_id_copied"), kind: .success)
            } label: {
                Label(PGI18n.t("copy_id"), systemImage: "doc.on.doc")
            }
            .buttonStyle(PGSoftButtonStyle(compact: true))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 14)
        .padding(.bottom, 9)
    }

    // MARK: - Tabs

    private func tabsBar(_ snapshot: InvocationSnapshot) -> some View {
        let sessionCount = model.rootSessionItems(for: snapshot.id).count
        let timelineCount = model.timeline(for: snapshot.id).count
        let protocolCount = model.protocolFrames(for: snapshot.id).count
        let contextPct = contextPercentText(snapshot)
        return HStack(spacing: 3) {
            tabButton(.session, badge: "\(sessionCount)", binding: tabBinding)
            tabButton(.timeline, badge: "\(timelineCount)", binding: tabBinding)
            tabButton(.protocolFrames, badge: "\(protocolCount)", binding: tabBinding)
            tabButton(.context, badge: contextPct, binding: tabBinding)
        }
        .padding(3)
        .frame(maxWidth: .infinity)
        .background(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(PGTheme.neutralSoft)
        )
        .padding(.horizontal, 14)
        .padding(.bottom, 9)
    }

    private func contextPercentText(_ snapshot: InvocationSnapshot) -> String {
        guard let usage = model.contextUsage(for: snapshot.id), let fraction = usage.fraction else {
            return "—"
        }
        return "\(Int((fraction * 100).rounded()))%"
    }

    private func tabButton(_ tab: InspectorTab, badge: String, binding: Binding<InspectorTab>) -> some View {
        let selected = binding.wrappedValue == tab
        return Button {
            withAnimation(PGMotion.quick) {
                binding.wrappedValue = tab
            }
        } label: {
            HStack(spacing: 4) {
                Text(tab.title)
                    .font(.system(size: 11.5, weight: selected ? .semibold : .medium))
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                Text(badge)
                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                    .foregroundStyle(selected ? PGTheme.accent : PGTheme.faint)
                    .contentTransition(.numericText())
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
            }
            .foregroundStyle(selected ? PGTheme.ink : PGTheme.muted)
            .padding(.horizontal, 6)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity)
            .background {
                if selected {
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(PGTheme.card)
                        .shadow(color: Color.black.opacity(0.09), radius: 2.5, x: 0, y: 1)
                }
            }
            .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
        }
        .buttonStyle(.plain)
        .frame(maxWidth: .infinity)
        .animation(PGMotion.quick, value: selected)
    }

    // MARK: - Tab content

    @ViewBuilder
    private func tabContent(_ snapshot: InvocationSnapshot) -> some View {
        switch activeTab {
        case .session:
            SessionFlowView(model: model, snapshot: snapshot)
        case .timeline:
            TimelinePane(model: model, snapshot: snapshot)
        case .protocolFrames:
            ProtocolPane(model: model, snapshot: snapshot)
        case .context:
            ContextPane(model: model, snapshot: snapshot)
        }
    }

    // MARK: - Footer

    private func footerBar(_ snapshot: InvocationSnapshot) -> some View {
        let color = pipelineStatusColor(snapshot.state)
        return HStack(spacing: 6) {
            Circle()
                .fill(color)
                .frame(width: 6, height: 6)
                .animation(PGMotion.fade, value: color)
            Text(footerText(snapshot))
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(PGTheme.muted)
                .lineLimit(1)
            Spacer(minLength: 4)
            if let stopReason = snapshot.stopReason {
                Text("stopReason: \(stopReason)")
                    .font(.system(size: 9.5, design: .monospaced))
                    .foregroundStyle(PGTheme.faint)
                    .lineLimit(1)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 7)
        .background(PGTheme.metaBackground)
        .overlay(alignment: .top) {
            Rectangle().fill(PGTheme.border).frame(height: 1)
        }
    }

    private func footerText(_ snapshot: InvocationSnapshot) -> String {
        switch snapshot.state {
        case .completed: return PGI18n.t("invocation_completed")
        case .failed: return PGI18n.t("调用失败：\(snapshot.error?.code.rawValue ?? "ERROR")")
        case .cancelled: return PGI18n.t("invocation_cancelled")
        case .waitingForPermission: return PGI18n.t("waiting_for_approval")
        default:
            let name = ["starting": PGI18n.t("starting"), "initializing": PGI18n.t("initializing"), "creatingSession": PGI18n.t("creating_session"), "prompting": PGI18n.t("generating")][snapshot.state.rawValue] ?? snapshot.state.rawValue
            return PGI18n.t("\(name) · 实时流式更新中…")
        }
    }
}
