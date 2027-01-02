import Darwin
import Foundation
import PolyGateCore

/// 通过 `/usr/bin` 层面的真实子进程执行构建命令；合并输出写入临时日志，失败时返回尾部。
public struct ProcessSourceBuildCommandRunner: SourceBuildCommandRunning {
    /// 创建执行器（无状态）。
    public init() {}

    /// 启动子进程并通过 `terminationHandler` 挂起等待，不阻塞协作线程；调用方任务取消时终止子进程并抛出 `CancellationError`。
    public func run(_ request: SourceBuildCommandRequest) async throws -> SourceBuildCommandResult {
        try Task.checkCancellation()
        let fm = FileManager.default
        let logURL = fm.temporaryDirectory
            .appendingPathComponent("polygate-source-build-command-\(UUID().uuidString).log")
        fm.createFile(atPath: logURL.path, contents: nil)
        guard let handle = try? FileHandle(forWritingTo: logURL) else {
            try? fm.removeItem(at: logURL)
            throw CocoaError(.fileWriteUnknown)
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: request.executable)
        process.arguments = request.arguments
        process.currentDirectoryURL = request.workingDirectory
        var environment = ProcessInfo.processInfo.environment
        for (key, value) in request.environment {
            environment[key] = value
        }
        process.environment = environment
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = handle
        process.standardError = handle
        let state = ProcessCancellationState(process: process, logURL: logURL)
        defer {
            try? handle.close()
            try? fm.removeItem(at: logURL)
        }

        let result = try await withTaskCancellationHandler(operation: {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<SourceBuildCommandResult, Error>) in
                state.launch(continuation: continuation)
            }
        }, onCancel: {
            state.cancel()
        })
        try Task.checkCancellation()
        return result
    }
}

/// 跟踪已启动子进程的取消状态，保证取消信号早于/晚于启动都能终止进程且只终止一次。
private final class ProcessCancellationState: @unchecked Sendable {
    private let lock = NSLock()
    private let process: Process
    private let logURL: URL
    private var launched = false
    private var cancelled = false
    private var terminated = false
    private var exited = false

    init(process: Process, logURL: URL) {
        self.process = process
        self.logURL = logURL
    }

    /// 安装终止回调并启动子进程；若取消先到则直接抛出 `CancellationError` 而不启动。
    func launch(continuation: CheckedContinuation<SourceBuildCommandResult, Error>) {
        process.terminationHandler = { [weak self] finished in
            let output = self?.readOutputTail() ?? ""
            self?.markExited()
            continuation.resume(returning: SourceBuildCommandResult(
                exitCode: finished.terminationStatus,
                output: output
            ))
        }
        if Task.isCancelled || isCancelled {
            process.terminationHandler = nil
            continuation.resume(throwing: CancellationError())
            return
        }
        do {
            try process.run()
        } catch {
            process.terminationHandler = nil
            continuation.resume(throwing: error)
            return
        }
        markLaunched()
    }

    private var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    private func markLaunched() {
        lock.lock()
        launched = true
        let shouldTerminate = cancelled && !terminated
        if shouldTerminate { terminated = true }
        lock.unlock()
        if shouldTerminate { terminateProcess() }
    }

    func cancel() {
        lock.lock()
        cancelled = true
        let shouldTerminate = launched && !terminated
        if shouldTerminate { terminated = true }
        lock.unlock()
        if shouldTerminate { terminateProcess() }
    }

    /// 进程终止回调运行后记录已退出，避免 SIGKILL 定时器误伤后续复用 PID。
    private func markExited() {
        lock.lock()
        exited = true
        lock.unlock()
    }

    /// 先发送 SIGTERM，若超时仍存活则升级 SIGKILL，保证 terminationHandler 一定触发并唤醒 continuation。
    private func terminateProcess() {
        guard process.isRunning else { return }
        process.terminate()
        DispatchQueue.global().asyncAfter(deadline: .now() + .seconds(3)) { [weak self] in
            self?.escalateToKillIfNeeded()
        }
    }

    /// 仅在已发送终止且进程尚未退出时发送 SIGKILL。
    private func escalateToKillIfNeeded() {
        lock.lock()
        let shouldKill = terminated && !exited
        lock.unlock()
        guard shouldKill, process.isRunning else { return }
        _ = kill(process.processIdentifier, SIGKILL)
    }

    /// 只读取日志末尾若干 KB，避免把冗长的构建输出整个读入内存；仍返回最后 4000 个字符。
    private func readOutputTail(maxCharacters: Int = 4_000) -> String {
        guard let handle = try? FileHandle(forReadingFrom: logURL) else { return "" }
        defer { try? handle.close() }
        do {
            let size = try handle.seekToEnd()
            let maxBytes = 32 * 1024
            let start = size > UInt64(maxBytes) ? size - UInt64(maxBytes) : 0
            try handle.seek(toOffset: start)
            let data = try handle.read(upToCount: maxBytes) ?? Data()
            return String(String(decoding: data, as: UTF8.self).suffix(maxCharacters))
        } catch {
            return ""
        }
    }
}

/// 检查工具链 → 下载 GitHub 源码归档 → 解压 → `make` 构建 runtime 与 ACP 适配器 → 安装到托管 Agents 目录。
public struct SourceBuildInstaller: LibrarySourceBuilding {
    private let runner: any SourceBuildCommandRunning
    private let searchPathsProvider: @Sendable () -> [String]
    private let managedDirectory: URL
    private let temporaryDirectory: URL?

    /// 创建安装器。
    /// - Parameters:
    ///   - runner: 子进程执行器，默认使用真实进程执行。
    ///   - searchPathsProvider: 工具链搜索路径来源，默认探测登录 shell PATH。
    ///   - managedDirectory: 托管 Agents 安装目录；省略时使用 `~/.polygate/agents`。
    ///   - temporaryDirectory: 构建临时目录根；省略时使用系统临时目录。
    public init(
        runner: any SourceBuildCommandRunning = ProcessSourceBuildCommandRunner(),
        searchPathsProvider: @escaping @Sendable () -> [String] = { SystemAgentProbe.searchPaths() },
        managedDirectory: URL? = nil,
        temporaryDirectory: URL? = nil
    ) {
        self.runner = runner
        self.searchPathsProvider = searchPathsProvider
        self.managedDirectory = managedDirectory ?? FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".polygate/agents", isDirectory: true)
        self.temporaryDirectory = temporaryDirectory
    }

    /// 按「检查工具链 → 下载 → 解压 → 构建 runtime / 适配器 → 安装」顺序执行构建。
    /// 通过 `onPhase` 汇报每个 `.running` 阶段；临时工作目录在返回或抛错时都会清理。
    /// - Parameters:
    ///   - spec: 构建描述。
    ///   - onPhase: 主线程阶段回调；本方法只汇报 `.running`，不汇报 `.completed` / `.failed`。
    /// - Returns: 已安装二进制路径与启动参数。
    /// - Throws: `LibrarySourceBuildFailure`（缺工具、命令失败、产物缺失或安装失败）。
    public func buildAndInstall(
        spec: LibrarySourceBuildSpec,
        onPhase: @escaping @MainActor @Sendable (LibrarySourceBuildPhase) async -> Void
    ) async throws -> SourceBuildInstalledBinaries {
        let fm = FileManager.default
        let paths = searchPathsProvider()
        let environment = ["PATH": paths.joined(separator: ":")]

        await onPhase(.running(.checkingToolchain))
        var tools: [String: String] = [:]
        for tool in spec.requiredTools {
            guard let found = SystemAgentProbe.locate(tool, in: paths) else {
                throw LibrarySourceBuildFailure.missingTool(tool)
            }
            tools[tool] = found.path
        }

        let baseTemp = temporaryDirectory ?? fm.temporaryDirectory
        let workRoot = baseTemp.appendingPathComponent(
            "polygate-source-build-\(UUID().uuidString)",
            isDirectory: true
        )
        try fm.createDirectory(at: workRoot, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: workRoot) }

        // 1. 下载 codeload tar.gz（GitHub 归档接口，比 git clone 更稳定）。
        await onPhase(.running(.downloading))
        let archiveURL = workRoot.appendingPathComponent("source.tar.gz")
        guard let archiveURLValue = URL(string: spec.archiveURL),
              archiveURLValue.scheme?.lowercased() == "https",
              archiveURLValue.host != nil else {
            throw LibrarySourceBuildFailure.commandFailed(
                stage: .downloading,
                exitCode: -1,
                output: "archiveURL 必须是合法的 HTTPS 地址"
            )
        }
        try await runTool(
            "curl",
            executable: tools["curl"] ?? "",
            arguments: [
                "-L", "--fail", "--silent", "--show-error",
                "--retry", "2", "--retry-delay", "2",
                "--connect-timeout", "20", "--max-time", "600",
                "-o", archiveURL.path, "--url", spec.archiveURL
            ],
            workingDirectory: workRoot,
            environment: environment,
            stage: .downloading
        )

        // 2. 解压并确认源码根目录。
        await onPhase(.running(.extracting))
        let extractDirectory = workRoot.appendingPathComponent("src", isDirectory: true)
        try fm.createDirectory(at: extractDirectory, withIntermediateDirectories: true)
        try await runTool(
            "tar",
            executable: tools["tar"] ?? "",
            arguments: ["-xzf", archiveURL.path, "-C", extractDirectory.path],
            workingDirectory: workRoot,
            environment: environment,
            stage: .extracting
        )
        let repoRoot = try Self.resolvedRelativePath(
            spec.sourceDirectoryName,
            under: extractDirectory,
            stage: .extracting
        )
        var repoIsDirectory: ObjCBool = false
        guard fm.fileExists(atPath: repoRoot.path, isDirectory: &repoIsDirectory),
              repoIsDirectory.boolValue else {
            throw LibrarySourceBuildFailure.missingArtifact(
                stage: .extracting,
                path: spec.sourceDirectoryName
            )
        }

        // 3. 依次构建 runtime CLI 与 ACP 适配器，并校验每一步的产物。
        for step in spec.buildSteps {
            await onPhase(.running(step.stage))
            try await runTool(
                "make",
                executable: tools["make"] ?? "",
                arguments: step.makeArguments,
                workingDirectory: repoRoot,
                environment: environment,
                stage: step.stage
            )
            if let artifact = step.artifactRelativePath {
                let artifactURL = try Self.resolvedRelativePath(artifact, under: repoRoot, stage: step.stage)
                var artifactIsDirectory: ObjCBool = false
                guard fm.fileExists(atPath: artifactURL.path, isDirectory: &artifactIsDirectory),
                      !artifactIsDirectory.boolValue else {
                    throw LibrarySourceBuildFailure.missingArtifact(stage: step.stage, path: artifact)
                }
            }
        }

        // 4. 原子替换式安装到托管目录。
        let runtimeSource = try Self.resolvedRelativePath(
            spec.runtimeRelativePath,
            under: repoRoot,
            stage: .buildingRuntime
        )
        let adapterSource = try Self.resolvedRelativePath(
            spec.adapterRelativePath,
            under: repoRoot,
            stage: .buildingAdapter
        )
        func isRegularFile(_ url: URL) -> Bool {
            var isDirectory: ObjCBool = false
            return fm.fileExists(atPath: url.path, isDirectory: &isDirectory) && !isDirectory.boolValue
        }
        guard isRegularFile(runtimeSource) else {
            throw LibrarySourceBuildFailure.missingArtifact(stage: .buildingRuntime, path: spec.runtimeRelativePath)
        }
        guard isRegularFile(adapterSource) else {
            throw LibrarySourceBuildFailure.missingArtifact(stage: .buildingAdapter, path: spec.adapterRelativePath)
        }

        await onPhase(.running(.installing))
        try Task.checkCancellation()
        try Self.validateExecutableName(spec.adapterExecutableName)
        try Self.validateExecutableName(spec.runtimeExecutableName)
        let adapterDestination = managedDirectory.appendingPathComponent(spec.adapterExecutableName, isDirectory: false)
        let runtimeDestination = managedDirectory.appendingPathComponent(spec.runtimeExecutableName, isDirectory: false)
        do {
            try await Self.withManagedDirectoryLock(managedDirectory, fileManager: fm) {
                try Self.installExecutablesAtomically(
                    [
                        (source: adapterSource, destination: adapterDestination),
                        (source: runtimeSource, destination: runtimeDestination)
                    ],
                    fileManager: fm
                )
            }
        } catch let failure as LibrarySourceBuildFailure {
            throw failure
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw LibrarySourceBuildFailure.commandFailed(
                stage: .installing,
                exitCode: -1,
                output: error.localizedDescription
            )
        }

        let adapterPath = adapterDestination.standardizedFileURL.path
        let runtimePath = runtimeDestination.standardizedFileURL.path
        return SourceBuildInstalledBinaries(
            itemID: spec.itemID,
            adapterPath: adapterPath,
            runtimePath: runtimePath,
            launchArguments: spec.runtimeLaunchArguments(runtimePath: runtimePath)
        )
    }

    /// 调用外部工具：启动失败或退出码非零统一映射为 `commandFailed`（启动失败时 exitCode 为 -1）。
    private func runTool(
        _ tool: String,
        executable: String,
        arguments: [String],
        workingDirectory: URL,
        environment: [String: String],
        stage: LibrarySourceBuildStage
    ) async throws {
        guard !executable.isEmpty else {
            throw LibrarySourceBuildFailure.missingTool(tool)
        }
        try Task.checkCancellation()
        let request = SourceBuildCommandRequest(
            executable: executable,
            arguments: arguments,
            workingDirectory: workingDirectory,
            environment: environment
        )
        let result: SourceBuildCommandResult
        do {
            result = try await runner.run(request)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            if Task.isCancelled {
                throw CancellationError()
            }
            throw LibrarySourceBuildFailure.commandFailed(
                stage: stage,
                exitCode: -1,
                output: error.localizedDescription
            )
        }
        try Task.checkCancellation()
        guard result.exitCode == 0 else {
            throw LibrarySourceBuildFailure.commandFailed(
                stage: stage,
                exitCode: result.exitCode,
                output: result.output
            )
        }
    }

    /// 校验相对路径不含绝对/上级分量且解析后仍位于根目录内，防止读取根目录之外的文件。
    private static func resolvedRelativePath(
        _ relativePath: String,
        under root: URL,
        stage: LibrarySourceBuildStage
    ) throws -> URL {
        guard !relativePath.isEmpty, !relativePath.hasPrefix("/") else {
            throw LibrarySourceBuildFailure.missingArtifact(stage: stage, path: relativePath)
        }
        let components = relativePath.split(separator: "/", omittingEmptySubsequences: false)
        guard !components.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." }) else {
            throw LibrarySourceBuildFailure.missingArtifact(stage: stage, path: relativePath)
        }
        let rootPath = root.resolvingSymlinksInPath().path
        let resolved = root.appendingPathComponent(relativePath).standardizedFileURL.resolvingSymlinksInPath()
        guard resolved.path.hasPrefix(rootPath + "/") else {
            throw LibrarySourceBuildFailure.missingArtifact(stage: stage, path: relativePath)
        }
        return resolved
    }

    /// 校验安装目标文件名是单个非空路径分量，防止写到托管目录之外。
    private static func validateExecutableName(_ name: String) throws {
        guard !name.isEmpty, name != ".", name != "..", !name.contains("/") else {
            throw LibrarySourceBuildFailure.missingArtifact(stage: .installing, path: name)
        }
    }

    /// 等待跨进程安装锁的最长时间。
    private static let managedDirectoryLockTimeout: Duration = .seconds(30)

    /// 对托管目录的安装操作加跨进程文件锁（非阻塞重试、可取消、有上限），避免并发安装交错替换与回滚互相覆盖。
    private static func withManagedDirectoryLock<T>(
        _ directory: URL,
        fileManager fm: FileManager,
        body: () throws -> T
    ) async throws -> T {
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let lockURL = directory.appendingPathComponent(".install.lock")
        let fd = lockURL.path.withCString { open($0, O_CREAT | O_RDWR | O_CLOEXEC, 0o600) }
        guard fd >= 0 else {
            throw LibrarySourceBuildFailure.commandFailed(
                stage: .installing,
                exitCode: -1,
                output: "无法创建安装锁：\(String(cString: strerror(errno)))"
            )
        }
        defer {
            _ = flock(fd, LOCK_UN)
            close(fd)
        }
        let deadline = ContinuousClock.now.advanced(by: Self.managedDirectoryLockTimeout)
        while true {
            if flock(fd, LOCK_EX | LOCK_NB) == 0 {
                return try body()
            }
            let code = errno
            if code != EWOULDBLOCK && code != EAGAIN {
                throw LibrarySourceBuildFailure.commandFailed(
                    stage: .installing,
                    exitCode: -1,
                    output: "无法获取安装锁：\(String(cString: strerror(code)))"
                )
            }
            if Task.isCancelled { throw CancellationError() }
            if ContinuousClock.now >= deadline {
                throw LibrarySourceBuildFailure.commandFailed(
                    stage: .installing,
                    exitCode: -1,
                    output: "等待安装锁超时（\(Self.managedDirectoryLockTimeout)）"
                )
            }
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    /// 两阶段安装 adapter 与 runtime：先为两者创建 staging 并备份旧文件，再逐个原子替换；
    /// 任一步失败时回滚已替换的目标并保留旧二进制，成功后清理 staging 与备份。
    static func installExecutablesAtomically(
        _ items: [(source: URL, destination: URL)],
        fileManager fm: FileManager = .default,
        replaceItem: ((URL, URL) throws -> Void)? = nil
    ) throws {
        struct StagedInstall {
            let staging: URL
            let destination: URL
            let backup: URL?
        }
        var plans: [StagedInstall] = []
        var stagingPaths: [URL] = []
        var backupPaths: [URL] = []
        var keepBackups = false
        let performReplace: (URL, URL) throws -> Void = replaceItem ?? { destination, staging in
            _ = try fm.replaceItemAt(destination, withItemAt: staging)
        }
        defer {
            for path in stagingPaths { try? fm.removeItem(at: path) }
            if !keepBackups {
                for path in backupPaths { try? fm.removeItem(at: path) }
            }
        }
        for item in items {
            let directory = item.destination.deletingLastPathComponent()
            try fm.createDirectory(at: directory, withIntermediateDirectories: true)
            let staging = directory
                .appendingPathComponent(".\(item.destination.lastPathComponent).staging-\(UUID().uuidString)")
            // 先登记清理路径：后续 copy/setAttributes 任一步失败时部分创建的 staging 也会被移除。
            stagingPaths.append(staging)
            try fm.copyItem(at: item.source, to: staging)
            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: staging.path)
            let backup: URL?
            if fm.fileExists(atPath: item.destination.path) {
                let backupURL = directory
                    .appendingPathComponent(".\(item.destination.lastPathComponent).backup-\(UUID().uuidString)")
                backupPaths.append(backupURL)
                try fm.copyItem(at: item.destination, to: backupURL)
                backup = backupURL
            } else {
                backup = nil
            }
            plans.append(StagedInstall(staging: staging, destination: item.destination, backup: backup))
        }
        var installedIndices: [Int] = []
        do {
            for index in plans.indices {
                let plan = plans[index]
                if plan.backup != nil {
                    try performReplace(plan.destination, plan.staging)
                } else {
                    try fm.moveItem(at: plan.staging, to: plan.destination)
                }
                installedIndices.append(index)
            }
        } catch {
            var rollbackFailures: [String] = []
            for index in installedIndices.reversed() {
                let plan = plans[index]
                if let backup = plan.backup {
                    do {
                        _ = try fm.replaceItemAt(plan.destination, withItemAt: backup)
                    } catch {
                        rollbackFailures.append("\(plan.destination.path): \(error.localizedDescription)")
                    }
                } else {
                    do {
                        try fm.removeItem(at: plan.destination)
                    } catch {
                        rollbackFailures.append("\(plan.destination.path): \(error.localizedDescription)")
                    }
                }
            }
            guard rollbackFailures.isEmpty else {
                keepBackups = true
                throw AtomicInstallFailure(
                    originalMessage: error.localizedDescription,
                    rollbackFailures: rollbackFailures,
                    retainedBackupPaths: backupPaths
                        .map(\.path)
                        .filter { fm.fileExists(atPath: $0) }
                )
            }
            throw error
        }
    }
}

/// 原子安装失败且回滚未完全成功时抛出的错误：保留原始错误、回滚失败项与仍可恢复的备份路径。
private struct AtomicInstallFailure: Error, LocalizedError {
    let originalMessage: String
    let rollbackFailures: [String]
    let retainedBackupPaths: [String]

    var errorDescription: String? {
        var message = "安装失败：\(originalMessage)；回滚未完成：\(rollbackFailures.joined(separator: "；"))"
        if !retainedBackupPaths.isEmpty {
            message += "；已保留备份：\(retainedBackupPaths.joined(separator: "、"))"
        }
        return message
    }
}
