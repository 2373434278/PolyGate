import Foundation
import Observation
import PolyGateCore
import PolyGateDomain

/// 插件市场状态与动作：安装、更新、卸载、刷新索引与 Agent 绑定编排。
extension PluginRuntimeController {
    /// 当前可用插件目录（内置清单与已验签市场索引合并）。
    public var marketplacePlugins: [PluginManifest] {
        snapshot.marketplacePlugins
    }

    /// 市场索引是否来自过期缓存。
    public var isMarketplaceStale: Bool {
        snapshot.marketplaceIsStale
    }

    /// 最近一次市场刷新错误文本。
    public var marketplaceErrorText: String? {
        snapshot.marketplaceError.map { pluginErrorDescription($0) }
    }

    /// 插件状态文件全局错误文本。
    public var pluginStateErrorText: String? {
        snapshot.pluginStateError.map { pluginErrorDescription($0) }
    }

    /// 最近一次市场验签时间。
    public var marketplaceVerifiedAt: Date? {
        snapshot.marketplaceVerifiedAt
    }

    /// 是否存在运行时操作或插件操作正在进行。
    public var isBusy: Bool {
        if isWorking { return true }
        return snapshot.pluginStatuses.values.contains { Self.isWorking($0) }
    }

    /// 当前托管 Bun 版本；未就绪时为 nil。
    public var currentRuntimeVersion: String? {
        if case let .ready(installation) = snapshot.runtimeStatus {
            return installation.version
        }
        return nil
    }

    /// 查找插件清单。
    public func pluginManifest(id: String) -> PluginManifest? {
        snapshot.marketplacePlugins.first { $0.id == id }
    }

    /// 指定插件的当前状态；目录中不存在时返回 nil。
    public func pluginStatus(for id: String) -> PluginStatus? {
        snapshot.pluginStatuses[id]
    }

    /// 插件错误的展示文本：稳定错误码 + 本地化消息，并在存在时附加结构化诊断。
    public func pluginErrorDescription(_ error: PluginManagementError) -> String {
        PluginFailureDescription.format(
            code: error.code.rawValue,
            message: error.message,
            diagnostic: error.diagnostic
        )
    }

    /// 指定插件最近一次操作错误文本。
    public func pluginErrorText(for id: String) -> String? {
        snapshot.pluginErrors[id].map { pluginErrorDescription($0) }
    }

    /// 指定插件当前阶段文本。
    public func pluginStageText(for id: String) -> String? {
        switch snapshot.pluginStatuses[id] {
        case let .installing(stage), let .updating(stage):
            return Self.localizedPluginStage(stage)
        default:
            return nil
        }
    }

    /// 指定插件状态摘要文本。
    public func pluginStatusText(for id: String) -> String {
        switch snapshot.pluginStatuses[id] {
        case let .installing(stage):
            return Self.localizedPluginStage(stage)
        case let .updating(stage):
            return Self.localizedPluginStage(stage)
        case .installed(_, let updateAvailable):
            return updateAvailable
                ? PGI18n.source("plugin_status_update_available")
                : PGI18n.source("plugin_status_installed")
        case .uninstalling:
            return PGI18n.source("plugin_status_uninstalling")
        case .broken:
            return PGI18n.source("plugin_status_broken")
        case .incompatible:
            return PGI18n.source("plugin_status_incompatible")
        case .notInstalled, .none:
            return PGI18n.source("plugin_status_not_installed")
        }
    }

    /// 指定插件是否处于安装/更新/卸载等瞬态。
    public func isPluginWorking(_ id: String) -> Bool {
        guard let status = snapshot.pluginStatuses[id] else { return false }
        return Self.isWorking(status)
    }

    /// 是否允许安装或修复插件。
    public func canInstallPlugin(_ manifest: PluginManifest) -> Bool {
        guard currentRuntimeVersion != nil, !isPluginWorking(manifest.id) else { return false }
        switch snapshot.pluginStatuses[manifest.id] {
        case .notInstalled, .broken, .none:
            return true
        case .installing, .installed, .updating, .uninstalling, .incompatible:
            return false
        }
    }

    /// 是否允许更新插件。
    public func canUpdatePlugin(_ id: String) -> Bool {
        guard currentRuntimeVersion != nil,
              case let .installed(_, updateAvailable) = snapshot.pluginStatuses[id] else { return false }
        return updateAvailable
    }

    /// 是否允许卸载插件。
    public func canUninstallPlugin(_ id: String) -> Bool {
        guard !isPluginWorking(id) else { return false }
        switch snapshot.pluginStatuses[id] {
        case .installed, .broken, .incompatible:
            return true
        default:
            return false
        }
    }

    /// 是否允许取消插件操作。
    public func canCancelPlugin(_ id: String) -> Bool {
        isPluginWorking(id)
    }

    /// 已绑定该插件的 Agent（优先启用中的）。
    public func boundAgent(for pluginID: String) -> AgentConfig? {
        guard let hooks = agentHooks else { return nil }
        let agents = hooks.listAgents()
        let bound = agents.filter {
            $0.pluginID == pluginID
                || ($0.libraryId == pluginID
                    && $0.command.hasPrefix(AgentConfig.pluginCommandSentinelPrefix))
        }
        return bound.first(where: \.enabled) ?? bound.first
    }

    /// 是否可以打开该插件绑定 Agent 的调用草稿。
    public func canOpenPluginAgent(_ pluginID: String) -> Bool {
        boundAgent(for: pluginID)?.enabled == true
    }

    /// 刷新远端插件市场索引并重新读取快照；刷新进行中时忽略重复触发。
    public func refreshCatalog() async {
        guard !isRefreshingCatalog else { return }
        isRefreshingCatalog = true
        defer { isRefreshingCatalog = false }
        let refreshed = await performPluginOperation {
            _ = try await service.refreshPluginCatalog()
            return true
        }
        if refreshed != nil {
            snapshot = await service.snapshot()
        }
    }

    /// 宿主是否提供了 Agent 绑定钩子。
    public var canRegisterAgent: Bool {
        agentHooks != nil
    }

    /// 为已安装插件登记或重新启用绑定 Agent；失败保留已安装状态。
    public func registerAgent(for manifest: PluginManifest) async {
        guard let hooks = agentHooks else {
            showToast(PGI18n.t("plugin_agent_binding_unavailable"), .warning)
            return
        }
        let registered = await performPluginOperation(
            { try await hooks.bindAgent(manifest) },
            mapError: { error in
                PGI18n.pick(
                    "登记 Agent 失败：\(SensitiveText.errorDescription(error))",
                    "Failed to register agent: \(SensitiveText.errorDescription(error))"
                )
            }
        )
        if registered != nil {
            snapshot = await service.snapshot()
        }
    }

    /// 安装或修复插件；成功后登记绑定 Agent。绑定失败不回收已安装插件，可单独重试。
    public func installPlugin(_ manifest: PluginManifest) async {
        guard canInstallPlugin(manifest) else { return }
        let installed = await performPluginOperation {
            _ = try await service.installPlugin(id: manifest.id)
            return true
        }
        guard installed != nil else { return }
        if let hooks = agentHooks {
            do {
                _ = try await hooks.bindAgent(manifest)
            } catch {
                snapshot = await service.snapshot()
                showToast(
                    PGI18n.pick(
                        "已安装插件「\(manifest.name)」，但登记 Agent 失败：\(SensitiveText.errorDescription(error))",
                        "Installed plugin “\(manifest.name)”, but agent registration failed: \(SensitiveText.errorDescription(error))"
                    ),
                    .warning
                )
                return
            }
        }
        snapshot = await service.snapshot()
        let registeredAgent = agentHooks != nil
        showToast(
            registeredAgent
                ? PGI18n.pick(
                    "已安装插件「\(manifest.name)」并登记 Agent",
                    "Installed plugin “\(manifest.name)” and registered agent"
                )
                : PGI18n.pick(
                    "已安装插件「\(manifest.name)」",
                    "Installed plugin “\(manifest.name)”"
                ),
            .success
        )
    }

    /// 更新插件到市场中的版本，并确保 Agent 绑定仍启用。
    public func updatePlugin(_ manifest: PluginManifest) async {
        guard canUpdatePlugin(manifest.id) else { return }
        guard let installation = await performPluginOperation({ try await service.updatePlugin(id: manifest.id) }) else {
            return
        }
        if let hooks = agentHooks {
            do {
                _ = try await hooks.bindAgent(manifest)
            } catch {
                snapshot = await service.snapshot()
                showToast(
                    PGI18n.pick(
                        "已更新插件「\(manifest.name)」到 v\(installation.version)，但登记 Agent 失败：\(SensitiveText.errorDescription(error))",
                        "Updated plugin “\(manifest.name)” to v\(installation.version), but agent registration failed: \(SensitiveText.errorDescription(error))"
                    ),
                    .warning
                )
                return
            }
        }
        snapshot = await service.snapshot()
        showToast(
            PGI18n.pick(
                "已更新插件「\(manifest.name)」到 v\(installation.version)",
                "Updated plugin “\(manifest.name)” to v\(installation.version)"
            ),
            .success
        )
    }

    /// 卸载插件：先移除插件状态与目录，成功后再清理绑定 Agent。
    public func uninstallPlugin(_ id: String) async {
        guard canUninstallPlugin(id) else { return }
        let uninstalled = await performPluginOperation {
            try await service.uninstallPlugin(id: id)
            return true
        }
        guard uninstalled != nil else { return }
        if let hooks = agentHooks {
            do {
                try await hooks.unbindAgents(id)
            } catch {
                snapshot = await service.snapshot()
                showToast(
                    PGI18n.pick(
                        "插件已卸载，但清理绑定 Agent 失败：\(SensitiveText.errorDescription(error))",
                        "Plugin uninstalled, but cleaning up the bound agent failed: \(SensitiveText.errorDescription(error))"
                    ),
                    .warning
                )
                return
            }
        }
        snapshot = await service.snapshot()
        showToast(PGI18n.source("plugin_uninstalled"), .success)
    }

    /// 执行一次插件服务操作，统一取消、错误映射与失败后的快照刷新。
    /// - Parameters:
    ///   - operation: 调用托管运行时服务的操作。
    ///   - mapError: 可选的错误文案映射；缺省时按 `PluginManagementError` 或通用敏感错误文案提示。
    /// - Returns: 操作成功时的结果；取消或失败时为 nil。
    private func performPluginOperation<T>(
        _ operation: () async throws -> T,
        mapError: ((any Error) -> String?)? = nil
    ) async -> T? {
        do {
            return try await operation()
        } catch is CancellationError {
            snapshot = await service.snapshot()
            return nil
        } catch {
            snapshot = await service.snapshot()
            let message: String
            if let mapError {
                message = mapError(error) ?? ""
            } else if let pluginError = error as? PluginManagementError {
                message = pluginErrorDescription(pluginError)
            } else {
                message = SensitiveText.errorDescription(error)
            }
            if !message.isEmpty {
                showToast(message, .error)
            }
            return nil
        }
    }

    /// 取消指定插件正在进行的操作。
    public func cancelPlugin(_ id: String) async {
        await service.cancelPluginOperation(id: id)
    }

    /// 打开插件绑定 Agent 的调用草稿；未绑定或已停用时提示先完成安装。
    public func invokePluginAgent(_ pluginID: String) {
        guard let hooks = agentHooks else {
            showToast(PGI18n.t("plugin_agent_binding_unavailable"), .warning)
            return
        }
        guard let agent = boundAgent(for: pluginID), agent.enabled else {
            showToast(PGI18n.t("install_and_enable_this_agent_first"), .warning)
            return
        }
        hooks.openInvokeDraft(agent.id)
    }

    /// 运行时约束展示文本。
    public func runtimeRequirementText(for manifest: PluginManifest) -> String {
        if let current = currentRuntimeVersion {
            return PGI18n.pick(
                "需要 Bun \(manifest.runtimeRequirement)（当前 \(current)）",
                "Requires Bun \(manifest.runtimeRequirement) (current \(current))"
            )
        }
        return PGI18n.pick(
            "需要 Bun \(manifest.runtimeRequirement)",
            "Requires Bun \(manifest.runtimeRequirement)"
        )
    }

    /// 是否处于可安装插件的运行时就绪状态。
    public var isRuntimeReadyForPlugins: Bool {
        currentRuntimeVersion != nil
    }

    /// 指定插件是否处于卸载/安装/更新等瞬态。
    private static func isWorking(_ status: PluginStatus) -> Bool {
        switch status {
        case .installing, .updating, .uninstalling:
            return true
        case .notInstalled, .installed, .broken, .incompatible:
            return false
        }
    }

    /// 插件安装阶段本地化文本。
    static func localizedPluginStage(_ stage: PluginInstallStage) -> String {
        switch stage {
        case .ensuringRuntime: return PGI18n.source("plugin_stage_ensuring_runtime")
        case .checkingPackageSecurity: return PGI18n.source("plugin_stage_checking_package_security")
        case .downloadingDependencies: return PGI18n.source("plugin_stage_downloading_dependencies")
        case .verifyingEntry: return PGI18n.source("plugin_stage_verifying_entry")
        case .committing: return PGI18n.source("plugin_stage_committing")
        case .registeringAgent: return PGI18n.source("plugin_stage_registering_agent")
        }
    }
}
