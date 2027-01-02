import Darwin
import Foundation
import PolyGateCore
import PolyGateDomain

/// `config.json` 与目录权限管理：目录 0700、文件 0600、临时文件 + 原子替换。
public struct ConfigStore: Sendable {
    /// 串行化“文件缺失时创建默认配置”的检查与写入，消除并发创建竞态。
    private static let createLock = NSLock()
    /// 串行化 `config.json` 与 `config.json.last-good` 的读写与快照刷新，避免后台刷新覆盖更新的保存。
    private static let snapshotLock = NSRecursiveLock()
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
    /// `config.json` 最近一次有效内容的快照路径（`config.json.last-good`）。
    public var configLastGoodURL: URL { dataDirectory.appendingPathComponent("config.json.last-good") }
    /// `agents.json` 最近一次有效内容的快照路径（`agents.json.last-good`）。
    public var agentsLastGoodURL: URL { dataDirectory.appendingPathComponent("agents.json.last-good") }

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
        Self.snapshotLock.lock()
        defer { Self.snapshotLock.unlock() }
        if !fileManager.fileExists(atPath: configURL.path) {
            if let restored = try restoreMissingConfigFromLastGood() {
                return restored
            }
            let config = GatewayConfig(ingressToken: TokenVault.generateToken())
            try save(config)
            return config
        }
        let loaded = try readValidatedConfigurationResult()
        refreshConfigLastGoodBestEffort(loaded.data)
        return loaded.config
    }

    /// 启动阶段读取 `config.json`：主文件损坏且 last-good 有效时备份损坏文件并恢复，返回恢复提示。
    ///
    /// 仅在主文件属于内容损坏（`ConfigStoreError.corrupt`）时尝试 last-good；
    /// 读取/权限 I/O 错误直接抛出，不触发回退。last-good 缺失或无效时保持原损坏文件不变并抛出原错误。
    /// - Returns: 有效配置与可选的启动恢复提示。
    /// - Throws: `ConfigStoreError.io`、`ConfigStoreError.corrupt` 或 `ConfigStoreError.invalidConfig`。
    public func loadOrCreateWithRecovery() throws -> (config: GatewayConfig, notice: FileRecoveryNotice?) {
        try ensureDirectory()
        let fileManager = FileManager.default
        Self.createLock.lock()
        defer { Self.createLock.unlock() }
        Self.snapshotLock.lock()
        defer { Self.snapshotLock.unlock() }
        if !fileManager.fileExists(atPath: configURL.path) {
            if let restored = try restoreMissingConfigFromLastGood() {
                return (restored, nil)
            }
            let config = GatewayConfig(ingressToken: TokenVault.generateToken())
            try save(config)
            return (config, nil)
        }
        do {
            let loaded = try readValidatedConfigurationResult()
            refreshConfigLastGoodBestEffort(loaded.data)
            return (loaded.config, nil)
        } catch let error as ConfigStoreError {
            switch error {
            case .corrupt:
                return try recoverFromLastGood(originalError: error)
            case .io, .invalidConfig:
                throw error
            }
        }
    }

    /// 仅读取并校验现有 `config.json`；不创建目录、不创建或覆盖主配置，也不写 last-good 快照。
    /// 供热加载与限额重载路径调用；调用方在后台另行调用 `refreshLastGoodSnapshot()` 刷新快照。
    public func loadExistingConfiguration() throws -> GatewayConfig {
        try readValidatedConfiguration()
    }

    private func readValidatedConfiguration() throws -> GatewayConfig {
        try readValidatedConfigurationResult().config
    }

    private func readValidatedConfigurationResult() throws -> (config: GatewayConfig, data: Data) {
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
            LastGoodSnapshot.logFailure(file: .config, operation: "无法收紧 config.json 权限", error: error)
        }
        let config = try decodeValidated(data)
        return (config, data)
    }

    private func decodeValidated(_ data: Data) throws -> GatewayConfig {
        let config: GatewayConfig
        do {
            config = try JSONDecoder().decode(GatewayConfig.self, from: data)
        } catch {
            throw ConfigStoreError.corrupt(file: "config.json", reason: "JSON 无效或字段缺失（\(error.localizedDescription)）")
        }
        try validateLoaded(config)
        return config
    }

    /// 主文件缺失且 last-good 存在时恢复主文件：有效则恢复；读取或校验失败时抛出错误且不覆盖主文件或快照。
    private func restoreMissingConfigFromLastGood() throws -> GatewayConfig? {
        let fileManager = FileManager.default
        guard fileManager.fileExists(atPath: configLastGoodURL.path) else { return nil }
        let data: Data
        do {
            data = try Data(contentsOf: configLastGoodURL)
        } catch {
            let failure = ConfigStoreError.io(
                file: configLastGoodURL.lastPathComponent,
                reason: error.localizedDescription
            )
            LastGoodSnapshot.logFailure(file: .config, operation: "last-good 快照不可读", error: failure)
            throw failure
        }
        let config: GatewayConfig
        do {
            config = try decodeValidated(data)
        } catch {
            let failure = ConfigStoreError.corrupt(
                file: configLastGoodURL.lastPathComponent,
                reason: error.localizedDescription
            )
            LastGoodSnapshot.logFailure(file: .config, operation: "last-good 快照损坏", error: failure)
            throw failure
        }
        try AtomicFileStore.atomicWrite(data, to: configURL)
        return config
    }

    private func recoverFromLastGood(
        originalError: ConfigStoreError
    ) throws -> (config: GatewayConfig, notice: FileRecoveryNotice?) {
        let recovered = try LastGoodSnapshot.recover(
            originalError: originalError,
            file: .config,
            lastGoodURL: configLastGoodURL,
            mainURL: configURL,
            decode: decodeValidated,
            backupCorruptFile: backupCorruptFileIfExists,
            restore: { data, url in
                try AtomicFileStore.atomicWrite(data, to: url)
            }
        )
        return (recovered.value, recovered.notice)
    }

    /// 主文件或 last-good 与有效数据一致时跳过写入；快照维护失败只记录脱敏日志。
    private func refreshConfigLastGoodBestEffort(_ data: Data) {
        LastGoodSnapshot.refreshBestEffort(
            data: data,
            lastGoodURL: configLastGoodURL,
            file: .config,
            write: { data, url in
                try AtomicFileStore.writeSnapshotAtomic(data, to: url)
            }
        )
    }

    /// 在后台刷新 `config.json.last-good`：锁外读取并校验主文件，锁内仅重新确认主文件未变化后尽力写入快照。
    ///
    /// 热重载路径通过 `Task.detached` 调用，失败只记录脱敏日志；若计算期间主文件已被保存更新，则跳过旧快照。
    public func refreshLastGoodSnapshot() {
        let snapshotData: Data
        do {
            snapshotData = try Data(contentsOf: configURL)
            _ = try decodeValidated(snapshotData)
        } catch {
            LastGoodSnapshot.logFailure(file: .config, operation: "last-good 快照刷新失败", error: error)
            return
        }
        Self.snapshotLock.lock()
        defer { Self.snapshotLock.unlock() }
        do {
            let currentData = try Data(contentsOf: configURL)
            guard currentData == snapshotData else { return }
            refreshConfigLastGoodBestEffort(snapshotData)
        } catch {
            LastGoodSnapshot.logFailure(file: .config, operation: "last-good 快照刷新失败", error: error)
        }
    }

    /// 校验待保存配置；端口、ingressToken 与可调限额统一复用领域层 `GatewayConfig.validate()`。
    /// - Throws: 校验失败时抛出 `ConfigStoreError.invalidConfig`。
    public func validateForSave(_ config: GatewayConfig) throws {
        do {
            try config.validate()
        } catch {
            throw ConfigStoreError.invalidConfig(reason: error.localizedDescription)
        }
    }

    private func validateLoaded(_ config: GatewayConfig) throws {
        do {
            try config.validate()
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
        Self.snapshotLock.lock()
        defer { Self.snapshotLock.unlock() }
        try atomicWrite(data, to: configURL)
        refreshConfigLastGoodBestEffort(data)
    }

    /// 把损坏文件复制为 `<name>.corrupt-<timestamp>` 备份后写入默认配置。
    public func recoverCorruptConfig() throws -> GatewayConfig {
        Self.snapshotLock.lock()
        defer { Self.snapshotLock.unlock() }
        try backupCorruptFileIfExists(configURL)
        let config = GatewayConfig(ingressToken: TokenVault.generateToken())
        try save(config)
        return config
    }

    /// 把损坏的 `agents.json` 复制为 `<name>.corrupt-<timestamp>` 备份并写入空数组。
    public func recoverCorruptAgents() throws {
        Self.snapshotLock.lock()
        defer { Self.snapshotLock.unlock() }
        try backupCorruptFileIfExists(agentsURL)
        let empty = Data("[]".utf8)
        try atomicWrite(empty, to: agentsURL)
        LastGoodSnapshot.refreshBestEffort(
            data: empty,
            lastGoodURL: agentsLastGoodURL,
            file: .agents,
            write: { data, url in
                try AtomicFileStore.writeSnapshotAtomic(data, to: url)
            }
        )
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
    public func backupCorruptFileIfExists(_ url: URL) throws -> URL? {
        try AtomicFileStore.backupCorruptFileIfExists(url)
    }
}

extension ConfigStore: AgentFileStore, GatewayConfigurationProviding {
    /// 通过 `save(_:)` 校验并原子保存配置。
    public func saveConfiguration(_ config: GatewayConfig) throws {
        try save(config)
    }
}
