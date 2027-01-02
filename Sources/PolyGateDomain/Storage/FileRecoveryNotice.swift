import Foundation

/// 受 last-good 快照保护的数据文件。
public enum MonitoredDataFile: String, Sendable, Equatable {
    /// 网关配置文件 `config.json`。
    case config = "config.json"
    /// Agent 定义文件 `agents.json`。
    case agents = "agents.json"
}

/// 启动时由 last-good 快照恢复成功后的提示信息。
public struct FileRecoveryNotice: Equatable, Sendable {
    /// 被恢复的数据文件。
    public let file: MonitoredDataFile
    /// 损坏原文件备份后的文件名（位于同一数据目录）。
    public let backupFileName: String

    /// 创建恢复提示。
    /// - Parameters:
    ///   - file: 被恢复的数据文件。
    ///   - backupFileName: 损坏原文件的备份文件名。
    public init(file: MonitoredDataFile, backupFileName: String) {
        self.file = file
        self.backupFileName = backupFileName
    }
}
