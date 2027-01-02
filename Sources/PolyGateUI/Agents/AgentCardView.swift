import AppKit
import PolyGateDomain
import SwiftUI

/// Agent 卡片：展示观测到的能力、命令与运行统计，并支持调用、编辑、删除及乐观式启用切换。
struct AgentCardView: View {
    /// 共享应用模型。
    @Bindable var model: AppModel
    /// 渲染时使用的 Agent 快照；实时状态优先从 `model.agents` 重新读取。
    let agent: AgentConfig
    /// 卡片图标的主题强调色。
    let accent: Color
    /// 该 Agent 当前活动调用数量；由父视图按一次快照遍历预先汇总后传入，避免每张卡片各扫一遍。
    let activeCount: Int
    /// 启用切换请求进行中，防止重复提交；由父视图持有，避免 `LazyVStack` 回收行后丢失互斥状态。
    @Binding var toggleBusy: Bool
    /// 删除请求进行中，防止重复触发并保持删除按钮禁用；由父视图持有。
    @Binding var deleting: Bool
    /// 乐观展示的启用状态；请求完成后清除，失败时回退到模型中的真实值；由父视图持有。
    @Binding var pendingEnabled: Bool?
    /// 点击编辑按钮时的回调，由父视图打开编辑器 sheet。
    let onEdit: () -> Void
    /// 能力行内运行统计与最近失败文本的最大宽度，避免长文本在流式布局中溢出卡片。
    private static let metaMaxWidth: CGFloat = 360

    /// 从模型读取该 Agent 的最新配置；若已被移除则回退到渲染快照。
    private var liveAgent: AgentConfig {
        model.agents.first(where: { $0.id == agent.id }) ?? agent
    }

    /// 界面实际显示的启用状态：切换请求期间优先显示乐观值。
    private var displayedEnabled: Bool {
        pendingEnabled ?? liveAgent.enabled
    }

    /// 该 Agent 最近一次探测到的能力信息；尚未观测到时为 `nil`。
    private var observed: AgentObservedInfo? { model.observedInfo(for: agent.id) }
    /// 该 Agent 的汇总运行统计（调用次数、成功率、平均耗时与最近错误）。
    private var stats: AgentRunStats { model.stats(for: agent.id) }

    var body: some View {
        HStack(alignment: .top, spacing: 13) {
            AgentIconTile(icon: agent.icon, accent: accent, size: 42)

            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 6) {
                    Text(agent.name)
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(PGTheme.ink)
                    if activeCount > 0 {
                        PGBadge(text: PGI18n.t("活动中 \(activeCount)"), tone: .accent)
                    }
                    if !displayedEnabled {
                        PGBadge(text: PGI18n.t("disabled"), tone: .gray)
                    }
                    if let observed {
                        if observed.supportsHTTPMCP == true {
                            PGBadge(text: PGI18n.t("mcp_http_nested_subcalls"), tone: .violet)
                        } else {
                            PGBadge(text: PGI18n.t("leaf_agent_mcpservers"), tone: .cyan)
                        }
                    } else {
                        PGBadge(text: PGI18n.t("http_mcp_pending_observation"), tone: .gray)
                    }
                }

                HStack(spacing: 5) {
                    Text(agent.id)
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(PGTheme.faint)
                        .lineLimit(1)
                        .textSelection(.enabled)
                    Button {
                        copyToPasteboard(agent.id)
                        model.showToast(PGI18n.t("agent_id_copied"), kind: .success)
                    } label: {
                        Image(systemName: "doc.on.doc")
                    }
                    .buttonStyle(PGIconButtonStyle())
                    if model.isLoadingModels(forAgentID: agent.id) {
                        HStack(spacing: 4) {
                            ProgressView()
                                .controlSize(.mini)
                            Text(PGI18n.t("models_loading"))
                        }
                        .font(.system(size: 10, weight: .medium, design: .monospaced))
                        .foregroundStyle(PGTheme.softCaption)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(RoundedRectangle(cornerRadius: 6).fill(PGTheme.neutralSoft))
                        .transition(.opacity)
                    } else {
                        Text(modelLabel)
                            .font(.system(size: 10, weight: .medium, design: .monospaced))
                            .foregroundStyle(PGTheme.softCaption)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(RoundedRectangle(cornerRadius: 6).fill(PGTheme.neutralSoft))
                            .transition(.opacity)
                    }
                }
                .animation(PGMotion.quick, value: model.isLoadingModels(forAgentID: agent.id))

                Text(commandLine)
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(PGTheme.inkSoft)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .fill(PGTheme.metaBackground)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .strokeBorder(PGTheme.hairline, lineWidth: 1)
                    )
                    .help(commandLine)

                PGFlowLayout(spacing: 5) {
                    PGKeyValuePill(text: "ACP v1")
                    PGKeyValuePill(text: PGI18n.pick("审批模式：\(liveAgent.approvalMode.rawValue)", "approval: \(liveAgent.approvalMode.rawValue)"))
                    if observed?.promptImage == true { PGKeyValuePill(text: "image") }
                    if observed?.embeddedContext == true { PGKeyValuePill(text: "embeddedContext") }
                    if observed?.loadSession == true { PGKeyValuePill(text: "loadSession") }
                    if let modes = observed?.modes, !modes.isEmpty {
                        PGKeyValuePill(text: "modes: \(modes.prefix(2).joined(separator: ", "))\(modes.count > 2 ? "…" : "")")
                    }
                    Text(PGI18n.t("调用 \(stats.calls) 次 · 成功率 \(String(format: "%.1f", stats.successRate))% · 均时 \(String(format: "%.1f", stats.averageSeconds))s"))
                        .font(.system(size: 10.5))
                        .foregroundStyle(PGTheme.faint)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .frame(maxWidth: Self.metaMaxWidth, alignment: .leading)
                    if let lastError = stats.lastError {
                        Text(PGI18n.t("最近失败: \(SensitiveText.singleLineRedacted(lastError))"))
                            .font(.system(size: 9.5, design: .monospaced))
                            .foregroundStyle(PGTheme.danger)
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .frame(maxWidth: Self.metaMaxWidth, alignment: .leading)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .fill(PGTheme.dangerSoft)
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .strokeBorder(PGTheme.danger.opacity(0.32), lineWidth: 1)
                            )
                    }
                }
            }

            Spacer(minLength: 6)

            VStack(alignment: .trailing, spacing: 8) {
                HStack(spacing: 6) {
                    Text(displayedEnabled ? PGI18n.t("on") : PGI18n.t("off"))
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(displayedEnabled ? PGTheme.accent : PGTheme.muted)
                    Toggle("", isOn: Binding(
                        get: { displayedEnabled },
                        set: { newValue in
                            guard !toggleBusy, newValue != displayedEnabled else { return }
                            toggleBusy = true
                            pendingEnabled = newValue
                            let agentID = agent.id
                            Task {
                                defer {
                                    toggleBusy = false
                                    pendingEnabled = nil
                                }
                                do {
                                    let updated = try await model.setAgentEnabled(id: agentID, enabled: newValue)
                                    model.showToast(PGI18n.t("\(updated.name) 已\(newValue ? "启用" : "停用")"), kind: .success)
                                } catch {
                                    model.errorBanner = SensitiveText.errorDescription(error)
                                }
                            }
                        }
                    ))
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .disabled(toggleBusy || deleting)
                    .accessibilityLabel(PGI18n.pick("启用 \(agent.name)", "Enable \(agent.name)"))
                    .help(PGI18n.t("this_switch_only_affects_new_calls_and_can_be_changed_anyt"))
                }

                HStack(spacing: 5) {
                    Button {
                        model.openInvokeDraft(targetAgentID: agent.id)
                    } label: {
                        Label(PGI18n.t("call"), systemImage: "play.fill")
                    }
                    .buttonStyle(PGSoftButtonStyle(compact: true))
                    .disabled(model.fatalBanner != nil || deleting)

                    Button(PGI18n.t("edit")) {
                        onEdit()
                    }
                    .buttonStyle(PGSoftButtonStyle(compact: true))
                    .disabled(deleting)

                    Button {
                        guard !deleting else { return }
                        deleting = true
                        let agentID = agent.id
                        let agentName = agent.name
                        Task {
                            defer { deleting = false }
                            do {
                                try await model.deleteAgent(id: agentID)
                                model.showToast(PGI18n.t("已删除 Agent：\(agentName)"), kind: .success)
                            } catch {
                                model.errorBanner = SensitiveText.errorDescription(error)
                            }
                        }
                    } label: {
                        Image(systemName: "trash")
                    }
                    .buttonStyle(PGDangerButtonStyle(compact: true))
                    .disabled(activeCount > 0 || deleting)
                    .help(activeCount > 0 ? PGI18n.t("this_agent_has_active_calls_and_cannot_be_deleted_yet") : PGI18n.t("delete_agent"))
                }
            }
        }
        .padding(.vertical, 13)
        .padding(.horizontal, 14)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(displayedEnabled ? PGTheme.card : PGTheme.metaBackground)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(PGTheme.border, lineWidth: 1)
        )
        .opacity(displayedEnabled ? 1 : 0.62)
        .animation(PGMotion.standard, value: displayedEnabled)
        .pgHoverLift(radius: 14)
        .task(id: agent.id) {
            await model.loadModels(forAgentID: agent.id)
        }
    }

    /// 当前模型名；未上报时显示本地化占位文案。
    private var modelLabel: String {
        let current = model.currentModel(forAgentID: agent.id)
        return current.isEmpty ? PGI18n.t("model_not_reported") : current
    }

    /// 由可执行命令与参数拼接而成的单行命令行展示文本。
    private var commandLine: String {
        ([agent.command] + agent.arguments).joined(separator: " ")
    }
}
