import SwiftUI
import PolyGateDomain

/// 调用历史页：累计统计、各 Agent 使用次数与可筛选的历史记录列表。
struct HistoryScreen: View {
    @Bindable var model: AppModel

    /// 右侧详情面板固定宽度。
    private static let detailPanelWidth: CGFloat = 360
    /// 统计卡片单卡最小宽度，保证窄窗口自动换行。
    private static let statsGridMinimumWidth: CGFloat = 150

    /// 当前注册表名称表（Agent id → 显示名），供使用统计缓存判定与聚合使用。
    private var currentAgentNames: [String: String] {
        Dictionary(
            model.agents.map { ($0.id, $0.name) },
            uniquingKeysWith: { _, latest in latest }
        )
    }

    /// 页面主体：页头、错误横幅、统计卡片、Agent 使用次数与调用记录。
    var body: some View {
        let summaries = model.callHistory.agentSummaries(currentNames: currentAgentNames)
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                header
                if let error = model.callHistory.loadError {
                    PGInlineBanner(
                        title: PGI18n.t("history_load_failed"),
                        message: error,
                        tone: .danger,
                        actionTitle: PGI18n.t("retry"),
                        action: { model.scheduleHistoryRefresh() }
                    )
                }
                statsGrid(summaries: summaries)
                usageSection(summaries: summaries)
                recordsSection(summaries: summaries)
            }
            .padding(.horizontal, 24)
            .padding(.top, 22)
            .padding(.bottom, 24)
            .frame(maxWidth: 1180, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .center)
        }
        .background(PGTheme.canvas)
    }

    // MARK: - 页头

    /// 页头：标题、副标题与刷新按钮。
    private var header: some View {
        HStack(alignment: .bottom, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text(PGI18n.t("call_history"))
                    .font(.system(size: 21, weight: .semibold))
                    .foregroundStyle(PGTheme.ink)
                Text(PGI18n.t("call_history_subtitle"))
                    .font(.system(size: 12))
                    .foregroundStyle(PGTheme.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            Button {
                model.scheduleHistoryRefresh()
            } label: {
                Image(systemName: "arrow.clockwise")
            }
            .buttonStyle(PGIconButtonStyle())
            .help(PGI18n.t("history_refresh"))
            .accessibilityLabel(PGI18n.t("history_refresh"))
            .disabled(model.callHistory.isLoading)
        }
    }

    // MARK: - 统计卡片

    /// 四张累计统计卡片：调用总数、成功率、累计耗时与使用过的 Agent 数。
    private func statsGrid(summaries: [AgentUsageSummary]) -> some View {
        let total = model.callHistory.totalCalls
        let succeeded = model.callHistory.succeededCount
        let rate = total == 0 ? 0 : Double(succeeded) / Double(total) * 100
        return LazyVGrid(
            columns: [GridItem(.adaptive(minimum: Self.statsGridMinimumWidth), spacing: 10)],
            spacing: 10
        ) {
            PGStatTile(
                title: PGI18n.t("history_total_calls"),
                value: formatInt(total),
                subtitle: PGI18n.t("history_stat_calls_subtitle"),
                icon: "phone.arrow.down.left",
                tint: PGTheme.accent
            )
            PGStatTile(
                title: PGI18n.t("history_success_rate"),
                value: String(format: "%.1f%%", rate),
                subtitle: PGI18n.t("history_stat_success_subtitle"),
                icon: "checkmark.circle",
                tint: PGTheme.success
            )
            PGStatTile(
                title: PGI18n.t("history_total_duration"),
                value: durationLabel(Double(model.callHistory.totalDurationMilliseconds) / 1000),
                subtitle: PGI18n.t("history_stat_duration_subtitle"),
                icon: "clock",
                tint: PGTheme.waiting
            )
            PGStatTile(
                title: PGI18n.t("history_agent_count"),
                value: formatInt(summaries.count),
                subtitle: PGI18n.t("history_stat_agents_subtitle"),
                icon: "cpu",
                tint: PGTheme.accent
            )
        }
    }

    // MARK: - 各 Agent 使用次数

    /// 各 Agent 使用次数区块：无记录显示空状态，否则渲染表头与可筛选行。
    private func usageSection(summaries: [AgentUsageSummary]) -> some View {
        let rows = summaries
        return VStack(alignment: .leading, spacing: 8) {
            Text(PGI18n.t("history_agent_usage"))
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(PGTheme.ink)
            if rows.isEmpty {
                emptyState(PGI18n.t("history_empty"))
            } else {
                VStack(spacing: 0) {
                    usageHeaderRow
                    ForEach(rows) { summary in
                        usageRow(summary)
                    }
                }
                .background(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(PGTheme.card)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(PGTheme.border, lineWidth: 1)
                )
            }
        }
    }

    /// Agent 使用统计表头。
    private var usageHeaderRow: some View {
        HStack(spacing: 10) {
            Text(PGI18n.t("history_column_agent"))
                .frame(maxWidth: .infinity, alignment: .leading)
            Text(PGI18n.t("history_column_calls"))
                .frame(width: 70, alignment: .trailing)
            Text(PGI18n.t("history_column_success_rate"))
                .frame(width: 80, alignment: .trailing)
            Text(PGI18n.t("history_column_avg_duration"))
                .frame(width: 90, alignment: .trailing)
            Text(PGI18n.t("history_column_last_call"))
                .frame(width: 110, alignment: .trailing)
        }
        .font(.system(size: 11, weight: .semibold))
        .foregroundStyle(PGTheme.muted)
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .overlay(alignment: .bottom) {
            Rectangle().fill(PGTheme.hairline).frame(height: 1)
        }
    }

    /// 单个 Agent 的统计行；点击切换按该 Agent 筛选，存在最近失败时显示错误摘要。
    private func usageRow(_ summary: AgentUsageSummary) -> some View {
        let isSelected = model.callHistory.agentFilter == summary.agentID
        return Button {
            model.callHistory.agentFilter = isSelected ? nil : summary.agentID
        } label: {
            HStack(spacing: 10) {
                HStack(spacing: 8) {
                    AgentIconView(
                        icon: model.agentIcon(summary.agentID),
                        fallbackSymbol: "cpu",
                        fallbackTint: PGTheme.accent,
                        size: 18
                    )
                    VStack(alignment: .leading, spacing: 1) {
                        Text(summary.agentName)
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(PGTheme.ink)
                            .lineLimit(1)
                        if let lastError = summary.lastError {
                            Text(PGI18n.t("最近失败: \(lastError.code.rawValue): \(SensitiveText.singleLineRedacted(lastError.message))"))
                                .font(.system(size: 9.5, design: .monospaced))
                                .foregroundStyle(PGTheme.danger)
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }
                    }
                    Spacer(minLength: 0)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                Text(formatInt(summary.calls))
                    .frame(width: 70, alignment: .trailing)
                Text(String(format: "%.1f%%", summary.successRate))
                    .frame(width: 80, alignment: .trailing)
                Text(durationLabel(Double(summary.averageDurationMilliseconds) / 1000))
                    .frame(width: 90, alignment: .trailing)
                Text(shortDateTime(summary.lastCallAt))
                    .frame(width: 110, alignment: .trailing)
            }
            .font(.system(size: 12))
            .foregroundStyle(PGTheme.softCaption)
            .monospacedDigit()
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(isSelected ? PGTheme.runningSoft : Color.clear)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(
            "\(summary.agentName) \(PGI18n.pick("\(summary.calls) 次调用", "\(summary.calls) calls"))"
        )
    }

    // MARK: - 调用记录

    /// 调用记录区块：工具栏、记录列表与可选的右侧详情面板。
    private func recordsSection(summaries: [AgentUsageSummary]) -> some View {
        let records = model.callHistory.filteredRecords
        return VStack(alignment: .leading, spacing: 8) {
            Text(PGI18n.t("history_records"))
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(PGTheme.ink)
            HStack(alignment: .top, spacing: 14) {
                VStack(alignment: .leading, spacing: 8) {
                    recordsToolbar(summaries: summaries)
                    if records.isEmpty {
                        emptyState(
                            model.callHistory.records.isEmpty ? PGI18n.t("history_empty") : PGI18n.t("history_no_match")
                        )
                    } else {
                        LazyVStack(spacing: 6) {
                            ForEach(records) { record in
                                HistoryRecordRow(
                                    record: record,
                                    targetName: targetName(for: record),
                                    callerName: callerName(for: record),
                                    isSelected: model.callHistory.selectedRecordID == record.id,
                                    onSelect: { model.callHistory.selectedRecordID = record.id }
                                )
                            }
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                if let selected = model.callHistory.selectedRecord {
                    HistoryDetailPanel(
                        record: selected,
                        targetName: targetName(for: selected),
                        callerName: callerName(for: selected)
                    ) {
                        model.callHistory.selectedRecordID = nil
                    }
                    .frame(width: Self.detailPanelWidth)
                }
            }
        }
    }

    /// 解析记录的目标 Agent 显示名：优先当前注册表名称，其次记录内名称，最后回退 ID。
    private func targetName(for record: CallHistoryRecord) -> String {
        if let agent = model.agents.first(where: { $0.id == record.targetAgentID }) {
            let current = agent.name.trimmingCharacters(in: .whitespacesAndNewlines)
            if !current.isEmpty {
                return current
            }
        }
        let recorded = record.targetAgentName.trimmingCharacters(in: .whitespacesAndNewlines)
        return recorded.isEmpty ? record.targetAgentID : recorded
    }

    /// 解析记录的调用方显示名：外部调用显示「你的 Agent」，已删除 Agent 回退 ID。
    private func callerName(for record: CallHistoryRecord) -> String {
        guard let callerID = record.callerAgentID else {
            return PGI18n.t("your_agent")
        }
        let name = model.agentName(callerID).trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? callerID : name
    }

    /// 记录工具栏：搜索框、状态筛选、Agent 筛选与清除按钮，窄宽度时换行。
    private func recordsToolbar(summaries: [AgentUsageSummary]) -> some View {
        let hasFilters = !model.callHistory.searchText
            .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || model.callHistory.agentFilter != nil
            || model.callHistory.stateFilter != .all
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                historySearchField
                historyFilterChips.fixedSize()
                agentFilterMenu(summaries: summaries)
                if hasFilters { clearFilterButton }
                Spacer(minLength: 0)
            }
            VStack(alignment: .leading, spacing: 8) {
                historySearchField.frame(maxWidth: 340)
                HStack(spacing: 8) {
                    historyFilterChips.fixedSize()
                    agentFilterMenu(summaries: summaries)
                    if hasFilters { clearFilterButton }
                    Spacer(minLength: 0)
                }
            }
        }
    }

    /// 调用记录搜索框，绑定到 `CallHistoryController.searchText`。
    private var historySearchField: some View {
        PGSearchField(
            placeholder: PGI18n.t("history_search_placeholder"),
            text: Binding(
                get: { model.callHistory.searchText },
                set: { model.callHistory.searchText = $0 }
            )
        )
        .frame(maxWidth: 340)
    }

    /// 终态状态筛选标签，绑定到 `CallHistoryController.stateFilter`。
    private var historyFilterChips: some View {
        PGFilterChips(
            options: HistoryStateFilter.allCases.map { ($0, $0.title) },
            selection: Binding(
                get: { model.callHistory.stateFilter },
                set: { model.callHistory.stateFilter = $0 }
            )
        )
    }

    /// 清除全部搜索与筛选条件。
    private var clearFilterButton: some View {
        Button(PGI18n.t("history_clear_filter")) {
            model.callHistory.agentFilter = nil
            model.callHistory.stateFilter = .all
            model.callHistory.searchText = ""
        }
        .buttonStyle(PGSoftButtonStyle(compact: true))
    }

    /// 按目标 Agent 筛选的菜单；标题显示当前筛选的 Agent 名称。
    private func agentFilterMenu(summaries: [AgentUsageSummary]) -> some View {
        let rows = summaries
        let title: String
        if let filterID = model.callHistory.agentFilter {
            title = rows.first(where: { $0.agentID == filterID })?.agentName
                ?? model.agentName(filterID)
        } else {
            title = PGI18n.t("history_filter_agent")
        }
        return Menu {
            Button(PGI18n.t("history_filter_agent")) {
                model.callHistory.agentFilter = nil
            }
            Divider()
            ForEach(rows) { summary in
                Button(summary.agentName) {
                    model.callHistory.agentFilter = summary.agentID
                }
            }
        } label: {
            HStack(spacing: 4) {
                Text(title)
                    .font(.system(size: 12, weight: .medium))
                    .lineLimit(1)
                Image(systemName: "chevron.down")
                    .font(.system(size: 9, weight: .semibold))
            }
            .foregroundStyle(PGTheme.softCaption)
            .padding(.horizontal, 9)
            .frame(height: 29)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(PGTheme.card)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(PGTheme.border, lineWidth: 1)
            )
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
    }

    /// 无记录或无匹配结果时的空状态卡片。
    private func emptyState(_ message: String) -> some View {
        VStack(spacing: 8) {
            Image(systemName: "clock.arrow.circlepath")
                .font(.system(size: 20, weight: .medium))
                .foregroundStyle(PGTheme.faint)
                .frame(width: 42, height: 42)
                .background(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(PGTheme.metaBackground)
                )
            Text(message)
                .font(.system(size: 12))
                .foregroundStyle(PGTheme.faint)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 26)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(PGTheme.card)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(PGTheme.border, lineWidth: 1)
        )
    }
}
