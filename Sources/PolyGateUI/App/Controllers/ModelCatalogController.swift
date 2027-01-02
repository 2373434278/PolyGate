import Foundation
import Observation
import PolyGateDomain

/// Agent 模型目录控制器：独占模型探测任务、加载/失败状态与观测缓存，
/// 通过代际与令牌丢弃过期探测结果；不依赖网关运行时，探测能力由调用方注入。
@MainActor
@Observable
public final class ModelCatalogController {
    /// 每个 Agent 的观测信息（模型列表、当前模型等，Agent id → 信息）。
    public private(set) var observedAgents: [String: AgentObservedInfo] = [:]
    /// 正在探测模型列表的 Agent（含尚未完成首次探测的启用 Agent，见 `isLoading`）。
    public private(set) var loadingAgents: Set<String> = []
    /// 最近一次模型探测失败原因（Agent id → 可读错误）。
    public private(set) var loadErrors: [String: String] = [:]

    /// 已发起过模型探测的 Agent id（自动探测每 Agent 一次）。
    @ObservationIgnored private var probedAgents: Set<String> = []
    /// 进行中的模型探测任务（Agent id → 任务）。
    @ObservationIgnored private var loadTasks: [String: Task<Void, Never>] = [:]
    /// 每个 Agent 最近一次模型探测的令牌（用于丢弃过期结果）。
    @ObservationIgnored private var loadTokens: [String: Int] = [:]
    /// 模型探测令牌计数器。
    @ObservationIgnored private var tokenCounter = 0
    /// 模型探测代际；`resetAll`/`invalidateInFlight` 时递增以作废旧任务结果。
    @ObservationIgnored private var generation = 0
    /// 探测任务使用的默认工作目录（由组合根/测试注入，避免直接读取进程环境）。
    @ObservationIgnored private let homeDirectoryPath: String

    /// 初始化模型目录控制器。
    /// - Parameter homeDirectoryPath: 模型探测与调用草稿默认使用的主目录路径。
    public init(homeDirectoryPath: String) {
        self.homeDirectoryPath = homeDirectoryPath
    }

    // MARK: - 查询

    /// 目标 Agent 在 ACP 会话中上报的可选模型（仅有 models id 时按 id 兜底合成）。
    public func modelOptions(forAgentID agentID: String) -> [ModelInfo] {
        guard let observed = observedAgents[agentID] else { return [] }
        if let options = observed.modelOptions, !options.isEmpty { return options }
        guard let ids = observed.models, !ids.isEmpty else { return [] }
        return ids.map { ModelInfo(id: $0, name: $0) }
    }

    /// 是否正在等待/执行模型列表探测（用于 New Call 弹窗的加载态）。
    public func isLoading(forAgentID agentID: String, isEnabled: Bool) -> Bool {
        if loadingAgents.contains(agentID) { return true }
        guard isEnabled else { return false }
        return modelOptions(forAgentID: agentID).isEmpty
            && !probedAgents.contains(agentID)
            && loadErrors[agentID] == nil
    }

    /// 最近一次模型探测失败原因；无失败时为 nil。
    public func loadError(forAgentID agentID: String) -> String? {
        loadErrors[agentID]
    }

    /// Agent 当前模型（已上报的 currentModel，过滤占位值 unknown）。
    public func currentModel(forAgentID agentID: String) -> String {
        let reported = (observedAgents[agentID]?.currentModel ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return reported == "unknown" ? "" : reported
    }

    /// 解析模型选择（对应原型 `PG.resolveModelChoice`）。
    public func resolveModelChoice(agentID: String, modelID: String?) -> ModelChoice {
        let target = (modelID ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let options = modelOptions(forAgentID: agentID)
        let reported = currentModel(forAgentID: agentID)
        let fallbackID = reported.isEmpty ? (options.first?.id ?? "") : reported
        let defaultOption: ModelInfo
        if let hit = options.first(where: { $0.id == fallbackID }) {
            defaultOption = hit
        } else if let first = options.first {
            defaultOption = first
        } else {
            defaultOption = ModelInfo(id: fallbackID, name: fallbackID)
        }
        if target.isEmpty {
            return ModelChoice(ok: true, model: defaultOption, defaultId: defaultOption.id, isDefault: true, options: options, requested: "")
        }
        if let hit = options.first(where: { $0.id == target }) {
            return ModelChoice(ok: true, model: hit, defaultId: defaultOption.id, isDefault: hit.id == defaultOption.id, options: options, requested: target)
        }
        if target == defaultOption.id, !defaultOption.id.isEmpty {
            return ModelChoice(ok: true, model: defaultOption, defaultId: defaultOption.id, isDefault: true, options: options, requested: target)
        }
        return ModelChoice(ok: false, model: nil, defaultId: defaultOption.id, isDefault: false, options: options, requested: target)
    }

    // MARK: - 探测

    /// 从 Agent 会话探测模型列表。同一 Agent 只自动探测一次；`force` 用于失败后重试。
    public func loadModels(
        forAgentID agentID: String,
        force: Bool = false,
        enabledAgentIDs: Set<String>,
        probe: @escaping @Sendable (String, String) async -> Result<AgentObservedInfo, GatewayError>
    ) async {
        guard let task = beginProbe(
            forAgentID: agentID,
            force: force,
            enabledAgentIDs: enabledAgentIDs,
            probe: probe
        ) else { return }
        await task.value
    }

    /// 为所有已启用且尚未探测的 Agent 预取模型列表（启动、刷新 Agent 后调用）。
    public func prefetchAgentModels(
        agentIDs: [String],
        probe: @escaping @Sendable (String, String) async -> Result<AgentObservedInfo, GatewayError>
    ) {
        let enabled = Set(agentIDs)
        for agentID in agentIDs {
            _ = beginProbe(forAgentID: agentID, force: false, enabledAgentIDs: enabled, probe: probe)
        }
    }

    /// 发起模型探测：仅接受已启用 Agent，按 `force` 取消重试；令牌与代际用于丢弃过期结果。
    @discardableResult
    private func beginProbe(
        forAgentID agentID: String,
        force: Bool,
        enabledAgentIDs: Set<String>,
        probe: @escaping @Sendable (String, String) async -> Result<AgentObservedInfo, GatewayError>
    ) -> Task<Void, Never>? {
        let trimmed = agentID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, enabledAgentIDs.contains(trimmed) else { return nil }
        if force {
            loadTasks[trimmed]?.cancel()
        } else if loadingAgents.contains(trimmed) || probedAgents.contains(trimmed) {
            return nil
        }
        probedAgents.insert(trimmed)
        loadingAgents.insert(trimmed)
        loadErrors[trimmed] = nil
        tokenCounter += 1
        let token = tokenCounter
        let generation = generation
        loadTokens[trimmed] = token
        let cwd = homeDirectoryPath
        let task = Task { [weak self] in
            guard !Task.isCancelled else { return }
            let result = await probe(trimmed, cwd)
            guard !Task.isCancelled else { return }
            self?.finishProbe(agentID: trimmed, result: result, token: token, generation: generation)
        }
        loadTasks[trimmed] = task
        return task
    }

    /// 应用模型探测结果（需匹配当前代际与令牌），成功合并观测信息，失败记录错误。
    private func finishProbe(
        agentID: String,
        result: Result<AgentObservedInfo, GatewayError>,
        token: Int,
        generation: Int
    ) {
        guard generation == self.generation, loadTokens[agentID] == token else { return }
        loadingAgents.remove(agentID)
        loadTasks.removeValue(forKey: agentID)
        loadTokens.removeValue(forKey: agentID)
        switch result {
        case .success(let info):
            observedAgents[agentID] = (observedAgents[agentID] ?? AgentObservedInfo()).merging(info)
            loadErrors[agentID] = nil
        case .failure(let error):
            loadErrors[agentID] = SensitiveText.singleLineRedacted(error.message)
        }
    }

    // MARK: - 生命周期

    /// 作废全部运行中探测并清空所有模型状态（安装新运行时/恢复默认时调用）。
    public func resetAll() {
        invalidateInFlight()
        probedAgents = []
        loadErrors = [:]
        observedAgents = [:]
    }

    /// 合并外部来源（如事件投影）的观测信息；保留控制器自身探测到的条目。
    public func mergeObservedAgents(_ updates: [String: AgentObservedInfo]) {
        for (agentID, info) in updates {
            if let existing = observedAgents[agentID] {
                observedAgents[agentID] = existing.merging(info)
            } else {
                observedAgents[agentID] = info
            }
        }
    }

    /// 作废运行中探测任务，清除加载态与令牌（关闭运行时调用），并回滚这些 Agent 的已探测标记。
    public func invalidateInFlight() {
        generation += 1
        probedAgents.subtract(loadingAgents)
        for task in loadTasks.values { task.cancel() }
        loadTasks = [:]
        loadTokens = [:]
        loadingAgents = []
    }

    /// 清除某 Agent 的模型探测与观测缓存；编辑接入命令或删除 Agent 后必须重新探测。
    public func invalidateAgent(_ agentID: String) {
        loadTasks.removeValue(forKey: agentID)?.cancel()
        loadTokens.removeValue(forKey: agentID)
        loadingAgents.remove(agentID)
        probedAgents.remove(agentID)
        loadErrors.removeValue(forKey: agentID)
        observedAgents.removeValue(forKey: agentID)
    }

    /// 清理已不在注册表中的 Agent 观测缓存与探测状态。
    public func removeStaleAgents(keeping validIDs: Set<String>) {
        let staleIDs = Set(loadTasks.keys)
            .union(probedAgents)
            .union(observedAgents.keys)
            .union(loadErrors.keys)
            .filter { !validIDs.contains($0) }
        for id in staleIDs {
            invalidateAgent(id)
        }
    }
}
