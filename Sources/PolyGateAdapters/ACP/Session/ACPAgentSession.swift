import ACPModel
import Foundation
import os
import PolyGateCore
import PolyGateDomain

/// ACP v1 stdio 客户端会话：每次调用独立启动一个子进程（`/usr/bin/env <command> <args>`，不经过 shell）。
/// 帧为每行一个 JSON-RPC 2.0 对象；stdout 单行上限 4 MiB；非法帧立即 `PROTOCOL_ERROR` 并终止进程。
/// 本文件仅声明 actor 状态与初始化；协议 API 见 `ACPAgentSession+Protocol.swift`，进程与帧传输见 `ACPAgentSession+Transport.swift`。
public actor ACPAgentSession: AgentSession, ProtocolFrameReporting, ModelConfigurableSession, ApprovalModeConfigurable, AgentObservationProbing {
    /// `events` 流的最大缓冲事件数；溢出时丢弃最新的普通事件，权限请求另行可靠投递。
    static let eventBufferLimit = 1024
    /// 会话向外发布的事件流，包含更新、权限请求与（未注册处理器时的）协议帧。
    public nonisolated let events: AsyncStream<AgentSessionEvent>
    /// `events` 的底层 continuation；`AsyncStream.Continuation` 本身线程安全，`yield` 可在任意上下文调用；
    /// `finish()` 仅通过 actor 隔离的 `finishEventsIfNeeded()` 调用，保证最多执行一次。
    nonisolated let continuation: AsyncStream<AgentSessionEvent>.Continuation
    /// 已注册的协议帧处理器；设置后协议帧不再进入 `events` 流，而是按产生顺序串行回调。
    var protocolFrameHandler: (@Sendable (ProtocolFrame) async -> Void)?
    /// 当前正在排空待转发帧队列的后台任务；队列为空时自动置空。
    var protocolForwardTask: Task<Void, Never>?
    /// 待转发给 `protocolFrameHandler` 的有界帧队列；最多保留最近 1024 帧。
    var frameSpool = ACPProtocolFrameSpool()
    /// 串行执行标准输入写入的 GCD 队列，保证并发请求帧不会交错写入同一管道。
    let writeQueue = DispatchQueue(label: "com.polygate.acp.stdin")

    let config: AgentConfig
    /// 当前 Agent 的权限模式策略（由 Agent 标识解析）；决定期望 configId、模式 id 与是否支持。
    let permissionModePolicy: PermissionModePolicy?
    let cwd: String
    let invocationID: String
    let limits: GatewayLimits
    let loginPath: String
    /// 托管插件解析出的启动计划；nil 表示直接使用 `config.command`/`arguments`。
    let launchPlan: AgentLaunchPlan?
    let logger: Logger

    /// 当前 ACP 子进程；启动失败或尚未启动时为 `nil`。
    var process: Process?
    /// 子进程标准输入写端；关闭后置空，后续写入直接失败。
    var stdinHandle: FileHandle?
    /// 标准输入是否已关闭；一旦为 `true` 不会再重新打开。
    var stdinClosed = false
    /// 是否已收到子进程终止回调；用于让等待退出与收尾逻辑幂等。
    var processExited = false
    /// 子进程退出码；仅在终止回调中写入一次。
    var exitStatus: Int32?
    /// 是否已处理 stdout EOF 或退出后兜底收尾；避免重复执行收尾。
    var stdoutEOFHandled = false
    /// 会话是否已终态收尾；确保所有 pending 请求只失败一次。
    var finalized = false

    /// 正在执行的关闭任务；并发调用 `shutdown()` 时复用同一任务。
    var shutdownTask: Task<Void, Never>?
    /// 当前模型对应的 ACP 配置项 id；`session/new` 解析到模型项后更新，未识别时回退为 `"model"`。
    var modelConfigID = "model"
    /// 当前会话的权限模式配置；未观测到模式项时为 `nil`。
    var modeConfiguration: ACPModeConfiguration?
    /// 是否已收到取消请求；用于关闭时等待会话收尾以及决定退出错误的分类。
    var cancelRequested = false
    /// 首个协议违规错误；一旦设置，所有请求与终止原因都以它为准。
    var protocolFailure: GatewayError?
    /// 会话终态错误；由退出、协议违规或强制收尾确定，供后续请求直接抛出。
    var terminalError: GatewayError?

    /// stdout 行分帧缓冲；超过 `limits.maxLineBytes` 且仍无换行即视为协议违规。
    var stdoutFramer: ACPFramingBuffer
    /// 仅保留最近 `limits.stderrRingBytes` 字节的 stderr 环形缓冲，用于错误附带的尾部诊断。
    var stderrRing: ACPStderrTailBuffer
    /// 已从 initialize/session/new/配置更新中解析出的 Agent 能力与模型快照。
    var observedInfo: AgentObservedInfo?
    /// 下一个 JSON-RPC 请求 id；从 1 开始单调递增。
    var nextRequestID = 1
    /// 按 JSON-RPC id 索引的待决请求；保存 continuation、method 与可选错误码以便映射错误并完成收尾。
    var pending: [RequestId: (continuation: CheckedContinuation<Result<JsonValue, GatewayError>, Never>, method: String, rpcErrorCode: GatewayErrorCode?)] = [:]
    /// 本地权限请求 id（带 invocationID 命名空间）到对端原始 JSON-RPC id 的映射；应答或会话失败时清理。
    var pendingPermissionIDs: [String: RequestId] = [:]
    /// 子代理会话所有权表：父会话与已声明子会话映射。
    var subagentOwnership = ACPSubagentOwnership()
    /// stdout/stderr 后台读取任务；保留引用以避免被提前释放，并便于生命周期管理。
    var readerTasks: [Task<Void, Never>] = []
    /// stdout 读端句柄；保留至会话终态，避免 detached 读取任务仍在阻塞时描述符被提前关闭或复用。
    var stdoutReaderHandle: FileHandle?
    /// stderr 读端句柄；保留至会话终态，避免 detached 读取任务仍在阻塞时描述符被提前关闭或复用。
    var stderrReaderHandle: FileHandle?
    /// `events` 流是否已 `finish()`；保证事件流只结束一次。
    var eventsFinished = false
    /// 进程已退出但 stdout 尚未 EOF 时的兜底收尾任务（800ms）。
    var exitFallbackTask: Task<Void, Never>?
    /// 可靠事件重试任务：事件流缓冲已满时重试投递；会话收尾时统一取消。
    var droppedEventRetryTasks: [UUID: Task<Void, Never>] = [:]

    /// 创建会话对象（仅供 `ACPAgentSessionFactory` 使用）；此时不启动子进程，需随后调用 `start()`。
    /// - Parameters:
    ///   - config: Agent 启动命令、参数与环境变量。
    ///   - cwd: 子进程工作目录。
    ///   - invocationID: 本次调用的唯一标识，用于隔离权限请求等状态。
    ///   - limits: stdout 行长与 stderr 缓冲/尾部限制。
    ///   - loginPath: 覆盖子进程 `PATH` 的登录 shell 解析结果。
    init(
        config: AgentConfig,
        cwd: String,
        invocationID: String,
        limits: GatewayLimits,
        loginPath: String,
        launchPlan: AgentLaunchPlan? = nil
    ) {
        self.config = config
        self.permissionModePolicy = PermissionModePolicy.policy(for: config)
        self.cwd = cwd
        self.invocationID = invocationID
        self.limits = limits
        self.loginPath = loginPath
        self.launchPlan = launchPlan
        self.logger = Logger(subsystem: "dev.polygate.app", category: "acp")
        self.stdoutFramer = ACPFramingBuffer(maxLineBytes: limits.maxLineBytes)
        self.stderrRing = ACPStderrTailBuffer(maxBytes: limits.stderrRingBytes)
        let (stream, cont) = AsyncStream<AgentSessionEvent>.makeStream(
            bufferingPolicy: .bufferingOldest(Self.eventBufferLimit)
        )
        self.events = stream
        self.continuation = cont
    }
}
