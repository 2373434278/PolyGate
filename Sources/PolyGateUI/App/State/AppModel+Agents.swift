import Foundation
import PolyGateCore
import PolyGateDomain

@MainActor
extension AppModel {
    // MARK: - Agent 管理

    /// 从注册表重读并排序 Agent；清理失效 Agent 的观测缓存后预取模型列表。
    public func refreshAgents() async {
        agentRefreshSequence += 1
        let sequence = agentRefreshSequence
        let generation = runtimeGeneration
        guard let runtime else {
            agents = []
            modelCatalog.removeStaleAgents(keeping: [])
            return
        }
        let all = await runtime.registry.all()
        guard !Task.isCancelled, runtimeGeneration == generation, agentRefreshSequence == sequence else { return }
        agents = all.sorted { lhs, rhs in
            if lhs.name != rhs.name { return lhs.name < rhs.name }
            return lhs.id < rhs.id
        }
        let validIDs = Set(agents.map(\.id))
        store.retainObservedAgents(keeping: validIDs)
        modelCatalog.removeStaleAgents(keeping: validIDs)
        prefetchAgentModels()
    }

    /// 从磁盘重读 Agent 配置；有变化时刷新列表并提示，失败时显示错误横幅并保留现有列表。
    public func syncAgentsFromDisk() async {
        guard let runtime else { return }
        let generation = runtimeGeneration
        do {
            let changed = try await runtime.registry.reloadFromDisk()
            guard !Task.isCancelled, runtimeGeneration == generation else { return }
            if let banner = errorBanner, banner.hasPrefix(PGI18n.source("agents_sync_failed")) {
                errorBanner = nil
            }
            guard changed else { return }
            await refreshAgents()
            guard !Task.isCancelled, runtimeGeneration == generation else { return }
            showToast(PGI18n.t("agents_sync_applied"), kind: .success)
        } catch {
            guard !Task.isCancelled, runtimeGeneration == generation else { return }
            errorBanner = PGI18n.source("agents_sync_failed") + error.localizedDescription
        }
    }

    /// 校验并新增 Agent（名称、命令必填）；成功后刷新列表并返回新配置。
    /// - Throws: `AgentEditError.notReady` / `.invalid`。
    @discardableResult
    public func addAgent(
        name: String,
        command: String,
        arguments: [String],
        enabled: Bool,
        icon: String? = nil,
        libraryId: String? = nil,
        approvalMode: ApprovalMode = .manual
    ) async throws -> AgentConfig {
        guard let runtime else { throw AgentEditError.notReady }
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedCommand = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else { throw AgentEditError.invalid(PGI18n.t("name_is_required")) }
        guard !trimmedCommand.isEmpty else { throw AgentEditError.invalid(PGI18n.t("command_is_required")) }
        let config = AgentConfig(
            id: AgentConfig.newID(),
            name: trimmedName,
            command: trimmedCommand,
            arguments: arguments,
            environment: [:],
            enabled: enabled,
            icon: icon,
            libraryId: libraryId,
            approvalMode: approvalMode
        )
        do {
            try await runtime.registry.add(config)
        } catch let error as AgentRegistryError {
            switch error {
            case .invalid(let reason):
                throw AgentEditError.invalid(reason)
            default:
                throw AgentEditError.registry(error.localizedDescription)
            }
        } catch {
            throw AgentEditError.registry(error.localizedDescription)
        }
        store.removeObservedAgent(config.id)
        modelCatalog.invalidateAgent(config.id)
        await refreshAgents()
        return config
    }

    /// 仅切换指定 Agent 的启用状态，避免用渲染快照覆盖期间发生的名称/命令/参数修改。
    /// - Throws: `AgentEditError.notReady` / `.registry`。
    @discardableResult
    public func setAgentEnabled(id: String, enabled: Bool) async throws -> AgentConfig {
        guard let runtime else { throw AgentEditError.notReady }
        let generation = runtimeGeneration
        guard let existing = await runtime.registry.find(id: id) else {
            throw AgentEditError.registry(PGI18n.t("未找到 Agent：\(id)"))
        }
        guard runtimeGeneration == generation else { throw AgentEditError.notReady }
        var updated = existing
        updated.enabled = enabled
        do {
            try await runtime.registry.update(updated)
        } catch let error as AgentRegistryError {
            switch error {
            case .invalid(let reason):
                throw AgentEditError.invalid(reason)
            default:
                throw AgentEditError.registry(error.localizedDescription)
            }
        } catch {
            throw AgentEditError.registry(error.localizedDescription)
        }
        guard runtimeGeneration == generation else { throw AgentEditError.notReady }
        if let index = agents.firstIndex(where: { $0.id == id }) {
            agents[index].enabled = enabled
        }
        store.removeObservedAgent(id)
        modelCatalog.invalidateAgent(id)
        await refreshAgents()
        return updated
    }

    /// 校验并更新 Agent；有活动调用时禁止改动启动命令或参数。
    /// - Throws: `AgentEditError.notReady` / `.invalid` / `.activeInvocation`。
    public func updateAgent(_ config: AgentConfig) async throws {
        guard let runtime else { throw AgentEditError.notReady }
        var updated = config
        updated.name = config.name.trimmingCharacters(in: .whitespacesAndNewlines)
        updated.command = config.command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !updated.name.isEmpty else { throw AgentEditError.invalid(PGI18n.t("name_is_required")) }
        guard !updated.command.isEmpty else { throw AgentEditError.invalid(PGI18n.t("command_is_required")) }

        if hasActiveInvocation(agentID: updated.id) {
            let generation = runtimeGeneration
            guard let existing = await runtime.registry.find(id: updated.id) else {
                throw AgentEditError.registry(PGI18n.t("未找到 Agent：\(updated.id)"))
            }
            guard runtimeGeneration == generation else { throw AgentEditError.notReady }
            if existing.command != updated.command || existing.arguments != updated.arguments {
                throw AgentEditError.activeInvocation
            }
        }
        do {
            try await runtime.registry.update(updated)
        } catch let error as AgentRegistryError {
            switch error {
            case .invalid(let reason):
                throw AgentEditError.invalid(reason)
            default:
                throw AgentEditError.registry(error.localizedDescription)
            }
        } catch {
            throw AgentEditError.registry(error.localizedDescription)
        }
        store.removeObservedAgent(updated.id)
        modelCatalog.invalidateAgent(updated.id)
        await refreshAgents()
    }

    /// 删除 Agent；存在活动调用或运行时未就绪时抛出相应 `AgentEditError`。
    public func deleteAgent(id: String) async throws {
        guard let runtime else { throw AgentEditError.notReady }
        guard !hasActiveInvocation(agentID: id) else { throw AgentEditError.activeInvocation }
        do {
            try await runtime.registry.remove(id: id)
        } catch let error as AgentRegistryError {
            switch error {
            case .invalid(let reason):
                throw AgentEditError.invalid(reason)
            default:
                throw AgentEditError.registry(error.localizedDescription)
            }
        } catch {
            throw AgentEditError.registry(error.localizedDescription)
        }
        store.removeObservedAgent(id)
        modelCatalog.removeStaleAgents(keeping: Set(agents.map(\.id)).subtracting([id]))
        await refreshAgents()
    }
}
