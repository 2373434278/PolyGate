import Foundation
import PolyGateDomain

/// 探测超时标记：超时子任务先置位再 forceKill，避免探测失败结果抢在超时结果之前返回。
private actor ProbeTimeoutFlag {
    private var marked = false

    /// 标记探测已超时；若此前未被标记则返回 `true`。
    func markIfUnmarked() -> Bool {
        guard !marked else { return false }
        marked = true
        return true
    }
    /// 超时是否已触发。
    var isMarked: Bool { marked }
}

/// 模型探测超时编排：并发执行 `probeObservation()` 与超时强制终止，先完成者生效。
enum AgentObservationProbeRunner {
    /// 执行一次带超时的探测；超时或失败时强制结束探测会话（成功后的正常 shutdown 由调用方负责）。
    static func run(
        session: any AgentSession,
        probing: any AgentObservationProbing,
        timeout: Duration,
        mapError: @escaping @Sendable (Error) -> GatewayError
    ) async -> Result<AgentObservedInfo, GatewayError> {
        let timeoutText = InvocationFormatting.secondsText(timeout)
        let timeoutError = GatewayError(code: .timeout, message: "探测模型超时（\(timeoutText)s）")
        let cancelledError = GatewayError(code: .cancelled, message: "探测已取消")
        let timeoutFlag = ProbeTimeoutFlag()
        return await withTaskGroup(of: Result<AgentObservedInfo, GatewayError>?.self) { group in
            group.addTask {
                await withTaskCancellationHandler {
                    do {
                        let info = try await probing.probeObservation()
                        if await timeoutFlag.isMarked || Task.isCancelled { return nil }
                        return .success(info)
                    } catch {
                        if await timeoutFlag.isMarked { return nil }
                        if !Task.isCancelled {
                            await session.forceKill()
                            return .failure(mapError(error))
                        }
                        await session.forceKill()
                        return nil
                    }
                } onCancel: {
                    // 仅当探测子任务仍在运行且超时尚未接管终止时，取消才需要强制结束会话。
                    // 成功后的 group.cancelAll() 不会触发这里（探测子任务已完成），
                    // 超时分支已先置位并调用 forceKill，不再重复终止。
                    Task {
                        if !(await timeoutFlag.isMarked) {
                            await session.forceKill()
                        }
                    }
                }
            }
            group.addTask {
                do {
                    try await Task.sleep(for: timeout)
                } catch {
                    return nil
                }
                if Task.isCancelled { return nil }
                guard await timeoutFlag.markIfUnmarked() else { return nil }
                await session.forceKill()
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
