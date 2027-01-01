import AppKit
import PolyGateDomain
import SwiftUI

/// Agents 页面：展示已注册的本地 ACP Agent，支持搜索/筛选、启用切换、删除、测试调用与编辑 sheet。
struct AgentsScreen: View {
    /// 承载 Agent 列表与操作状态的共享应用模型。
    @Bindable var model: AppModel
    @State private var editor: AgentEditorState?
    @State private var search = ""
    @State private var filter: AgentFilter = .all

    /// 列表筛选类别：全部、已启用、已停用，以及观测到支持 HTTP MCP（可派生子调用）的 Agent。
    private enum AgentFilter: String, CaseIterable, Identifiable {
        case all, enabled, disabled, http

        var id: String { rawValue }
        var title: String {
            switch self {
            case .all: return PGI18n.t("all")
            case .enabled: return PGI18n.t("enabled")
            case .disabled: return PGI18n.t("disabled")
            case .http: return PGI18n.t("can_spawn_subcalls")
            }
        }
    }

    /// 全部 Agent 的稳定排序结果：先按名称再按 id 升序，供统计与列表复用。
    private var sortedAgents: [AgentConfig] {
        model.agents.sorted {
            let nameOrder = $0.name.localizedCaseInsensitiveCompare($1.name)
            if nameOrder != .orderedSame { return nameOrder == .orderedAscending }
            return $0.id < $1.id
        }
    }

    /// 按当前筛选类别与搜索词过滤后的 Agent；搜索不区分大小写并匹配名称、命令、参数与 id。
    private var filteredAgents: [AgentConfig] {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return sortedAgents.filter { agent in
            switch filter {
            case .all: break
            case .enabled: if !agent.enabled { return false }
            case .disabled: if agent.enabled { return false }
            case .http: if model.observedInfo(for: agent.id)?.supportsHTTPMCP != true { return false }
            }
            if !query.isEmpty {
                let hay = ([agent.name, agent.command] + agent.arguments + [agent.id]).joined(separator: " ").lowercased()
                if !hay.contains(query) { return false }
            }
            return true
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                header
                statsRow
                toolbar
                if let banner = model.fatalBanner, banner.fileName == "agents.json", banner.canRecover {
                    PGInlineBanner(
                        title: PGI18n.t("agents_json_corrupted"),
                        message: PGI18n.t("the_registry_has_not_been_loaded_and_the_original_file_was"),
                        tone: .danger
                    )
                }
                content
            }
            .padding(.horizontal, 24)
            .padding(.top, 22)
            .padding(.bottom, 24)
            .frame(maxWidth: 1180, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .center)
        }
        .background(PGTheme.canvas)
        .sheet(item: $editor) { state in
            AgentEditorSheet(model: model, editor: state)
        }
    }

    /// 页面头部：标题与说明，以及“测试调用”（无 Agent 时禁用）和“添加 Agent”（配置损坏时禁用）按钮。
    private var header: some View {
        HStack(alignment: .bottom, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Agents")
                    .font(.system(size: 21, weight: .semibold))
                    .foregroundStyle(PGTheme.ink)
                Text(PGI18n.t("register_local_acp_agent_commands_id_is_generated_at_creat"))
                    .font(.system(size: 12))
                    .foregroundStyle(PGTheme.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            Button {
                model.openInvokeDraft()
            } label: {
                Label(PGI18n.t("test_call"), systemImage: "paperplane")
            }
            .buttonStyle(PGSoftButtonStyle())
            .disabled(model.agents.isEmpty || model.fatalBanner != nil)

            Button {
                editor = AgentEditorState.creating()
            } label: {
                Label(PGI18n.t("add_agent"), systemImage: "plus")
            }
            .buttonStyle(PGPrimaryButtonStyle())
            .disabled(model.fatalBanner != nil)
        }
    }

    private var statsRow: some View {
        let activeAgents = sortedAgents.filter { model.hasActiveInvocation(agentID: $0.id) }.count
        let httpCount = sortedAgents.filter { model.observedInfo(for: $0.id)?.supportsHTTPMCP == true }.count
        return LazyVGrid(columns: [GridItem(.adaptive(minimum: 170), spacing: 10)], spacing: 10) {
            PGStatTile(
                title: PGI18n.t("registered_agents"),
                value: "\(sortedAgents.count)",
                subtitle: PGI18n.t("number_of_items_in_agents_json"),
                icon: "cpu",
                tint: PGTheme.accent
            )
            PGStatTile(
                title: PGI18n.t("enabled"),
                value: "\(sortedAgents.filter(\.enabled).count)",
                subtitle: PGI18n.t("included_in_polygate_list_agents_and_prechecks"),
                icon: "checkmark.circle.fill",
                tint: PGTheme.success
            )
            PGStatTile(
                title: PGI18n.t("active_agents"),
                value: "\(activeAgents)",
                subtitle: PGI18n.t("command_editing_and_deletion_are_locked_during_active_call"),
                icon: "waveform.path.ecg",
                tint: PGTheme.violet
            )
            PGStatTile(
                title: PGI18n.t("http_mcp_injection"),
                value: "\(httpCount)",
                subtitle: PGI18n.t("observed_can_spawn_nested_subcalls"),
                icon: "point.3.connected.trianglepath.dotted",
                tint: PGTheme.cyan
            )
        }
    }

    private var toolbar: some View {
        HStack(spacing: 10) {
            PGSearchField(placeholder: PGI18n.t("search_name_command_uuid"), text: $search)
                .frame(maxWidth: 340)
            PGFilterChips(
                options: AgentFilter.allCases.map { ($0, $0.title) },
                selection: $filter
            )
            Spacer(minLength: 4)
            Text(PGI18n.t("sort_by_name"))
                .font(.system(size: 11))
                .foregroundStyle(PGTheme.faint)
                .lineLimit(1)
                .fixedSize()
        }
    }

    /// 列表区域：区分无 Agent、筛选无结果与正常列表三种状态，并绑定 Agent 编辑 sheet。
    @ViewBuilder
    private var content: some View {
        if sortedAgents.isEmpty {
            VStack(spacing: 9) {
                ZStack {
                    Circle().fill(PGTheme.neutralSoft).frame(width: 44, height: 44)
                    Image(systemName: "cpu")
                        .font(.system(size: 18, weight: .medium))
                        .foregroundStyle(PGTheme.faint)
                }
                Text(PGI18n.t("no_agents_registered_yet"))
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(PGTheme.softCaption)
                Text(PGI18n.t("click_add_agent_to_register_a_local_acp_agent_launch_comma"))
                    .font(.system(size: 12))
                    .foregroundStyle(PGTheme.muted)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 44)
            .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(PGTheme.metaBackground))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(PGTheme.border, lineWidth: 1))
            .transition(.opacity)
        } else if filteredAgents.isEmpty {
            VStack(spacing: 9) {
                Image(systemName: "line.3.horizontal.decrease.circle")
                    .font(.system(size: 22, weight: .medium))
                    .foregroundStyle(PGTheme.faint)
                Text(PGI18n.t("no_matching_agents"))
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(PGTheme.softCaption)
                Text(PGI18n.t("adjust_the_search_keyword_or_filters"))
                    .font(.system(size: 12))
                    .foregroundStyle(PGTheme.muted)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 34)
            .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(PGTheme.metaBackground))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(PGTheme.border, lineWidth: 1))
            .transition(.opacity)
        } else {
            LazyVStack(spacing: 9) {
                ForEach(filteredAgents, id: \.id) { agent in
                    AgentCardView(
                        model: model,
                        agent: agent,
                        accent: accentColor(agentID: agent.id)
                    ) {
                        editor = AgentEditorState(editing: agent)
                    }
                    .transition(.opacity.combined(with: .move(edge: .top)))
                }
            }
            .animation(PGMotion.standard, value: filteredAgents.map(\.id))
        }
    }

    /// 按 Agent id 的稳定哈希在固定主题色板中选取强调色；筛选/搜索不会改变颜色。
    private func accentColor(agentID: String) -> Color {
        let palette: [Color] = [PGTheme.accent, PGTheme.cyan, PGTheme.success, PGTheme.violet, PGTheme.waiting, PGTheme.danger]
        var hash: UInt64 = 14_695_981_039_346_656_037
        for byte in agentID.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 1_099_511_628_211
        }
        return palette[Int(hash % UInt64(palette.count))]
    }
}
