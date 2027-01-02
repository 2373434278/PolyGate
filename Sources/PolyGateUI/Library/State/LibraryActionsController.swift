import Foundation
import AppKit
import PolyGateCore
import PolyGateDomain

/// 资源库安装接入流程的编排与状态：持有安装中集合、联网同步任务，并把 Agent 登记/提示/打开调用等宿主能力注入为闭包。
/// 宿主（AppModel）只负责对外暴露 `actions`，不再承载资源库业务逻辑。
@MainActor
final class LibraryActionsController {
    /// 联网资源库状态（搜索、分类、详情表、MCP 接入清单）。
    private let libraryStore: LibraryStore
    /// 读取宿主当前 Agent 列表。
    private let listAgents: () -> [AgentConfig]
    /// 新增 Agent 登记（失败抛出 `AgentEditError`）。
    private let addAgent: (String, String, [String], String?, String?) async throws -> AgentConfig
    /// 更新 Agent 登记（失败抛出 `AgentEditError`）。
    private let updateAgent: (AgentConfig) async throws -> Void
    /// 删除 Agent 登记（失败抛出 `AgentEditError`）。
    private let deleteAgent: (String) async throws -> Void
    /// 该 Agent 是否存在活动调用。
    private let hasActiveInvocation: (String) -> Bool
    /// 打开调用弹窗并预选指定 Agent。
    private let openInvokeDraft: (String) -> Void
    /// 显示 toast 提示。
    private let showToast: (String, ToastKind) -> Void

    /// 正在执行接入流程的资源库条目 id，防止双击或探测回调并发重复登记 Agent。
    private var installInFlight: Set<String> = []
    /// 资源库联网同步任务。
    private var syncTask: Task<Void, Never>?
    /// 同步任务代次：每轮同步自增，用于让被取代的旧任务退出时不误清空新任务引用。
    private var syncGeneration: Int = 0

    /// 创建资源库动作控制器。
    init(
        libraryStore: LibraryStore,
        listAgents: @escaping () -> [AgentConfig],
        addAgent: @escaping (String, String, [String], String?, String?) async throws -> AgentConfig,
        updateAgent: @escaping (AgentConfig) async throws -> Void,
        deleteAgent: @escaping (String) async throws -> Void,
        hasActiveInvocation: @escaping (String) -> Bool,
        openInvokeDraft: @escaping (String) -> Void,
        showToast: @escaping (String, ToastKind) -> Void
    ) {
        self.libraryStore = libraryStore
        self.listAgents = listAgents
        self.addAgent = addAgent
        self.updateAgent = updateAgent
        self.deleteAgent = deleteAgent
        self.hasActiveInvocation = hasActiveInvocation
        self.openInvokeDraft = openInvokeDraft
        self.showToast = showToast
    }

    /// 取消进行中的联网同步任务并清空引用（运行时关闭/重装时调用）。
    func cancelSync() {
        syncTask?.cancel()
        syncTask = nil
    }

    /// 绑定给资源库视图的交互动作闭包集合（安装、卸载、同步、调用、复制等）。
    var actions: LibraryActions {
        LibraryActions(
            install: { [weak self] item in self?.installLibraryItem(item) },
            uninstall: { [weak self] item in self?.uninstallLibraryItem(item) },
            sync: { [weak self] in self?.syncLibraryIndex() },
            invoke: { [weak self] item in self?.invokeFromLibrary(item) },
            copy: { [weak self] item in self?.copyLibraryItem(item) },
            closeSheet: { [weak self] in self?.libraryStore.selectSheet(nil) },
            openLink: { [weak self] urlString in self?.openLibraryLink(urlString) }
        )
    }

    /// 安装/启用资源库条目：MCP 仅记录接入；ACP 优先复用已有登记，必要时探测本机或启动源码构建。
    private func installLibraryItem(_ item: LibraryItem) {
        guard item.kind != .doc else { return }
        if item.kind == .mcp {
            if !libraryStore.mcpInstalled.contains(item.id) {
                libraryStore.mcpInstalled.append(item.id)
            }
            showToast(PGI18n.t("已接入 MCP 服务「\(item.name)」"), .success)
            return
        }
        let agents = listAgents()
        if libraryStore.isInstalled(item, agents: agents) { return }
        guard !libraryStore.isBuildingSource(item) else { return }
        guard installInFlight.insert(item.id).inserted else { return }

        // 已有登记（seed 或 libraryId 命中）：直接启用；旧登记缺少命令时用检测到的可执行文件补齐。
        if let existing = libraryStore.installedAgents(for: item, agents: agents).first {
            if !existing.command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                var updated = existing
                updated.enabled = true
                enableLibraryAgent(updated, item: item, existingName: existing.name, installItemID: item.id)
                return
            }
            if item.sourceBuildSpec != nil {
                installSourceBuiltLibraryItemIfAvailable(item, existing: existing)
                return
            }
            guard let installation = libraryStore.systemInstallation(for: item) else {
                redetectThenRetryInstall(item)
                return
            }
            guard installation.isSystemInstalled, let adapter = installation.adapter else {
                installInFlight.remove(item.id)
                copyLibraryItem(item)
                return
            }
            var updated = existing
            updated.command = adapter.path
            updated.arguments = item.systemLaunchArguments
            updated.enabled = true
            enableLibraryAgent(updated, item: item, existingName: existing.name, installItemID: item.id)
            return
        }

        // 新登记前必须拿到本机探测结果；尚未探测过时先探测再继续。
        guard let installation = libraryStore.systemInstallation(for: item) else {
            redetectThenRetryInstall(item)
            return
        }
        if item.sourceBuildSpec != nil {
            installSourceBuiltLibraryItemIfAvailable(item, existing: nil, installation: installation)
            return
        }
        // 未检测到 ACP 适配器（含只检测到 CLI 的情况）：不登记无效 Agent，改为复制安装命令。
        guard installation.isSystemInstalled, let adapter = installation.adapter else {
            installInFlight.remove(item.id)
            copyLibraryItem(item)
            return
        }
        let name = item.agentName ?? item.name
        Task { [weak self] in
            guard let self else { return }
            defer { self.installInFlight.remove(item.id) }
            do {
                _ = try await self.addAgent(name, adapter.path, item.systemLaunchArguments, item.agentIcon, item.id)
                self.showToast(PGI18n.t("已接入「\(item.name)」并登记到 Agents"), .success)
            } catch {
                self.showToast(SensitiveText.errorDescription(error), .error)
            }
        }
    }

    /// 尚未取得本机探测结果时的统一重试路径：强制探测一次，清理 in-flight 标记后按探测结果重试接入。
    private func redetectThenRetryInstall(_ item: LibraryItem) {
        Task { [weak self] in
            guard let self else { return }
            await self.libraryStore.detectSystemAgents(force: true)
            self.installInFlight.remove(item.id)
            guard self.libraryStore.systemInstallation(for: item) != nil else { return }
            self.installLibraryItem(item)
        }
    }

    /// 启用已有 Agent 登记并提示结果；失败时以错误 toast 呈现。
    private func enableLibraryAgent(
        _ updated: AgentConfig,
        item: LibraryItem,
        existingName: String,
        installItemID: String? = nil
    ) {
        Task { [weak self] in
            guard let self else { return }
            defer { if let installItemID { self.installInFlight.remove(installItemID) } }
            do {
                try await self.updateAgent(updated)
                self.showToast(PGI18n.t("已接入「\(item.name)」：Agents 中的「\(existingName)」已启用"), .success)
            } catch {
                self.showToast(SensitiveText.errorDescription(error), .error)
            }
        }
    }

    /// 源码构建资源：已有可用产物就登记/启用；否则在后台启动构建并自动接入。
    private func installSourceBuiltLibraryItemIfAvailable(
        _ item: LibraryItem,
        existing: AgentConfig?,
        installation: SystemAgentInstallation? = nil
    ) {
        guard let resolved = installation ?? libraryStore.systemInstallation(for: item) else {
            redetectThenRetryInstall(item)
            return
        }
        guard resolved.isSystemInstalled,
              let adapter = resolved.adapter,
              let runtime = resolved.cli else {
            startSourceBuild(for: item)
            return
        }
        let binaries = SourceBuildInstalledBinaries(
            itemID: item.id,
            adapterPath: adapter.path,
            runtimePath: runtime.path,
            launchArguments: item.runtimeLaunchArguments(runtimePath: runtime.path)
        )
        if let existing {
            var updated = existing
            updated.command = binaries.adapterPath
            updated.arguments = binaries.launchArguments
            updated.enabled = true
            enableLibraryAgent(updated, item: item, existingName: existing.name, installItemID: item.id)
            return
        }
        Task { [weak self] in
            guard let self else { return }
            defer { self.installInFlight.remove(item.id) }
            await self.registerSourceBuiltAgent(item: item, binaries: binaries, isRebuild: false)
        }
    }

    /// 后台构建并安装源码资源，成功后自动登记或更新 Agent。
    private func startSourceBuild(for item: LibraryItem) {
        Task { [weak self] in
            guard let self else { return }
            defer { self.installInFlight.remove(item.id) }
            guard let result = await self.libraryStore.buildAndInstallSource(item) else { return }
            switch result {
            case .success(let binaries):
                await self.registerSourceBuiltAgent(item: item, binaries: binaries, isRebuild: true)
            case .failure(let failure):
                self.showToast(failure.message, .error)
            }
        }
    }

    /// 将源码构建产物登记为 Agent，或更新已有登记的启动命令并启用。
    private func registerSourceBuiltAgent(
        item: LibraryItem,
        binaries: SourceBuildInstalledBinaries,
        isRebuild: Bool
    ) async {
        if let existing = libraryStore.installedAgents(for: item, agents: listAgents()).first {
            var updated = existing
            updated.command = binaries.adapterPath
            updated.arguments = binaries.launchArguments
            updated.enabled = true
            do {
                try await updateAgent(updated)
                showToast(
                    isRebuild
                        ? PGI18n.pick("已构建并接入「\(item.name)」", "Built and connected \(item.name)")
                        : PGI18n.t("已接入「\(item.name)」：Agents 中的「\(existing.name)」已启用"),
                    .success
                )
            } catch {
                showToast(SensitiveText.errorDescription(error), .error)
            }
            return
        }
        do {
            _ = try await addAgent(item.agentName ?? item.name, binaries.adapterPath, binaries.launchArguments, item.agentIcon, item.id)
            showToast(
                isRebuild
                    ? PGI18n.pick("已构建并接入「\(item.name)」", "Built and connected \(item.name)")
                    : PGI18n.t("已接入「\(item.name)」并登记到 Agents"),
                .success
            )
        } catch {
            showToast(SensitiveText.errorDescription(error), .error)
        }
    }

    /// 卸载资源库接入：MCP 直接移除记录；有活动调用的 Agent 拒绝操作；seed 登记改为停用，其余删除。
    private func uninstallLibraryItem(_ item: LibraryItem) {
        guard item.kind != .doc else { return }
        if item.kind == .mcp {
            let before = libraryStore.mcpInstalled.count
            libraryStore.mcpInstalled.removeAll { $0 == item.id }
            showToast(
                before != libraryStore.mcpInstalled.count ? PGI18n.t("已移除 MCP 服务「\(item.name)」的接入") : PGI18n.t("「\(item.name)」尚未接入"),
                .info
            )
            return
        }
        if installInFlight.contains(item.id) || libraryStore.isBuildingSource(item) {
            showToast(
                PGI18n.pick(
                    "「\(item.name)」正在接入，请等待完成后再移除",
                    "\(item.name) is still being connected. Wait for it to finish before removing it."
                ),
                .info
            )
            return
        }
        guard let agent = libraryStore.installedAgents(for: item, agents: listAgents()).first else {
            showToast(PGI18n.pick("「\(item.name)」尚未接入", "\(item.name) is not connected yet"), .info)
            return
        }
        if hasActiveInvocation(agent.id) {
            showToast(PGI18n.t("「\(agent.name)」存在活动调用，暂不能移除接入"), .error)
            return
        }
        installInFlight.insert(item.id)
        if item.seedAgentId != nil, agent.id == item.seedAgentId {
            var updated = agent
            updated.enabled = false
            Task { [weak self] in
                guard let self else { return }
                defer { self.installInFlight.remove(item.id) }
                do {
                    try await self.updateAgent(updated)
                    self.showToast(PGI18n.t("已移除「\(item.name)」接入：Agents 中的「\(agent.name)」已停用"), .info)
                } catch {
                    self.showToast(SensitiveText.errorDescription(error), .error)
                }
            }
            return
        }
        Task { [weak self] in
            guard let self else { return }
            defer { self.installInFlight.remove(item.id) }
            do {
                try await self.deleteAgent(agent.id)
                self.showToast(PGI18n.t("已移除「\(item.name)」接入"), .info)
            } catch {
                self.showToast(SensitiveText.errorDescription(error), .error)
            }
        }
    }

    /// 取消旧的联网同步任务并在后台启动新的同步，等待旧任务退出后再开始抓取（避免并发守卫误吞新一轮），完成后提示结果。
    private func syncLibraryIndex() {
        syncGeneration &+= 1
        let generation = syncGeneration
        let previous = syncTask
        previous?.cancel()
        syncTask = Task { [weak self] in
            _ = await previous?.value
            guard let self else { return }
            defer {
                if self.syncGeneration == generation { self.syncTask = nil }
            }
            guard !Task.isCancelled else { return }
            guard let outcome = await self.libraryStore.syncOnlineIndex() else { return }
            guard !Task.isCancelled else { return }
            self.announceLibrarySync(outcome)
        }
    }

    /// 按联网同步结果给出成功 / 部分失败 / 全部失败提示。
    private func announceLibrarySync(_ outcome: LibraryOnlineSyncOutcome) {
        let total = libraryStore.catalog.count
        let updated = outcome.updatedCount
        let failed = outcome.failedCount
        if failed == 0 {
            if updated > 0 {
                showToast(
                    PGI18n.pick(
                        "联网同步完成：已更新 \(updated) 项资源（共 \(total) 项）",
                        "Online sync complete: updated \(updated) of \(total) resources"
                    ),
                    .success
                )
            } else {
                showToast(
                    PGI18n.pick(
                        "索引已是最新 · 共 \(total) 项资源",
                        "Index is up to date · \(total) resources"
                    ),
                    .success
                )
            }
        } else if updated > 0 {
            showToast(
                PGI18n.pick(
                    "联网同步完成：已更新 \(updated) 项资源，\(failed) 项获取失败",
                    "Online sync complete: updated \(updated) resources, \(failed) failed to fetch"
                ),
                .warning
            )
        } else {
            showToast(
                PGI18n.pick(
                    "联网同步失败：\(failed) 项无法获取最新版本，已保留当前索引",
                    "Online sync failed: could not fetch latest versions for \(failed) resources; kept current index"
                ),
                .warning
            )
        }
    }

    /// 用资源库中已启用的 Agent 打开调用弹窗并关闭资源库详情。
    private func invokeFromLibrary(_ item: LibraryItem) {
        guard let agent = libraryStore.installedAgents(for: item, agents: listAgents()).first(where: \.enabled) else {
            showToast(PGI18n.t("install_and_enable_this_agent_first"), .warning)
            return
        }
        libraryStore.selectSheet(nil)
        openInvokeDraft(agent.id)
    }

    /// 按条目类型复制安装命令、MCP 配置或官方链接到剪贴板并提示。
    private func copyLibraryItem(_ item: LibraryItem) {
        switch item.kind {
        case .acp:
            guard let command = item.installCommand, !command.isEmpty else { return }
            copyToPasteboard(command)
            showToast(PGI18n.t("install_command_copied_run_in_terminal_then_sync"), .success)
        case .mcp:
            guard let config = item.mcpConfigJSON, !config.isEmpty else { return }
            copyToPasteboard(config)
            showToast(PGI18n.t("copied_mcp_config"), .success)
        case .doc:
            if let link = item.link {
                copyToPasteboard(link)
                showToast(PGI18n.t("copied_official_link"), .success)
            }
        }
    }

    /// 仅允许 http/https 链接在系统浏览器中打开。
    private func openLibraryLink(_ link: String) {
        guard let url = URL(string: link),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else { return }
        NSWorkspace.shared.open(url)
    }
}
