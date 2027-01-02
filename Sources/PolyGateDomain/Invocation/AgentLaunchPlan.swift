import Foundation

/// 托管插件 Agent 的实际启动计划；由启动解析器在创建会话前生成，
/// 替代 `AgentConfig.command`/`arguments` 作为进程启动参数（`/usr/bin/env` 直接 exec，不经 shell）。
public struct AgentLaunchPlan: Sendable, Equatable {
    /// 实际可执行文件绝对路径（托管 Bun 二进制）。
    public let executablePath: String
    /// 传给可执行文件的参数列表（插件入口绝对路径 + 清单参数）。
    public let arguments: [String]
    /// 追加到子进程环境的覆盖项（不包含 token）。
    public let environmentOverrides: [String: String]
    /// 前置到子进程 `PATH` 的目录（托管 Bun 所在目录），后接登录 shell 的 PATH。
    public let pathPrepend: String

    /// 创建启动计划。
    /// - Parameters:
    ///   - executablePath: 可执行文件绝对路径。
    ///   - arguments: 启动参数。
    ///   - environmentOverrides: 环境变量覆盖项。
    ///   - pathPrepend: `PATH` 前置目录。
    public init(
        executablePath: String,
        arguments: [String],
        environmentOverrides: [String: String] = [:],
        pathPrepend: String
    ) {
        self.executablePath = executablePath
        self.arguments = arguments
        self.environmentOverrides = environmentOverrides
        self.pathPrepend = pathPrepend
    }
}
