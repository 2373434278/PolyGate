import Foundation
import PolyGateDomain

extension ManagedRuntimeCoordinator {
    // MARK: - 启动对账

    /// 启动时对账本地状态（幂等）：清理暂存残留、校验安装完整性并发布状态。
    /// - Returns: 对账后的快照。
    public func reconcileOnLaunch() async -> ManagedRuntimeSnapshot {
        if !didReconcile {
            _ = performReconcile()
        }
        await loadMarketplaceCacheIfNeeded()
        return currentSnapshot()
    }

    /// 同步执行一次本地对账。
    /// - Returns: 对账后的快照。
    @discardableResult
    func performReconcile() -> ManagedRuntimeSnapshot {
        didReconcile = true
        runtimeStore.cleanupRuntimeTemporaryDirectories()
        runtimeError = nil
        previousInstallation = nil
        do {
            if let installation = try runtimeStore.loadRuntimeInstallation() {
                if let reason = runtimeStore.validateRuntimeInstallation(installation) {
                    runtimeStatus = .broken(reason: reason)
                    readyInstallation = installation
                    runtimeBinaryPath = nil
                } else {
                    runtimeStatus = .ready(installation)
                    readyInstallation = installation
                    runtimeBinaryPath = try? runtimeStore.runtimeBinaryURL(for: installation).path
                    if runtimeBinaryPath == nil {
                        runtimeStatus = .broken(reason: "无法解析托管 Bun 二进制路径")
                    }
                }
            } else {
                runtimeStatus = .notInstalled
                readyInstallation = nil
                runtimeBinaryPath = nil
            }
        } catch let error as RuntimeManagementError {
            runtimeStatus = .broken(reason: error.description)
            readyInstallation = nil
            runtimeBinaryPath = nil
            runtimeError = error
        } catch {
            let error = RuntimeManagementError(
                code: .corruptState,
                message: "读取运行时状态失败：\(error.localizedDescription)"
            )
            runtimeStatus = .broken(reason: error.description)
            readyInstallation = nil
            runtimeBinaryPath = nil
            runtimeError = error
        }
        performPluginReconcile()
        pluginStore.prunePluginCache(now: now())
        if case .broken = runtimeStatus {
            attemptPreviousRuntimeFallback()
        }
        refreshRuntimeRetentionState()
        publishSnapshot()
        return currentSnapshot()
    }

    /// 当前活动版本损坏且保留的上一版本可验证、与已安装插件兼容时自动回退。
    func attemptPreviousRuntimeFallback() {
        guard case let .broken(brokenReason) = runtimeStatus else {
            return
        }
        guard let previous = try? runtimeStore.loadPreviousRuntimeInstallation(),
              runtimeStore.validateRuntimeInstallation(previous) == nil,
              incompatiblePluginDescriptions(forRuntimeVersion: previous.version).isEmpty,
              let binaryPath = try? runtimeStore.runtimeBinaryURL(for: previous).path else {
            return
        }
        guard let activated = try? runtimeStore.activatePreviousRuntimeInstallation() else {
            return
        }
        runtimeStatus = .ready(activated)
        readyInstallation = activated
        runtimeBinaryPath = binaryPath
        runtimeError = RuntimeManagementError(
            code: .corruptState,
            message: "已自动回退到 Bun \(activated.version)：原版本不可用（\(brokenReason)）"
        )
        rebuildPluginStatuses()
    }

    /// 当前实际安装的运行时版本；旧状态缺少计划时以安装记录为准，避免版本被高估。
    func actualRuntimeVersion() -> String {
        readyInstallation?.version ?? activePlan.version
    }

    /// 解析可信运行时计划：持久化计划来自可写状态文件，仅在完全等于内置固定计划时复用。
    /// - Parameter installation: 持久化安装记录。
    /// - Returns: 可信的运行时计划；不匹配时回退内置固定计划。
    func trustedRuntimePlan(for installation: BunRuntimeInstallation) -> BunRuntimePlan {
        guard let persisted = installation.plan,
              installation.hasConsistentPlan,
              isPinnedRuntimeReleasePlan(persisted) else {
            return plan
        }
        return persisted
    }

    /// 判断持久化计划是否指向 `oven-sh/bun` 官方发布资产的固定路径与文件名。
    ///
    /// 仅校验 `github.com` 主机不足以约束路径；持久化状态被篡改时可能指向同主机
    /// 任意仓库的资产，即使摘要与字节数被同步改写。仅内置计划或官方发布路径可复用。
    private func isPinnedRuntimeReleasePlan(_ persisted: BunRuntimePlan) -> Bool {
        if persisted == plan {
            return true
        }
        guard !persisted.version.isEmpty, !persisted.version.contains("/") else {
            return false
        }
        let base = "https://github.com/oven-sh/bun/releases/download/bun-v\(persisted.version)/"
        return persisted.arm64.url.absoluteString == base + "bun-darwin-aarch64.zip"
            && persisted.x64.url.absoluteString == base + "bun-darwin-x64.zip"
    }

    /// 根据已就绪运行时刷新活动计划、可回退版本与更新候选保留状态。
    func refreshRuntimeRetentionState() {
        switch runtimeStatus {
        case let .ready(installation):
            activePlan = trustedRuntimePlan(for: installation)
            if let previous = try? runtimeStore.loadPreviousRuntimeInstallation(),
               runtimeStore.validateRuntimeInstallation(previous) == nil {
                previousInstallation = previous
            } else {
                previousInstallation = nil
            }
            clearSupersededRuntimeUpdate(currentVersion: installation.version)
        case .broken:
            activePlan = readyInstallation.map(trustedRuntimePlan(for:)) ?? plan
            if let previous = try? runtimeStore.loadPreviousRuntimeInstallation(),
               runtimeStore.validateRuntimeInstallation(previous) == nil {
                previousInstallation = previous
            } else {
                previousInstallation = nil
            }
            clearSupersededRuntimeUpdate(currentVersion: actualRuntimeVersion())
        case .notInstalled:
            activePlan = plan
            previousInstallation = nil
            availableRuntimeUpdate = nil
        case .installing, .removing:
            break
        }
    }

    /// 更新候选不高于当前版本时清除，避免保留过期更新。
    func clearSupersededRuntimeUpdate(currentVersion: String) {
        guard let update = availableRuntimeUpdate,
              let current = SemVer(currentVersion),
              let candidate = SemVer(update.plan.version),
              candidate <= current else {
            return
        }
        availableRuntimeUpdate = nil
    }

    // MARK: - 安装 / 修复

    /// 安装、修复或更新托管 Bun 运行时到固定计划版本。
    /// - Returns: 提交成功的安装记录。
    /// - Throws: `RuntimeManagementError` 或 `CancellationError`；失败或取消时恢复操作前状态。
    public func installRuntime() async throws -> BunRuntimeInstallation {
        if !didReconcile {
            _ = performReconcile()
        }
        return try await startRuntimeInstall(plan: activePlan)
    }

    /// 启动一次受单飞约束的运行时安装/更新任务。
    /// - Parameter plan: 要安装的运行时计划。
    /// - Returns: 提交成功的安装记录。
    func startRuntimeInstall(plan: BunRuntimePlan) async throws -> BunRuntimeInstallation {
        guard activeInstallTask == nil, !isUninstalling else {
            throw RuntimeManagementError(code: .busy, message: "已有运行时操作在进行中")
        }
        let conflicts = incompatiblePluginDescriptions(forRuntimeVersion: plan.version)
        if !conflicts.isEmpty {
            let error = RuntimeManagementError(
                code: .incompatibleWithPlugins,
                message: "托管 Bun \(plan.version) 不满足已安装插件要求：\(conflicts.joined(separator: "、"))"
            )
            runtimeError = error
            publishSnapshot()
            throw error
        }
        let priorStatus = runtimeStatus
        let priorInstallation = readyInstallation
        let priorBinaryPath = runtimeBinaryPath
        let operationID = UUID()
        runtimeError = nil
        let task = Task<BunRuntimeInstallation, Error> { [self] in
            try await performInstall(
                plan: plan,
                priorStatus: priorStatus,
                priorInstallation: priorInstallation,
                priorBinaryPath: priorBinaryPath
            )
        }
        activeInstallTask = task
        activeInstallID = operationID
        do {
            let installation = try await withTaskCancellationHandler {
                try await task.value
            } onCancel: {
                task.cancel()
            }
            clearInstallTask(operationID)
            return installation
        } catch {
            clearInstallTask(operationID)
            throw error
        }
    }

    // MARK: - 更新检查 / 更新安装 / 回退

    /// 检查比当前活动版本更新的受支持运行时并发布到快照；并发调用复用同一共享检查任务。
    ///
    /// 共享任务自行完成结果发布并清理登记；任一调用方取消只放弃本次等待，不影响其他并发调用。
    /// - Returns: 可用更新候选；无更新返回 `nil`。
    public func checkRuntimeUpdate() async throws -> BunRuntimeUpdateDescriptor? {
        if !didReconcile {
            _ = performReconcile()
        }
        guard activeInstallTask == nil, !isUninstalling else {
            throw RuntimeManagementError(code: .busy, message: "已有运行时操作在进行中")
        }
        guard let runtimeUpdater else {
            let error = RuntimeManagementError(
                code: .updateCheckFailed,
                message: "未配置托管 Bun 运行时更新检查器"
            )
            runtimeError = error
            publishSnapshot()
            throw error
        }
        let architecture: BunRuntimeArchitecture
        do {
            architecture = try hostArchitecture.currentArchitecture()
        } catch {
            let mapped = RuntimeManagementError(
                code: .archUnsupported,
                message: "无法确定当前进程架构：\(error.localizedDescription)",
                diagnostic: .runtimeIncompatible
            )
            runtimeError = mapped
            publishSnapshot()
            throw mapped
        }
        try Task.checkCancellation()
        let task: Task<BunRuntimeUpdateDescriptor?, Error>
        if let existing = activeRuntimeUpdateCheckTask {
            task = existing
        } else {
            let currentVersion = actualRuntimeVersion()
            let updater = runtimeUpdater
            let createdID = UUID()
            let created = Task<BunRuntimeUpdateDescriptor?, Error> { [weak self] in
                let descriptor: BunRuntimeUpdateDescriptor?
                do {
                    descriptor = try await updater.latestRuntimeUpdate(
                        currentVersion: currentVersion,
                        architecture: architecture
                    )
                } catch is CancellationError {
                    await self?.clearRuntimeUpdateCheck(checkID: createdID)
                    throw CancellationError()
                } catch let error as RuntimeManagementError {
                    await self?.completeRuntimeUpdateCheckFailure(checkID: createdID, error: error)
                    throw error
                } catch {
                    let message = "检查托管 Bun 更新失败：\(error.localizedDescription)"
                    let mapped = RuntimeManagementError(
                        code: .updateCheckFailed,
                        message: message,
                        diagnostic: RuntimeFailureDiagnostic.classify(message: message)
                            ?? .updateCheckFailed
                    )
                    await self?.completeRuntimeUpdateCheckFailure(checkID: createdID, error: mapped)
                    throw mapped
                }
                guard let self else { return nil }
                return try await self.completeRuntimeUpdateCheck(
                    checkID: createdID,
                    descriptor: descriptor,
                    architecture: architecture
                )
            }
            activeRuntimeUpdateCheckID = createdID
            activeRuntimeUpdateCheckTask = created
            task = created
        }
        let descriptor = try await CancellableSharedTaskWaiter<BunRuntimeUpdateDescriptor?>()
            .wait(for: task)
        if Task.isCancelled {
            throw CancellationError()
        }
        return descriptor
    }

    /// 清理指定单飞检查登记（仅当仍为当前检查时）。
    private func clearRuntimeUpdateCheck(checkID: UUID) {
        guard activeRuntimeUpdateCheckID == checkID else { return }
        activeRuntimeUpdateCheckID = nil
        activeRuntimeUpdateCheckTask = nil
    }

    /// 清理单飞登记并发布检查失败（busy 竞争不记为错误）。
    private func completeRuntimeUpdateCheckFailure(
        checkID: UUID,
        error: RuntimeManagementError
    ) {
        guard activeRuntimeUpdateCheckID == checkID else { return }
        activeRuntimeUpdateCheckID = nil
        activeRuntimeUpdateCheckTask = nil
        if error.code != .busy {
            runtimeError = error
            publishSnapshot()
        }
    }

    /// 由共享检查任务在完成网络请求后统一应用结果并清理单飞登记。
    private func completeRuntimeUpdateCheck(
        checkID: UUID,
        descriptor: BunRuntimeUpdateDescriptor?,
        architecture: BunRuntimeArchitecture
    ) throws -> BunRuntimeUpdateDescriptor? {
        guard activeRuntimeUpdateCheckID == checkID else {
            return availableRuntimeUpdate
        }
        activeRuntimeUpdateCheckID = nil
        activeRuntimeUpdateCheckTask = nil
        do {
            return try applyRuntimeUpdateCheckResult(descriptor, architecture: architecture)
        } catch let error as RuntimeManagementError {
            if error.code != .busy {
                runtimeError = error
                publishSnapshot()
            }
            throw error
        } catch {
            let mapped = RuntimeManagementError(
                code: .updateCheckFailed,
                message: "检查托管 Bun 更新失败：\(error.localizedDescription)"
            )
            runtimeError = mapped
            publishSnapshot()
            throw mapped
        }
    }

    /// 在重新核对实际安装状态与版本后应用更新检查结果。
    private func applyRuntimeUpdateCheckResult(
        _ descriptor: BunRuntimeUpdateDescriptor?,
        architecture: BunRuntimeArchitecture
    ) throws -> BunRuntimeUpdateDescriptor? {
        guard activeInstallTask == nil, !isUninstalling else {
            throw RuntimeManagementError(code: .busy, message: "已有运行时操作在进行中")
        }
        switch runtimeStatus {
        case .installing, .removing:
            throw RuntimeManagementError(code: .busy, message: "已有运行时操作在进行中")
        case .notInstalled:
            availableRuntimeUpdate = nil
            runtimeError = nil
            publishSnapshot()
            return nil
        case .ready, .broken:
            break
        }
        refreshRuntimeRetentionState()
        let accepted = try validatedRuntimeUpdateCandidate(descriptor, architecture: architecture)
        availableRuntimeUpdate = accepted
        runtimeError = nil
        publishSnapshot()
        return accepted
    }

    /// 校验候选是否高于当前实际安装版本且资产元数据可信；不高于当前版本视为无更新。
    private func validatedRuntimeUpdateCandidate(
        _ descriptor: BunRuntimeUpdateDescriptor?,
        architecture: BunRuntimeArchitecture
    ) throws -> BunRuntimeUpdateDescriptor? {
        guard let descriptor else { return nil }
        let currentVersion = actualRuntimeVersion()
        guard let current = SemVer(currentVersion) else {
            throw RuntimeManagementError(
                code: .updateCheckFailed,
                message: "当前托管 Bun 版本号无法比较：\(currentVersion)",
                diagnostic: .updateCheckFailed
            )
        }
        guard let candidate = SemVer(descriptor.plan.version) else {
            throw RuntimeManagementError(
                code: .updateCheckFailed,
                message: "更新候选版本号非法：\(descriptor.plan.version)",
                diagnostic: .updateCheckFailed
            )
        }
        guard candidate > current else {
            return nil
        }
        guard isPinnedRuntimeReleasePlan(descriptor.plan) else {
            throw RuntimeManagementError(
                code: .updateCheckFailed,
                message: "更新候选计划未通过来源校验：\(descriptor.plan.version)",
                diagnostic: .untrustedSource
            )
        }
        let asset = descriptor.plan.asset(for: architecture)
        guard asset.isTrustedSource,
              asset.sha256.count == 64,
              asset.byteSize > 0 else {
            throw RuntimeManagementError(
                code: .updateCheckFailed,
                message: "更新资产元数据未通过校验：\(descriptor.plan.version)",
                diagnostic: .updateCheckFailed
            )
        }
        return descriptor
    }

    /// 安装最近一次检查发现的可用更新。
    /// - Returns: 提交成功的安装记录。
    public func installAvailableRuntimeUpdate() async throws -> BunRuntimeInstallation {
        if !didReconcile {
            _ = performReconcile()
        }
        guard activeInstallTask == nil, !isUninstalling else {
            throw RuntimeManagementError(code: .busy, message: "已有运行时操作在进行中")
        }
        guard let update = availableRuntimeUpdate else {
            let error = RuntimeManagementError(
                code: .updateUnavailable,
                message: "当前没有可安装的托管 Bun 更新"
            )
            runtimeError = error
            publishSnapshot()
            throw error
        }
        guard let current = SemVer(actualRuntimeVersion()),
              let candidate = SemVer(update.plan.version),
              candidate > current else {
            availableRuntimeUpdate = nil
            let error = RuntimeManagementError(
                code: .updateUnavailable,
                message: "更新候选版本已不是当前版本的升级"
            )
            runtimeError = error
            publishSnapshot()
            throw error
        }
        return try await startRuntimeInstall(plan: update.plan)
    }

    /// 回退到保留的上一版本运行时；保留原版本以便再次切换。
    /// - Returns: 切换后的活动安装记录。
    public func rollbackRuntime() async throws -> BunRuntimeInstallation {
        if !didReconcile {
            _ = performReconcile()
        }
        guard activeInstallTask == nil, !isUninstalling else {
            throw RuntimeManagementError(code: .busy, message: "已有运行时操作在进行中")
        }
        let previous: BunRuntimeInstallation
        do {
            guard let stored = try runtimeStore.loadPreviousRuntimeInstallation() else {
                throw RuntimeManagementError(
                    code: .rollbackUnavailable,
                    message: "没有可回退的上一版本托管 Bun 运行时"
                )
            }
            if let reason = runtimeStore.validateRuntimeInstallation(stored) {
                throw RuntimeManagementError(
                    code: .corruptState,
                    message: "上一版本托管 Bun 运行时不可用：\(reason)"
                )
            }
            previous = stored
        } catch let error as RuntimeManagementError {
            runtimeError = error
            publishSnapshot()
            throw error
        } catch {
            let mapped = RuntimeManagementError(
                code: .corruptState,
                message: "读取可回退运行时失败：\(error.localizedDescription)"
            )
            runtimeError = mapped
            publishSnapshot()
            throw mapped
        }
        let conflicts = incompatiblePluginDescriptions(forRuntimeVersion: previous.version)
        if !conflicts.isEmpty {
            let error = RuntimeManagementError(
                code: .incompatibleWithPlugins,
                message: "回退到 Bun \(previous.version) 不满足已安装插件要求：\(conflicts.joined(separator: "、"))"
            )
            runtimeError = error
            publishSnapshot()
            throw error
        }
        let priorStatus = runtimeStatus
        let priorInstallation = readyInstallation
        let priorBinaryPath = runtimeBinaryPath
        let priorPrevious = previousInstallation
        let priorAvailableUpdate = availableRuntimeUpdate
        isUninstalling = true
        defer { isUninstalling = false }

        let gateResult = await acquireMutationGate()
        guard case let .acquired(lease) = gateResult else {
            let error: RuntimeManagementError
            switch gateResult {
            case .inUse:
                error = RuntimeManagementError(
                    code: .inUse,
                    message: "存在进行中的调用或已安装插件，无法回退托管运行时"
                )
            case .busy, .acquired:
                error = RuntimeManagementError(
                    code: .busy,
                    message: "托管运行时正在切换或已有变更操作在进行中"
                )
            case .cancelled:
                throw CancellationError()
            }
            runtimeError = error
            publishSnapshot()
            throw error
        }
        let lateConflicts = incompatiblePluginDescriptions(forRuntimeVersion: previous.version)
        if !lateConflicts.isEmpty {
            await lease.release()
            let error = RuntimeManagementError(
                code: .incompatibleWithPlugins,
                message: "回退到 Bun \(previous.version) 不满足已安装插件要求：\(lateConflicts.joined(separator: "、"))"
            )
            runtimeError = error
            publishSnapshot()
            throw error
        }
        do {
            let activated = try runtimeStore.activatePreviousRuntimeInstallation()
            let binaryPath = try runtimeStore.runtimeBinaryURL(for: activated).path
            runtimeStatus = .ready(activated)
            readyInstallation = activated
            runtimeBinaryPath = binaryPath
            runtimeError = nil
            activePlan = trustedRuntimePlan(for: activated)
            if let previous = try? runtimeStore.loadPreviousRuntimeInstallation(),
               runtimeStore.validateRuntimeInstallation(previous) == nil {
                previousInstallation = previous
            } else {
                previousInstallation = nil
            }
            clearSupersededRuntimeUpdate(currentVersion: activated.version)
            rebuildPluginStatuses()
            publishSnapshot()
            await lease.release()
            return activated
        } catch {
            await lease.release()
            let mapped = error as? RuntimeManagementError
                ?? RuntimeManagementError(
                    code: .rollbackUnavailable,
                    message: "回退托管 Bun 运行时失败：\(error.localizedDescription)"
                )
            runtimeStatus = priorStatus
            readyInstallation = priorInstallation
            runtimeBinaryPath = priorBinaryPath
            previousInstallation = priorPrevious
            availableRuntimeUpdate = priorAvailableUpdate
            restoreRuntime(
                status: priorStatus,
                installation: priorInstallation,
                binaryPath: priorBinaryPath,
                error: mapped
            )
            throw mapped
        }
    }

    /// 请求取消正在进行的安装。
    public func cancelRuntimeOperation() async {
        activeInstallTask?.cancel()
    }

    /// 清除已完成安装任务的登记。
    /// - Parameter id: 任务 ID。
    func clearInstallTask(_ id: UUID) {
        guard activeInstallID == id else { return }
        activeInstallTask = nil
        activeInstallID = nil
    }

    /// 执行安装流程；失败/取消时清理暂存并恢复原状态。
    /// - Parameters:
    ///   - plan: 固定运行时计划。
    ///   - priorStatus: 操作前状态。
    ///   - priorInstallation: 操作前安装记录。
    ///   - priorBinaryPath: 操作前二进制路径。
    /// - Returns: 提交成功的安装记录。
    func performInstall(
        plan: BunRuntimePlan,
        priorStatus: BunRuntimeStatus,
        priorInstallation: BunRuntimeInstallation?,
        priorBinaryPath: String?
    ) async throws -> BunRuntimeInstallation {
        var stagingDirectory: URL?
        do {
            runtimeStatus = .installing(stage: .checkingEnvironment)
            publishSnapshot()

            let architecture: BunRuntimeArchitecture
            do {
                architecture = try hostArchitecture.currentArchitecture()
            } catch let error as RuntimeManagementError {
                throw error
            } catch {
                throw RuntimeManagementError(
                    code: .archUnsupported,
                    message: "无法确定当前进程架构：\(error.localizedDescription)"
                )
            }
            let asset = plan.asset(for: architecture)
            guard asset.isTrustedSource else {
                throw RuntimeManagementError(
                    code: .downloadFailed,
                    message: "运行时资产地址不受信任：\(asset.url.absoluteString)"
                )
            }
            let staging: URL
            do {
                staging = try runtimeStore.makeRuntimeStagingDirectory()
            } catch let error as RuntimeManagementError {
                throw error
            } catch {
                throw RuntimeManagementError(
                    code: .installFailed,
                    message: "无法创建运行时暂存目录：\(error.localizedDescription)"
                )
            }
            stagingDirectory = staging

            let verified = try await installer.install(
                plan: plan,
                architecture: architecture,
                stagingDirectory: staging,
                onStage: { [weak self] stage in
                    await self?.publishRuntimeStage(stage)
                }
            )
            try Task.checkCancellation()
            let stagingRoot = staging.resolvingSymlinksInPath().standardizedFileURL.path
            let verifiedBinary = verified.binaryURL.resolvingSymlinksInPath().standardizedFileURL.path
            guard verifiedBinary.hasPrefix(stagingRoot + "/") else {
                throw RuntimeManagementError(
                    code: .installFailed,
                    message: "安装器返回的二进制路径越出暂存目录"
                )
            }

            let installation = BunRuntimeInstallation(
                version: plan.version,
                architecture: architecture,
                sha256: asset.sha256,
                binaryRelativePath: "bun",
                sourceURL: asset.url,
                byteSize: asset.byteSize,
                installedAt: now(),
                plan: plan
            )
            let binaryPath: String
            do {
                binaryPath = try runtimeStore.runtimeBinaryURL(for: installation).path
            } catch let error as RuntimeManagementError {
                throw error
            } catch {
                throw RuntimeManagementError(
                    code: .installFailed,
                    message: "无法解析运行时二进制路径：\(error.localizedDescription)"
                )
            }

            runtimeStatus = .installing(stage: .committing)
            publishSnapshot()
            let gateResult = await acquireMutationGate()
            guard case let .acquired(lease) = gateResult else {
                switch gateResult {
                case .inUse:
                    throw RuntimeManagementError(
                        code: .inUse,
                        message: "存在活动调用或已安装插件，当前无法替换托管运行时"
                    )
                case .cancelled:
                    throw CancellationError()
                case .busy, .acquired:
                    throw RuntimeManagementError(
                        code: .busy,
                        message: "托管运行时正在切换或已有变更操作在进行中"
                    )
                }
            }

            do {
                try Task.checkCancellation()
                try runtimeStore.commitRuntimeInstallation(installation, stagingDirectory: staging)
                runtimeStatus = .ready(installation)
                readyInstallation = installation
                runtimeBinaryPath = binaryPath
                runtimeError = nil
                activePlan = plan
                if let previous = try? runtimeStore.loadPreviousRuntimeInstallation(),
                   runtimeStore.validateRuntimeInstallation(previous) == nil {
                    previousInstallation = previous
                } else {
                    previousInstallation = nil
                }
                clearSupersededRuntimeUpdate(currentVersion: installation.version)
                rebuildPluginStatuses()
                publishSnapshot()
                await lease.release()
            } catch {
                await lease.release()
                throw error
            }
            stagingDirectory = nil
            return installation
        } catch is CancellationError {
            if let stagingDirectory {
                runtimeStore.discardRuntimeStagingDirectory(stagingDirectory)
            }
            restoreRuntime(
                status: priorStatus,
                installation: priorInstallation,
                binaryPath: priorBinaryPath,
                error: nil
            )
            throw CancellationError()
        } catch let error as RuntimeManagementError {
            if let stagingDirectory {
                runtimeStore.discardRuntimeStagingDirectory(stagingDirectory)
            }
            restoreRuntime(
                status: priorStatus,
                installation: priorInstallation,
                binaryPath: priorBinaryPath,
                error: error
            )
            throw error
        } catch {
            if let stagingDirectory {
                runtimeStore.discardRuntimeStagingDirectory(stagingDirectory)
            }
            let mapped = RuntimeManagementError(
                code: .installFailed,
                message: "安装托管 Bun 运行时失败：\(error.localizedDescription)"
            )
            restoreRuntime(
                status: priorStatus,
                installation: priorInstallation,
                binaryPath: priorBinaryPath,
                error: mapped
            )
            throw mapped
        }
    }

    // MARK: - 卸载

    /// 卸载托管运行时；必须取得独占变更许可，被活动调用/插件占用时失败关闭。
    /// - Throws: `RuntimeManagementError`；失败时恢复操作前状态。
    public func uninstallRuntime() async throws {
        if !didReconcile {
            _ = performReconcile()
        }
        guard activeInstallTask == nil, !isUninstalling else {
            throw RuntimeManagementError(code: .busy, message: "已有运行时操作在进行中")
        }
        if runtimeStatus == .notInstalled {
            throw RuntimeManagementError(code: .notInstalled, message: "托管 Bun 运行时尚未安装")
        }
        let dependents = installedPluginIDs()
        if !dependents.isEmpty {
            let error = RuntimeManagementError(
                code: .inUse,
                message: "托管 Bun 运行时仍被已安装插件占用：\(dependents.joined(separator: "、"))"
            )
            runtimeError = error
            publishSnapshot()
            throw error
        }
        let priorStatus = runtimeStatus
        let priorInstallation = readyInstallation
        let priorBinaryPath = runtimeBinaryPath
        isUninstalling = true
        defer { isUninstalling = false }

        let gateResult = await acquireMutationGate()
        guard case let .acquired(lease) = gateResult else {
            let error: RuntimeManagementError
            switch gateResult {
            case .inUse:
                error = RuntimeManagementError(
                    code: .inUse,
                    message: "存在进行中的调用或已安装插件，无法卸载托管运行时"
                )
            case .busy, .acquired:
                error = RuntimeManagementError(
                    code: .busy,
                    message: "托管运行时正在切换或已有变更操作在进行中"
                )
            case .cancelled:
                throw CancellationError()
            }
            runtimeError = error
            publishSnapshot()
            throw error
        }

        let lateDependents = installedPluginIDs()
        if !lateDependents.isEmpty {
            await lease.release()
            let error = RuntimeManagementError(
                code: .inUse,
                message: "托管 Bun 运行时仍被已安装插件占用：\(lateDependents.joined(separator: "、"))"
            )
            runtimeError = error
            publishSnapshot()
            throw error
        }
        runtimeStatus = .removing
        runtimeError = nil
        publishSnapshot()
        do {
            try runtimeStore.removeRuntime()
            runtimeStore.cleanupRuntimeCache()
            runtimeStatus = .notInstalled
            readyInstallation = nil
            runtimeBinaryPath = nil
            runtimeError = nil
            activePlan = plan
            previousInstallation = nil
            availableRuntimeUpdate = nil
            rebuildPluginStatuses()
            publishSnapshot()
            await lease.release()
        } catch {
            await lease.release()
            let mapped = error as? RuntimeManagementError
                ?? RuntimeManagementError(
                    code: .installFailed,
                    message: "卸载托管 Bun 运行时失败：\(error.localizedDescription)"
                )
            restoreRuntime(
                status: priorStatus,
                installation: priorInstallation,
                binaryPath: priorBinaryPath,
                error: mapped
            )
            throw mapped
        }
    }
}
