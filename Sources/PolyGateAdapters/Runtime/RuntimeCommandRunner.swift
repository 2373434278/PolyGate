import Darwin
import Foundation

/// 受控子进程执行请求；始终以参数数组启动，不经 shell。
public struct RuntimeCommandRequest: Sendable, Equatable {
    /// 可执行文件绝对路径。
    public let executableURL: URL
    /// 参数数组。
    public let arguments: [String]
    /// 追加/覆盖到子进程环境的键值；`nil` 时仅透传最小环境白名单（PATH/HOME/TMPDIR/LANG 等），不继承宿主进程的其余变量。
    public let environment: [String: String]?
    /// 工作目录；`nil` 表示沿用当前进程工作目录。
    public let workingDirectoryURL: URL?

    /// 创建请求。
    /// - Parameters:
    ///   - executableURL: 可执行文件路径。
    ///   - arguments: 参数数组。
    ///   - environment: 环境变量覆盖。
    ///   - workingDirectoryURL: 工作目录。
    public init(
        executableURL: URL,
        arguments: [String],
        environment: [String: String]? = nil,
        workingDirectoryURL: URL? = nil
    ) {
        self.executableURL = executableURL
        self.arguments = arguments
        self.environment = environment
        self.workingDirectoryURL = workingDirectoryURL
    }
}

/// 子进程执行结果（输出尾部已截断）。
public struct RuntimeCommandResult: Sendable, Equatable {
    /// 进程退出码；被信号终止时为 `128 + 信号编号`。
    public let status: Int32
    /// stdout/stderr 合并输出尾部（最多 4000 字符）。
    public let output: String

    /// 创建结果。
    /// - Parameters:
    ///   - status: 退出码。
    ///   - output: 输出尾部。
    public init(status: Int32, output: String) {
        self.status = status
        self.output = output
    }
}

/// 子进程执行错误。
public enum RuntimeCommandError: Error, Sendable, Equatable, LocalizedError {
    /// 无法启动进程。
    case launchFailed(String)
    /// 超时终止（附带已产生的输出尾部）。
    case timedOut(output: String)

    /// 错误描述。
    public var errorDescription: String? {
        switch self {
        case let .launchFailed(message): return "无法启动子进程：\(message)"
        case let .timedOut(output): return output.isEmpty ? "子进程执行超时" : "子进程执行超时：\(output)"
        }
    }
}

/// 受控子进程执行端口（测试可注入 fake）。
public protocol RuntimeCommandRunning: Sendable {
    /// 运行请求并等待退出；超时抛 `RuntimeCommandError.timedOut`，取消抛 `CancellationError`。
    func run(_ request: RuntimeCommandRequest, timeout: Duration) async throws -> RuntimeCommandResult
}

/// 基于 `posix_spawn` 的实现：临时日志文件收集输出、进程组隔离、支持超时与取消、输出尾部截断。
public struct ProcessRuntimeCommandRunner: RuntimeCommandRunning {
    /// 输出尾部字符上限。
    static let outputTailLimit = 4000

    /// 子进程可继承的环境变量白名单；其余宿主变量（令牌、代理口令等）一律不传给运行时命令。
    static let inheritedEnvironmentKeys: [String] = [
        "PATH", "HOME", "TMPDIR", "TMP", "LANG", "LC_ALL", "USER", "LOGNAME", "SHELL"
    ]

    /// 创建执行器。
    public init() {}

    /// 运行请求。
    public func run(_ request: RuntimeCommandRequest, timeout: Duration) async throws -> RuntimeCommandResult {
        try Task.checkCancellation()
        let logURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("polygate-runtime-command-\(UUID().uuidString).log", isDirectory: false)
        let logDescriptor = open(logURL.path, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0o600)
        guard logDescriptor >= 0 else {
            throw RuntimeCommandError.launchFailed("无法创建命令日志：\(logURL.path)")
        }

        let state = RuntimeCommandProcessState(
            executablePath: request.executableURL.path,
            arguments: request.arguments,
            environment: Self.childEnvironment(overrides: request.environment),
            workingDirectoryPath: request.workingDirectoryURL?.path,
            logDescriptor: logDescriptor,
            logURL: logURL
        )
        let timeoutTask = Task {
            do {
                try await Task.sleep(for: timeout)
            } catch {
                return
            }
            state.timeOut()
        }
        defer {
            timeoutTask.cancel()
            try? FileManager.default.removeItem(at: logURL)
        }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                state.start(continuation: continuation)
            }
        } onCancel: {
            state.cancel()
        }
    }

    /// 构造子进程环境：宿主变量仅白名单透传，再由请求覆盖项追加/修改。
    /// - Parameter overrides: 调用方显式提供的环境变量。
    /// - Returns: 供 `posix_spawn` 使用的完整环境。
    static func childEnvironment(overrides: [String: String]?) -> [String: String] {
        let host = ProcessInfo.processInfo.environment
        var environment: [String: String] = [:]
        for key in inheritedEnvironmentKeys {
            if let value = host[key] {
                environment[key] = value
            }
        }
        if environment["PATH"] == nil {
            environment["PATH"] = "/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
        }
        if let overrides {
            for (key, value) in overrides {
                environment[key] = value
            }
        }
        return environment
    }
}

/// 子进程启动结果。
private enum SpawnOutcome: Sendable {
    /// 启动成功并返回进程号。
    case success(pid_t)
    /// 启动失败并携带错误描述。
    case failure(String)
}

/// 子进程状态、进程组信号与一次性 continuation 保护；所有可变字段与 `pid` 生命周期由 `NSLock` 保护。
/// 子进程以独立进程组启动，`waitpid(..., WNOHANG)` 在同一把锁内回收：未回收前 `pid` 不会被复用，
/// 因此延迟的 `SIGKILL` 只会打到该子进程组而不会误杀无关进程。
private final class RuntimeCommandProcessState: @unchecked Sendable {
    /// 终止原因。
    private enum TerminationReason: Equatable {
        /// 任务取消。
        case cancelled
        /// 超时。
        case timedOut
    }

    private let lock = NSLock()
    private let executablePath: String
    private let arguments: [String]
    private let environment: [String: String]
    private let workingDirectoryPath: String?
    private let logURL: URL
    private var logDescriptor: Int32
    private var pid: pid_t = 0
    private var continuation: CheckedContinuation<RuntimeCommandResult, Error>?
    private var finished = false
    private var cancelled = false
    private var terminationReason: TerminationReason?
    private var killScheduled = false
    /// 进程退出事件源；子进程回收后取消并释放。
    private var exitSource: DispatchSourceProcess?

    /// 创建子进程状态。
    /// - Parameters:
    ///   - executablePath: 可执行文件绝对路径。
    ///   - arguments: 参数数组。
    ///   - environment: 完整环境变量。
    ///   - workingDirectoryPath: 工作目录路径。
    ///   - logDescriptor: 已打开的日志文件描述符；父进程在启动后关闭自己的副本。
    ///   - logURL: 日志文件 URL。
    init(
        executablePath: String,
        arguments: [String],
        environment: [String: String],
        workingDirectoryPath: String?,
        logDescriptor: Int32,
        logURL: URL
    ) {
        self.executablePath = executablePath
        self.arguments = arguments
        self.environment = environment
        self.workingDirectoryPath = workingDirectoryPath
        self.logDescriptor = logDescriptor
        self.logURL = logURL
    }

    /// 启动子进程并等待结果。
    /// - Parameter continuation: 结果 continuation。
    func start(continuation: CheckedContinuation<RuntimeCommandResult, Error>) {
        lock.lock()
        if cancelled {
            finished = true
            closeLogDescriptorLocked()
            lock.unlock()
            continuation.resume(throwing: CancellationError())
            return
        }
        if let reason = terminationReason {
            finished = true
            closeLogDescriptorLocked()
            lock.unlock()
            Self.resume(continuation, reason: reason, status: 0, logURL: logURL)
            return
        }
        self.continuation = continuation
        lock.unlock()

        let spawnResult = spawnChild()
        lock.lock()
        switch spawnResult {
        case let .failure(message):
            finished = true
            closeLogDescriptorLocked()
            let pending = self.continuation
            self.continuation = nil
            lock.unlock()
            pending?.resume(throwing: RuntimeCommandError.launchFailed(message))
        case let .success(spawnedPid):
            pid = spawnedPid
            let reason = terminationReason
            lock.unlock()
            startWaitForExit(spawnedPid)
            if let reason {
                beginTermination(reason, markCancelledFirst: false)
            }
        }
    }

    /// 请求取消：记录原因并终止整个子进程组。
    func cancel() {
        beginTermination(.cancelled, markCancelledFirst: true)
    }

    /// 请求超时终止：记录原因并终止整个子进程组。
    func timeOut() {
        beginTermination(.timedOut, markCancelledFirst: false)
    }

    /// 由进程退出事件源回收子进程，避免轮询 `waitpid` 占用全局队列线程；`waitpid` 与 `finished` 更新在同一把锁内完成，保证 `pid` 不会在信号发出前被复用。
    /// - Parameter childPid: 子进程 pid。
    private func startWaitForExit(_ childPid: pid_t) {
        let source = DispatchSource.makeProcessSource(
            identifier: childPid,
            eventMask: .exit,
            queue: DispatchQueue.global(qos: .utility)
        )
        source.setEventHandler { [weak self] in
            guard let self else { return }
            var status: Int32 = 0
            var result: pid_t
            repeat {
                result = waitpid(childPid, &status, 0)
            } while result == -1 && errno == EINTR
            let failureCode: Int32 = result == -1 ? errno : 0
            completeWait(childPid: childPid, status: status, failureCode: failureCode)
        }
        lock.lock()
        if finished {
            lock.unlock()
            return
        }
        exitSource = source
        lock.unlock()
        source.resume()

        // 覆盖进程在注册事件源前已退出（或事件源尚未投递）的窗口。
        var status: Int32 = 0
        let immediate = waitpid(childPid, &status, WNOHANG)
        if immediate == childPid || (immediate == -1 && errno != EINTR) {
            completeWait(
                childPid: childPid,
                status: status,
                failureCode: immediate == -1 ? errno : 0
            )
        }
    }

    /// 完成子进程回收（幂等）；释放事件源并恢复等待 continuation。
    private func completeWait(childPid: pid_t, status: Int32, failureCode: Int32) {
        lock.lock()
        if finished {
            let staleSource = exitSource
            exitSource = nil
            lock.unlock()
            staleSource?.cancel()
            return
        }
        finished = true
        let pending = continuation
        continuation = nil
        let reason = terminationReason
        pid = 0
        closeLogDescriptorLocked()
        let source = exitSource
        exitSource = nil
        lock.unlock()
        source?.cancel()
        guard let pending else { return }
        if failureCode != 0 {
            let failure = String(cString: strerror(failureCode))
            switch reason {
            case .cancelled:
                pending.resume(throwing: CancellationError())
            case .timedOut:
                Self.resume(pending, reason: .timedOut, status: 0, logURL: logURL)
            case nil:
                pending.resume(throwing: RuntimeCommandError.launchFailed("等待子进程退出失败：\(failure)"))
            }
        } else {
            Self.resume(pending, reason: reason, status: Self.decodeWaitStatus(status), logURL: logURL)
        }
    }

    /// 记录终止原因；若子进程尚未启动或 continuation 尚未就绪则只记录，由 `start` 在启动后应用。
    /// - Parameters:
    ///   - reason: 终止原因。
    ///   - markCancelledFirst: 是否为取消请求。
    private func beginTermination(_ reason: TerminationReason, markCancelledFirst: Bool) {
        lock.lock()
        if markCancelledFirst {
            cancelled = true
        }
        guard !finished else {
            lock.unlock()
            return
        }
        if terminationReason == nil {
            terminationReason = reason
        }
        guard continuation != nil, pid > 0 else {
            lock.unlock()
            return
        }
        let targetPid = pid
        let shouldScheduleKill = !killScheduled
        killScheduled = true
        _ = kill(-targetPid, SIGTERM)
        lock.unlock()
        guard shouldScheduleKill else { return }
        DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(250)) { [weak self] in
            guard let self else { return }
            self.lock.lock()
            if !self.finished, self.terminationReason != nil, self.pid > 0 {
                _ = kill(-self.pid, SIGKILL)
            }
            self.lock.unlock()
        }
    }

    /// 启动子进程并放入独立进程组。
    /// - Returns: 成功返回 pid，失败返回错误描述。
    private func spawnChild() -> SpawnOutcome {
        var actions: posix_spawn_file_actions_t?
        var attributes: posix_spawnattr_t?
        guard posix_spawn_file_actions_init(&actions) == 0 else {
            closeLogDescriptor()
            return .failure("无法初始化启动参数")
        }
        defer { posix_spawn_file_actions_destroy(&actions) }
        guard posix_spawnattr_init(&attributes) == 0 else {
            closeLogDescriptor()
            return .failure("无法初始化启动属性")
        }
        defer { posix_spawnattr_destroy(&attributes) }

        let descriptor = logDescriptor
        var setupStatus = posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0)
        if setupStatus == 0 {
            setupStatus = posix_spawn_file_actions_adddup2(&actions, descriptor, STDOUT_FILENO)
        }
        if setupStatus == 0 {
            setupStatus = posix_spawn_file_actions_adddup2(&actions, descriptor, STDERR_FILENO)
        }
        if setupStatus == 0, descriptor > STDERR_FILENO {
            setupStatus = posix_spawn_file_actions_addclose(&actions, descriptor)
        }
        if setupStatus == 0, let workingDirectoryPath {
            setupStatus = posix_spawn_file_actions_addchdir_np(&actions, workingDirectoryPath)
        }
        if setupStatus == 0 {
            setupStatus = posix_spawnattr_setflags(
                &attributes,
                Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT)
            )
        }
        if setupStatus == 0 {
            setupStatus = posix_spawnattr_setpgroup(&attributes, 0)
        }
        guard setupStatus == 0 else {
            closeLogDescriptor()
            return .failure("无法配置子进程启动参数：\(String(cString: strerror(setupStatus)))")
        }

        let argvStrings = [executablePath] + arguments
        let environmentStrings = environment.map { "\($0.key)=\($0.value)" }
        guard var argv = makeCStringArray(argvStrings) else {
            closeLogDescriptor()
            return .failure("无法分配子进程参数字符串")
        }
        guard var envp = makeCStringArray(environmentStrings) else {
            for pointer in argv {
                if let pointer { free(pointer) }
            }
            closeLogDescriptor()
            return .failure("无法分配子进程环境变量字符串")
        }
        defer {
            for pointer in argv {
                if let pointer { free(pointer) }
            }
            for pointer in envp {
                if let pointer { free(pointer) }
            }
        }

        var spawnedPid: pid_t = 0
        let result = posix_spawn(&spawnedPid, executablePath, &actions, &attributes, &argv, &envp)
        lock.lock()
        closeLogDescriptorLocked()
        lock.unlock()
        guard result == 0 else {
            return .failure("\(String(cString: strerror(result)))（可执行文件：\(executablePath)）")
        }
        return .success(spawnedPid)
    }

    /// 关闭父进程持有的日志描述符（幂等）。
    private func closeLogDescriptorLocked() {
        if logDescriptor >= 0 {
            _ = close(logDescriptor)
            logDescriptor = -1
        }
    }

    /// 在未持锁路径上关闭父进程的日志描述符（幂等）。
    private func closeLogDescriptor() {
        lock.lock()
        closeLogDescriptorLocked()
        lock.unlock()
    }

    /// 把 `waitpid` 的原始状态解码为退出码；信号终止映射为 `128 + 信号编号`。
    /// - Parameter rawStatus: 原始状态。
    /// - Returns: 对调用方可见的退出状态。
    private static func decodeWaitStatus(_ rawStatus: Int32) -> Int32 {
        let signal = rawStatus & 0x7f
        if signal == 0 {
            return (rawStatus >> 8) & 0xff
        }
        return 128 + signal
    }

    /// 按终止原因恢复 continuation。
    /// - Parameters:
    ///   - continuation: 待恢复的 continuation。
    ///   - reason: 终止原因；`nil` 表示正常退出。
    ///   - status: 解码后的退出状态。
    ///   - logURL: 日志文件 URL。
    private static func resume(
        _ continuation: CheckedContinuation<RuntimeCommandResult, Error>,
        reason: TerminationReason?,
        status: Int32,
        logURL: URL
    ) {
        switch reason {
        case .cancelled:
            continuation.resume(throwing: CancellationError())
        case .timedOut:
            let output = readOutputTail(logURL, limit: ProcessRuntimeCommandRunner.outputTailLimit)
            continuation.resume(throwing: RuntimeCommandError.timedOut(output: output))
        case nil:
            let output = readOutputTail(logURL, limit: ProcessRuntimeCommandRunner.outputTailLimit)
            continuation.resume(returning: RuntimeCommandResult(status: status, output: output))
        }
    }

    /// 读取输出尾部；按字节窗口读取后裁掉可能被截断的 UTF-8 续字节，读取失败返回可辨识的标记文本。
    /// - Parameters:
    ///   - url: 日志文件 URL。
    ///   - limit: 字符上限。
    /// - Returns: 输出尾部或读取失败标记。
    private static func readOutputTail(_ url: URL, limit: Int) -> String {
        let handle: FileHandle
        do {
            handle = try FileHandle(forReadingFrom: url)
        } catch {
            return "[polygate: 无法读取命令输出：\(error.localizedDescription)]"
        }
        defer {
            // 关闭失败不影响已读取的诊断文本。
            try? handle.close()
        }
        let window: UInt64 = 64 * 1024
        do {
            let end = try handle.seekToEnd()
            guard end > 0 else { return "" }
            let start = end > window ? end - window : 0
            try handle.seek(toOffset: start)
            var data = try handle.readToEnd() ?? Data()
            if start > 0 {
                // 窗口起点可能落在多字节字符中间；跳过 UTF-8 续字节，避免头部出现 U+FFFD。
                while let first = data.first, (first & 0xC0) == 0x80 {
                    data.removeFirst()
                }
            }
            guard !data.isEmpty else { return "" }
            let text = String(decoding: data, as: UTF8.self)
            guard text.count > limit else { return text }
            return String(text.suffix(limit))
        } catch {
            return "[polygate: 无法读取命令输出：\(error.localizedDescription)]"
        }
    }

}

/// 把 Swift 字符串数组复制为 `posix_spawn` 需要的 C 字符串数组（末尾含 `nil` 哨兵）；调用方负责释放每个元素。
/// - Parameter strings: 字符串数组。
/// - Returns: 以 `nil` 结尾的 C 字符串指针数组；任一 `strdup` 失败时释放已分配项并返回 `nil`。
private func makeCStringArray(_ strings: [String]) -> [UnsafeMutablePointer<CChar>?]? {
    var pointers: [UnsafeMutablePointer<CChar>?] = []
    pointers.reserveCapacity(strings.count + 1)
    for string in strings {
        guard let pointer = strdup(string) else {
            for allocated in pointers {
                if let allocated { free(allocated) }
            }
            return nil
        }
        pointers.append(pointer)
    }
    pointers.append(nil)
    return pointers
}
