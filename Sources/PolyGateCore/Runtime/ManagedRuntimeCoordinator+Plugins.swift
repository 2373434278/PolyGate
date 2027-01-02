import Foundation
import PolyGateDomain

/// 正在进行的插件操作类型。
enum PluginOperationKind: Sendable {
    /// 首次安装。
    case install
    /// 升级到更高版本。
    case update
    /// 卸载。
    case uninstall
}

/// 插件操作最终结果。
enum PluginOperationOutcome: Sendable {
    /// 安装/更新完成后的记录。
    case installation(PluginInstallation)
    /// 卸载完成。
    case uninstalled
}

/// 单飞插件操作记录：持有任务句柄以支持取消，并防止同插件并发操作。
struct ActivePluginOperation: Sendable {
    /// 操作唯一标识。
    let id: UUID
    /// 操作类型。
    let kind: PluginOperationKind
    /// 执行任务。
    let task: Task<PluginOperationOutcome, Error>
}

extension ManagedRuntimeCoordinator {
    // MARK: - 启动对账

    /// 读取插件状态文件与目录、清理暂存残留并重建插件状态表。
    func performPluginReconcile() {
        pluginStore.cleanupPluginTemporaryDirectories()
        pluginStateError = nil
        do {
            let records = try pluginStore.loadPluginInstallations()
            var map: [String: PluginInstallation] = [:]
            for record in records {
                map[record.pluginID] = record
            }
            pluginInstallations = map
        } catch let error as PluginManagementError {
            pluginInstallations = [:]
            pluginStateError = error
        } catch {
            pluginInstallations = [:]
            pluginStateError = PluginManagementError(
                code: .pluginCorruptState,
                message: "读取插件状态失败：\(error.localizedDescription)"
            )
        }
        rebuildPluginStatuses()
    }

    /// 首次对账时读取并验证本地市场缓存；没有缓存时保持内置目录。
    func loadMarketplaceCacheIfNeeded() async {
        guard !didLoadMarketplaceCache else { return }
        didLoadMarketplaceCache = true
        guard marketplaceVerifiedAt == nil else { return }
        guard let cached = await marketplaceClient.loadCachedIndex() else { return }
        marketplaceCatalog = mergedCatalog(remote: cached.index)
        marketplaceVerifiedAt = cached.verifiedAt
        marketplaceIsStale = true
        rebuildPluginStatuses()
        publishSnapshot()
    }

    // MARK: - 状态重建

    /// 合并内置目录与已验证远端索引：同名插件以远端清单覆盖，保留内置顺序并追加远端独有条目。
    func mergedCatalog(remote: PluginCatalogIndex?) -> PluginCatalogIndex {
        guard let remote else { return builtinCatalog }
        var plugins = builtinCatalog.plugins
        for manifest in remote.plugins {
            if let index = plugins.firstIndex(where: { $0.id == manifest.id }) {
                plugins[index] = manifest
            } else {
                plugins.append(manifest)
            }
        }
        return PluginCatalogIndex(
            schemaVersion: builtinCatalog.schemaVersion,
            generatedAt: remote.generatedAt,
            plugins: plugins
        )
    }

    /// 按当前安装表、目录与运行时状态重建所有插件状态；默认保留进行中操作的瞬态状态。
    func rebuildPluginStatuses(preserveActiveOperations: Bool = true, excluding excludedID: String? = nil) {
        var rebuilt: [String: PluginStatus] = [:]
        var visited: Set<String> = []
        for manifest in marketplaceCatalog.plugins {
            visited.insert(manifest.id)
            rebuilt[manifest.id] = makePluginStatus(for: manifest.id, manifest: manifest)
        }
        for id in pluginInstallations.keys where !visited.contains(id) {
            rebuilt[id] = makePluginStatus(for: id, manifest: nil)
        }
        if preserveActiveOperations {
            for (id, status) in pluginStatuses
            where activePluginOperations[id] != nil && id != excludedID {
                rebuilt[id] = status
            }
        }
        pluginStatuses = rebuilt
    }

    /// 计算单个插件的稳定状态。
    private func makePluginStatus(for id: String, manifest: PluginManifest?) -> PluginStatus {
        guard let installation = pluginInstallations[id] else { return .notInstalled }
        do {
            let constraint = try VersionConstraint(installation.requiredRuntimeRange)
            if case .ready(let runtime) = runtimeStatus {
                guard let current = SemVer(runtime.version) else {
                    return .broken(reason: "托管 Bun 版本号非法：\(runtime.version)")
                }
                if !constraint.isSatisfied(by: current) {
                    return .incompatible(required: installation.requiredRuntimeRange, current: runtime.version)
                }
            }
        } catch {
            return .broken(reason: "插件运行时约束非法：\(installation.requiredRuntimeRange)")
        }
        if let reason = pluginStore.validatePluginInstallation(installation) {
            return .broken(reason: reason)
        }
        let hasUpdate = updateAvailable(manifest: manifest, installation: installation)
        return .installed(installation: installation, updateAvailable: hasUpdate)
    }

    /// 目录清单版本是否高于已安装版本。
    private func updateAvailable(manifest: PluginManifest?, installation: PluginInstallation) -> Bool {
        guard let manifest,
              let catalogVersion = SemVer(manifest.version),
              let installedVersion = SemVer(installation.version) else { return false }
        return catalogVersion > installedVersion
    }

    /// 按 id 在合并目录中查找清单。
    func catalogManifest(for id: String) -> PluginManifest? {
        marketplaceCatalog.plugins.first(where: { $0.id == id })
    }

    /// 已安装插件的 id 列表（升序）。
    func installedPluginIDs() -> [String] {
        pluginInstallations.keys.sorted()
    }

    /// 检查给定运行时版本是否满足全部已安装插件的约束，返回不满足的插件描述。
    func incompatiblePluginDescriptions(forRuntimeVersion version: String) -> [String] {
        guard let runtimeVersion = SemVer(version) else {
            return installedPluginIDs().map { "\($0)（插件要求 \(pluginInstallations[$0]?.requiredRuntimeRange ?? "")）" }
        }
        var failures: [String] = []
        for id in installedPluginIDs() {
            guard let installation = pluginInstallations[id] else { continue }
            guard let constraint = try? VersionConstraint(installation.requiredRuntimeRange) else {
                failures.append("\(id)（约束非法：\(installation.requiredRuntimeRange)）")
                continue
            }
            if !constraint.isSatisfied(by: runtimeVersion) {
                failures.append("\(id)（要求 \(installation.requiredRuntimeRange)）")
            }
        }
        return failures
    }

    // MARK: - 市场索引刷新

    /// 刷新并验证远端索引；进行中时复用同一任务，失败时回退已验证缓存并保留错误状态。
    public func refreshPluginCatalog() async throws -> PluginMarketplaceSnapshot {
        if !didReconcile {
            _ = performReconcile()
        }
        let refreshID: UUID
        let task: Task<PluginMarketplaceSnapshot, Error>
        if let existing = activeCatalogRefreshTask {
            refreshID = activeCatalogRefreshID ?? UUID()
            task = existing
        } else {
            let client = marketplaceClient
            let created = Task { try await client.fetchIndex() }
            let createdID = UUID()
            activeCatalogRefreshID = createdID
            activeCatalogRefreshTask = created
            refreshID = createdID
            task = created
        }
        do {
            let snapshot = try await task.value
            if activeCatalogRefreshID == refreshID {
                activeCatalogRefreshID = nil
                activeCatalogRefreshTask = nil
                marketplaceCatalog = mergedCatalog(remote: snapshot.index)
                marketplaceVerifiedAt = snapshot.verifiedAt
                marketplaceIsStale = snapshot.isStale
                marketplaceError = nil
                rebuildPluginStatuses()
                publishSnapshot()
            }
            return snapshot
        } catch is CancellationError {
            if activeCatalogRefreshID == refreshID {
                activeCatalogRefreshID = nil
                activeCatalogRefreshTask = nil
            }
            throw CancellationError()
        } catch {
            if activeCatalogRefreshID == refreshID {
                activeCatalogRefreshID = nil
                activeCatalogRefreshTask = nil
                let mapped = mapPluginError(
                    error,
                    fallbackCode: .marketplaceUnavailable,
                    fallbackMessage: "插件市场索引刷新失败"
                )
                marketplaceError = mapped
                if let cached = await marketplaceClient.loadCachedIndex() {
                    marketplaceCatalog = mergedCatalog(remote: cached.index)
                    marketplaceVerifiedAt = cached.verifiedAt
                    marketplaceIsStale = true
                }
                rebuildPluginStatuses()
                publishSnapshot()
                throw mapped
            }
            throw mapPluginError(
                error,
                fallbackCode: .marketplaceUnavailable,
                fallbackMessage: "插件市场索引刷新失败"
            )
        }
    }

    // MARK: - 插件安装 / 更新 / 卸载

    /// 从市场目录安装插件；同版本已安装时幂等返回。
    public func installPlugin(id: String) async throws -> PluginInstallation {
        if !didReconcile {
            _ = performReconcile()
        }
        if let active = activePluginOperations[id] {
            throw PluginManagementError(
                code: .pluginBusy,
                message: "插件 \(id) 有\(active.kind == .uninstall ? "卸载" : "安装")操作正在进行"
            )
        }
        if let existing = pluginInstallations[id] {
            guard let manifest = catalogManifest(for: id) else {
                throw PluginManagementError(code: .pluginNotFound, message: "市场目录中找不到插件 \(id)")
            }
            if pluginStore.validatePluginInstallation(existing) != nil {
                // 损坏的安装无法就地修复：先在独占许可窗口清理旧记录与目录，再按全新安装重装。
                try await removeBrokenPluginInstallation(id: id)
                if let concurrent = activePluginOperations[id] {
                    throw PluginManagementError(
                        code: .pluginBusy,
                        message: "插件 \(id) 有\(concurrent.kind == .uninstall ? "卸载" : "安装")操作正在进行"
                    )
                }
            } else {
                if existing.version == manifest.version {
                    return existing
                }
                throw PluginManagementError(
                    code: .pluginInstallFailed,
                    message: "插件 \(id) 已安装 \(existing.version)，请使用更新操作"
                )
            }
        }
        guard let manifest = catalogManifest(for: id) else {
            throw PluginManagementError(code: .pluginNotFound, message: "市场目录中找不到插件 \(id)")
        }
        return try await startPluginOperation(id: id, kind: .install, manifest: manifest)
    }

    /// 将已安装插件更新到市场中的更高版本；失败保留旧版本。
    public func updatePlugin(id: String) async throws -> PluginInstallation {
        if !didReconcile {
            _ = performReconcile()
        }
        if let active = activePluginOperations[id] {
            throw PluginManagementError(
                code: .pluginBusy,
                message: "插件 \(id) 有\(active.kind == .uninstall ? "卸载" : "安装/更新")操作正在进行"
            )
        }
        guard let existing = pluginInstallations[id] else {
            throw PluginManagementError(code: .pluginNotInstalled, message: "插件 \(id) 尚未安装")
        }
        guard let manifest = catalogManifest(for: id) else {
            throw PluginManagementError(code: .pluginNotFound, message: "市场目录中找不到插件 \(id)")
        }
        guard let target = SemVer(manifest.version), let installed = SemVer(existing.version) else {
            throw PluginManagementError(code: .pluginInvalidManifest, message: "插件版本号非法")
        }
        guard target > installed else {
            if target == installed { return existing }
            throw PluginManagementError(
                code: .pluginInstallFailed,
                message: "市场版本 \(manifest.version) 低于已安装版本 \(existing.version)"
            )
        }
        return try await startPluginOperation(id: id, kind: .update, manifest: manifest)
    }

    /// 卸载插件：取得独占变更许可后原子移除记录与目录，失败保留原版本。
    public func uninstallPlugin(id: String) async throws {
        if !didReconcile {
            _ = performReconcile()
        }
        if let active = activePluginOperations[id] {
            throw PluginManagementError(
                code: .pluginBusy,
                message: "插件 \(id) 有\(active.kind == .uninstall ? "卸载" : "安装/更新")操作正在进行"
            )
        }
        guard pluginInstallations[id] != nil else {
            throw PluginManagementError(code: .pluginNotInstalled, message: "插件 \(id) 尚未安装")
        }
        let operationID = UUID()
        let task = Task<PluginOperationOutcome, Error> {
            try await self.performPluginUninstall(id: id, operationID: operationID)
        }
        activePluginOperations[id] = ActivePluginOperation(id: operationID, kind: .uninstall, task: task)
        pluginErrors[id] = nil
        pluginStatuses[id] = .uninstalling
        publishSnapshot()
        do {
            _ = try await withTaskCancellationHandler {
                try await task.value
            } onCancel: {
                task.cancel()
            }
            activePluginOperations[id] = nil
            return
        } catch is CancellationError {
            activePluginOperations[id] = nil
            pluginErrors[id] = nil
            rebuildPluginStatuses()
            publishSnapshot()
            throw CancellationError()
        } catch {
            activePluginOperations[id] = nil
            let mapped = mapPluginError(error, fallbackCode: .pluginInstallFailed, fallbackMessage: "卸载插件 \(id) 失败")
            pluginErrors[id] = mapped
            rebuildPluginStatuses()
            publishSnapshot()
            throw mapped
        }
    }

    /// 请求取消指定插件正在进行的操作。
    public func cancelPluginOperation(id: String) async {
        activePluginOperations[id]?.task.cancel()
    }

    // MARK: - 操作实现

    /// 在独占变更许可内清理损坏的插件安装，供修复/重装路径使用。
    private func removeBrokenPluginInstallation(id: String) async throws {
        switch await acquireMutationGate() {
        case .busy:
            throw PluginManagementError(code: .pluginBusy, message: "运行时正在切换或已有托管变更，请稍后重试")
        case .inUse:
            throw PluginManagementError(
                code: .pluginInUse,
                message: "存在活动调用，当前无法修复插件 \(id)"
            )
        case .cancelled:
            throw CancellationError()
        case .acquired(let lease):
            do {
                if pluginInstallations[id] != nil {
                    try pluginStore.removePluginInstallation(pluginID: id)
                    pluginInstallations[id] = nil
                }
                pluginErrors[id] = nil
                rebuildPluginStatuses(excluding: id)
                publishSnapshot()
                await lease.release()
            } catch is CancellationError {
                await lease.release()
                throw CancellationError()
            } catch {
                await lease.release()
                throw mapPluginError(
                    error,
                    fallbackCode: .pluginInstallFailed,
                    fallbackMessage: "清理损坏插件 \(id) 失败"
                )
            }
        }
    }

    /// 创建并等待一次安装/更新任务。
    private func startPluginOperation(
        id: String,
        kind: PluginOperationKind,
        manifest: PluginManifest
    ) async throws -> PluginInstallation {
        let operationID = UUID()
        let task = Task<PluginOperationOutcome, Error> {
            try await self.performPluginInstall(manifest: manifest, kind: kind, operationID: operationID)
        }
        activePluginOperations[id] = ActivePluginOperation(id: operationID, kind: kind, task: task)
        pluginErrors[id] = nil
        pluginStatuses[id] = kind == .update ? .updating(stage: .ensuringRuntime) : .installing(stage: .ensuringRuntime)
        publishSnapshot()
        do {
            let outcome = try await withTaskCancellationHandler {
                try await task.value
            } onCancel: {
                task.cancel()
            }
            activePluginOperations[id] = nil
            switch outcome {
            case .installation(let installation):
                return installation
            case .uninstalled:
                throw PluginManagementError(code: .pluginInstallFailed, message: "插件安装任务返回了意外结果")
            }
        } catch is CancellationError {
            activePluginOperations[id] = nil
            pluginErrors[id] = nil
            rebuildPluginStatuses()
            publishSnapshot()
            throw CancellationError()
        } catch {
            activePluginOperations[id] = nil
            let mapped = mapPluginError(error, fallbackCode: .pluginInstallFailed, fallbackMessage: "安装插件 \(id) 失败")
            pluginErrors[id] = mapped
            rebuildPluginStatuses()
            publishSnapshot()
            throw mapped
        }
    }

    /// 更新指定插件的操作阶段（仅在操作仍为当前单飞任务时生效）。
    private func updatePluginStage(id: String, operationID: UUID, kind: PluginOperationKind, stage: PluginInstallStage) {
        guard activePluginOperations[id]?.id == operationID else { return }
        pluginStatuses[id] = kind == .update ? .updating(stage: stage) : .installing(stage: stage)
        publishSnapshot()
    }

    /// 执行插件物化、入口校验与独占许可窗口内的原子提交。
    private func performPluginInstall(
        manifest: PluginManifest,
        kind: PluginOperationKind,
        operationID: UUID
    ) async throws -> PluginOperationOutcome {
        let id = manifest.id
        guard let readyInstallation = readyRuntimeInstallation() else {
            throw PluginManagementError(
                code: .pluginInstallFailed,
                message: "托管 Bun 运行时未就绪，请先安装或修复运行时"
            )
        }
        let runtimeBinary = try runtimeStore.runtimeBinaryURL(for: readyInstallation)
        let constraint = try VersionConstraint(manifest.runtimeRequirement)
        guard let currentVersion = SemVer(readyInstallation.version), constraint.isSatisfied(by: currentVersion) else {
            throw PluginManagementError(
                code: .pluginIncompatible,
                message: "插件 \(id) 需要 Bun \(manifest.runtimeRequirement)，当前托管版本为 \(readyInstallation.version)"
            )
        }
        updatePluginStage(id: id, operationID: operationID, kind: kind, stage: .ensuringRuntime)
        try Task.checkCancellation()
        updatePluginStage(
            id: id,
            operationID: operationID,
            kind: kind,
            stage: .checkingPackageSecurity
        )
        do {
            try await packageSecurityChecker.verifyPackage(
                package: manifest.distribution.package,
                version: manifest.distribution.version
            )
        } catch let error as CancellationError {
            throw error
        } catch {
            throw mapPluginError(
                error,
                fallbackCode: .pluginSecurityCheckFailed,
                fallbackMessage: "插件 \(id) 依赖安全检查失败"
            )
        }
        try Task.checkCancellation()
        let cacheDirectory = try pluginStore.pluginCacheDirectory()
        let staging = try pluginStore.makePluginStagingDirectory()
        defer { pluginStore.discardPluginStagingDirectory(staging) }
        let materialized: VerifiedPluginMaterialization
        do {
            materialized = try await materializer.materialize(
                manifest: manifest,
                runtimeBinaryURL: runtimeBinary,
                stagingDirectory: staging,
                cacheDirectory: cacheDirectory,
                onStage: { [weak self] stage in
                    guard let self else { return }
                    await self.updatePluginStage(id: id, operationID: operationID, kind: kind, stage: stage)
                }
            )
        } catch let error as CancellationError {
            throw error
        } catch {
            throw mapPluginError(error, fallbackCode: .pluginInstallFailed, fallbackMessage: "插件 \(id) 物化失败")
        }
        try Task.checkCancellation()
        let expectedDigest: String
        do {
            expectedDigest = try PluginManifestDigest.digest(of: manifest)
        } catch {
            throw PluginManagementError(code: .pluginInstallFailed, message: "插件 \(id) 清单无法计算摘要")
        }
        updatePluginStage(id: id, operationID: operationID, kind: kind, stage: .verifyingEntry)
        guard materialized.manifestDigest == expectedDigest, materialized.entryRelativePath == manifest.entry else {
            throw PluginManagementError(
                code: .pluginIntegrityFailed,
                message: "插件 \(id) 物化结果与清单不一致"
            )
        }
        // 标记文件使用 ISO-8601 整秒精度；先规范化时间，避免提交后回读比对失败。
        let installedAt = Date(timeIntervalSince1970: floor(now().timeIntervalSince1970))
        let installation = PluginInstallation(
            pluginID: id,
            version: manifest.version,
            manifestDigest: expectedDigest,
            entryRelativePath: manifest.entry,
            requiredRuntimeRange: manifest.runtimeRequirement,
            installedAt: installedAt,
            source: manifest.source
        )
        updatePluginStage(id: id, operationID: operationID, kind: kind, stage: .committing)
        switch await acquireMutationGate() {
        case .busy:
            throw PluginManagementError(code: .pluginBusy, message: "运行时正在切换或已有托管变更，请稍后重试")
        case .inUse:
            throw PluginManagementError(
                code: .pluginInUse,
                message: "存在活动调用，当前无法替换插件 \(id)"
            )
        case .cancelled:
            throw CancellationError()
        case .acquired(let lease):
            do {
                try Task.checkCancellation()
                guard let readyRuntime = readyRuntimeInstallation() else {
                    throw PluginManagementError(
                        code: .pluginInstallFailed,
                        message: "托管 Bun 运行时在安装期间已卸载，无法提交插件 \(id)"
                    )
                }
                let currentConstraint = try VersionConstraint(manifest.runtimeRequirement)
                guard let readyVersion = SemVer(readyRuntime.version),
                      currentConstraint.isSatisfied(by: readyVersion) else {
                    throw PluginManagementError(
                        code: .pluginIncompatible,
                        message: "插件 \(id) 需要 Bun \(manifest.runtimeRequirement)，当前托管版本为 \(readyRuntime.version)"
                    )
                }
                try pluginStore.commitPluginInstallation(installation, manifest: manifest, stagingDirectory: staging)
                pluginInstallations[id] = installation
                pluginErrors[id] = nil
                rebuildPluginStatuses(excluding: id)
                publishSnapshot()
                await lease.release()
                return .installation(installation)
            } catch is CancellationError {
                await lease.release()
                throw CancellationError()
            } catch {
                await lease.release()
                throw mapPluginError(error, fallbackCode: .pluginInstallFailed, fallbackMessage: "提交插件 \(id) 失败")
            }
        }
    }

    /// 在独占许可窗口内卸载插件。
    private func performPluginUninstall(id: String, operationID: UUID) async throws -> PluginOperationOutcome {
        switch await acquireMutationGate() {
        case .busy:
            throw PluginManagementError(code: .pluginBusy, message: "运行时正在切换或已有托管变更，请稍后重试")
        case .inUse:
            throw PluginManagementError(code: .pluginInUse, message: "存在活动调用，当前无法卸载插件 \(id)")
        case .cancelled:
            throw CancellationError()
        case .acquired(let lease):
            do {
                if activePluginOperations[id]?.id == operationID {
                    pluginStatuses[id] = .uninstalling
                    publishSnapshot()
                }
                try Task.checkCancellation()
                try pluginStore.removePluginInstallation(pluginID: id)
                pluginInstallations[id] = nil
                pluginErrors[id] = nil
                rebuildPluginStatuses(excluding: id)
                publishSnapshot()
                await lease.release()
                return .uninstalled
            } catch is CancellationError {
                await lease.release()
                throw CancellationError()
            } catch {
                await lease.release()
                throw mapPluginError(error, fallbackCode: .pluginInstallFailed, fallbackMessage: "卸载插件 \(id) 失败")
            }
        }
    }

    // MARK: - 辅助

    /// 当前可用的已安装运行时记录。
    func readyRuntimeInstallation() -> BunRuntimeInstallation? {
        guard case .ready(let installation) = runtimeStatus else { return nil }
        return installation
    }

    /// 将任意错误映射为稳定插件管理错误；已是管理错误则原样返回。
    func mapPluginError(
        _ error: Error,
        fallbackCode: PluginManagementErrorCode,
        fallbackMessage: String
    ) -> PluginManagementError {
        if let pluginError = error as? PluginManagementError {
            if pluginError.diagnostic != nil { return pluginError }
            let diagnostic = RuntimeFailureDiagnostic.classify(
                message: pluginError.message,
                outputTail: pluginError.outputTail
            )
            return PluginManagementError(
                code: pluginError.code,
                message: pluginError.message,
                outputTail: pluginError.outputTail,
                diagnostic: diagnostic
            )
        }
        if error is CancellationError {
            return PluginManagementError(code: fallbackCode, message: "\(fallbackMessage)：操作已取消")
        }
        if let runtimeError = error as? RuntimeManagementError {
            let diagnostic = runtimeError.diagnostic
                ?? RuntimeFailureDiagnostic.classify(
                    message: runtimeError.message,
                    outputTail: runtimeError.outputTail
                )
            return PluginManagementError(
                code: fallbackCode,
                message: "\(fallbackMessage)：\(runtimeError.description)",
                outputTail: runtimeError.outputTail,
                diagnostic: diagnostic
            )
        }
        let message = "\(fallbackMessage)：\(error.localizedDescription)"
        return PluginManagementError(
            code: fallbackCode,
            message: message,
            diagnostic: RuntimeFailureDiagnostic.classify(message: message)
        )
    }
}
