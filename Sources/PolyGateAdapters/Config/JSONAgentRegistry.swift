import Foundation
import PolyGateCore
import PolyGateDomain

/// `agents.json` 载入时的损坏恢复策略。
public enum AgentFileRecoveryPolicy: Sendable, Equatable {
    /// 严格模式：任何损坏都抛出错误且不覆盖主文件（热重载与运行期重建使用）。
    case strict
    /// 启动恢复模式：主文件内容损坏且 last-good 有效时备份损坏文件并恢复（仅首次 bootstrap 使用）。
    case recoverLastGood
}

/// `agents.json` 仓库（actor）。初始化时载入文件，支持 `reloadFromDisk()` 热加载外部修改；之后的增删改只经由此 Registry 并原子写回。
public actor JSONAgentRegistry: AgentRegistry {
    private let fileStore: any AgentFileStore
    private var configs: [AgentConfig]
    private var startupRecoveryNotice: FileRecoveryNotice?

    /// 从 `agents.json` 载入全部 Agent 配置；启动恢复模式下文件缺失且 last-good 有效时先用 last-good 恢复主文件，
    /// 否则写入空数组 `[]` 并同步 last-good。
    /// - Parameters:
    ///   - configStore: 提供文件路径、目录保证与原子写入的文件存储端口。
    ///   - recoveryPolicy: 损坏时的恢复策略；启动路径传 `.recoverLastGood`，其余默认 `.strict`。
    /// - Throws: 文件读取/解码失败、内容校验失败（`ConfigStoreError`）或初始文件创建失败时抛出。
    public init(
        configStore: any AgentFileStore,
        recoveryPolicy: AgentFileRecoveryPolicy = .strict
    ) throws {
        self.fileStore = configStore
        self.configs = []
        self.startupRecoveryNotice = nil
        try configStore.ensureDirectory()
        let fileManager = FileManager.default
        if !fileManager.fileExists(atPath: configStore.agentsURL.path) {
            if recoveryPolicy == .recoverLastGood,
               let restored = try Self.restoreMissingFromLastGood(fileStore: configStore) {
                self.configs = restored
                return
            }
            let empty = Data("[]".utf8)
            try configStore.atomicWrite(empty, to: configStore.agentsURL)
            // 已有 last-good 时不用默认空数组覆盖快照，避免静默丢失仍然有效的 Agent 定义。
            if !fileManager.fileExists(atPath: configStore.agentsLastGoodURL.path) {
                Self.refreshLastGoodBestEffort(data: empty, fileStore: configStore)
            }
            return
        }
        do {
            let loaded = try Self.loadConfigsFromDisk(fileStore: configStore)
            Self.refreshLastGoodBestEffort(data: loaded.data, fileStore: configStore)
            self.configs = loaded.configs
        } catch let error as ConfigStoreError {
            guard recoveryPolicy == .recoverLastGood, case .corrupt = error else {
                throw error
            }
            let recovered = try Self.recoverFromLastGood(fileStore: configStore, originalError: error)
            self.configs = recovered.configs
            self.startupRecoveryNotice = recovered.notice
        } catch {
            throw error
        }
    }

    /// 返回并清空启动恢复提示；非启动恢复场景返回 nil。
    public func consumeStartupRecoveryNotice() -> FileRecoveryNotice? {
        defer { startupRecoveryNotice = nil }
        return startupRecoveryNotice
    }

    private struct LoadedAgentFile {
        let configs: [AgentConfig]
        let data: Data
    }

    private nonisolated static func loadConfigsFromDisk(
        fileStore: any AgentFileStore
    ) throws -> LoadedAgentFile {
        let fileManager = FileManager.default
        let data: Data
        do {
            data = try Data(contentsOf: fileStore.agentsURL)
        } catch {
            throw ConfigStoreError.io(file: "agents.json", reason: error.localizedDescription)
        }
        do {
            try fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileStore.agentsURL.path)
        } catch {
            LastGoodSnapshot.logFailure(file: .agents, operation: "无法收紧 agents.json 权限", error: error)
        }
        let decoded = try decodeConfigs(data)
        return LoadedAgentFile(configs: decoded, data: data)
    }

    /// 解码并校验 agents.json 内容。
    ///
    /// 无效插件绑定被容错解码中性化后会留下无命令、无 pluginID 的条目；在数组级过滤这些记录，
    /// 避免单个字段错误导致整个文件被判损坏，其余配置仍按加载规则校验。
    private nonisolated static func decodeConfigs(_ data: Data) throws -> [AgentConfig] {
        let decoded: [AgentConfig]
        do {
            decoded = try JSONDecoder().decode([AgentConfig].self, from: data)
        } catch {
            throw ConfigStoreError.corrupt(
                file: "agents.json",
                reason: "JSON 无效或字段缺失（\(error.localizedDescription)）"
            )
        }
        let sanitized = decoded.filter { config in
            !(config.pluginID == nil && config.command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        try validateForLoad(sanitized)
        return sanitized
    }

    /// 主文件缺失且 last-good 存在时恢复主文件：有效则恢复；读取或校验失败时抛出错误且不覆盖主文件或快照。
    private nonisolated static func restoreMissingFromLastGood(
        fileStore: any AgentFileStore
    ) throws -> [AgentConfig]? {
        let fileManager = FileManager.default
        guard fileManager.fileExists(atPath: fileStore.agentsLastGoodURL.path) else { return nil }
        let data: Data
        do {
            data = try Data(contentsOf: fileStore.agentsLastGoodURL)
        } catch {
            let failure = ConfigStoreError.io(
                file: fileStore.agentsURL.lastPathComponent,
                reason: "agents.json.last-good 不可读：\(error.localizedDescription)"
            )
            LastGoodSnapshot.logFailure(file: .agents, operation: "last-good 快照不可读", error: failure)
            throw failure
        }
        let configs: [AgentConfig]
        do {
            configs = try decodeConfigs(data)
        } catch {
            let failure = ConfigStoreError.corrupt(
                file: fileStore.agentsURL.lastPathComponent,
                reason: "agents.json.last-good 无法解析：\(error.localizedDescription)"
            )
            LastGoodSnapshot.logFailure(file: .agents, operation: "last-good 快照损坏", error: failure)
            throw failure
        }
        try fileStore.atomicWrite(data, to: fileStore.agentsURL)
        return configs
    }

    /// 启动恢复：仅在主文件内容损坏时尝试 last-good；I/O 失败不回退，last-good 无效时保留主文件并抛原错误。
    private nonisolated static func recoverFromLastGood(
        fileStore: any AgentFileStore,
        originalError: ConfigStoreError
    ) throws -> (configs: [AgentConfig], notice: FileRecoveryNotice?) {
        let recovered = try LastGoodSnapshot.recover(
            originalError: originalError,
            file: .agents,
            lastGoodURL: fileStore.agentsLastGoodURL,
            mainURL: fileStore.agentsURL,
            decode: decodeConfigs,
            backupCorruptFile: fileStore.backupCorruptFileIfExists,
            restore: { data, url in
                try fileStore.atomicWrite(data, to: url)
            }
        )
        return (recovered.value, recovered.notice)
    }

    /// last-good 已与有效数据一致时跳过写入；快照维护失败只记录脱敏日志。
    private nonisolated static func refreshLastGoodBestEffort(
        data: Data,
        fileStore: any AgentFileStore
    ) {
        LastGoodSnapshot.refreshBestEffort(
            data: data,
            lastGoodURL: fileStore.agentsLastGoodURL,
            file: .agents,
            write: { data, url in
                try fileStore.atomicWrite(data, to: url)
            }
        )
    }

    // MARK: - AgentRegistry

    /// 返回内存中的全部 Agent 配置快照（顺序与 `agents.json` 一致）。
    public func all() async -> [AgentConfig] {
        configs
    }

    /// 按 id 查找 Agent 配置；不存在时返回 nil。
    public func find(id: String) async -> AgentConfig? {
        configs.first { $0.id == id }
    }

    /// 新增 Agent 配置并原子持久化；id 重复时抛 `duplicateID`，校验失败抛 `invalid`。
    /// 写入失败时回滚内存状态，保持与磁盘一致。
    public func add(_ config: AgentConfig) async throws {
        try Self.validateForEdit(config)
        guard !configs.contains(where: { $0.id == config.id }) else {
            throw AgentRegistryError.duplicateID(config.id)
        }
        let previous = configs
        configs.append(config)
        do {
            try persist()
        } catch {
            configs = previous
            throw error
        }
    }

    /// 替换同 id 的 Agent 配置并原子持久化；不存在时抛 `notFound`。
    /// 写入失败时回滚内存状态，保持与磁盘一致。
    public func update(_ config: AgentConfig) async throws {
        try Self.validateForEdit(config)
        guard let index = configs.firstIndex(where: { $0.id == config.id }) else {
            throw AgentRegistryError.notFound(config.id)
        }
        let previous = configs
        configs[index] = config
        do {
            try persist()
        } catch {
            configs = previous
            throw error
        }
    }

    /// 仅原子切换同 id 的 Agent 启用状态并持久化；不存在时抛 `notFound`，写入失败时回滚内存状态。
    /// - Parameters:
    ///   - id: 目标 Agent id。
    ///   - enabled: 新的启用状态。
    /// - Returns: 更新后的 Agent 配置。
    /// - Throws: `AgentRegistryError.notFound` 或写入失败错误。
    @discardableResult
    public func setEnabled(id: String, enabled: Bool) async throws -> AgentConfig {
        guard let index = configs.firstIndex(where: { $0.id == id }) else {
            throw AgentRegistryError.notFound(id)
        }
        guard configs[index].enabled != enabled else { return configs[index] }
        try Self.validateForEdit(configs[index])
        let previous = configs
        configs[index].enabled = enabled
        do {
            try persist()
        } catch {
            configs = previous
            throw error
        }
        return configs[index]
    }

    /// 从磁盘重新读取 `agents.json`；仅当内容与原配置不同时更新内存并返回 true。
    /// 读取、解析或校验失败时抛出 `ConfigStoreError` 且不改动内存配置；不回写主文件，
    /// 成功读取后会尽力刷新 `agents.json.last-good` 快照（失败只记录脱敏日志）。
    public func reloadFromDisk() async throws -> Bool {
        let loaded = try Self.loadConfigsFromDisk(fileStore: fileStore)
        Self.refreshLastGoodBestEffort(data: loaded.data, fileStore: fileStore)
        guard loaded.configs != configs else { return false }
        configs = loaded.configs
        return true
    }

    /// 删除指定 id 的 Agent 配置并原子持久化；不存在时抛 `notFound`。
    /// 写入失败时回滚内存状态，保持与磁盘一致。
    public func remove(id: String) async throws {
        guard let index = configs.firstIndex(where: { $0.id == id }) else {
            throw AgentRegistryError.notFound(id)
        }
        let previous = configs
        configs.remove(at: index)
        do {
            try persist()
        } catch {
            configs = previous
            throw error
        }
    }

    // MARK: - 校验与持久化

    private static func validateForLoad(_ configs: [AgentConfig]) throws {
        var seen = Set<String>()
        for config in configs {
            guard AgentConfig.isValidID(config.id) else {
                throw ConfigStoreError.corrupt(
                    file: "agents.json",
                    reason: "Agent id 必须是小写 UUID：\(config.id)"
                )
            }
            guard seen.insert(config.id).inserted else {
                throw ConfigStoreError.corrupt(file: "agents.json", reason: "存在重复的 Agent id：\(config.id)")
            }
            guard !config.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw ConfigStoreError.corrupt(file: "agents.json", reason: "Agent 名称不能为空（id \(config.id)）")
            }
            guard !config.command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw ConfigStoreError.corrupt(file: "agents.json", reason: "Agent 命令不能为空（id \(config.id)）")
            }
        }
    }

    private static func validateForEdit(_ config: AgentConfig) throws {
        guard AgentConfig.isValidID(config.id) else {
            throw AgentRegistryError.invalid("Agent id 必须是小写 UUID")
        }
        guard !config.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw AgentRegistryError.invalid("名称不能为空")
        }
        guard !config.command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw AgentRegistryError.invalid("命令不能为空")
        }
    }

    private func persist() throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        do {
            let data = try encoder.encode(configs)
            try fileStore.atomicWrite(data, to: fileStore.agentsURL)
            Self.refreshLastGoodBestEffort(data: data, fileStore: fileStore)
        } catch {
            throw AgentRegistryError.persistence(error.localizedDescription)
        }
    }
}
