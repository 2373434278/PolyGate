import Foundation
import PolyGateCore
import PolyGateDomain

/// 固定返回指定架构的宿主架构 fake。
public struct FakeHostArchitecture: HostArchitectureProviding {
    /// 返回的架构。
    public let architecture: BunRuntimeArchitecture

    /// 创建 fake。
    /// - Parameter architecture: 返回值。
    public init(_ architecture: BunRuntimeArchitecture = .arm64) {
        self.architecture = architecture
    }

    /// 返回配置的架构。
    public func currentArchitecture() throws -> BunRuntimeArchitecture {
        architecture
    }
}

/// 可阻塞安装器、用于确定性并发测试的暂停门。
public actor PauseGate {
    private var started = false
    private var released = false
    private var startedWaiters: [CheckedContinuation<Void, Never>] = []
    private var holdContinuation: CheckedContinuation<Void, Never>?

    /// 创建暂停门。
    public init() {}

    /// 标记已开始并挂起，直到调用 `release()`。
    public func hold() async {
        started = true
        for waiter in startedWaiters {
            waiter.resume()
        }
        startedWaiters.removeAll()
        if released {
            return
        }
        await withCheckedContinuation { continuation in
            if released {
                continuation.resume()
            } else {
                holdContinuation = continuation
            }
        }
    }

    /// 等待安装器进入挂起点。
    public func waitUntilStarted() async {
        if started { return }
        await withCheckedContinuation { continuation in
            startedWaiters.append(continuation)
        }
    }

    /// 放行挂起的安装器。
    public func release() {
        released = true
        holdContinuation?.resume()
        holdContinuation = nil
    }
}

/// 可编程结果的 Bun 运行时安装器 fake；在 staging 内写入 `bun` 文件。
public actor FakeBunRuntimeInstaller: BunRuntimeInstalling {
    /// 安装结果。
    public enum Outcome: Sendable {
        /// 成功返回已验证产物。
        case success
        /// 抛出指定运行时管理错误。
        case failure(RuntimeManagementError)
        /// 抛出取消错误。
        case cancelled
    }

    /// 剩余依次使用的结果队列；用尽后重复最后一个。
    private var outcomes: [Outcome]
    /// 可选暂停门；每次安装开始后挂起直到放行。
    private let gate: PauseGate?
    /// 已发布阶段记录。
    public private(set) var publishedStages: [BunRuntimeInstallStage] = []
    /// 已调用的安装次数。
    public private(set) var installCount = 0
    /// 每次安装收到的运行时计划。
    public private(set) var requestedPlans: [BunRuntimePlan] = []

    /// 创建 fake。
    /// - Parameters:
    ///   - outcomes: 结果队列。
    ///   - gate: 可选暂停门。
    public init(outcomes: [Outcome] = [.success], gate: PauseGate? = nil) {
        self.outcomes = outcomes.isEmpty ? [.success] : outcomes
        self.gate = gate
    }

    /// 追加结果。
    public func setOutcomes(_ newOutcomes: [Outcome]) {
        outcomes = newOutcomes.isEmpty ? [.success] : newOutcomes
    }

    /// 执行 fake 安装。
    public func install(
        plan: BunRuntimePlan,
        architecture: BunRuntimeArchitecture,
        stagingDirectory: URL,
        onStage: @escaping @Sendable (BunRuntimeInstallStage) async -> Void
    ) async throws -> VerifiedBunRuntime {
        installCount += 1
        requestedPlans.append(plan)
        await onStage(.downloading)
        publishedStages.append(.downloading)
        if let gate {
            await gate.hold()
        }
        await onStage(.selfTesting)
        publishedStages.append(.selfTesting)
        let outcome = outcomes.count > 1 ? outcomes.removeFirst() : outcomes[0]
        switch outcome {
        case .success:
            let binary = stagingDirectory.appendingPathComponent("bun", isDirectory: false)
            FileManager.default.createFile(atPath: binary.path, contents: Data("fake-bun".utf8))
            return VerifiedBunRuntime(binaryURL: binary, version: plan.version)
        case let .failure(error):
            throw error
        case .cancelled:
            throw CancellationError()
        }
    }
}

/// 可编程的独占变更许可 fake。
public actor FakeMutationGate {
    /// 许可获取结果模式。
    public enum Mode: Sendable {
        /// 成功发放。
        case acquired
        /// 已有切换操作。
        case busy
        /// 存在活动调用。
        case inUse
        /// 等待活动调用排空期间被取消。
        case cancelled
    }

    /// 当前结果模式。
    private var mode: Mode = .acquired
    /// 可选一次性获取暂停门；设置后下一次成功获取许可前挂起并清空。
    private var acquireGate: PauseGate?
    /// 获取调用次数。
    public private(set) var acquireCount = 0
    /// 释放调用次数。
    public private(set) var releaseCount = 0

    /// 创建 fake。
    public init(mode: Mode = .acquired) {
        self.mode = mode
    }

    /// 设置结果模式。
    public func setMode(_ mode: Mode) {
        self.mode = mode
    }

    /// 设置一次性获取暂停门。
    public func setAcquireGate(_ gate: PauseGate?) {
        acquireGate = gate
    }

    /// 获取许可。
    public func acquire() async -> ManagedRuntimeMutationGateResult {
        acquireCount += 1
        switch mode {
        case .busy:
            return .busy
        case .inUse:
            return .inUse
        case .cancelled:
            return .cancelled
        case .acquired:
            if let acquireGate {
                self.acquireGate = nil
                await acquireGate.hold()
            }
            return .acquired(
                ManagedRuntimeMutationLease(release: { [weak self] in
                    await self?.didRelease()
                })
            )
        }
    }

    /// 记录释放。
    private func didRelease() {
        releaseCount += 1
    }
}

/// 内存型运行时持久化 fake，记录提交/清理/卸载调用。
public final class FakeManagedRuntimeStore: ManagedRuntimeStoring, PluginInstallationStoring, @unchecked Sendable {
    private let lock = NSLock()
    private let root: URL
    private var storedInstallation: BunRuntimeInstallation?
    private var storedPreviousInstallation: BunRuntimeInstallation?
    private var activatePreviousError: RuntimeManagementError?
    private var validationReason: String?
    private var validationReasonsByVersion: [String: String] = [:]
    private var commitCount = 0
    private var removeCount = 0
    private var cleanupTemporaryCount = 0
    private var cleanupCacheCount = 0
    private var pluginCachePruneCount = 0
    private var pluginInstallations: [PluginInstallation] = []
    private var pluginManifests: [String: PluginManifest] = [:]
    private var pluginValidationReason: String?
    private var pluginLoadError: PluginManagementError?
    private var pluginTemporaryCleanupCount = 0

    /// 创建 fake。
    public init(root: URL) {
        self.root = root
    }

    /// 设置当前安装记录。
    public func setInstallation(_ installation: BunRuntimeInstallation?) {
        lock.lock()
        storedInstallation = installation
        lock.unlock()
    }

    /// 设置校验失败原因；`nil` 表示一致。
    public func setValidationReason(_ reason: String?) {
        lock.lock()
        validationReason = reason
        lock.unlock()
    }

    /// 按版本设置校验失败原因，覆盖全局原因。
    public func setValidationReason(_ reason: String?, forVersion version: String) {
        lock.lock()
        if let reason {
            validationReasonsByVersion[version] = reason
        } else {
            validationReasonsByVersion.removeValue(forKey: version)
        }
        lock.unlock()
    }

    /// 直接设置可回退的上一版本记录。
    public func setPreviousInstallation(_ installation: BunRuntimeInstallation?) {
        lock.lock()
        storedPreviousInstallation = installation
        lock.unlock()
    }

    /// 设置切换上一版本时抛出的错误（模拟激活阶段 I/O 失败）。
    public func setActivatePreviousError(_ error: RuntimeManagementError?) {
        lock.lock()
        activatePreviousError = error
        lock.unlock()
    }

    /// 读取可回退的上一版本记录。
    public func loadPreviousRuntimeInstallation() throws -> BunRuntimeInstallation? {
        lock.lock()
        defer { lock.unlock() }
        return storedPreviousInstallation
    }

    /// 切换上一版本记录。
    public func activatePreviousRuntimeInstallation() throws -> BunRuntimeInstallation {
        lock.lock()
        defer { lock.unlock() }
        guard let previous = storedPreviousInstallation else {
            throw RuntimeManagementError(code: .rollbackUnavailable, message: "fake 没有上一版本")
        }
        if let reason = validationReasonsByVersion[previous.version] ?? validationReason {
            throw RuntimeManagementError(code: .corruptState, message: reason)
        }
        if let activatePreviousError {
            throw activatePreviousError
        }
        let current = storedInstallation
        storedInstallation = previous
        if let current, current.version != previous.version,
           (validationReasonsByVersion[current.version] ?? validationReason) == nil {
            storedPreviousInstallation = current
        } else {
            storedPreviousInstallation = nil
        }
        return previous
    }

    /// 当前提交次数。
    public var commits: Int {
        lock.lock()
        defer { lock.unlock() }
        return commitCount
    }

    /// 当前移除次数。
    public var removals: Int {
        lock.lock()
        defer { lock.unlock() }
        return removeCount
    }

    /// 当前临时目录清理次数。
    public var temporaryCleanups: Int {
        lock.lock()
        defer { lock.unlock() }
        return cleanupTemporaryCount
    }

    /// 当前缓存清理次数。
    public var cacheCleanups: Int {
        lock.lock()
        defer { lock.unlock() }
        return cleanupCacheCount
    }

    /// 读取活动安装记录。
    public func loadRuntimeInstallation() throws -> BunRuntimeInstallation? {
        lock.lock()
        defer { lock.unlock() }
        return storedInstallation
    }

    /// 创建暂存目录。
    public func makeRuntimeStagingDirectory() throws -> URL {
        let url = root.appendingPathComponent("staging-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: url,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        return url
    }

    /// 清理暂存目录。
    public func discardRuntimeStagingDirectory(_ directory: URL) {
        try? FileManager.default.removeItem(at: directory)
    }

    /// 提交安装记录。
    public func commitRuntimeInstallation(
        _ installation: BunRuntimeInstallation,
        stagingDirectory: URL
    ) throws {
        lock.lock()
        commitCount += 1
        if let old = storedInstallation, old.version != installation.version,
           (validationReasonsByVersion[old.version] ?? validationReason) == nil {
            storedPreviousInstallation = old
        } else if let previous = storedPreviousInstallation,
                  previous.version != installation.version,
                  (validationReasonsByVersion[previous.version] ?? validationReason) == nil {
            storedPreviousInstallation = previous
        } else {
            storedPreviousInstallation = nil
        }
        storedInstallation = installation
        lock.unlock()
    }

    /// 移除安装记录。
    public func removeRuntime() throws {
        lock.lock()
        removeCount += 1
        storedInstallation = nil
        storedPreviousInstallation = nil
        lock.unlock()
    }

    /// 校验安装。
    public func validateRuntimeInstallation(_ installation: BunRuntimeInstallation) -> String? {
        lock.lock()
        defer { lock.unlock() }
        return validationReasonsByVersion[installation.version] ?? validationReason
    }

    /// 返回二进制路径。
    public func runtimeBinaryURL(for installation: BunRuntimeInstallation) throws -> URL {
        root.appendingPathComponent("bun", isDirectory: false)
    }

    /// 清理临时目录。
    public func cleanupRuntimeTemporaryDirectories() {
        lock.lock()
        cleanupTemporaryCount += 1
        lock.unlock()
    }

    /// 清理缓存。
    public func cleanupRuntimeCache() {
        lock.lock()
        cleanupCacheCount += 1
        lock.unlock()
    }

    /// 清理插件依赖缓存（记录调用次数）。
    public func prunePluginCache(now: Date) {
        lock.lock()
        pluginCachePruneCount += 1
        lock.unlock()
    }

    /// 插件缓存清理次数。
    public var pluginCachePrunes: Int {
        lock.lock()
        defer { lock.unlock() }
        return pluginCachePruneCount
    }

    /// 设置插件安装记录（测试用）。
    public func setPluginInstallations(_ installations: [PluginInstallation]) {
        lock.lock()
        pluginInstallations = installations
        lock.unlock()
    }

    /// 设置插件校验失败原因；`nil` 表示一致。
    public func setPluginValidationReason(_ reason: String?) {
        lock.lock()
        pluginValidationReason = reason
        lock.unlock()
    }

    /// 设置读取插件状态时的错误。
    public func setPluginLoadError(_ error: PluginManagementError?) {
        lock.lock()
        pluginLoadError = error
        lock.unlock()
    }

    /// 加载插件安装记录。
    public func loadPluginInstallations() throws -> [PluginInstallation] {
        lock.lock()
        defer { lock.unlock() }
        if let pluginLoadError {
            throw pluginLoadError
        }
        return pluginInstallations
    }

    /// 创建插件暂存目录。
    public func makePluginStagingDirectory() throws -> URL {
        let url = root.appendingPathComponent("plugin-staging-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: url,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        return url
    }

    /// 清理插件暂存目录。
    public func discardPluginStagingDirectory(_ directory: URL) {
        try? FileManager.default.removeItem(at: directory)
    }

    /// 清理插件临时目录。
    public func cleanupPluginTemporaryDirectories() {
        lock.lock()
        pluginTemporaryCleanupCount += 1
        lock.unlock()
    }

    /// 插件临时目录清理次数。
    public var pluginTemporaryCleanups: Int {
        lock.lock()
        defer { lock.unlock() }
        return pluginTemporaryCleanupCount
    }

    /// 返回受管依赖缓存目录。
    public func pluginCacheDirectory() throws -> URL {
        let url = root.appendingPathComponent("plugin-cache", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// 提交插件安装。
    public func commitPluginInstallation(
        _ installation: PluginInstallation,
        manifest: PluginManifest,
        stagingDirectory: URL
    ) throws {
        lock.lock()
        pluginInstallations.removeAll { $0.pluginID == installation.pluginID }
        pluginInstallations.append(installation)
        pluginManifests[installation.pluginID] = manifest
        lock.unlock()
    }

    /// 移除插件安装记录。
    public func removePluginInstallation(pluginID: String) throws {
        lock.lock()
        pluginInstallations.removeAll { $0.pluginID == pluginID }
        pluginManifests.removeValue(forKey: pluginID)
        pluginValidationReason = nil
        lock.unlock()
    }

    /// 校验插件安装。
    public func validatePluginInstallation(_ installation: PluginInstallation) -> String? {
        lock.lock()
        defer { lock.unlock() }
        return pluginValidationReason
    }

    /// 读取插件清单标记。
    public func loadPluginManifest(for installation: PluginInstallation) throws -> PluginManifest {
        lock.lock()
        defer { lock.unlock() }
        guard let manifest = pluginManifests[installation.pluginID] else {
            throw PluginManagementError(code: .pluginIntegrityFailed, message: "fake 缺少插件清单")
        }
        return manifest
    }

    /// 返回插件入口路径。
    public func pluginEntryURL(for installation: PluginInstallation) throws -> URL {
        root
            .appendingPathComponent("plugins", isDirectory: true)
            .appendingPathComponent(installation.pluginID, isDirectory: true)
            .appendingPathComponent(installation.version, isDirectory: true)
            .appendingPathComponent(installation.entryRelativePath, isDirectory: false)
    }
}

/// 可编程的 Bun 运行时更新检查 fake。
public actor FakeRuntimeUpdateChecker: BunRuntimeUpdateChecking {
    /// 检查返回的候选。
    public var descriptor: BunRuntimeUpdateDescriptor?
    /// 检查抛出的错误。
    public var error: RuntimeManagementError?
    /// 收到的 (当前版本, 架构) 请求记录。
    public private(set) var requests: [(String, BunRuntimeArchitecture)] = []
    /// 检查请求进入后挂起的暂停门（用于确定性并发测试）。
    private var pauseGate: PauseGate?

    /// 创建 fake。
    /// - Parameters:
    ///   - descriptor: 返回候选。
    ///   - error: 抛出错误；优先于候选。
    ///   - pauseGate: 请求记录后挂起的暂停门。
    public init(
        descriptor: BunRuntimeUpdateDescriptor? = nil,
        error: RuntimeManagementError? = nil,
        pauseGate: PauseGate? = nil
    ) {
        self.descriptor = descriptor
        self.error = error
        self.pauseGate = pauseGate
    }

    /// 设置候选。
    public func setDescriptor(_ newValue: BunRuntimeUpdateDescriptor?) {
        descriptor = newValue
    }

    /// 设置暂停门。
    public func setPauseGate(_ newValue: PauseGate?) {
        pauseGate = newValue
    }

    /// 检查更新。
    public func latestRuntimeUpdate(
        currentVersion: String,
        architecture: BunRuntimeArchitecture
    ) async throws -> BunRuntimeUpdateDescriptor? {
        requests.append((currentVersion, architecture))
        if let pauseGate {
            await pauseGate.hold()
        }
        if let error {
            throw error
        }
        return descriptor
    }
}

/// 可编程的运行时服务 fake，供 UI 控制器测试使用。
public actor FakeManagedRuntimeService: ManagedRuntimeServicing {
    /// 当前快照。
    private var current: ManagedRuntimeSnapshot
    /// 快照订阅 continuation。
    private var continuations: [UUID: AsyncStream<ManagedRuntimeSnapshot>.Continuation] = [:]
    /// 安装时抛出的错误；`nil` 表示成功并发布就绪快照。
    public var installError: RuntimeManagementError?
    /// 卸载时抛出的错误；`nil` 表示成功并发布未安装快照。
    public var uninstallError: RuntimeManagementError?
    /// 卸载调用是否抛出取消错误。
    public var uninstallCancellation = false
    /// 对账次数。
    public private(set) var reconcileCount = 0
    /// 安装次数。
    public private(set) var installCount = 0
    /// 卸载次数。
    public private(set) var uninstallCount = 0
    /// 取消次数。
    public private(set) var cancelCount = 0
    /// 市场刷新错误。
    public var refreshError: PluginManagementError?
    /// 插件安装/更新错误。
    public var pluginError: PluginManagementError?
    /// 插件卸载错误。
    public var pluginUninstallError: PluginManagementError?
    /// 当前可安装的市场目录。
    public var pluginCatalog: [PluginManifest] = []
    /// 已安装插件。
    private var pluginInstallations: [String: PluginInstallation] = [:]
    /// 市场刷新次数。
    public private(set) var refreshCount = 0
    /// 插件安装/更新次数。
    public private(set) var pluginInstallCount = 0
    /// 插件卸载次数。
    public private(set) var pluginUninstallCount = 0
    /// 插件取消次数。
    public private(set) var pluginCancelCount = 0
    /// 更新检查返回值。
    public var runtimeUpdateCandidate: BunRuntimeUpdateDescriptor?
    /// 更新检查时抛出的错误。
    public var updateCheckError: RuntimeManagementError?
    /// 安装更新时抛出的错误。
    public var installUpdateError: RuntimeManagementError?
    /// 回退时抛出的错误。
    public var rollbackError: RuntimeManagementError?
    /// 更新检查请求进入后挂起的暂停门。
    private var updateCheckGate: PauseGate?
    private var rollbackGate: PauseGate?
    private var installGate: PauseGate?
    private var uninstallGate: PauseGate?
    /// 回退是否抛出取消错误。
    private var rollbackCancellation = false
    /// 更新检查次数。
    public private(set) var checkUpdateCount = 0
    /// 更新安装次数。
    public private(set) var installUpdateCount = 0
    /// 回退次数。
    public private(set) var rollbackCount = 0

    /// 创建 fake。
    public init(initial: ManagedRuntimeSnapshot = ManagedRuntimeSnapshot()) {
        current = initial
    }

    /// 设置安装错误。
    public func setInstallError(_ error: RuntimeManagementError?) {
        installError = error
    }

    /// 设置卸载错误。
    public func setUninstallError(_ error: RuntimeManagementError?) {
        uninstallError = error
    }

    /// 设置卸载调用是否抛出取消错误。
    public func setUninstallCancellation(_ enabled: Bool) {
        uninstallCancellation = enabled
    }

    /// 设置更新检查暂停门。
    public func setUpdateCheckGate(_ gate: PauseGate?) {
        updateCheckGate = gate
    }

    /// 设置回退暂停门。
    public func setRollbackGate(_ gate: PauseGate?) {
        rollbackGate = gate
    }

    /// 设置安装暂停门。
    public func setInstallGate(_ gate: PauseGate?) {
        installGate = gate
    }

    /// 设置卸载暂停门。
    public func setUninstallGate(_ gate: PauseGate?) {
        uninstallGate = gate
    }

    /// 设置更新检查返回的候选。
    public func setRuntimeUpdateCandidate(_ candidate: BunRuntimeUpdateDescriptor?) {
        runtimeUpdateCandidate = candidate
    }

    /// 设置回退调用是否抛出取消错误。
    public func setRollbackCancellation(_ enabled: Bool) {
        rollbackCancellation = enabled
    }

    /// 主动发布快照。
    public func emit(_ snapshot: ManagedRuntimeSnapshot) {
        current = snapshot
        for continuation in continuations.values {
            continuation.yield(snapshot)
        }
    }

    /// 返回当前快照。
    public func snapshot() async -> ManagedRuntimeSnapshot {
        current
    }

    /// 订阅快照。
    public func snapshotStream() async -> AsyncStream<ManagedRuntimeSnapshot> {
        let id = UUID()
        let (stream, continuation) = AsyncStream<ManagedRuntimeSnapshot>.makeStream(
            bufferingPolicy: .bufferingNewest(1)
        )
        continuations[id] = continuation
        continuation.yield(current)
        continuation.onTermination = { [weak self] _ in
            Task { await self?.removeContinuation(id) }
        }
        return stream
    }

    /// 对账并返回当前快照。
    public func reconcileOnLaunch() async -> ManagedRuntimeSnapshot {
        reconcileCount += 1
        return current
    }

    /// 安装运行时。
    public func installRuntime() async throws -> BunRuntimeInstallation {
        installCount += 1
        if let installGate {
            await installGate.hold()
        }
        if let installError {
            throw installError
        }
        let installation = BunRuntimeInstallation(
            version: "1.5.0",
            architecture: .arm64,
            sha256: String(repeating: "a", count: 64),
            binaryRelativePath: "bun",
            sourceURL: BunRuntimePlan.current.arm64.url,
            byteSize: 1,
            installedAt: Date(timeIntervalSince1970: 0)
        )
        emit(
            ManagedRuntimeSnapshot(
                runtimeStatus: .ready(installation),
                runtimeBinaryPath: "/fake/bun",
                runtimeError: nil
            )
        )
        return installation
    }

    /// 检查运行时更新；成功时发布候选到快照。
    public func checkRuntimeUpdate() async throws -> BunRuntimeUpdateDescriptor? {
        checkUpdateCount += 1
        if let updateCheckGate {
            await updateCheckGate.hold()
        }
        if let updateCheckError {
            throw updateCheckError
        }
        current.availableRuntimeUpdate = runtimeUpdateCandidate
        emit(current)
        return runtimeUpdateCandidate
    }

    /// 安装最近发现的更新。
    public func installAvailableRuntimeUpdate() async throws -> BunRuntimeInstallation {
        installUpdateCount += 1
        if let installUpdateError {
            throw installUpdateError
        }
        guard let candidate = runtimeUpdateCandidate else {
            throw RuntimeManagementError(code: .updateUnavailable, message: "fake 没有更新候选")
        }
        let implementation = try await installRuntime()
        let updated = BunRuntimeInstallation(
            version: candidate.plan.version,
            architecture: implementation.architecture,
            sha256: candidate.plan.asset(for: implementation.architecture).sha256,
            binaryRelativePath: implementation.binaryRelativePath,
            sourceURL: candidate.plan.asset(for: implementation.architecture).url,
            byteSize: candidate.plan.asset(for: implementation.architecture).byteSize,
            installedAt: implementation.installedAt,
            plan: candidate.plan
        )
        let prior = current.previousRuntimeInstallation
        current = ManagedRuntimeSnapshot(
            runtimeStatus: .ready(updated),
            runtimeBinaryPath: "/fake/bun",
            runtimeError: nil,
            previousRuntimeInstallation: prior
        )
        emit(current)
        return updated
    }

    /// 回退到上一版本运行时。
    public func rollbackRuntime() async throws -> BunRuntimeInstallation {
        rollbackCount += 1
        if let rollbackGate {
            await rollbackGate.hold()
        }
        if rollbackCancellation {
            throw CancellationError()
        }
        if let rollbackError {
            throw rollbackError
        }
        let previous = current.previousRuntimeInstallation ?? BunRuntimeInstallation(
            version: "1.5.0",
            architecture: .arm64,
            sha256: String(repeating: "a", count: 64),
            binaryRelativePath: "bun",
            sourceURL: BunRuntimePlan.current.arm64.url,
            byteSize: 1,
            installedAt: Date(timeIntervalSince1970: 0)
        )
        current.runtimeStatus = .ready(previous)
        current.previousRuntimeInstallation = nil
        current.availableRuntimeUpdate = nil
        emit(current)
        return previous
    }

    /// 卸载运行时。
    public func uninstallRuntime() async throws {
        uninstallCount += 1
        if let uninstallGate {
            await uninstallGate.hold()
        }
        if uninstallCancellation {
            throw CancellationError()
        }
        if let uninstallError {
            throw uninstallError
        }
        emit(ManagedRuntimeSnapshot())
    }

    /// 取消操作。
    public func cancelRuntimeOperation() async {
        cancelCount += 1
    }

    /// 设置市场目录（同步发布快照）。
    public func setPluginCatalog(_ plugins: [PluginManifest]) {
        pluginCatalog = plugins
        current.marketplacePlugins = plugins
        emit(current)
    }

    /// 设置已安装插件（同步发布状态）。
    public func setInstalledPlugins(_ installations: [PluginInstallation]) {
        pluginInstallations = Dictionary(uniqueKeysWithValues: installations.map { ($0.pluginID, $0) })
        for installation in installations {
            current.pluginStatuses[installation.pluginID] = .installed(
                installation: installation,
                updateAvailable: false
            )
        }
        emit(current)
    }

    /// 刷新插件市场。
    public func refreshPluginCatalog() async throws -> PluginMarketplaceSnapshot {
        refreshCount += 1
        if let refreshError {
            throw refreshError
        }
        let index = PluginCatalogIndex(
            generatedAt: "2027-01-01T00:00:00Z",
            plugins: pluginCatalog
        )
        let verifiedAt = Date(timeIntervalSince1970: 1_000)
        current.marketplacePlugins = pluginCatalog
        current.marketplaceVerifiedAt = verifiedAt
        current.marketplaceIsStale = false
        current.marketplaceError = nil
        emit(current)
        return PluginMarketplaceSnapshot(index: index, verifiedAt: verifiedAt, isStale: false)
    }

    /// 安装插件。
    public func installPlugin(id: String) async throws -> PluginInstallation {
        pluginInstallCount += 1
        if let pluginError {
            throw pluginError
        }
        guard let manifest = pluginCatalog.first(where: { $0.id == id }) else {
            throw PluginManagementError(code: .pluginNotFound, message: "找不到插件 \(id)")
        }
        if let existing = pluginInstallations[id], existing.version == manifest.version {
            return existing
        }
        let installation = PluginInstallation(
            pluginID: id,
            version: manifest.version,
            manifestDigest: String(repeating: "a", count: 64),
            entryRelativePath: manifest.entry,
            requiredRuntimeRange: manifest.runtimeRequirement,
            installedAt: Date(timeIntervalSince1970: 1_000),
            source: manifest.source
        )
        pluginInstallations[id] = installation
        current.pluginStatuses[id] = .installed(installation: installation, updateAvailable: false)
        current.pluginErrors[id] = nil
        emit(current)
        return installation
    }

    /// 更新插件。
    public func updatePlugin(id: String) async throws -> PluginInstallation {
        pluginInstallCount += 1
        if let pluginError {
            throw pluginError
        }
        guard let manifest = pluginCatalog.first(where: { $0.id == id }) else {
            throw PluginManagementError(code: .pluginNotFound, message: "找不到插件 \(id)")
        }
        let installation = PluginInstallation(
            pluginID: id,
            version: manifest.version,
            manifestDigest: String(repeating: "b", count: 64),
            entryRelativePath: manifest.entry,
            requiredRuntimeRange: manifest.runtimeRequirement,
            installedAt: Date(timeIntervalSince1970: 2_000),
            source: manifest.source
        )
        pluginInstallations[id] = installation
        current.pluginStatuses[id] = .installed(installation: installation, updateAvailable: false)
        current.pluginErrors[id] = nil
        emit(current)
        return installation
    }

    /// 卸载插件。
    public func uninstallPlugin(id: String) async throws {
        pluginUninstallCount += 1
        if let pluginUninstallError {
            throw pluginUninstallError
        }
        pluginInstallations.removeValue(forKey: id)
        current.pluginStatuses[id] = .notInstalled
        emit(current)
    }

    /// 取消插件操作。
    public func cancelPluginOperation(id: String) async {
        pluginCancelCount += 1
    }

    private func removeContinuation(_ id: UUID) {
        continuations.removeValue(forKey: id)
    }
}
