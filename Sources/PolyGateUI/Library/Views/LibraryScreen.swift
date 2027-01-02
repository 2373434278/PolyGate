import SwiftUI
import PolyGateCore
import PolyGateDomain

// MARK: - 动作回调（由 AppModel / RootView 注入）

/// 资源库页面动作回调集合，由 AppModel / RootView 注入，页面内所有写操作都经此转发。
public struct LibraryActions {
    /// 安装 / 接入资源（ACP 登记、MCP 接入或触发源码构建）。
    public var install: (LibraryItem) -> Void
    /// 卸载 / 移除已接入的资源。
    public var uninstall: (LibraryItem) -> Void
    /// 联网同步资源索引并重新探测本机 Agent。
    public var sync: () -> Void
    /// 对已接入的 ACP Agent 发起一次调用（通常打开调用页）。
    public var invoke: (LibraryItem) -> Void
    /// 复制安装命令 / MCP 配置 / 官方链接（由父层根据条目决定文案）。
    public var copy: (LibraryItem) -> Void
    /// 关闭详情侧边表单浮层。
    public var closeSheet: () -> Void
    /// 用系统默认浏览器打开指定 URL。
    public var openLink: (String) -> Void

    /// 创建动作回调；所有回调默认都是空操作（便于预览与测试）。
    public init(
        install: @escaping (LibraryItem) -> Void = { _ in },
        uninstall: @escaping (LibraryItem) -> Void = { _ in },
        sync: @escaping () -> Void = {},
        invoke: @escaping (LibraryItem) -> Void = { _ in },
        copy: @escaping (LibraryItem) -> Void = { _ in },
        closeSheet: @escaping () -> Void = {},
        openLink: @escaping (String) -> Void = { _ in }
    ) {
        self.install = install
        self.uninstall = uninstall
        self.sync = sync
        self.invoke = invoke
        self.copy = copy
        self.closeSheet = closeSheet
        self.openLink = openLink
    }
}

// MARK: - 页面

/// 联网资源库页面（对应原型 `#page-library`）：推荐位、搜索与分类筛选、卡片网格，以及详情侧边表单浮层。
public struct LibraryScreen: View {
    /// 资源库界面状态（筛选、表单选中、构建与探测进度）。
    @Bindable var store: LibraryStore
    /// 当前 Agents 登记列表，用于判定 ACP 资源是否已接入。
    let agents: [AgentConfig]
    /// 由父层注入的动作回调。
    let actions: LibraryActions
    /// 托管运行时与插件市场控制器；未注入时插件市场显示不可用提示。
    let runtimeController: PluginRuntimeController?

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// 创建资源库页面。
    /// - Parameters:
    ///   - store: 资源库状态容器。
    ///   - agents: 当前 Agents 登记列表。
    ///   - actions: 安装 / 同步 / 复制等动作回调。
    ///   - runtimeController: 托管运行时与插件市场控制器。
    public init(
        store: LibraryStore,
        agents: [AgentConfig],
        actions: LibraryActions,
        runtimeController: PluginRuntimeController? = nil
    ) {
        self.store = store
        self.agents = agents
        self.actions = actions
        self.runtimeController = runtimeController
    }

    public var body: some View {
        let managedIDs = coveredLibraryItemIDs
        let sheetItem = store.sheetItem.flatMap { managedIDs.contains($0.id) ? nil : $0 }
        return ZStack(alignment: .trailing) {
            page(managedIDs: managedIDs)
                .allowsHitTesting(sheetItem == nil)
                .disabled(sheetItem != nil)
                .accessibilityHidden(sheetItem != nil)

            if let item = sheetItem {
                LibrarySheetView(
                    item: item,
                    store: store,
                    agents: agents,
                    actions: actions,
                    reduceMotion: reduceMotion
                )
                .zIndex(2)
                .transition(reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 0.96, anchor: .trailing)))
            }
        }
        .animation(reduceMotion ? nil : .snappy(duration: 0.24), value: store.sheetItemID)
        .background(PGTheme.canvas)
        .task {
            await store.detectSystemAgents(force: false)
        }
        .onChange(of: managedIDs) { _, covered in
            if let selectedID = store.sheetItemID, covered.contains(selectedID) {
                actions.closeSheet()
            }
        }
    }

    // MARK: 页面骨架

    private func page(managedIDs: Set<String>) -> some View {
        let counts = adjustedCounts(managedIDs: managedIDs)
        let items = store.category == .plugins
            ? []
            : store.filteredItems(agents: agents, excluding: managedIDs)
        return ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                header
                hero(managedIDs: managedIDs)
                toolbar(counts: counts, managedIDs: managedIDs)
                results(items: items, counts: counts)
            }
            .padding(.horizontal, 24)
            .padding(.top, 22)
            .padding(.bottom, 24)
            .frame(maxWidth: 1060, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .center)
        }
        .background(PGTheme.canvas)
    }

    private var header: some View {
        HStack(alignment: .bottom, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Image(systemName: "network")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(PGTheme.accent)
                    Text(PGI18n.t("official_registries_live_sync"))
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(PGTheme.muted)
                }
                Text(PGI18n.t("resource_library"))
                    .font(.system(size: 21, weight: .semibold))
                    .foregroundStyle(PGTheme.ink)
                Text(PGI18n.t("pick_capabilities_from_the_acp_registry_mcp_registry_and_o"))
                    .font(.system(size: 12))
                    .foregroundStyle(PGTheme.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            syncButton
        }
    }

    /// 同步索引按钮：同步或本机探测进行中时禁用并显示转圈。
    private var syncButton: some View {
        let busy = store.syncing || store.isDetectingSystemAgents
        return Button(action: actions.sync) {
            HStack(spacing: 5) {
                if busy {
                    ProgressView()
                        .controlSize(.small)
                        .scaleEffect(0.6)
                        .frame(width: 12, height: 12)
                } else {
                    Image(systemName: "arrow.triangle.2.circlepath")
                        .font(.system(size: 11.5, weight: .semibold))
                }
                Text(busy ? PGI18n.t("syncing") : PGI18n.t("sync_index"))
            }
        }
        .buttonStyle(PGSoftButtonStyle())
        .disabled(busy)
        .help(PGI18n.t("fetch_latest_versions_online_and_recheck_local_agents"))
    }

    // MARK: 推荐位

    private func hero(managedIDs: Set<String>) -> some View {
        HStack(alignment: .center, spacing: 24) {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 6) {
                    Image(systemName: "sparkles")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Color(red: 116 / 255, green: 185 / 255, blue: 1))
                    Text(PGI18n.t("recommended"))
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Color(red: 116 / 255, green: 185 / 255, blue: 1))
                }
                Text(PGI18n.t("add_a_new_teammate_to_your_local_gateway_or_connect_the_t"))
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(Color(red: 245 / 255, green: 245 / 255, blue: 247 / 255))
                    .lineSpacing(3)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 8)
                    .padding(.bottom, 8)
                Text(PGI18n.t("8_acp_agents_can_be_registered_as_agents_directly_8_mcp_se"))
                    .font(.system(size: 12))
                    .foregroundStyle(Color.white.opacity(0.68))
                    .lineSpacing(3)
                    .fixedSize(horizontal: false, vertical: true)
                heroMeta
                    .padding(.top, 12)
            }
            Spacer(minLength: 0)
            VStack(alignment: .leading, spacing: 7) {
                Text(PGI18n.t("start_with_these_three"))
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(Color.white.opacity(0.48))
                    .padding(.leading, 2)
                ForEach(store.heroPicks.filter { !managedIDs.contains($0.id) }) { item in
                    HeroPickButton(
                        item: item,
                        installed: store.isInstalled(item, agents: agents)
                    ) {
                        store.selectSheet(item.id)
                    }
                }
            }
            .frame(maxWidth: 360)
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 22)
        .background(heroBackground)
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(Color.white.opacity(0.08), lineWidth: 1)
        )
    }

    private var heroBackground: some View {
        ZStack {
            LinearGradient(
                colors: [
                    Color(red: 38 / 255, green: 39 / 255, blue: 45 / 255),
                    Color(red: 28 / 255, green: 28 / 255, blue: 30 / 255),
                    Color(red: 16 / 255, green: 17 / 255, blue: 20 / 255)
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            RadialGradient(
                colors: [Color(red: 10 / 255, green: 132 / 255, blue: 255 / 255).opacity(0.40), .clear],
                center: .topTrailing,
                startRadius: 10,
                endRadius: 420
            )
            RadialGradient(
                colors: [Color(red: 88 / 255, green: 86 / 255, blue: 214 / 255).opacity(0.26), .clear],
                center: .bottomLeading,
                startRadius: 10,
                endRadius: 360
            )
        }
    }

    private var heroMeta: some View {
        HStack(spacing: 8) {
            Text("ACP Registry")
            heroSeparator
            Text("MCP Registry")
            heroSeparator
            Text(PGI18n.t("official_docs"))
            if store.lastSyncAt != nil {
                heroSeparator
                // 定时刷新「刚刚 / 时间」文案；仅依赖 store 的观测状态会在 60 秒窗口结束后停留在旧文案。
                TimelineView(.periodic(from: .now, by: 30)) { _ in
                    HStack(spacing: 4) {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(Color(red: 143 / 255, green: 224 / 255, blue: 166 / 255))
                        Text(PGI18n.t("synced_online") + store.lastSync)
                            .foregroundStyle(Color(red: 143 / 255, green: 224 / 255, blue: 166 / 255))
                    }
                }
            }
        }
        .font(.system(size: 10.5, weight: .medium))
        .foregroundStyle(Color.white.opacity(0.50))
        .lineLimit(1)
    }

    private var heroSeparator: some View {
        Circle()
            .fill(Color.white.opacity(0.32))
            .frame(width: 3, height: 3)
    }

    // MARK: 工具栏

    private func toolbar(counts: LibraryCounts, managedIDs: Set<String>) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                PGSearchField(placeholder: PGI18n.t("search_agents_mcp_services_capabilities_or_maintainers"), text: $store.query)
                    .frame(minWidth: 220, maxWidth: 340)
                LibraryCategoryChips(store: store, counts: counts)
                    .fixedSize()
                Spacer(minLength: 4)
                Text(PGI18n.t("recommended_order"))
                    .font(.system(size: 11))
                    .foregroundStyle(PGTheme.faint)
                    .lineLimit(1)
                    .fixedSize()
            }
            systemDetectionSummary(managedIDs: managedIDs)
        }
    }

    /// 本机 ACP Agent 安装探测结果摘要；探测完成后淡入显示。
    @ViewBuilder
    private func systemDetectionSummary(managedIDs: Set<String>) -> some View {
        let visibleCatalog = store.catalog.filter { !managedIDs.contains($0.id) }
        let acpTotal = visibleCatalog.filter { $0.kind == .acp }.count
        HStack(spacing: 5) {
            Image(systemName: "desktopcomputer")
                .font(.system(size: 10.5, weight: .semibold))
            if store.isDetectingSystemAgents {
                Text(PGI18n.t("checking_system_agents"))
            } else if let detectedAt = store.lastSystemDetection {
                Text(PGI18n.pick(
                    "本机检测：已安装 \(visibleCatalog.filter { store.systemInstallation(for: $0)?.isSystemInstalled == true }.count)/\(acpTotal) 个 ACP Agent",
                    "System check: \(visibleCatalog.filter { store.systemInstallation(for: $0)?.isSystemInstalled == true }.count)/\(acpTotal) ACP agents installed"
                ))
                Text("·")
                    .foregroundStyle(PGTheme.faint)
                Text(detectedAt.formatted(date: .omitted, time: .shortened))
            } else {
                Text(PGI18n.t("system_agents_not_detected_yet"))
            }
            Spacer(minLength: 0)
        }
        .font(.system(size: 10.5, weight: .medium))
        .foregroundStyle(PGTheme.muted)
        .padding(.horizontal, 2)
        .padding(.top, 1)
        .animation(reduceMotion ? nil : PGMotion.quick, value: store.isDetectingSystemAgents)
        .animation(reduceMotion ? nil : PGMotion.quick, value: store.lastSystemDetection)
    }

    // MARK: 结果

    /// 由市场插件覆盖的旧 ACP 目录条目：插件 id 与条目 id 相同，或其 npm 分发包出现在安装命令中。
    private var coveredLibraryItemIDs: Set<String> {
        guard let runtimeController else { return [] }
        let plugins = runtimeController.marketplacePlugins
        guard !plugins.isEmpty else { return [] }
        var ids = Set(plugins.map(\.id))
        let packageSet = Set(plugins.map(\.distribution.package).filter { !$0.isEmpty })
        for item in store.catalog where item.kind == .acp {
            guard let command = item.installCommand, !command.isEmpty else { continue }
            let tokens = command.split(whereSeparator: { $0.isWhitespace }).map(Self.packageToken)
            if !packageSet.isDisjoint(with: tokens) {
                ids.insert(item.id)
            }
        }
        return ids
    }

    /// 从安装命令 token 中剥离 `@version` 后缀，得到完整 npm 包名（含 scoped 前缀 `@`）。
    private static func packageToken(_ token: Substring) -> String {
        let text = String(token)
        if text.hasPrefix("@") {
            let rest = text.dropFirst()
            if let at = rest.firstIndex(of: "@") {
                return String(text[..<at])
            }
            return text
        }
        if let at = text.firstIndex(of: "@") {
            return String(text[..<at])
        }
        return text
    }

    /// 按被插件覆盖的条目重算 ACP/总数/已接入计数，并合并市场插件数量。
    private func adjustedCounts(managedIDs: Set<String>) -> LibraryCounts {
        var counts = store.counts(agents: agents, excluding: managedIDs)
        counts.plugins = runtimeController?.marketplacePlugins.count ?? 0
        return counts
    }

    @ViewBuilder
    private func results(items: [LibraryItem], counts: LibraryCounts) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            if store.category == .plugins {
                if let runtimeController {
                    PluginMarketView(controller: runtimeController, query: store.query)
                } else {
                    pluginMarketUnavailable
                }
            } else {
                resultSummary(items: items, counts: counts)
                    .font(.system(size: 11.5))
                    .foregroundStyle(PGTheme.muted)
                    .padding(.horizontal, 2)
                    .padding(.bottom, 0.5)

                if items.isEmpty {
                    emptyState
                        .transition(.opacity)
                } else {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 250), spacing: 12)], spacing: 12) {
                        ForEach(items) { item in
                            LibraryCardView(
                                item: item,
                                installed: store.isInstalled(item, agents: agents),
                                systemInstallation: store.systemInstallation(for: item),
                                sourceBuildPhase: store.sourceBuildPhase(for: item),
                                isDetecting: store.isDetectingSystemAgents,
                                onOpen: {
                                    store.selectSheet(item.id)
                                },
                                onInstall: {
                                    actions.install(item)
                                },
                                onCopy: {
                                    actions.copy(item)
                                }
                            )
                            .transition(reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 0.98)))
                        }
                    }
                    .animation(reduceMotion ? nil : PGMotion.standard, value: items.map(\.id))
                }
            }
        }
    }

    private var pluginMarketUnavailable: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(PGI18n.source("plugin_market_empty_title"))
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(PGTheme.ink)
            Text(PGI18n.source("plugin_market_unavailable_desc"))
                .font(.system(size: 11.5))
                .foregroundStyle(PGTheme.muted)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(18)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous).fill(PGTheme.neutralSoft)
        )
    }

    /// 结果计数摘要：无筛选时展示总数与已接入数，有筛选时展示命中数及当前关键词 / 分类。
    private func resultSummary(items: [LibraryItem], counts: LibraryCounts) -> Text {
        let q = store.query.trimmingCharacters(in: .whitespacesAndNewlines)
        let dot = Text(" · ").foregroundColor(PGTheme.faint)
        if store.category == .all && q.isEmpty {
            return Text(PGI18n.pick("共 ", "Total "))
                + Text("\(counts.total)").bold().foregroundColor(PGTheme.ink)
                + Text(PGI18n.pick(" 项资源", " items"))
                + dot
                + Text(PGI18n.pick("其中已接入 ", "installed "))
                + Text("\(counts.installed)").bold().foregroundColor(PGTheme.ink)
                + Text(PGI18n.pick(" 项", ""))
        }
        var summary = Text(PGI18n.pick("找到 ", "Found "))
            + Text("\(items.count)").bold().foregroundColor(PGTheme.ink)
            + Text(PGI18n.pick(" 项资源", " items"))
        if !q.isEmpty {
            summary = summary + dot
                + Text(PGI18n.pick("关键词「", "query “"))
                + Text(q).foregroundColor(PGTheme.ink)
                + Text(PGI18n.pick("」", "”"))
        }
        if store.category != .all {
            summary = summary + dot
                + Text(PGI18n.pick("分类「", "category “"))
                + Text(store.category.label)
                + Text(PGI18n.pick("」", "”"))
        }
        summary = summary + dot
            + Text(PGI18n.pick("共 ", "total "))
            + Text("\(counts.total)")
            + Text(PGI18n.pick(" 项", " items"))
        return summary
    }

    private var emptyState: some View {
        let q = store.query.trimmingCharacters(in: .whitespacesAndNewlines)
        let hint: String = q.isEmpty
            ? PGI18n.t("no_resources_in_this_category_yet_switch_to_all_or_search")
            : PGI18n.pick(
                "没有找到与「\(q)」匹配的资源；试试更换关键词，或清除当前筛选。",
                "No resources match “\(q)”. Try another keyword or clear the current filters."
            )
        return VStack(spacing: 6) {
            ZStack {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(PGTheme.surface)
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(PGTheme.muted)
            }
            .frame(width: 40, height: 40)
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(PGTheme.border, lineWidth: 1))
            .shadow(color: Color.black.opacity(0.05), radius: 4, x: 0, y: 1)
            .padding(.bottom, 4)

            Text(PGI18n.t("no_matching_resources"))
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(PGTheme.ink)
            Text(hint)
                .font(.system(size: 12))
                .foregroundStyle(PGTheme.muted)
                .multilineTextAlignment(.center)
                .lineSpacing(2)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: 430)
            Button {
                withAnimation(reduceMotion ? nil : PGMotion.standard) {
                    store.clearFilters()
                }
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "arrow.triangle.2.circlepath")
                        .font(.system(size: 10.5, weight: .semibold))
                    Text(PGI18n.t("clear_search_filters"))
                }
            }
            .buttonStyle(PGSoftButtonStyle(compact: true))
            .padding(.top, 6)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 44)
        .padding(.horizontal, 24)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(PGTheme.metaBackground)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(PGTheme.borderStrong, style: StrokeStyle(lineWidth: 1, dash: [5, 4]))
        )
    }
}
