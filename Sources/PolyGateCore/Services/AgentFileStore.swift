import Foundation

/// Agent 仓库持久化所需的文件能力端口；由适配器（ConfigStore）实现。
public protocol AgentFileStore: Sendable {
    /// `agents.json` 的完整路径。
    var agentsURL: URL { get }
    /// 确保数据目录存在并收紧权限。
    func ensureDirectory() throws
    /// 以临时文件 + 原子替换方式写入数据。
    func atomicWrite(_ data: Data, to url: URL) throws
}
