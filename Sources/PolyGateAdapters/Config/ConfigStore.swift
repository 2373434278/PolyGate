import Darwin
import Foundation
import PolyGateCore
import PolyGateDomain

/// `config.json` 与目录权限管理：目录 0700、文件 0600、临时文件 + 原子替换。
public struct ConfigStore: Sendable {
    /// 串行化“文件缺失时创建默认配置”的检查与写入，消除并发创建竞态。
    private static let createLock = NSLock()
    /// 存放 `config.json` 与 `agents.json` 的数据目录。
    public let dataDirectory: URL

    /// 创建配置仓库；不访问磁盘，首次读写时才创建目录。
    /// - Parameter dataDirectory: 数据目录，默认由 `AppPaths.dataDirectory()` 解析。
    public init(dataDirectory: URL = AppPaths.dataDirectory()) {
        self.dataDirectory = dataDirectory
    }

    /// 网关配置文件路径（`<dataDirectory>/config.json`）。
    public var configURL: URL { dataDirectory.appendingPathComponent("config.json") }
    /// Agent 配置文件路径（`<dataDirectory>/agents.json`）。
    public var agentsURL: URL { dataDirectory.appendingPathComponent("agents.json") }

    /// 创建数据目录并强制 0700。
    public func ensureDirectory() throws {
        try AtomicFileStore.ensureDirectory(dataDirectory)
    }

    /// 读取 `config.json`；缺失时创建默认配置。解析或字段非法时抛错且**不覆盖**原文件。
    public func loadOrCreate() throws -> GatewayConfig {
        try ensureDirectory()
        let fileManager = FileManager.default
        Self.createLock.lock()
        defer { Self.createLock.unlock() }
        if !fileManager.fileExists(atPath: configURL.path) {
            let config = GatewayConfig(ingressToken: TokenVault.generateToken())
            try save(config)
            return config
        }
        return try readValidatedConfiguration()
    }

    /// 仅读取并校验现有 `config.json`；不创建目录、不创建或覆盖文件，供热加载与限额重载使用。
    public func loadExistingConfiguration() throws -> GatewayConfig {
        try readValidatedConfiguration()
    }

    private func readValidatedConfiguration() throws -> GatewayConfig {
        let fileManager = FileManager.default
        let data: Data
        do {
            data = try Data(contentsOf: configURL)
        } catch {
            throw ConfigStoreError.io(file: "config.json", reason: error.localizedDescription)
        }
        do {
            try fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: configURL.path)
        } catch {
            throw ConfigStoreError.io(file: "config.json", reason: error.localizedDescription)
        }
        let config: GatewayConfig
        do {
            config = try JSONDecoder().decode(GatewayConfig.self, from: data)
        } catch {
            throw ConfigStoreError.corrupt(file: "config.json", reason: "JSON 无效或字段缺失（\(error.localizedDescription)）")
        }
        try validateLoaded(config)
        return config
    }

    /// 校验待保存配置。
    public func validateForSave(_ config: GatewayConfig) throws {
        guard GatewayConfig.portRange.contains(config.port) else {
            throw ConfigStoreError.invalidConfig(reason: "端口必须在 1024–65535 之间")
        }
        guard !config.ingressToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ConfigStoreError.invalidConfig(reason: "ingressToken 不能为空")
        }
        do {
            try config.limits.validate()
        } catch {
            throw ConfigStoreError.invalidConfig(reason: error.localizedDescription)
        }
    }

    private func validateLoaded(_ config: GatewayConfig) throws {
        guard GatewayConfig.portRange.contains(config.port) else {
            throw ConfigStoreError.corrupt(
                file: "config.json",
                reason: "port 必须在 1024–65535 之间（当前 \(config.port)）"
            )
        }
        guard !config.ingressToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ConfigStoreError.corrupt(file: "config.json", reason: "ingressToken 不能为空")
        }
        do {
            try config.limits.validate()
        } catch {
            throw ConfigStoreError.corrupt(file: "config.json", reason: error.localizedDescription)
        }
    }

    /// 校验配置后以美化排序 JSON 原子写入 `config.json`（权限 0600）。
    /// - Parameter config: 待保存配置；端口或 ingress token 非法时抛 `invalidConfig`。
    /// - Throws: 校验、编码或落盘失败时抛出 `ConfigStoreError`。
    public func save(_ config: GatewayConfig) throws {
        try validateForSave(config)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data: Data
        do {
            data = try encoder.encode(config)
        } catch {
            throw ConfigStoreError.invalidConfig(reason: "无法编码 config.json：\(error.localizedDescription)")
        }
        try atomicWrite(data, to: configURL)
    }

    /// 把损坏文件改名为 `<name>.corrupt-<timestamp>` 后写入默认配置。
    public func recoverCorruptConfig() throws -> GatewayConfig {
        try backupCorruptFileIfExists(configURL)
        let config = GatewayConfig(ingressToken: TokenVault.generateToken())
        try save(config)
        return config
    }

    /// 把损坏的 `agents.json` 改名备份并写入空数组。
    public func recoverCorruptAgents() throws {
        try backupCorruptFileIfExists(agentsURL)
        try atomicWrite(Data("[]".utf8), to: agentsURL)
    }

    /// 临时文件 + 原子替换；文件权限 0600。
    public func atomicWrite(_ data: Data, to url: URL) throws {
        try AtomicFileStore.atomicWrite(data, to: url)
    }

    /// 若文件存在则复制为 `<name>.corrupt-<timestamp>` 备份（重名时附加随机后缀），不移动原文件。
    /// - Parameter url: 待备份文件路径。
    /// - Returns: 备份文件 URL；源文件不存在时返回 nil。
    /// - Throws: 复制失败时抛出 `ConfigStoreError.io`。
    @discardableResult
    func backupCorruptFileIfExists(_ url: URL) throws -> URL? {
        try AtomicFileStore.backupCorruptFileIfExists(url)
    }
}

extension ConfigStore: AgentFileStore, GatewayConfigurationProviding {
    /// 通过 `save(_:)` 校验并原子保存配置。
    public func saveConfiguration(_ config: GatewayConfig) throws {
        try save(config)
    }
}
