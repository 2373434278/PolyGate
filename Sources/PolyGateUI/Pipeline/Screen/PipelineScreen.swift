import PolyGateDomain
import SwiftUI

/// 流水线主屏：汇总实时调用状态，顶部提供视图模式切换、发起调用与清理已完成；
/// 可按拓扑、管道图或列表浏览调用，存在预检拒绝时显示提示条，选中调用后在右侧内嵌检查器。
struct PipelineScreen: View {
    /// 应用模型：提供流水线状态投影（行、活动数、预检拒绝），并承接筛选、选择、清理与打开调用草稿等操作。
    @Bindable var model: AppModel
    @State private var showAllPrecheck = false
    /// 左侧内容区宽度低于该阈值时压缩页头、统计卡与工具栏，避免把检查器及顶栏控件挤出窗口。
    private static let compactLayoutThreshold: CGFloat = 620
    /// 右侧调用检查器宽度。
    private static let inspectorWidth: CGFloat = 340
    /// 右侧检查器与 1pt 分隔线合计占用的宽度。
    private static var inspectorOccupiedWidth: CGFloat { inspectorWidth + 1 }

    var body: some View {
        GeometryReader { proxy in
            let hasInspector = model.inspectorOpen && model.selectedSnapshot != nil
            let contentWidth = proxy.size.width - (hasInspector ? Self.inspectorOccupiedWidth : 0)
            let isCompact = contentWidth < Self.compactLayoutThreshold
            HStack(spacing: 0) {
                VStack(spacing: 0) {
                    header(isCompact: isCompact)
                    PipelineStatsRow(model: model, isCompact: isCompact)
                    if !model.precheckRejects.isEmpty {
                        precheckStrip
                    }
                    if model.pipeViewMode == .topo {
                        PipelineTopologyView(model: model)
                    } else {
                        toolbar(isCompact: isCompact)
                        contentArea
                    }
                }
                if model.inspectorOpen, let snapshot = model.selectedSnapshot {
                    Rectangle()
                        .fill(PGTheme.border)
                        .frame(width: 1)
                    InvocationInspector(model: model, invocationID: snapshot.id, scope: .inspector)
                        .id(snapshot.id)
                        .frame(width: Self.inspectorWidth)
                        .background(PGTheme.surface)
                        .transition(.move(edge: .trailing).combined(with: .opacity))
                }
            }
            .frame(width: proxy.size.width, height: proxy.size.height, alignment: .topLeading)
            .animation(PGMotion.panel, value: model.inspectorOpen)
            .animation(PGMotion.fade, value: model.selectedSnapshot?.id)
            .animation(PGMotion.standard, value: model.precheckRejects.isEmpty)
            .animation(PGMotion.standard, value: model.pipeViewMode)
            .onChange(of: model.precheckRejects.count) { _, count in
                if count <= 4 { showAllPrecheck = false }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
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

    /// 页头：宽屏单行并排；宽度不足时拆成标题行与流式操作控件，保持右侧检查器完整可见。
    @ViewBuilder
    private func header(isCompact: Bool) -> some View {
        Group {
            if isCompact {
                compactHeader
            } else {
                regularHeader
            }
        }
        .padding(.horizontal, 18)
        .padding(.top, 14)
        .padding(.bottom, 8)
        .animation(PGMotion.fade, value: subtitleText)
        .animation(PGMotion.fade, value: model.clearFinishedEnabled)
    }

    /// 标题与副文案并排的标题组；副文案在空间不足时尾部截断。
    private var headerTitleGroup: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(PGI18n.t("live_pipeline"))
                .font(.system(size: 18, weight: .bold))
                .tracking(-0.36)
                .foregroundStyle(PGTheme.ink)
                .fixedSize(horizontal: true, vertical: false)
            Text(subtitleText)
                .font(.system(size: 12))
                .foregroundStyle(PGTheme.muted)
                .lineLimit(1)
                .truncationMode(.tail)
                .contentTransition(.opacity)
        }
    }

    /// 宽屏单行页头：标题副文案与右侧视图切换、发起调用、清理已完成并排。
    private var regularHeader: some View {
        HStack(alignment: .center, spacing: 12) {
            headerTitleGroup
                .frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: 6) {
                viewModeChips
                newCallButton
                clearCompletedButton
            }
            .fixedSize(horizontal: true, vertical: false)
        }
    }

    /// 紧凑页头：标题行与操作控件分行，操作控件按可用宽度自动换行。
    private var compactHeader: some View {
        VStack(alignment: .leading, spacing: 8) {
            headerTitleGroup
                .frame(maxWidth: .infinity, alignment: .leading)
            PGFlowLayout(spacing: 6) {
                viewModeChips
                newCallButton
                clearCompletedButton
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// 视图模式切换分段控件。
    private var viewModeChips: some View {
        PGFilterChips(
            options: PipelineViewMode.allCases.map { ($0, $0.title) },
            selection: $model.pipeViewMode
        )
    }

    /// 发起调用按钮。
    private var newCallButton: some View {
        Button {
            model.openInvokeDraft()
        } label: {
            Label(PGI18n.t("new_call"), systemImage: "plus")
                .font(.system(size: 12.5, weight: .semibold))
        }
        .buttonStyle(PGPrimaryButtonStyle(compact: true))
        .frame(minHeight: 30)
        .disabled(model.fatalBanner != nil)
    }

    /// 清理已完成调用按钮。
    private var clearCompletedButton: some View {
        Button {
            Task { await model.clearFinished() }
        } label: {
            Label(PGI18n.t("clear_completed"), systemImage: "trash")
                .font(.system(size: 12.5, weight: .medium))
        }
        .buttonStyle(PGSoftButtonStyle(compact: true))
        .frame(minHeight: 30)
        .disabled(!model.clearFinishedEnabled)
        .help(PGI18n.t("removes_only_finished_root_call_trees_terminal_subcalls_un"))
    }

    // MARK: - Toolbar

    /// 工具栏：宽屏单行；宽度不足时在搜索行下方追加状态筛选，搜索框保持固定树位置以维持焦点。
    private func toolbar(isCompact: Bool) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                searchField
                    .frame(
                        minWidth: isCompact ? 80 : 70,
                        maxWidth: isCompact ? .infinity : 280
                    )
                if !isCompact {
                    stateFilterChips
                        .fixedSize(horizontal: true, vertical: false)
                    Spacer(minLength: 0)
                }
                if hasActiveFilters {
                    resetFiltersButton
                }
                agentFilterPicker
                    .frame(width: 128)
            }
            if isCompact {
                stateFilterChips
            }
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 4)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(PGTheme.surface)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(PGTheme.border, lineWidth: 1)
        )
        .shadow(color: PGTheme.topoShadowXS, radius: 1.5, x: 0, y: 1)
        .padding(.horizontal, 18)
        .padding(.bottom, 8)
        .animation(PGMotion.quick, value: hasActiveFilters)
    }

    /// 工具栏搜索框。
    private var searchField: some View {
        PGSearchField(
            placeholder: PGI18n.t("search_agents_prompts_call_ids"),
            text: $model.pipeSearchText,
            compact: true
        )
    }

    /// 状态筛选分段控件。
    private var stateFilterChips: some View {
        PGFilterChips(
            options: InvocationFilter.allCases.map { ($0, $0.title) },
            selection: $model.pipeStateFilter
        )
    }

    /// 目标 Agent 筛选菜单。
    private var agentFilterPicker: some View {
        Picker("", selection: $model.pipeAgentFilter) {
            Text(PGI18n.t("all_target_agents")).tag(String?.none)
            ForEach(model.agents) { agent in
                Text(agent.name).tag(String?.some(agent.id))
            }
        }
        .labelsHidden()
        .pickerStyle(.menu)
        .help(PGI18n.t("all_target_agents"))
    }

    /// 清除全部筛选条件的重置按钮。
    private var resetFiltersButton: some View {
        Button {
            resetFilters()
        } label: {
            Image(systemName: "arrow.counterclockwise")
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(PGTheme.accent)
                .frame(width: 24, height: 26)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(PGI18n.t("reset_filters"))
        .accessibilityLabel(PGI18n.t("reset_filters"))
        .transition(.opacity)
    }

    /// 是否存在任意搜索/状态/目标 Agent 筛选条件。
    private var hasActiveFilters: Bool {
        !model.pipeSearchText.isEmpty || model.pipeStateFilter != .all || model.pipeAgentFilter != nil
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
            ViewThatFits(in: .vertical) {
                VStack(alignment: .leading, spacing: 7) {
                    precheckRows
                }
                .fixedSize(horizontal: false, vertical: true)
                ScrollView(.vertical, showsIndicators: true) {
                    VStack(alignment: .leading, spacing: 7) {
                        precheckRows
                    }
                }
            }
            .frame(maxHeight: 220)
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
        .padding(.horizontal, 18)
        .padding(.bottom, 8)
        .transition(.move(edge: .top).combined(with: .opacity))
    }

    /// 预检拦截列表行：折叠时最多 4 条；展开时由 `ViewThatFits` 限制高度并允许滚动。
    @ViewBuilder
    private var precheckRows: some View {
        ForEach(model.precheckRejects.prefix(showAllPrecheck ? model.precheckRejects.count : 4)) { reject in
            HStack(spacing: 7) {
                Text(reject.code.rawValue)
                    .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                    .foregroundStyle(PGTheme.danger)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2)
                    .background(RoundedRectangle(cornerRadius: 5).fill(PGTheme.card.opacity(0.8)))
                Text(PGI18n.t(reject.message))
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
                .help(PGI18n.t("remove"))
                .accessibilityLabel(PGI18n.t("remove"))
            }
        }
    }

    // MARK: - Content

    /// 非拓扑模式内容：管道图或调用列表，按当前筛选结果渲染空态、无匹配或实际内容。
    @ViewBuilder
    private var contentArea: some View {
        let rows = model.rows
        let visibleRows = model.visibleRows
        Group {
            if model.pipeViewMode == .graph {
                PipelineGraphView(model: model, rows: visibleRows, allRowsEmpty: rows.isEmpty)
            } else {
                listModeContent(rows: rows, visibleRows: visibleRows)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .transition(.opacity)
        .animation(PGMotion.fade, value: rows.isEmpty)
        .animation(PGMotion.standard, value: RowSetToken(visibleRows))
    }

    /// 可见行集合的轻量标记：仅用计数与 id 哈希驱动动画，避免每次 body 求值分配 id 数组。
    private struct RowSetToken: Equatable {
        let count: Int
        let digest: UInt64

        init(_ rows: [PipelineRow]) {
            var hasher = Hasher()
            hasher.combine(rows.count)
            for row in rows {
                hasher.combine(row.snapshot.id)
            }
            count = rows.count
            digest = UInt64(bitPattern: Int64(hasher.finalize()))
        }
    }

    /// 调用列表模式：空态或无匹配时显示居中虚线卡片，否则显示完整列表。
    @ViewBuilder
    private func listModeContent(rows: [PipelineRow], visibleRows: [PipelineRow]) -> some View {
        if rows.isEmpty {
            EmptyPipelineView()
        } else if visibleRows.isEmpty {
            filteredEmptyState
        } else {
            PipelineListView(model: model, rows: visibleRows)
        }
    }

    /// 清空搜索、状态与目标 Agent 筛选条件。
    private func resetFilters() {
        model.pipeSearchText = ""
        model.pipeStateFilter = .all
        model.pipeAgentFilter = nil
    }

    /// 列表无匹配筛选结果：虚线空态卡片 + 重置筛选按钮。
    private var filteredEmptyState: some View {
        PipelineFilteredEmptyView(isGraph: false, onReset: resetFilters)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(PGTheme.canvas)
    }
}
