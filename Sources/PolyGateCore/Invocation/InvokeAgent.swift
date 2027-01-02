import Foundation
import PolyGateDomain

/// `InvokeAgent` 的输入。
public struct InvokeAgentCommand: Sendable, Equatable {
    /// 调用者上下文：来源、已走过的调用链 path 与父调用 id；外部直接调用来源为 `.external`。
    public var caller: CallerContext
    /// 目标 Agent 的 id（必须存在于 `AgentRegistry` 且处于启用状态）。
    public var targetAgentID: String
    /// 发送给目标 Agent 的提示文本；不能为空，UTF-8 字节数不得超过 `GatewayLimits.maxPromptBytes`。
    public var prompt: String
    /// 显式工作目录（绝对路径）；nil 时依次继承父调用 cwd 或用户主目录。
    public var cwd: String?
    /// 期望的会话模型 id；首尾空白会被去除，nil 或纯空白表示不指定。
    public var model: String?
    /// 本次调用的审批模式覆盖；nil 表示沿用目标 Agent 的 `approvalMode` 配置。
    public var approvalMode: ApprovalMode?

    /// 创建调用命令。
    /// - Parameters:
    ///   - caller: 调用者上下文。
    ///   - targetAgentID: 目标 Agent 的 id。
    ///   - prompt: 提示文本。
    ///   - cwd: 显式工作目录；默认 nil 表示按父调用或用户主目录解析。
    ///   - model: 期望模型 id；默认 nil 表示不指定。
    ///   - approvalMode: 审批模式覆盖；默认 nil 表示沿用目标 Agent 配置。
    public init(
        caller: CallerContext,
        targetAgentID: String,
        prompt: String,
        cwd: String? = nil,
        model: String? = nil,
        approvalMode: ApprovalMode? = nil
    ) {
        self.caller = caller
        self.targetAgentID = targetAgentID
        self.prompt = prompt
        self.cwd = cwd
        self.model = model
        self.approvalMode = approvalMode
    }
}

/// Chain 在处理器之间传递的上下文。
/// 前置处理器填充校验结果，后续处理器消费并继续传递。
struct ChainContext: Sendable {
    /// 调用命令（进入链前已完成参数与模型 id 规范化）。
    let command: InvokeAgentCommand
    /// `TargetValidationHandler` 校验通过后的目标配置；尚未执行该步时为 nil。
    var target: AgentConfig?
    /// 截至当前步骤的调用链路径（含已加入的目标 id），用于循环与深度校验。
    var path: [String]
    /// `ConcurrencyGateHandler` 预占的并发名额票据，供 `InvocationCoordinator.start` 消费；未到该步时为 nil。
    var ticket: ReservationTicket?
    /// 调用记录创建后立即回传 invocationID 的回调，用于把外部取消精确转发到该调用。
    let onStarted: @Sendable (String) async -> Void

    /// 创建链上下文。
    /// - Parameters:
    ///   - command: 调用命令。
    ///   - target: 已解析的目标配置，默认 nil。
    ///   - path: 初始调用链路径，默认空。
    ///   - ticket: 已预占的并发名额票据，默认 nil。
    ///   - onStarted: 调用记录创建后的 invocationID 回调。
    init(
        command: InvokeAgentCommand,
        target: AgentConfig? = nil,
        path: [String] = [],
        ticket: ReservationTicket? = nil,
        onStarted: @escaping @Sendable (String) async -> Void
    ) {
        self.command = command
        self.target = target
        self.path = path
        self.ticket = ticket
        self.onStarted = onStarted
    }
}

/// Chain of Responsibility 处理器。
protocol InvocationChainHandler: Sendable {
    /// 处理当前链步骤并委托下一处理器。
    /// - Parameter context: 处理器之间传递的链上下文。
    /// - Returns: 整条链完成后的最终调用结果。
    /// - Throws: 校验、并发或执行失败时抛出 `GatewayError`。
    func handle(_ context: ChainContext) async throws -> AgentCallResult
}

/// 1. 目标存在且 `enabled`，否则 `AGENT_NOT_FOUND` / `AGENT_DISABLED`。
struct TargetValidationHandler: InvocationChainHandler {
    private let registry: any AgentRegistry
    private let next: any InvocationChainHandler

    /// 创建目标校验处理器。
    /// - Parameters:
    ///   - registry: 用于按 id 查询 Agent 配置的仓库。
    ///   - next: 校验通过后调用的下一处理器。
    init(registry: any AgentRegistry, next: any InvocationChainHandler) {
        self.registry = registry
        self.next = next
    }

    /// 校验目标存在且已启用：不存在抛 `.agentNotFound`，停用抛 `.agentDisabled`；
    /// 通过后把目标配置写入上下文并继续。
    func handle(_ context: ChainContext) async throws -> AgentCallResult {
        let target = try await Self.validate(
            targetID: context.command.targetAgentID,
            registry: registry
        )
        var nextContext = context
        nextContext.target = target
        return try await next.handle(nextContext)
    }

    /// 目标校验的唯一规则实现：存在且已启用。
    static func validate(targetID: String, registry: any AgentRegistry) async throws -> AgentConfig {
        guard let target = await registry.find(id: targetID) else {
            throw GatewayError(code: .agentNotFound, message: "未找到 Agent：\(targetID)")
        }
        guard target.enabled else {
            throw GatewayError(code: .agentDisabled, message: "Agent 已停用：\(target.name)")
        }
        return target
    }
}

/// 2. 自调用 → `SELF_CALL_REJECTED`；目标已在 caller.path → `RECURSION_REJECTED`；
///    加入目标后 `path.count <= maxDepth`，否则 `DEPTH_EXCEEDED`（外部首次调用深度为 1）。
struct RecursionGuardHandler: InvocationChainHandler {
    private let limits: GatewayLimits
    private let next: any InvocationChainHandler

    /// 创建递归防护处理器。
    /// - Parameters:
    ///   - limits: 最大调用深度限制。
    ///   - next: 校验通过后调用的下一处理器。
    init(limits: GatewayLimits, next: any InvocationChainHandler) {
        self.limits = limits
        self.next = next
    }

    /// 依次校验自调用（`.selfCallRejected`）、目标已在祖先路径（`.recursionRejected`）与加入目标后的
    /// 深度是否超过 `limits.maxDepth`（`.depthExceeded`）；通过后把目标追加到上下文 path 并继续。
    func handle(_ context: ChainContext) async throws -> AgentCallResult {
        let newPath = try Self.validate(
            targetID: context.command.targetAgentID,
            caller: context.command.caller,
            path: context.path,
            limits: limits
        )
        var nextContext = context
        nextContext.path = newPath
        return try await next.handle(nextContext)
    }

    /// 递归校验的唯一规则实现：自调用 → 祖先循环 → 深度上限；返回含目标的调用链。
    static func validate(
        targetID: String,
        caller: CallerContext,
        path: [String],
        limits: GatewayLimits
    ) throws -> [String] {
        if let callingAgentID = caller.callingAgentID, callingAgentID == targetID {
            throw GatewayError(code: .selfCallRejected, message: "Agent 不能调用自身：\(callingAgentID)")
        }
        if path.contains(targetID) {
            throw GatewayError(
                code: .recursionRejected,
                message: "检测到循环调用：\(path.joined(separator: " → ")) → \(targetID)"
            )
        }
        let newPath = path + [targetID]
        guard newPath.count <= limits.maxDepth else {
            throw GatewayError(
                code: .depthExceeded,
                message: "调用深度 \(newPath.count) 超过上限 \(limits.maxDepth)"
            )
        }
        return newPath
    }
}

/// 并发名额门控的唯一规则实现，供协调器与预检共用。
enum ConcurrencyPolicy {
    /// 活动调用数 + 预占数达到上限时抛 `BUSY`。
    static func validate(active: Int, reserved: Int, maxConcurrent: Int) throws {
        guard active + reserved < maxConcurrent else {
            throw GatewayError(
                code: .busy,
                message: "并发调用已达上限 \(maxConcurrent)，请稍后重试"
            )
        }
    }
}

/// 3. 原子预占并发名额；全局活动调用数已达 `maxConcurrent` 时立即 `BUSY`，不排队。
///    后续步骤失败（未创建调用记录）时释放预占；已被 `start` 消费的票据释放为空操作。
struct ConcurrencyGateHandler: InvocationChainHandler {
    private let coordinator: any InvocationCoordinating
    private let next: any InvocationChainHandler

    /// 创建并发门控处理器。
    /// - Parameters:
    ///   - coordinator: 负责原子预占与释放并发名额的协调器。
    ///   - next: 预占成功后调用的下一处理器。
    init(coordinator: any InvocationCoordinating, next: any InvocationChainHandler) {
        self.coordinator = coordinator
        self.next = next
    }

    /// 原子预占一个全局并发名额；满载时 `reserveSlot` 抛出 `.busy` 且不排队。
    /// 预占成功后票据写入上下文；若后续步骤抛出错误，则释放预占并原样重抛。
    func handle(_ context: ChainContext) async throws -> AgentCallResult {
        let ticket = try await coordinator.reserveSlot()
        var nextContext = context
        nextContext.ticket = ticket
        do {
            return try await next.handle(nextContext)
        } catch {
            await coordinator.releaseReservation(ticket)
            throw error
        }
    }
}

/// 4. 解析 cwd、创建调用记录并交给 `InvocationCoordinator` 执行，等待最终结果。
///    支持调用方 Task 取消：取消时调用 `coordinator.cancel(invocationID:)`。
struct ExecuteInvocationHandler: InvocationChainHandler {
    private let coordinator: any InvocationCoordinating

    /// 创建执行处理器。
    /// - Parameter coordinator: 负责创建、跟踪、取消调用并等待结果的协调器。
    init(coordinator: any InvocationCoordinating) {
        self.coordinator = coordinator
    }

    /// 确认目标已通过前置校验、父调用仍存活并解析 cwd，随后创建调用记录交给协调器执行并等待最终结果。
    /// 调用方 Task 取消时，会把取消转发到 `coordinator.cancel(invocationID:)`。
    /// - Parameter context: 已完成目标、递归与并发预占的链上下文。
    /// - Returns: 子进程执行的最终调用结果。
    /// - Throws: 缺少目标（`.invalidArgument`）、父调用已结束（`.cancelled`）、cwd 无效（`.invalidCwd`）
    ///   或调用执行失败时抛出。
    func handle(_ context: ChainContext) async throws -> AgentCallResult {
        guard let target = context.target else {
            throw GatewayError(code: .invalidArgument, message: "缺少目标 Agent 校验结果")
        }
        try await Self.validateParent(caller: context.command.caller, coordinator: coordinator)
        let cwd = try await Self.resolveCWD(
            explicit: context.command.cwd,
            caller: context.command.caller,
            coordinator: coordinator
        )
        let request = InvocationRequest(
            caller: context.command.caller,
            target: target,
            path: context.path,
            cwd: cwd,
            prompt: context.command.prompt,
            model: context.command.model,
            approvalMode: context.command.approvalMode,
            ticket: context.ticket
        )
        if Task.isCancelled {
            throw GatewayError(code: .cancelled, message: "调用已被取消")
        }
        let invocationID = try await coordinator.start(request)
        await context.onStarted(invocationID)
        return try await withTaskCancellationHandler {
            try await coordinator.waitForResult(invocationID: invocationID)
        } onCancel: {
            Task { await coordinator.cancel(invocationID: invocationID) }
        }
    }

    /// 父调用（若存在）必须仍处于活动状态，否则 `CANCELLED`。
    static func validateParent(caller: CallerContext, coordinator: any InvocationCoordinating) async throws {
        if let parentID = caller.parentInvocationID,
           await !coordinator.isActiveInvocation(parentID) {
            throw GatewayError(code: .cancelled, message: "父调用已结束或已被清除：\(parentID)")
        }
    }

    /// cwd 解析顺序：显式参数 → 父调用 cwd → 用户主目录；
    /// 必须存在且是目录，并转换为解析过符号链接的绝对路径，否则 `INVALID_CWD`。
    static func resolveCWD(
        explicit: String?,
        caller: CallerContext,
        coordinator: any InvocationCoordinating
    ) async throws -> String {
        let base: String
        if let explicit {
            guard explicit.hasPrefix("/") else {
                throw GatewayError(code: .invalidCwd, message: "cwd 必须是绝对路径：\(explicit)")
            }
            base = explicit
        } else if let parentID = caller.parentInvocationID {
            guard let snapshot = await coordinator.snapshot(invocationID: parentID) else {
                throw GatewayError(code: .cancelled, message: "父调用已结束或已被清除：\(parentID)")
            }
            guard await coordinator.isActiveInvocation(parentID) else {
                throw GatewayError(code: .cancelled, message: "父调用已结束或已被清除：\(parentID)")
            }
            base = snapshot.cwd
        } else {
            base = FileManager.default.homeDirectoryForCurrentUser.path
        }

        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: base, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw GatewayError(code: .invalidCwd, message: "cwd 不存在或不是目录：\(base)")
        }
        let resolved = URL(fileURLWithPath: base).resolvingSymlinksInPath().path
        var resolvedIsDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: resolved, isDirectory: &resolvedIsDirectory), resolvedIsDirectory.boolValue else {
            throw GatewayError(code: .invalidCwd, message: "cwd 无法解析为目录：\(base)")
        }
        return resolved
    }
}

/// 调用核心用例（Command）：参数校验 → 固定顺序的 Chain → `InvocationCoordinator`。
public struct InvokeAgent: Sendable {
    private let registry: any AgentRegistry
    private let coordinator: any InvocationCoordinating
    private let limits: GatewayLimits
    private let chain: any InvocationChainHandler

    /// 创建调用用例，并按固定顺序装配处理器链：
    /// TargetValidation → RecursionGuard → ConcurrencyGate → ExecuteInvocation。
    /// - Parameters:
    ///   - registry: Agent 配置仓库。
    ///   - coordinator: 调用生命周期与并发名额协调器。
    ///   - limits: 深度、并发与 prompt 大小等限制配置。
    public init(registry: any AgentRegistry, coordinator: InvocationCoordinator, limits: GatewayLimits) {
        self.init(
            registry: registry,
            coordinator: coordinator as any InvocationCoordinating,
            limits: limits
        )
    }

    /// 面向 Core 内部测试的装配入口：可注入任意 `InvocationCoordinating` 实现。
    init(registry: any AgentRegistry, coordinator: any InvocationCoordinating, limits: GatewayLimits) {
        self.registry = registry
        self.coordinator = coordinator
        self.limits = limits
        let execute = ExecuteInvocationHandler(coordinator: coordinator)
        let gate = ConcurrencyGateHandler(coordinator: coordinator, next: execute)
        let recursion = RecursionGuardHandler(limits: limits, next: gate)
        let validation = TargetValidationHandler(registry: registry, next: recursion)
        self.chain = validation
    }

    /// 执行调用命令，不关心 invocationID 回调（等价于传入空 `onStarted`）。
    /// - Parameter command: 调用命令。
    /// - Returns: 目标 Agent 的最终调用结果。
    /// - Throws: 参数校验、目标/递归/并发校验或执行失败时抛出 `GatewayError`。
    public func call(_ command: InvokeAgentCommand) async throws -> AgentCallResult {
        try await call(command, onStarted: { _ in })
    }

    /// `onStarted` 在调用记录创建后立即回调 invocationID；
    /// MCP 工具 handler 用它把 MCP 客户端任务取消精确转发到 `coordinator.cancel(invocationID:)`。
    public func call(
        _ command: InvokeAgentCommand,
        onStarted: @escaping @Sendable (String) async -> Void
    ) async throws -> AgentCallResult {
        let normalized = try Self.validateAndNormalize(command, limits: limits)
        let context = ChainContext(
            command: normalized,
            path: normalized.caller.path,
            onStarted: onStarted
        )
        return try await chain.handle(context)
    }

    /// 参数校验与模型 id 规范化的唯一实现，供 `call` 与 `precheck` 共用。
    static func validateAndNormalize(_ command: InvokeAgentCommand, limits: GatewayLimits) throws -> InvokeAgentCommand {
        if command.prompt.isEmpty {
            throw GatewayError(code: .invalidArgument, message: "prompt 不能为空")
        }
        let promptBytes = command.prompt.utf8.count
        if promptBytes > limits.maxPromptBytes {
            throw GatewayError(
                code: .promptTooLarge,
                message: "prompt 大小为 \(promptBytes) 字节，超过 \(limits.maxPromptBytes) 字节上限"
            )
        }
        var normalized = command
        normalized.model = Self.normalizedModel(command.model)
        if let approvalMode = command.approvalMode {
            guard let normalizedMode = approvalMode.normalized() else {
                throw GatewayError(code: .invalidArgument, message: "审批模式 id 不能为空")
            }
            normalized.approvalMode = normalizedMode
        }
        return normalized
    }

    /// 模型 id 首尾空白去除；空串按未指定处理。
    static func normalizedModel(_ model: String?) -> String? {
        guard let trimmed = model?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else { return nil }
        return trimmed
    }

    // MARK: - 无副作用预检（供 App 的发起调用弹窗使用）

    /// 按真实 Chain 的顺序执行校验：TargetValidation → RecursionGuard → ConcurrencyGate → Execute。
    /// 不预占并发名额、不创建调用记录、不启动子进程。
    public func precheck(_ command: InvokeAgentCommand) async -> InvokePrecheckReport {
        var steps: [PrecheckStep] = [
            PrecheckStep(
                key: "target",
                title: "TargetValidation",
                subtitle: "目标存在 / 启用 / 参数与 cwd",
                passed: false
            ),
            PrecheckStep(
                key: "recursion",
                title: "RecursionGuard",
                subtitle: "自调用 / 循环 / 深度 ≤ \(limits.maxDepth)",
                passed: false
            ),
            PrecheckStep(
                key: "concurrency",
                title: "ConcurrencyGate",
                subtitle: "预占并发名额（全局 ≤ \(limits.maxConcurrent)）",
                passed: false
            ),
            PrecheckStep(
                key: "execute",
                title: "ExecuteInvocation",
                subtitle: "创建快照并启动 ACP 子进程",
                passed: false
            )
        ]

        func failure(step: Int, code: GatewayErrorCode, message: String, cwd: String? = nil, path: [String] = []) -> InvokePrecheckReport {
            steps[step].passed = false
            steps[step].code = code
            steps[step].detail = message
            return InvokePrecheckReport(
                ok: false,
                steps: steps,
                code: code,
                message: message,
                resolvedCwd: cwd,
                path: path
            )
        }

        let normalized: InvokeAgentCommand
        do {
            normalized = try Self.validateAndNormalize(command, limits: limits)
        } catch let error as GatewayError {
            return failure(step: 0, code: error.code, message: error.message)
        } catch {
            return failure(step: 0, code: .invalidArgument, message: error.localizedDescription)
        }
        let model = normalized.model
        let promptBytes = command.prompt.utf8.count
        // 1. TargetValidation（复用真实链的规则）
        do {
            let target = try await TargetValidationHandler.validate(
                targetID: normalized.targetAgentID,
                registry: registry
            )
            steps[0].passed = true
            steps[0].detail = "「\(target.name)」已启用 · 模型 \(model ?? "未上报") · prompt \(promptBytes) B"
        } catch let error as GatewayError {
            return failure(step: 0, code: error.code, message: error.message)
        } catch {
            return failure(step: 0, code: .agentNotFound, message: error.localizedDescription)
        }

        // 2. RecursionGuard（复用真实链的规则）
        let nextPath: [String]
        do {
            nextPath = try RecursionGuardHandler.validate(
                targetID: normalized.targetAgentID,
                caller: normalized.caller,
                path: normalized.caller.path,
                limits: limits
            )
            steps[1].passed = true
            steps[1].detail = "自调用与祖先循环均未命中；预计深度 \(nextPath.count)/\(limits.maxDepth)"
        } catch let error as GatewayError {
            let displayPath = normalized.caller.path + [normalized.targetAgentID]
            return failure(step: 1, code: error.code, message: error.message, path: displayPath)
        } catch {
            return failure(step: 1, code: .recursionRejected, message: error.localizedDescription)
        }

        // 3. ConcurrencyGate（单次原子读取 active + reserved + 准入闸门状态）
        let usage = await coordinator.concurrencyUsage()
        do {
            if usage.admissionBlocked {
                throw GatewayError(code: .busy, message: "运行时正在切换，请稍后重试")
            }
            try ConcurrencyPolicy.validate(
                active: usage.active,
                reserved: usage.reserved,
                maxConcurrent: limits.maxConcurrent
            )
            steps[2].passed = true
            steps[2].detail = "当前活动 \(usage.active)/\(limits.maxConcurrent)，预占 1 个名额"
        } catch let error as GatewayError {
            return failure(step: 2, code: error.code, message: error.message, path: nextPath)
        } catch {
            return failure(step: 2, code: .busy, message: error.localizedDescription, path: nextPath)
        }

        // 4. ExecuteInvocation：父调用存活校验与 cwd 解析均复用真实执行阶段
        let resolvedCwd: String
        do {
            try await ExecuteInvocationHandler.validateParent(
                caller: normalized.caller,
                coordinator: coordinator
            )
            resolvedCwd = try await ExecuteInvocationHandler.resolveCWD(
                explicit: normalized.cwd,
                caller: normalized.caller,
                coordinator: coordinator
            )
        } catch let error as GatewayError {
            return failure(step: 3, code: error.code, message: error.message, path: nextPath)
        } catch {
            return failure(step: 3, code: .invalidCwd, message: error.localizedDescription, path: nextPath)
        }
        steps[3].passed = true
        steps[3].detail = "cwd 可解析；将创建 Invocation（深度 \(nextPath.count)），启动独立 ACP 子进程；支持 HTTP MCP 的 Agent 将注入 polygate"
        return InvokePrecheckReport(
            ok: true,
            steps: steps,
            message: "预检链全部通过",
            resolvedCwd: resolvedCwd,
            path: nextPath
        )
    }
}
