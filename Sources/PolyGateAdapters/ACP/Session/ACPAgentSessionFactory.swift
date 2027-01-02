import Foundation
import PolyGateCore
import PolyGateDomain

/// 为每次调用创建独立的 `ACPAgentSession`（新进程、不复用）。
public struct ACPAgentSessionFactory: AgentSessionFactory {
    private let limits: GatewayLimits
    private let loginPath: String
    private let launchResolver: (any AgentLaunchResolving)?

    /// 创建会话工厂。
    /// - Parameters:
    ///   - limits: 子进程 stdout/stderr 的行长、缓冲与尾部裁剪限制。
    ///   - loginPath: 通过登录 shell 解析得到的 PATH，启动子进程时覆盖继承值。
    ///   - launchResolver: 可选托管插件启动解析器；`nil` 时所有 Agent 直接使用自身命令。
    public init(
        limits: GatewayLimits = .default,
        loginPath: String,
        launchResolver: (any AgentLaunchResolving)? = nil
    ) {
        self.limits = limits
        self.loginPath = loginPath
        self.launchResolver = launchResolver
    }

    /// 创建并启动一个独立 ACP 会话；只有子进程成功启动后才返回。
    /// - Parameters:
    ///   - config: 目标 Agent 启动命令、参数与环境。
    ///   - cwd: 会话工作目录，也是子进程当前目录。
    ///   - invocationID: 本次调用的唯一标识，用于隔离权限请求等跨会话状态。
    /// - Throws: 托管运行时解析失败时抛出 `.runtimeNotInstalled`、`.pluginNotInstalled`、
    ///   `.pluginIntegrityFailed`、`.pluginIncompatible`；子进程启动失败时抛出 `.targetExited`；
    ///   调用方任务取消时回收子进程并抛出 `CancellationError`。
    public func makeSession(config: AgentConfig, cwd: String, invocationID: String) async throws -> any AgentSession {
        try Task.checkCancellation()
        let launchPlan = try await launchResolver?.resolveLaunchPlan(for: config)
        try Task.checkCancellation()
        let session = ACPAgentSession(
            config: config,
            cwd: cwd,
            invocationID: invocationID,
            limits: limits,
            loginPath: loginPath,
            launchPlan: launchPlan
        )
        try Task.checkCancellation()
        try await session.start()
        if Task.isCancelled {
            // 启动期间调用方已取消：先回收刚启动的子进程再抛出取消，避免泄漏。
            await session.forceKill()
            throw CancellationError()
        }
        return session
    }
}
