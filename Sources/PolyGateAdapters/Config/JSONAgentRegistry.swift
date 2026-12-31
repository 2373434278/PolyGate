import Foundation
import PolyGateCore
import PolyGateDomain

/// `agents.json` 仓库（actor）。初始化时载入文件，支持 `reloadFromDisk()` 热加载外部修改；之后的增删改只经由此 Registry 并原子写回。
public actor JSONAgentRegistry: AgentRegistry {
    private let fileStore: any AgentFileStore
    private var configs: [AgentConfig]

    /// 从 `agents.json` 载入全部 Agent 配置；文件缺失时先写入空数组 `[]`。
    /// - Parameter configStore: 提供文件路径、目录保证与原子写入的文件存储端口。
    /// - Throws: 文件读取/解码失败、内容校验失败（`ConfigStoreError`）或初始文件创建失败时抛出。
    public init(configStore: any AgentFileStore) throws {
        self.fileStore = configStore
        self.configs = []
        try configStore.ensureDirectory()
        let fileManager = FileManager.default
        if !fileManager.fileExists(atPath: configStore.agentsURL.path) {
            try configStore.atomicWrite(Data("[]".utf8), to: configStore.agentsURL)
        }
        self.configs = try Self.loadConfigsFromDisk(fileStore: configStore)
    }

    private nonisolated static func loadConfigsFromDisk(fileStore: any AgentFileStore) throws -> [AgentConfig] {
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
            throw ConfigStoreError.io(file: "agents.json", reason: error.localizedDescription)
        }
        let decoded: [AgentConfig]
        do {
            decoded = try JSONDecoder().decode([AgentConfig].self, from: data)
        } catch {
            throw ConfigStoreError.corrupt(
                file: "agents.json",
                reason: "JSON 无效或字段缺失（\(error.localizedDescription)）"
            )
        }
        try Self.validateForLoad(decoded)
        return decoded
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

    /// 从磁盘重新读取 `agents.json`；仅当内容与原配置不同时更新内存并返回 true。
    /// 读取、解析或校验失败时抛出 `ConfigStoreError` 且不改动内存配置；不回写磁盘。
    public func reloadFromDisk() async throws -> Bool {
        let decoded = try Self.loadConfigsFromDisk(fileStore: fileStore)
        guard decoded != configs else { return false }
        configs = decoded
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
        } catch let error as AgentRegistryError {
            throw error
        } catch {
            throw AgentRegistryError.persistence(error.localizedDescription)
        }
    }
}
