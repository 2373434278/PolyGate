import CoreFoundation
import Darwin
import Dispatch
import Foundation
import os
import PolyGateCore
import PolyGateDomain

extension ACPAgentSession {
    // MARK: - 进程启动

    /// 由 `ACPAgentSessionFactory` 在返回会话前调用：启动子进程并开始读取 stdout/stderr。
    func start() async throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = [config.command] + config.arguments
        process.currentDirectoryURL = URL(fileURLWithPath: cwd)

        // 继承 App 环境，合并 Agent 配置；PATH 用登录 shell 解析结果覆盖。不记录环境变量值。
        var environment = ProcessInfo.processInfo.environment
        for (key, value) in config.environment {
            environment[key] = value
        }
        environment["PATH"] = loginPath
        process.environment = environment

        let stdinPipe = Pipe()
        // 管道读端关闭时返回 EPIPE 而不是向进程发送 SIGPIPE，让写入失败进入 handleWriteFailure。
        _ = fcntl(stdinPipe.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardInput = stdinPipe
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        self.process = process
        self.stdinHandle = stdinPipe.fileHandleForWriting
        // 必须在 run() 之前安装终止回调，避免子进程立即退出时丢失退出通知。
        process.terminationHandler = { [weak self] finished in
            let status = finished.terminationStatus
            Task { await self?.processDidExit(status: status) }
        }
        do {
            try process.run()
        } catch {
            self.process = nil
            self.stdinHandle = nil
            process.terminationHandler = nil
            throw GatewayError(
                code: .targetExited,
                message: "无法启动子进程：\(config.command)（\(error.localizedDescription)）"
            )
        }

        startStdoutReader(handle: stdoutPipe.fileHandleForReading)
        startStderrReader(handle: stderrPipe.fileHandleForReading)
    }

    // MARK: - 关闭

    /// 关闭序列：取消时等会话收尾最多 2 秒 → stdin.close() → 等 1 秒 → terminate() → 等 1 秒 → kill()。
    /// 执行关闭序列：取消时先给会话最多 2 秒收尾，再关闭 stdin、终止并最终强制结束子进程；重复调用复用同一任务。
    public func shutdown() async {
        if let task = shutdownTask {
            await task.value
            return
        }
        let task = Task { [weak self] in
            guard let self else { return }
            await self.performShutdown()
        }
        shutdownTask = task
        await task.value
    }

    /// 按“可选取消等待 → 关闭 stdin → terminate → SIGKILL”的顺序收尾并完成终态处理。
    private func performShutdown() async {
        guard let process else {
            finishEventsIfNeeded()
            return
        }

        if cancelRequested && !processExited {
            // 等会话收尾：进程退出或待决的 prompt 请求拿到响应，最多 2 秒
            let deadline = ContinuousClock.now.advanced(by: .seconds(GatewayTeardown.cancelWaitSeconds))
            while !processExited && !pending.isEmpty && ContinuousClock.now < deadline {
                try? await Task.sleep(for: .milliseconds(10))
            }
        }

        if !processExited {
            closeStdinLocked()
            await waitForExit(process, timeout: .seconds(GatewayTeardown.stdinCloseWaitSeconds))
        }

        if !processExited {
            process.terminate()
            await waitForExit(process, timeout: .seconds(GatewayTeardown.terminateWaitSeconds))
        }

        if !processExited && process.isRunning {
            kill(process.processIdentifier, SIGKILL)
            await waitForExit(process, timeout: .milliseconds(GatewayTeardown.sigkillWaitMilliseconds))
        }

        closeStdinLocked()
        forceFinalizeIfNeeded()
    }

    /// App 退出兜底：直接强杀。
    /// App 退出时的兜底：立即 `SIGKILL` 子进程、关闭 stdin 并完成终态收尾。
    public func forceKill() async {
        if let process, process.isRunning {
            kill(process.processIdentifier, SIGKILL)
        }
        closeStdinLocked()
        forceFinalizeIfNeeded()
    }

    /// 任意强制收尾路径都必须失败所有 pending continuation，不能只依赖 stdout EOF。
    private func forceFinalizeIfNeeded() {
        exitFallbackTask?.cancel()
        if !finalized {
            finalized = true
            let error = exitError()
            terminalError = error
            failAllPending(error)
        }
        finishEventsIfNeeded()
    }

    // MARK: - stdout 帧读取

    /// 启动 detached 后台任务以 64 KiB 块读取 stdout；遇到 EINTR 重试，EOF 后触发收尾。
    private func startStdoutReader(handle: FileHandle) {
        let descriptor = handle.fileDescriptor
        let task = Task.detached { [weak self] in
            var buffer = [UInt8](repeating: 0, count: 65_536)
            while true {
                let count = buffer.withUnsafeMutableBytes { raw in
                    Darwin.read(descriptor, raw.baseAddress, raw.count)
                }
                if count > 0 {
                    let chunk = Data(buffer[0..<count])
                    guard let self else { return }
                    let stop = await self.ingestStdout(chunk)
                    if stop { return }
                } else if count == 0 {
                    break
                } else if errno == EINTR {
                    continue
                } else {
                    break
                }
            }
            await self?.stdoutReachedEOF()
        }
        readerTasks.append(task)
    }

    /// 将 stdout 字节追加到行缓冲并逐行解析，强制 `limits.maxLineBytes` 上限。
    /// - Returns: `true` 表示已发生协议违规、读取循环应立即停止。
    private func ingestStdout(_ chunk: Data) -> Bool {
        guard protocolFailure == nil, !finalized else { return true }
        let decoded = stdoutFramer.append(chunk)
        for lineData in decoded.lines {
            if protocolFailure != nil || finalized { return true }
            processLine(lineData)
            if protocolFailure != nil || finalized { return true }
        }
        switch decoded.overflow {
        case .line(let limitBytes):
            protocolViolation("stdout 单行超过 \(limitBytes) 字节上限")
            return true
        case .unterminated(let limitBytes):
            protocolViolation("stdout 单行超过 \(limitBytes) 字节上限（无换行）")
            return true
        case nil:
            return false
        }
    }

    /// 解析单行 JSON-RPC 帧：去掉行尾 CR、跳过空行；JSON 解析成功后即记录收到的协议帧，
    /// 再校验 JSON 对象与 `jsonrpc: "2.0"`，并按请求/通知/响应分派。非法帧触发协议违规。
    private func processLine(_ line: Data) {
        var trimmed = line
        if trimmed.last == 0x0D {
            trimmed = trimmed.dropLast()
        }
        if trimmed.isEmpty { return }

        let parsed: Any
        do {
            parsed = try JSONSerialization.jsonObject(with: Data(trimmed))
        } catch {
            protocolViolation("stdout 帧不是合法 JSON")
            return
        }
        emitProtocolFrame(direction: .receive, payload: Data(trimmed))
        guard let dict = parsed as? [String: Any] else {
            protocolViolation("stdout 帧不是 JSON 对象")
            return
        }
        guard let version = dict["jsonrpc"] as? String, version == "2.0" else {
            protocolViolation("JSON-RPC 帧缺少 jsonrpc: \"2.0\"")
            return
        }
        let method = dict["method"] as? String
        let rawID = dict["id"]
        let hasID = rawID != nil && !(rawID is NSNull)

        if let method {
            if hasID {
                guard let id = JSONRPCID.parse(rawID) else {
                    protocolViolation("JSON-RPC 请求 id 非法")
                    return
                }
                handleIncomingRequest(id: id, method: method, params: dict["params"] as? [String: Any] ?? [:])
            } else {
                handleNotification(method: method, params: dict["params"] as? [String: Any] ?? [:])
            }
        } else if hasID {
            guard let id = JSONRPCID.parse(rawID) else {
                protocolViolation("JSON-RPC 响应 id 非法")
                return
            }
            handleResponse(id: id, dict: dict)
        } else {
            protocolViolation("JSON-RPC 帧缺少 method 与 id")
        }
    }

    // MARK: - stderr

    /// 启动 detached 后台任务以 4 KiB 块读取 stderr，并保留用于错误诊断的尾部。
    private func startStderrReader(handle: FileHandle) {
        let descriptor = handle.fileDescriptor
        let task = Task.detached { [weak self] in
            var buffer = [UInt8](repeating: 0, count: 4096)
            while true {
                let count = buffer.withUnsafeMutableBytes { raw in
                    Darwin.read(descriptor, raw.baseAddress, raw.count)
                }
                if count > 0 {
                    await self?.ingestStderr(Data(buffer[0..<count]))
                } else if count == 0 {
                    break
                } else if errno == EINTR {
                    continue
                } else {
                    break
                }
            }
        }
        readerTasks.append(task)
    }

    /// 将 stderr 字节追加到环形缓冲，只保留最近 `limits.stderrRingBytes` 字节。
    private func ingestStderr(_ chunk: Data) {
        stderrRing.append(chunk)
    }

    /// 返回 stderr 缓冲末尾的 UTF-8 文本（最多 `limits.stderrTailCharacters` 个字符）；无输出时返回 `nil`。
    func stderrTailOrNil() -> String? {
        stderrRing.tail(characterLimit: limits.stderrTailCharacters)
    }

    // MARK: - 进程退出与收尾

    /// 以 10ms 轮询等待进程终止回调记录退出状态，最多等待 `timeout`。
    private func waitForExit(_ process: Process, timeout: Duration) async {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while !processExited && ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    /// 子进程终止回调：仅首次记录退出码；若 stdout 已 EOF 则立即收尾，
    /// 否则启动 800ms 兜底任务，防止继承 stdout 的派生子进程让读取永不 EOF。
    private func processDidExit(status: Int32) async {
        guard exitStatus == nil else { return }
        exitStatus = status
        processExited = true
        if stdoutEOFHandled {
            completeAfterExit()
        } else {
            // 目标进程已退出但派生子进程可能继承 stdout 永不 EOF：给一个短窗排空后强制收尾。
            exitFallbackTask?.cancel()
            exitFallbackTask = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(800))
                guard !Task.isCancelled else { return }
                await self?.completeAfterExitFallback()
            }
        }
    }

    /// 退出兜底窗到期后强制视为 stdout EOF 并完成收尾。
    private func completeAfterExitFallback() async {
        guard !finalized else { return }
        stdoutEOFHandled = true
        completeAfterExit()
    }

    /// stdout 到达 EOF：协议失败时直接返回；否则短暂等待退出码到达，再完成收尾。
    private func stdoutReachedEOF() async {
        if protocolFailure != nil || finalized {
            return
        }
        exitFallbackTask?.cancel()
        exitFallbackTask = nil
        if exitStatus == nil {
            let deadline = ContinuousClock.now.advanced(by: .milliseconds(300))
            while exitStatus == nil && ContinuousClock.now < deadline {
                try? await Task.sleep(for: .milliseconds(5))
            }
        }
        if exitStatus == nil, let process, process.isRunning {
            // 子进程先关闭 stdout 但仍在运行：终止它并报告真实原因，而非误报“已退出”。
            process.terminate()
            terminalError = GatewayError(
                code: .targetExited,
                message: "目标进程 stdout 提前关闭（进程仍在运行）",
                stderrTail: stderrTailOrNil()
            )
        }
        stdoutEOFHandled = true
        completeAfterExit()
    }

    /// 幂等完成会话终态：按协议失败、既有终态错误、退出错误优先级确定 `terminalError`，
    /// 失败所有待决请求并结束事件流。
    func completeAfterExit() {
        guard !finalized else { return }
        finalized = true
        let error: GatewayError
        if let protocolFailure {
            error = protocolFailure
        } else if let terminalError {
            error = terminalError
        } else {
            error = exitError()
        }
        terminalError = error
        failAllPending(error)
        finishEventsIfNeeded()
    }

    /// 根据当前状态构造退出错误：协议失败优先，其次取消请求，否则以退出码/stderr 构造 `.targetExited`。
    func exitError() -> GatewayError {
        if let protocolFailure { return protocolFailure }
        if cancelRequested {
            return GatewayError(code: .cancelled, message: "调用已取消", stderrTail: stderrTailOrNil())
        }
        let stderr = stderrTailOrNil()
        if let status = exitStatus {
            let message = status == 0
                ? "目标进程提前退出（退出码 0）"
                : "目标进程退出（退出码 \(status)）"
            return GatewayError(code: .targetExited, message: message, stderrTail: stderr)
        }
        return GatewayError(code: .targetExited, message: "目标进程已退出", stderrTail: stderr)
    }

    /// 协议违规：立即 PROTOCOL_ERROR 并终止进程（SIGKILL），所有待决请求以该错误失败。
    func protocolViolation(_ message: String) {
        guard protocolFailure == nil, !finalized else { return }
        let error = GatewayError(code: .protocolError, message: message, stderrTail: stderrTailOrNil())
        protocolFailure = error
        terminalError = error
        finalized = true
        failAllPending(error)
        finishEventsIfNeeded()
        if let process, process.isRunning {
            kill(process.processIdentifier, SIGKILL)
        }
        closeStdinLocked()
    }

    /// 记录一次协议违规并返回对应的 `GatewayError`，便于在响应校验处直接 `throw`。
    func protocolFailureNow(_ message: String) -> GatewayError {
        protocolViolation(message)
        return protocolFailure ?? GatewayError(code: .protocolError, message: message, stderrTail: stderrTailOrNil())
    }

    /// 以给定错误失败并清空所有待决请求，同时丢弃未应答的权限映射。
    func failAllPending(_ error: GatewayError) {
        let entries = pending
        pending.removeAll()
        for (_, entry) in entries {
            entry.continuation.resume(returning: .failure(error))
        }
        pendingPermissionIDs.removeAll()
    }

    /// 幂等结束 `events` 事件流。
    func finishEventsIfNeeded() {
        guard !eventsFinished else { return }
        eventsFinished = true
        continuation.finish()
    }
}
