import Foundation
import PolyGateDomain

/// 探测终止仲裁：在探测子任务、超时与取消路径之间做一次性裁决，并跟踪唯一的强制终止任务。
private actor ProbeTerminator {
    /// 被探测的会话。
    private let session: any AgentSession
    /// 是否已有路径决定本次探测结果（成功或需要终止）。
    private var claimed = false
    /// 共享的强制终止任务；重复调用复用同一任务并等待完成。
    private var terminationTask: Task<Void, Never>?

    /// 创建仲裁者。
    /// - Parameter session: 超时、失败或取消时需要强制结束的探测会话。
    init(session: any AgentSession) {
        self.session = session
    }

    /// 探测成功返回前申请写入成功结果；已被超时/取消/失败接管时返回 `false`。
    func claimSuccess() -> Bool {
        guard !claimed else { return false }
        claimed = true
        return true
    }

    /// 超时、失败或取消路径申请接管探测结果；成功返回 `true` 表示由调用方决定结果。
    func claimTermination() -> Bool {
        guard !claimed else { return false }
        claimed = true
        return true
    }

    /// 取消路径尝试接管并终止会话；若探测已成功认领或已由其它路径接管，则等待既有终止而不重复强杀。
    func cancel() async {
        guard claimTermination() else { return }
        await terminate()
    }

    /// 强制结束探测会话；多个路径共享同一终止任务并等待其完成，避免结果先于进程终止返回。
    func terminate() async {
        if let terminationTask {
            await terminationTask.value
            return
        }
        let session = self.session
        let task = Task { await session.forceKill() }
        terminationTask = task
        await task.value
    }
}

/// 模型探测超时编排：并发执行 `probeObservation()` 与超时强制终止，先完成且成功认领的一方生效。
enum AgentObservationProbeRunner {
    /// 执行一次带超时的探测；取消、超时或失败时强制结束探测会话并等待终止完成（成功后的正常 shutdown 由调用方负责）。
    static func run(
        session: any AgentSession,
        probing: any AgentObservationProbing,
        timeout: Duration,
        mapError: @escaping @Sendable (Error) -> GatewayError
    ) async -> Result<AgentObservedInfo, GatewayError> {
        let timeoutText = InvocationFormatting.secondsText(timeout)
        let timeoutError = GatewayError(code: .timeout, message: "探测模型超时（\(timeoutText)s）")
        let cancelledError = GatewayError(code: .cancelled, message: "探测已取消")
        guard !Task.isCancelled else { return .failure(cancelledError) }
        let terminator = ProbeTerminator(session: session)
        return await withTaskGroup(of: Result<AgentObservedInfo, GatewayError>?.self) { group in
            group.addTask {
                await withTaskCancellationHandler {
                    if Task.isCancelled {
                        await terminator.cancel()
                        await terminator.terminate()
                        return nil
                    }
                    do {
                        let info = try await probing.probeObservation()
                        if Task.isCancelled {
                            await terminator.cancel()
                            await terminator.terminate()
                            return nil
                        }
                        guard await terminator.claimSuccess() else { return nil }
                        return .success(info)
                    } catch {
                        if Task.isCancelled {
                            await terminator.cancel()
                            await terminator.terminate()
                            return nil
                        }
                        guard await terminator.claimTermination() else { return nil }
                        await terminator.terminate()
                        return .failure(mapError(error))
                    }
                } onCancel: {
                    Task { await terminator.cancel() }
                }
            }
            group.addTask {
                do {
                    try await Task.sleep(for: timeout)
                } catch {
                    return nil
                }
                if Task.isCancelled { return nil }
                guard await terminator.claimTermination() else { return nil }
                await terminator.terminate()
                if Task.isCancelled { return nil }
                return .failure(timeoutError)
            }
            var first: Result<AgentObservedInfo, GatewayError>?
            while let next = await group.next() {
                guard let next else { continue }
                first = next
                group.cancelAll()
                break
            }
            if let first { return first }
            return .failure(Task.isCancelled ? cancelledError : timeoutError)
        }
    }
}
