import Foundation
import PolyGateDomain

/// 托管 Bun 运行时与插件状态的唯一 actor 所有者；负责单飞操作、阶段发布、原子提交与启动对账。
public actor ManagedRuntimeCoordinator: ManagedRuntimeServicing {
    /// 固定运行时计划。
    let plan: BunRuntimePlan
    /// 当前宿主架构探测端口。
    let hostArchitecture: any HostArchitectureProviding
    /// 运行时安装器端口。
    let installer: any BunRuntimeInstalling
    /// 运行时持久化端口。
    let runtimeStore: any ManagedRuntimeStoring
    /// 插件安装持久化端口。
    let pluginStore: any PluginInstallationStoring
    /// 插件物化端口。
    let materializer: any PluginMaterializing
    /// npm 依赖安全检查端口（发布冷静期/弃用/安全公告）。
    let packageSecurityChecker: any PluginPackageSecurityChecking
    /// 插件市场索引端口。
    let marketplaceClient: any PluginIndexFetching
    /// 运行时更新候选检查端口；为 `nil` 时更新检查失败关闭。
    let runtimeUpdater: (any BunRuntimeUpdateChecking)?
    /// 内置可信插件目录。
    let builtinCatalog: PluginCatalogIndex
    /// 组合根注入的独占变更许可获取闭包。
    let acquireMutationGate: ManagedRuntimeMutationGateAcquiring
    /// 当前时间提供者（测试注入）。
    let now: @Sendable () -> Date

    /// 当前活动运行时计划版本；首次就绪或更新后指向已提交版本。
    var activePlan: BunRuntimePlan
    /// 最近一次检查发现的可用更新。
    var availableRuntimeUpdate: BunRuntimeUpdateDescriptor?
    /// 可回退的上一版本运行时。
    var previousInstallation: BunRuntimeInstallation?
    /// 当前运行时状态。
    var runtimeStatus: BunRuntimeStatus = .notInstalled
    /// 已就绪或最近一次已知的安装记录，用于失败回滚。
    var readyInstallation: BunRuntimeInstallation?
    /// 已就绪时的二进制绝对路径。
    var runtimeBinaryPath: String?
    /// 最近一次操作错误。
    var runtimeError: RuntimeManagementError?
    /// 是否已完成启动对账。
    var didReconcile = false
    /// 当前进行的安装任务。
    var activeInstallTask: Task<BunRuntimeInstallation, Error>?
    /// 当前进行的安装任务 ID。
    var activeInstallID: UUID?
    /// 是否正在进行卸载。
    var isUninstalling = false
    /// 快照订阅者。
    var subscribers: [UUID: AsyncStream<ManagedRuntimeSnapshot>.Continuation] = [:]
    /// 已安装插件记录表（按插件 id）。
    var pluginInstallations: [String: PluginInstallation] = [:]
    /// 插件状态表。
    var pluginStatuses: [String: PluginStatus] = [:]
    /// 插件最近错误表。
    var pluginErrors: [String: PluginManagementError] = [:]
    /// 插件全局状态错误（状态文件损坏等）。
    var pluginStateError: PluginManagementError?
    /// 当前可用插件目录（内置清单与已验证市场索引合并）。
    var marketplaceCatalog: PluginCatalogIndex
    /// 最近一次市场索引验签时间。
    var marketplaceVerifiedAt: Date?
    /// 市场索引是否来自缓存。
    var marketplaceIsStale = false
    /// 最近一次市场刷新错误。
    var marketplaceError: PluginManagementError?
    /// 启动对账是否已尝试读取本地市场缓存。
    var didLoadMarketplaceCache = false
    /// 正在进行的插件操作表（每插件单飞）。
    var activePluginOperations: [String: ActivePluginOperation] = [:]
    /// 正在进行中的市场索引刷新任务。
    var activeCatalogRefreshTask: Task<PluginMarketplaceSnapshot, Error>?
    /// 当前共享刷新任务的唯一标识；仅创建者可在完成后清理并应用结果。
    var activeCatalogRefreshID: UUID?
    /// 正在进行中的运行时更新检查任务（单飞）。
    var activeRuntimeUpdateCheckTask: Task<BunRuntimeUpdateDescriptor?, Error>?
    /// 当前补运行时更新检查任务的唯一标识；仅创建者可在完成后清理并应用结果。
    var activeRuntimeUpdateCheckID: UUID?

    /// 创建协调器；构造本身不进行 I/O。
    /// - Parameters:
    ///   - plan: 固定运行时计划。
    ///   - hostArchitecture: 架构探测端口。
    ///   - installer: 运行时安装器端口。
    ///   - runtimeStore: 运行时持久化端口。
    ///   - pluginStore: 插件安装持久化端口。
    ///   - materializer: 插件物化端口。
    ///   - packageSecurityChecker: npm 依赖安全检查端口。
    ///   - marketplaceClient: 插件市场索引端口。
    ///   - runtimeUpdater: 运行时更新检查端口；缺省为 `nil`（更新检查失败关闭）。
    ///   - builtinCatalog: 内置可信插件目录。
    ///   - acquireMutationGate: 独占变更许可获取闭包。
    ///   - now: 时间提供者。
    public init(
        plan: BunRuntimePlan,
        hostArchitecture: any HostArchitectureProviding,
        installer: any BunRuntimeInstalling,
        runtimeStore: any ManagedRuntimeStoring,
        pluginStore: any PluginInstallationStoring,
        materializer: any PluginMaterializing,
        packageSecurityChecker: any PluginPackageSecurityChecking,
        marketplaceClient: any PluginIndexFetching,
        runtimeUpdater: (any BunRuntimeUpdateChecking)? = nil,
        builtinCatalog: PluginCatalogIndex,
        acquireMutationGate: @escaping ManagedRuntimeMutationGateAcquiring,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.plan = plan
        self.hostArchitecture = hostArchitecture
        self.installer = installer
        self.runtimeStore = runtimeStore
        self.pluginStore = pluginStore
        self.materializer = materializer
        self.packageSecurityChecker = packageSecurityChecker
        self.marketplaceClient = marketplaceClient
        self.runtimeUpdater = runtimeUpdater
        self.activePlan = plan
        self.builtinCatalog = builtinCatalog
        self.acquireMutationGate = acquireMutationGate
        self.now = now
        self.marketplaceCatalog = builtinCatalog
        var initialStatuses: [String: PluginStatus] = [:]
        for manifest in builtinCatalog.plugins {
            initialStatuses[manifest.id] = .notInstalled
        }
        self.pluginStatuses = initialStatuses
    }

    // MARK: - 快照与订阅

    /// 返回当前快照。
    public func snapshot() async -> ManagedRuntimeSnapshot {
        currentSnapshot()
    }

    /// 订阅快照流；订阅者立即收到当前快照，后续变化按最新值缓冲发布。
    public func snapshotStream() async -> AsyncStream<ManagedRuntimeSnapshot> {
        let id = UUID()
        let (stream, continuation) = AsyncStream<ManagedRuntimeSnapshot>.makeStream(
            bufferingPolicy: .bufferingNewest(1)
        )
        subscribers[id] = continuation
        continuation.yield(currentSnapshot())
        continuation.onTermination = { [weak self] _ in
            Task { await self?.removeSubscriber(id) }
        }
        return stream
    }

    /// 当前快照值。
    /// - Returns: 由当前状态构造的快照。
    func currentSnapshot() -> ManagedRuntimeSnapshot {
        ManagedRuntimeSnapshot(
            runtimeStatus: runtimeStatus,
            runtimeBinaryPath: runtimeBinaryPath,
            runtimeError: runtimeError,
            pluginStatuses: pluginStatuses,
            pluginErrors: pluginErrors,
            pluginStateError: pluginStateError,
            marketplacePlugins: marketplaceCatalog.plugins,
            marketplaceVerifiedAt: marketplaceVerifiedAt,
            marketplaceIsStale: marketplaceIsStale,
            marketplaceError: marketplaceError,
            availableRuntimeUpdate: availableRuntimeUpdate,
            previousRuntimeInstallation: previousInstallation
        )
    }

    /// 向所有订阅者发布当前快照。
    func publishSnapshot() {
        let snapshot = currentSnapshot()
        var terminated: [UUID] = []
        for (id, continuation) in subscribers {
            if case .terminated = continuation.yield(snapshot) {
                terminated.append(id)
            }
        }
        for id in terminated {
            subscribers.removeValue(forKey: id)
        }
    }

    /// 移除断开的订阅者。
    /// - Parameter id: 订阅者 ID。
    func removeSubscriber(_ id: UUID) {
        subscribers.removeValue(forKey: id)
    }

    /// 发布运行时安装阶段并同步更新当前状态。
    /// - Parameter stage: 新阶段。
    func publishRuntimeStage(_ stage: BunRuntimeInstallStage) {
        guard activeInstallTask != nil || runtimeStatus.isInstallingLike else { return }
        runtimeStatus = .installing(stage: stage)
        publishSnapshot()
    }

    /// 恢复操作前的状态与错误。
    /// - Parameters:
    ///   - status: 恢复后的状态。
    ///   - installation: 恢复后的已知安装记录。
    ///   - binaryPath: 恢复后的二进制路径。
    ///   - error: 要展示的错误；取消时为 `nil`。
    func restoreRuntime(
        status: BunRuntimeStatus,
        installation: BunRuntimeInstallation?,
        binaryPath: String?,
        error: RuntimeManagementError?
    ) {
        runtimeStatus = status
        readyInstallation = installation
        runtimeBinaryPath = binaryPath
        runtimeError = error
        rebuildPluginStatuses()
        publishSnapshot()
    }
}

private extension BunRuntimeStatus {
    /// 是否处于安装/修复阶段。
    var isInstallingLike: Bool {
        if case .installing = self { return true }
        return false
    }
}
