import Foundation

/// Agent 仓库持久化所需的文件能力端口；由适配器（ConfigStore）实现。
public protocol AgentFileStore: Sendable {
    /// `agents.json` 的完整路径。
    var agentsURL: URL { get }
    /// 确保数据目录存在并收紧权限。
    func ensureDirectory() throws
    /// 以临时文件 + 原子替换方式写入数据；写入后的文件权限必须为 0600（数据可能包含环境变量等敏感信息）。
    func atomicWrite(_ data: Data, to url: URL) throws
    /// `agents.json` 最近一次有效内容的快照路径（`agents.json.last-good`）。
    var agentsLastGoodURL: URL { get }
    /// 将损坏文件复制为 `<name>.corrupt-<timestamp>` 备份并返回备份 URL；源文件不存在时返回 nil。
    func backupCorruptFileIfExists(_ url: URL) throws -> URL?
}
