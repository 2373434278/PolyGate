import PolyGateDomain
import SwiftUI

/// 流水线主屏：汇总实时调用状态，顶部提供视图模式切换、发起调用与清理已完成；
/// 可按拓扑或列表浏览调用，存在预检拒绝时显示提示条，选中调用后在右侧内嵌检查器。
struct PipelineScreen: View {
    /// 应用模型：提供流水线状态投影（行、活动数、预检拒绝），并承接筛选、选择、清理与打开调用草稿等操作。
    @Bindable var model: AppModel
    @State private var showAllPrecheck = false

    var body: some View {
        HStack(spacing: 0) {
            VStack(spacing: 0) {
                header
                actionBar
                if !model.precheckRejects.isEmpty {
                    precheckStrip
                }
                Divider()
                if model.pipeViewMode == .topo {
                    PipelineTopologyView(model: model)
                } else {
                    listModeContent
                }
            }
            if model.inspectorOpen, let snapshot = model.selectedSnapshot {
                Rectangle()
                    .fill(PGTheme.border)
                    .frame(width: 1)
                InvocationInspector(model: model, invocationID: snapshot.id, scope: .inspector)
                    .id(snapshot.id)
                    .frame(width: 340)
                    .background(PGTheme.surface)
                    .transition(.move(edge: .trailing).combined(with: .opacity))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .animation(PGMotion.panel, value: model.inspectorOpen)
        .animation(PGMotion.fade, value: model.selectedSnapshot?.id)
        .animation(PGMotion.standard, value: model.precheckRejects.isEmpty)
        .animation(PGMotion.standard, value: model.pipeViewMode)
        .onChange(of: model.precheckRejects.count) { _, count in
            if count <= 4 { showAllPrecheck = false }
        }
    }

    // MARK: - Header

    /// 标题副文案：无调用时显示引导语，有活动调用时显示活动/已结束计数，全部结束时提示可清理已完成调用。
    private var subtitleText: String {
        let active = model.activeInvocationCount
        let total = model.rows.count
        if total == 0 {
            return PGI18n.t("calls_converge_between_the_mcp_ingress_and_agent_subcalls")
        }
        if active > 0 {
            return PGI18n.t("实时更新中：\(active) 个活动调用，\(total - active) 个已结束。")
        }
        return PGI18n.t("all_invocations_finished_click_clear_completed_to_return_t")
    }

    private var header: some View {
        headerTitle
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 20)
            .padding(.top, 16)
            .padding(.bottom, 10)
            .animation(PGMotion.fade, value: subtitleText)
    }

    private var headerTitle: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(PGI18n.t("live_pipeline"))
                .font(.system(size: 21, weight: .semibold))
                .foregroundStyle(PGTheme.ink)
            Text(subtitleText)
                .font(.system(size: 12.5))
                .foregroundStyle(PGTheme.muted)
                .contentTransition(.opacity)
        }
    }

    /// 顶部操作栏：视图切换、发起调用、清理已完成，独立成一栏放在标题下方。
    private var actionBar: some View {
        HStack(spacing: 8) {
            PGFilterChips(
                options: PipelineViewMode.allCases.map { ($0, $0.title) },
                selection: $model.pipeViewMode
            )

            Spacer(minLength: 8)

            Button {
                model.openInvokeDraft()
            } label: {
                Label(PGI18n.t("new_call"), systemImage: "plus")
            }
            .buttonStyle(PGPrimaryButtonStyle(compact: true))
            .disabled(model.fatalBanner != nil)

            Button {
                Task { await model.clearFinished() }
            } label: {
                Label(PGI18n.t("clear_completed"), systemImage: "trash")
            }
            .buttonStyle(PGSoftButtonStyle(compact: true))
            .disabled(!model.clearFinishedEnabled)
            .help(PGI18n.t("removes_only_finished_root_call_trees_terminal_subcalls_un"))
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 8)
        .background(PGTheme.surface)
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(PGTheme.border)
                .frame(height: 1)
        }
        .animation(PGMotion.fade, value: model.clearFinishedEnabled)
    }

    // MARK: - Toolbar

    private var toolbar: some View {
        VStack(spacing: 7) {
            HStack(spacing: 8) {
                PGSearchField(placeholder: PGI18n.t("search_agents_prompts_call_ids"), text: $model.pipeSearchText)
                Picker("", selection: $model.pipeAgentFilter) {
                    Text(PGI18n.t("all_target_agents")).tag(String?.none)
                    ForEach(model.agents) { agent in
                        Text(agent.name).tag(String?.some(agent.id))
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .frame(width: 150)
            }
            HStack(spacing: 8) {
                PGFilterChips(
                    options: InvocationFilter.allCases.map { ($0, $0.title) },
                    selection: $model.pipeStateFilter
                )
                Spacer(minLength: 0)
                if !model.pipeSearchText.isEmpty || model.pipeStateFilter != .all || model.pipeAgentFilter != nil {
                    Button(PGI18n.t("reset_filters")) {
                        resetFilters()
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(PGTheme.accent)
                }
            }
        }
        .padding(.horizontal, 20)
        .padding(.top, 10)
        .padding(.bottom, 10)
    }

    // MARK: - Precheck strip

    private var precheckStrip: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(PGTheme.waiting)
                Text(PGI18n.t("precheck_blocked"))
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(PGTheme.ink)
                Text("\(model.precheckRejects.count)")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(PGTheme.waiting)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(Capsule().fill(PGTheme.card.opacity(0.7)))
                Spacer()
                Button(PGI18n.t("clear_all")) {
                    model.clearPrecheckRejects()
                }
                .buttonStyle(.plain)
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(PGTheme.waiting)
            }
            ForEach(model.precheckRejects.prefix(showAllPrecheck ? model.precheckRejects.count : 4)) { reject in
                HStack(spacing: 7) {
                    Text(reject.code.rawValue)
                        .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                        .foregroundStyle(PGTheme.danger)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 2)
                        .background(RoundedRectangle(cornerRadius: 5).fill(PGTheme.card.opacity(0.8)))
                    Text(reject.message)
                        .font(.system(size: 11))
                        .foregroundStyle(PGTheme.softCaption)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    Text(shortTime(reject.timestamp))
                        .font(.system(size: 9.5, design: .monospaced))
                        .foregroundStyle(PGTheme.faint)
                    Button(PGI18n.t("replay_dialog")) {
                        model.replayPrecheck(reject)
                    }
                    .buttonStyle(PGSoftButtonStyle(compact: true))
                    Button {
                        model.removePrecheckReject(id: reject.id)
                    } label: {
                        Image(systemName: "xmark")
                    }
                    .buttonStyle(PGIconButtonStyle(tint: PGTheme.waiting))
                }
            }
            if model.precheckRejects.count > 4 {
                Button(showAllPrecheck ? PGI18n.t("collapse") : PGI18n.t("显示全部 \(model.precheckRejects.count) 条")) {
                    showAllPrecheck.toggle()
                }
                .buttonStyle(.plain)
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(PGTheme.waiting)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(PGTheme.waitingSoft.opacity(0.75))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(PGTheme.waiting.opacity(0.3), lineWidth: 1)
        )
        .padding(.horizontal, 20)
        .padding(.top, 8)
        .padding(.bottom, 10)
        .transition(.move(edge: .top).combined(with: .opacity))
    }

    // MARK: - Content

    /// 调用列表模式：保留完整列表页面。
    private var listModeContent: some View {
        let rows = model.rows
        let visibleRows = model.visibleRows
        return VStack(spacing: 0) {
            toolbar
            Divider()
            Group {
                if rows.isEmpty {
                    EmptyPipelineView(model: model)
                } else if visibleRows.isEmpty {
                    filteredEmptyState
                } else {
                    PipelineListView(model: model, rows: visibleRows)
                }
            }
            .transition(.opacity)
            .animation(PGMotion.fade, value: rows.isEmpty)
            .animation(PGMotion.standard, value: visibleRows.map(\.id))
        }
        .transition(.opacity)
    }

    /// 清空搜索、状态与目标 Agent 筛选条件。
    private func resetFilters() {
        model.pipeSearchText = ""
        model.pipeStateFilter = .all
        model.pipeAgentFilter = nil
    }

    private var filteredEmptyState: some View {
        VStack(spacing: 10) {
            Image(systemName: "line.3.horizontal.decrease.circle")
                .font(.system(size: 26))
                .foregroundStyle(PGTheme.faint)
            Text(PGI18n.t("no_matching_calls"))
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(PGTheme.softCaption)
            Text(PGI18n.t("adjust_the_search_keyword_status_or_target_agent_filter"))
                .font(.system(size: 11.5))
                .foregroundStyle(PGTheme.muted)
            Button(PGI18n.t("reset_filters")) {
                resetFilters()
            }
            .buttonStyle(PGSoftButtonStyle(compact: true))
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(DotPatternBackground())
    }
}
