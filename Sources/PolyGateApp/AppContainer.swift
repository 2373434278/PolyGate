import Foundation
import os
import PolyGateAdapters
import PolyGateCore
import PolyGateDomain
import PolyGateUI

/// 运行时切换失败原因：旧监听端口未释放，不能安全安装新运行时。
private enum RuntimeInstallError: LocalizedError {
    case gatewayStillBound(port: Int)

    var errorDescription: String? {
        switch self {
        case .gatewayStillBound(let port):
            return "旧网关未能释放端口 \(port)，无法切换运行时"
        }
    }
}

/// 运行时切换被进行中的调用/预占名额延后。
private enum RuntimeSwitchError: LocalizedError {
    case deferredByActiveInvocations

    var errorDescription: String? {
        switch self {
        case .deferredByActiveInvocations:
            return PGI18n.source("gateway_limits_active_calls_block")
        }
    }
}


/// 唯一 Composition Root：读取配置 → 构造 Registry/ConfigStore → 构造 TokenVault、EventBus、
/// PermissionBroker、AgentSessionFactory、InvocationCoordinator、InvokeAgent → MCPServerHost →
/// AppModel（先订阅 EventBus）→ GatewayHost.start。
@MainActor
final class AppContainer {
    /// 全局唯一的状态持有者，供 SwiftUI 视图层绑定与观察；构造时即已创建，但其运行时依赖在
    /// `bootstrap()` 完成前为空，此时视图可展示加载/错误横幅。
    let appModel: AppModel
    /// 配置存储，与 `appModel` 共用同一数据目录；损坏配置的恢复也通过它执行。
    private let configStore: ConfigStore
    /// 调用历史存储；跨配置热重载/运行时替换复用同一实例（单写者 + 缓存）。
    private let callHistoryStore: JSONLCallHistoryStore
    /// 更新后启动确认端口；仅更新脚本注入环境变量且版本匹配时写入确认标记。
    private let startupConfirmation: any UpdateStartupConfirmationWriting
    /// 当前已安装并可用的运行时依赖图；构造失败或首次启动完成前为 `nil`。
    private var runtime: AppRuntime?
    /// 首次启动的异步 bootstrap 任务。持有引用仅为在容器生命周期内保持任务存活，不主动取消。
    private var bootstrapTask: Task<Void, Never>?
    /// 运行时切换或更新安装闸门持有期间为 true，拒绝并发恢复、配置或限额切换。
    fileprivate var isSwitchingRuntime = false
    /// 托管运行时/插件独占变更许可持有期间为 true；独立于切换标记，避免被其他路径误清除。
    fileprivate var isRuntimeMutationHeld = false
    /// 是否存在任何运行时独占锁（切换中或托管变更许可持有中）。
    fileprivate var isRuntimeLocked: Bool { isSwitchingRuntime || isRuntimeMutationHeld }
    /// 更新安装闸门探活期间为 true；仅用于阻止并发运行时段切换，不对外表示为运行时切换。
    fileprivate var isAcquiringInstallGate = false
    /// 更新安装流程是否已持有协调器准入闸门；仅在持有时才允许释放。
    private var updateInstallGateHeld = false
    /// 当前闸门租约的身份，防止已丢弃租约的迟到异步释放误开新租约的闸门。
    private var activeInstallLeaseID: UUID?
    /// 当前生效的更新安装租约弱引用；调用方丢弃结果时租约自动归还闸门。
    private weak var activeInstallLease: UpdateInstallLease?
    /// 托管运行时/插件状态切换的独占准入闸门。
    private let runtimeMutationGate: RuntimeMutationGateController
    /// 托管 Bun 运行时与插件协调器；跨配置热重载保持单例。
    private let managedRuntimeCoordinator: ManagedRuntimeCoordinator
    /// 首次 bootstrap 尚未结束（含损坏配置恢复前）时为 true，更新安装闸门返回 false。
    fileprivate var isBootstrapping = true
    /// 本次进程是否已尝试写入更新启动确认标记；用于避免恢复流程重复写入陈旧标记。
    private var startupUpdateConfirmationAttempted = false
    /// 配置目录变化监听器；首次启动或恢复成功后创建。
    private var configWatcher: ConfigDirectoryWatcher?
    /// 配置目录变化防抖检查任务。
    private var syncCheckTask: Task<Void, Never>?
    /// 存在进行中调用时排队等待应用的配置变更任务。
    private var pendingConfigDrainTask: Task<Void, Never>?
    /// 配置变化处理的串行工作任务；新变化只排队，不取消正在进行的应用/切换。
    private var configProcessTask: Task<Void, Never>?
    /// 串行工作任务完成后是否需要再处理一轮目录变化。
    private var configProcessPending = false
    /// macOS 系统菜单栏图标与居中拓扑面板控制器；启动完成后安装。
    private var menuBarController: MenuBarController?

    /// 同步构造 `ConfigStore`、`AppModel` 并连接恢复回调，随后在独立 `Task` 中启动异步
    /// bootstrap。构造本身不抛出；所有启动失败都通过 `appModel.fatalBanner` 呈现。
    /// 仅需在 `@MainActor` 上调用，且必须保持存活直至 bootstrap 完成。
    init() {
        let dataDirectory = AppPaths.prepareDataDirectory()
        let store = ConfigStore(dataDirectory: dataDirectory)
        self.configStore = store
        let mutationGate = RuntimeMutationGateController()
        self.runtimeMutationGate = mutationGate
        let managedPaths = ManagedRuntimePaths(dataDirectory: dataDirectory)
        let pluginCacheMutex = CancellableAsyncMutex()
        let managedCoordinator = ManagedRuntimeCoordinator(
            plan: .current,
            hostArchitecture: HostArchitecture(),
            installer: BunRuntimeInstaller(
                resumeCacheDirectory: managedPaths.resumeDownloadCacheURL
            ),
            runtimeStore: BunRuntimeFileStore(paths: managedPaths),
            pluginStore: BunRuntimeFileStore(paths: managedPaths),
            materializer: BunPluginMaterializer(cacheMutex: pluginCacheMutex),
            packageSecurityChecker: NPMPackageSecurityClient(),
            marketplaceClient: PluginMarketplaceClient(
                endpoint: PluginMarketplaceClient.configuredEndpoint(),
                trustedKeys: PluginMarketplaceClient.configuredTrustedKeys(),
                cacheURL: managedPaths.marketplaceCacheURL
            ),
            runtimeUpdater: GitHubBunRuntimeUpdateClient(),
            builtinCatalog: Self.loadBuiltinPluginCatalog(),
            acquireMutationGate: { await mutationGate.acquire() }
        )
        self.managedRuntimeCoordinator = managedCoordinator
        self.callHistoryStore = JSONLCallHistoryStore(dataDirectory: dataDirectory)
        let agentsDirectory = dataDirectory.appendingPathComponent("agents", isDirectory: true)
        let libraryStore = LibraryStore(
            onlineFetcher: LibraryOnlineFetcher(),
            sourceBuilder: SourceBuildInstaller(managedDirectory: agentsDirectory),
            systemProbe: SystemAgentDetector(agentsDirectory: agentsDirectory)
        )
        let updateService = GitHubAppUpdater(dataDirectory: dataDirectory)
        self.startupConfirmation = UpdateStartupConfirmation(
            currentVersion: updateService.currentVersion,
            dataDirectory: dataDirectory
        )
        let model = AppModel(
            configProvider: store,
            dataDirectoryPath: store.dataDirectory.path,
            homeDirectoryPath: FileManager.default.homeDirectoryForCurrentUser.path,
            libraryStore: libraryStore,
            updateService: updateService,
            managedRuntimeService: managedCoordinator
        )
        self.appModel = model
        mutationGate.isHostWorkBlocked = { [weak self] in
            guard let self else { return true }
            return self.isBootstrapping || self.isAcquiringInstallGate
        }
        mutationGate.isHostRuntimeLocked = { [weak self] in
            self?.isRuntimeLocked ?? true
        }
        mutationGate.onMutationHoldChanged = { [weak self] held in
            self?.isRuntimeMutationHeld = held
        }
        model.updateInstallGate = { [weak self] in
            await self?.canInstallUpdateNow() ?? .blocked
        }
        AppDelegate.setAppearanceHandler { [weak model] in
            model?.applyStoredAppearanceToApplication()
        }
        AppDelegate.setMenuBarHandler { [weak self] in
            self?.installMenuBar()
        }
        model.recoveryHandler = { [weak self, weak model] in
            guard let self, let model else { return }
            let fileName = model.fatalBanner?.fileName
            await self.recover(model: model, fileName: fileName)
        }
        model.limitsApplyHandler = { [weak self] in
            guard let self else { return PGI18n.source("runtime_not_ready_yet") }
            return await self.reloadRuntimeForLimits()
        }
        bootstrapTask = Task { [weak self] in
            await self?.bootstrap()
        }
    }

    /// 在主窗口出现前安装 macOS 菜单栏图标与居中拓扑面板控制器。
    private func installMenuBar() {
        guard menuBarController == nil else { return }
        let controller = MenuBarController(model: appModel)
        controller.install()
        menuBarController = controller
    }

    /// 热重载路径读取配置后在后台刷新 last-good，避免在主线程同步写盘与 fsync。
    private func loadExistingConfigurationForHotReload() throws -> GatewayConfig {
        let config = try configStore.loadExistingConfiguration()
        let store = configStore
        _ = Task.detached(priority: .utility) {
            store.refreshLastGoodSnapshot()
        }
        return config
    }

    /// 解析登录 shell 的 PATH，依次构造运行时、安装运行时并启动 `AppModel`。
    /// 配置损坏时写入可恢复的 `FatalBanner`（`canRecover: true`），其他错误（含旧网关未释放）
    /// 写入不可恢复横幅；均不抛出。启动失败后 `runtime` 保持为 `nil`，网关不会监听。
    private func bootstrap() async {
        let loginPath = await Self.resolveLoginPath()
        var recoveryNotices: [FileRecoveryNotice] = []
        do {
            let loaded = try configStore.loadOrCreateWithRecovery()
            if let notice = loaded.notice {
                recoveryNotices.append(notice)
            }
            let assembly = try await makeRuntime(
                loginPath: loginPath,
                config: loaded.config,
                recoveryPolicy: .recoverLastGood
            )
            recoveryNotices.append(contentsOf: assembly.notices)
            try await install(assembly.runtime)
            await appModel.start()
            startConfigWatcher()
            applyRecoveryNotices(recoveryNotices)
        } catch let error as ConfigStoreError where error.isCorrupt {
            appModel.fatalBanner = FatalBanner(
                fileName: error.fileName ?? "config.json",
                message: fatalMessage(error, notices: recoveryNotices),
                canRecover: true
            )
        } catch {
            appModel.fatalBanner = FatalBanner(
                fileName: (error as? ConfigStoreError)?.fileName ?? "config.json",
                message: fatalMessage(error, notices: recoveryNotices),
                canRecover: false
            )
        }
        isBootstrapping = false
        if appModel.fatalBanner == nil {
            await confirmStartupUpdateIfRequested()
        }
        await appModel.updateController.start()
        await appModel.startRuntimeController()
    }

    /// 完成更新后启动确认：仅当本次启动已达可用终态（无致命横幅）时写入确认标记，
    /// 并等待安装脚本写回结果，随后由更新控制器按既有逻辑展示“已更新到 vX”或阻断失败版本。
    /// 确认错误只记录脱敏日志，不阻断本次启动；有致命横幅时保持未确认，让安装脚本超时回滚。
    private func confirmStartupUpdateIfRequested() async {
        guard !startupUpdateConfirmationAttempted else { return }
        let confirmedVersion: AppVersion?
        do {
            confirmedVersion = try startupConfirmation.confirmIfRequested()
        } catch {
            Self.runtimeLogger.error(
                "更新启动确认失败：\(SensitiveText.errorDescription(error), privacy: .public)"
            )
            confirmedVersion = nil
        }
        guard let confirmedVersion else { return }
        // 仅在成功确认后置位，允许瞬时写入失败时在恢复路径重试。
        startupUpdateConfirmationAttempted = true
        await appModel.updateController.waitForInstallResult(
            of: confirmedVersion,
            timeout: .seconds(2)
        )
        // 首次启动时由随后的 start() 读取结果；恢复默认路径中 start() 已执行过，需立即消费。
        await appModel.updateController.applyInstallResultIfAvailable()
    }

    /// 把启动期 last-good 恢复提示映射为语言无关的源文案；由视图层按当前语言本地化。
    private func recoveryNoticesText(_ notices: [FileRecoveryNotice]) -> String {
        notices.map { notice -> String in
            let key = notice.file == .config ? "config_recovered_last_good" : "agents_recovered_last_good"
            return PGI18n.source(key) + notice.backupFileName
        }.joined(separator: "\n")
    }

    /// 致命横幅文案：保留已发生的 last-good 恢复提示，避免后续错误将其丢弃。
    private func fatalMessage(_ error: any Error, notices: [FileRecoveryNotice]) -> String {
        let reason = SensitiveText.errorDescription(error)
        let recovery = recoveryNoticesText(notices)
        return recovery.isEmpty ? reason : recovery + "\n" + reason
    }

    /// 把启动期 last-good 恢复提示映射为可关闭的错误横幅；多条提示用换行分隔，并与已有横幅合并。
    private func applyRecoveryNotices(_ notices: [FileRecoveryNotice]) {
        let joined = recoveryNoticesText(notices)
        guard !joined.isEmpty else { return }
        if let existing = appModel.errorBanner, !existing.isEmpty {
            appModel.errorBanner = existing + "\n" + joined
        } else {
            appModel.errorBanner = joined
        }
    }

    /// 查询安全退出并安装更新的可用性：引导中或切换中返回 `.busy`；
    /// 已无运行时且存在未恢复致命横幅返回 `.blocked`；否则取得准入闸门并返回携带租约的 `.available`。
    /// 调用方必须持有租约并在失败/取消时释放；丢弃租约会自动归还。
    private func canInstallUpdateNow() async -> UpdateInstallAvailability {
        guard !isBootstrapping else { return .busy }
        if updateInstallGateHeld {
            guard let activeInstallLease else { return .busy }
            return .available(activeInstallLease)
        }
        guard !isRuntimeLocked, !isAcquiringInstallGate else { return .busy }
        guard let runtime else {
            guard appModel.fatalBanner == nil else { return .blocked }
            // 启动失败且无未恢复横幅时没有活动调用；仍记录占用状态并发出租约，
            // 使 `.available` 始终表示调用方持有可归还的闸门。
            isSwitchingRuntime = true
            return acquireInstallLease()
        }
        // 探活阶段只占用独立标记，不把运行时切换状态暴露给配置/限额路径。
        isAcquiringInstallGate = true
        defer { isAcquiringInstallGate = false }
        let usage = await runtime.coordinator.concurrencyUsage()
        guard usage.active == 0 && usage.reserved == 0 else {
            return .busy
        }
        let gated = await runtime.coordinator.beginRuntimeSwitch()
        guard gated.active == 0 && gated.reserved == 0 else {
            await runtime.coordinator.endRuntimeSwitch()
            return .busy
        }
        isSwitchingRuntime = true
        return acquireInstallLease()
    }

    /// 创建本次安装的唯一准入租约并标记闸门已持有；容器只弱引用租约，调用方丢弃结果时自动归还。
    private func acquireInstallLease() -> UpdateInstallAvailability {
        let leaseID = UUID()
        let lease = UpdateInstallLease { [weak self] in
            guard let self else { return }
            await self.releaseUpdateInstallGate(leaseID: leaseID)
        }
        activeInstallLease = lease
        activeInstallLeaseID = leaseID
        updateInstallGateHeld = true
        return .available(lease)
    }

    /// 安装未能完成、取消或租约被丢弃时恢复运行时准入与切换权限。
    /// 只有仍持有闸门的当前租约能归还，旧租约的迟到释放会被忽略。
    private func releaseUpdateInstallGate(leaseID: UUID) async {
        guard updateInstallGateHeld, activeInstallLeaseID == leaseID else { return }
        updateInstallGateHeld = false
        activeInstallLease = nil
        activeInstallLeaseID = nil
        let heldRuntime = runtime
        if let heldRuntime {
            await heldRuntime.coordinator.endRuntimeSwitch()
        }
        isSwitchingRuntime = false
        scheduleConfigSyncCheck()
    }

    /// 「恢复默认」：把损坏文件改名为 `<name>.corrupt-<timestamp>`，写默认值，重建运行时并启动网关。
    private func recover(model: AppModel, fileName: String?) async {
        guard !isRuntimeLocked, !isAcquiringInstallGate else { return }
        isSwitchingRuntime = true
        defer { isSwitchingRuntime = false }
        do {
            if fileName == configStore.agentsURL.lastPathComponent {
                try configStore.recoverCorruptAgents()
            } else {
                _ = try configStore.recoverCorruptConfig()
            }
            let loginPath = await Self.resolveLoginPath()
            let runtime = try await makeRuntime(loginPath: loginPath)
            try await install(runtime)
            // 新运行时装入后再清除横幅，避免切换期间界面可操作却指向已停止的旧运行时。
            model.fatalBanner = nil
            await model.start()
            startConfigWatcher()
            await confirmStartupUpdateIfRequested()
        } catch let error as ConfigStoreError where error.isCorrupt {
            model.fatalBanner = FatalBanner(
                fileName: error.fileName ?? "config.json",
                message: SensitiveText.errorDescription(error),
                canRecover: true
            )
        } catch {
            model.fatalBanner = FatalBanner(
                fileName: (error as? ConfigStoreError)?.fileName ?? "config.json",
                message: SensitiveText.errorDescription(error),
                canRecover: false
            )
        }
    }

    /// 保存限额后重建运行时并应用新的 `config.limits`；返回 nil 表示成功，否则返回可读失败原因。
    /// 若有进行中的调用、运行时未就绪或正在切换运行时则拒绝；建新运行时会保持网关原有运行状态。
    private func reloadRuntimeForLimits() async -> String? {
        while isAcquiringInstallGate {
            if Task.isCancelled {
                return PGI18n.source("runtime_not_ready_yet")
            }
            try? await Task.sleep(for: .milliseconds(10))
        }
        guard !isRuntimeLocked, let runtime else { return PGI18n.source("runtime_not_ready_yet") }
        isSwitchingRuntime = true
        defer {
            isSwitchingRuntime = false
            scheduleConfigSyncCheck()
        }
        let usage = await runtime.coordinator.concurrencyUsage()
        if usage.active > 0 || usage.reserved > 0 {
            return PGI18n.source("gateway_limits_active_calls_block")
        }
        do {
            let loginPath = await Self.resolveLoginPath()
            let config = try loadExistingConfigurationForHotReload()
            try await switchRuntime(to: config, loginPath: loginPath, autoStartGateway: nil)
            clearConfigSyncFailureBanner()
            return nil
        } catch {
            return SensitiveText.errorDescription(error)
        }
    }

    /// 创建配置目录监听器并启动监听；创建失败时设置错误横幅且不重试，应用继续运行。
    private func startConfigWatcher() {
        guard configWatcher == nil else { return }
        do {
            let watcher = try ConfigDirectoryWatcher(directory: configStore.dataDirectory) { [weak self] in
                Task { @MainActor [weak self] in
                    self?.scheduleConfigSyncCheck()
                }
            }
            configWatcher = watcher
            scheduleConfigSyncCheck()
        } catch {
            appModel.errorBanner = PGI18n.source("config_watch_failed") + SensitiveText.errorDescription(error)
        }
    }

    /// 防抖 300ms 后再请求处理配置目录变化；新事件只重置防抖，不取消正在进行的应用/切换。
    private func scheduleConfigSyncCheck() {
        syncCheckTask?.cancel()
        syncCheckTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled, let self else { return }
            self.requestConfigProcessing()
        }
    }

    /// 请求一轮配置目录变化处理；已有串行任务运行时只标记需要再跑一轮。
    private func requestConfigProcessing() {
        if configProcessTask != nil {
            configProcessPending = true
            return
        }
        configProcessPending = true
        configProcessTask = Task { @MainActor [weak self] in
            while let self {
                guard self.configProcessPending, !Task.isCancelled else { break }
                self.configProcessPending = false
                await self.processConfigDirectoryChange()
            }
            self?.configProcessTask = nil
        }
    }

    /// 处理配置目录变化：重读并校验 `config.json`，非法内容拒绝应用并显示横幅；
    /// 有进行中调用时排队等待全部结束后再应用外部配置；最后同步 `agents.json`。
    private func processConfigDirectoryChange() async {
        guard !isRuntimeLocked, !isAcquiringInstallGate else {
            scheduleConfigSyncCheck()
            return
        }
        guard runtime != nil, appModel.fatalBanner == nil else { return }
        let latest: GatewayConfig
        do {
            latest = try loadExistingConfigurationForHotReload()
        } catch {
            await handleConfigLoadFailure(error)
            return
        }
        if latest == appModel.config {
            clearConfigSyncFailureBanner()
            pendingConfigDrainTask?.cancel()
            pendingConfigDrainTask = nil
        } else {
            let activeCount = await runtime?.coordinator.activeInvocationCount() ?? 0
            guard !isRuntimeLocked, !isAcquiringInstallGate, appModel.fatalBanner == nil else {
                if isRuntimeLocked || isAcquiringInstallGate {
                    scheduleConfigSyncCheck()
                }
                return
            }
            let refreshed: GatewayConfig
            do {
                refreshed = try loadExistingConfigurationForHotReload()
            } catch {
                await handleConfigLoadFailure(error)
                return
            }
            if refreshed == appModel.config {
                clearConfigSyncFailureBanner()
                pendingConfigDrainTask?.cancel()
                pendingConfigDrainTask = nil
            } else if activeCount > 0 {
                queuePendingConfig()
            } else {
                await applyExternalConfig(refreshed)
            }
        }
        await appModel.syncAgentsFromDisk()
    }

    /// 配置文件读取/校验失败的统一处理：取消排队、同步 Agent 后再显示配置错误横幅。
    private func handleConfigLoadFailure(_ error: Error) async {
        pendingConfigDrainTask?.cancel()
        pendingConfigDrainTask = nil
        await appModel.syncAgentsFromDisk()
        appModel.errorBanner = PGI18n.source("config_sync_failed") + SensitiveText.errorDescription(error)
    }

    /// 仅在当前横幅属于配置同步错误时清除，保留无关错误。
    private func clearConfigSyncFailureBanner() {
        guard let banner = appModel.errorBanner,
              banner.hasPrefix(PGI18n.source("config_sync_failed")) else { return }
        appModel.errorBanner = nil
    }

    /// 排队等待所有进行中调用结束后应用最新配置；提示一次并保持事件流订阅。
    private func queuePendingConfig() {
        if pendingConfigDrainTask == nil {
            appModel.showToast(PGI18n.t("config_sync_queued"), kind: .info)
        }
        pendingConfigDrainTask?.cancel()
        pendingConfigDrainTask = Task { @MainActor [weak self] in
            guard let self, let runtime = self.runtime else { return }
            let subscription = await runtime.eventBus.subscribe()
            guard !Task.isCancelled else { return }
            var shouldApply = false
            if await runtime.coordinator.activeInvocationCount() == 0 {
                guard !Task.isCancelled else { return }
                self.pendingConfigDrainTask = nil
                shouldApply = true
            } else {
                guard !Task.isCancelled else { return }
                for await event in subscription.stream {
                    guard !Task.isCancelled else { return }
                    guard case .invocationUpdated(let snapshot) = event.payload,
                          snapshot.state.isTerminal else { continue }
                    let activeCount = await runtime.coordinator.activeInvocationCount()
                    guard !Task.isCancelled else { return }
                    if activeCount == 0 {
                        self.pendingConfigDrainTask = nil
                        shouldApply = true
                        break
                    }
                }
            }
            if !shouldApply {
                if !Task.isCancelled {
                    self.pendingConfigDrainTask = nil
                }
                return
            }
            let latest: GatewayConfig
            do {
                latest = try self.loadExistingConfigurationForHotReload()
            } catch {
                guard !Task.isCancelled else { return }
                await self.appModel.syncAgentsFromDisk()
                guard !Task.isCancelled else { return }
                self.appModel.errorBanner = PGI18n.source("config_sync_failed") + SensitiveText.errorDescription(error)
                return
            }
            guard !Task.isCancelled else { return }
            if latest != self.appModel.config {
                await self.applyExternalConfig(latest)
            } else {
                self.clearConfigSyncFailureBanner()
            }
        }
    }

    /// 应用外部 `config.json` 变更：重建运行时并保持网关原有运行状态；失败保留旧运行时并显示横幅。
    private func applyExternalConfig(_ config: GatewayConfig) async {
        guard !isRuntimeLocked, !isAcquiringInstallGate, appModel.fatalBanner == nil, appModel.config != config else {
            if isRuntimeLocked || isAcquiringInstallGate {
                scheduleConfigSyncCheck()
            }
            return
        }
        pendingConfigDrainTask?.cancel()
        pendingConfigDrainTask = nil
        isSwitchingRuntime = true
        defer { isSwitchingRuntime = false }
        do {
            let loginPath = await Self.resolveLoginPath()
            try await switchRuntime(to: config, loginPath: loginPath, autoStartGateway: nil)
            clearConfigSyncFailureBanner()
            if appModel.gatewayFailureReason == nil {
                appModel.showToast(PGI18n.t("config_sync_applied"), kind: .success)
            }
            scheduleConfigSyncCheck()
        } catch is RuntimeSwitchError {
            queuePendingConfig()
        } catch {
            appModel.errorBanner = PGI18n.source("config_sync_failed") + SensitiveText.errorDescription(error)
        }
    }

    /// 用给定配置替换运行时并启动 `AppModel`；取消排队中的配置应用，保持网关原有运行状态。
    private func switchRuntime(
        to config: GatewayConfig,
        loginPath: String,
        autoStartGateway: Bool? = nil
    ) async throws {
        let oldRuntime = runtime
        let oldCoordinator = oldRuntime?.coordinator
        if let oldCoordinator {
            let usage = await oldCoordinator.beginRuntimeSwitch()
            if usage.active > 0 || usage.reserved > 0 {
                await oldCoordinator.endRuntimeSwitch()
                throw RuntimeSwitchError.deferredByActiveInvocations
            }
        }
        pendingConfigDrainTask?.cancel()
        pendingConfigDrainTask = nil
        do {
            let wasRunning: Bool
            if let oldRuntime {
                wasRunning = await oldRuntime.gateway.currentPort() != nil
            } else {
                wasRunning = false
            }
            let newRuntime = try await makeRuntime(loginPath: loginPath, config: config).runtime
            try await install(newRuntime)
            await oldCoordinator?.endRuntimeSwitch()
            await appModel.start(autoStartGateway: autoStartGateway ?? wasRunning)
        } catch {
            await oldCoordinator?.endRuntimeSwitch()
            throw error
        }
    }

    /// 安装新的运行时依赖图：先并行停止旧运行时的网关与调用协调器（3 秒超时），确认旧监听
    /// 端口已释放后再把新运行时交给 `appModel`，并向 `AppDelegate` 注册退出收尾回调。
    /// 若旧网关在宽限期后仍占用端口则抛出 `RuntimeInstallError`，不改装旧运行时；
    /// 调用顺序保证切换期间不会出现两个网关同时监听或旧调用未排空就被替换。
    private func install(_ runtime: AppRuntime) async throws {
        if let old = self.runtime {
            async let stopGateway: Void = old.gateway.stop()
            async let stopCalls: Void = old.coordinator.shutdown(timeout: .seconds(3))
            _ = await (stopGateway, stopCalls)
            do {
                try await ensureGatewayReleased(old.gateway)
            } catch let error as RuntimeInstallError {
                // 旧运行时已停止而新运行时未能装入：保留旧运行时引用但显式报告失败状态，
                // 避免界面仍显示为运行中。
                let description = SensitiveText.errorDescription(error)
                appModel.gatewayStatus = .failed(message: description)
                appModel.gatewayFailureReason = description
                appModel.errorBanner = description
                throw error
            }
        }
        self.runtime = runtime
        runtimeMutationGate.activeCoordinator = runtime.coordinator
        appModel.install(runtime: runtime)
        let gateway = runtime.gateway
        let coordinator = runtime.coordinator
        AppDelegate.setShutdownHandler {
            async let stopGateway: Void = gateway.stop()
            async let stopCalls: Void = coordinator.shutdown(timeout: .seconds(3))
            _ = await (stopGateway, stopCalls)
        }
    }

    /// 等待旧网关真正释放监听端口：`GatewayHost.stop()` 在内部期限后可能先返回而旧监听仍在，
    /// 直接换入新运行时会与仍在绑定的端口冲突；超时后抛出可区分的安装错误。
    private func ensureGatewayReleased(_ gateway: any GatewayControlling) async throws {
        if await gateway.currentPort() == nil { return }
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while ContinuousClock.now < deadline {
            do {
                try await Task.sleep(for: .milliseconds(50))
            } catch {
                throw CancellationError()
            }
            if await gateway.currentPort() == nil { return }
        }
        if let port = await gateway.currentPort() {
            throw RuntimeInstallError.gatewayStillBound(port: port)
        }
    }

    /// 在后台线程解析登录 shell 的 PATH（用于拉起 ACP 子进程），避免阻塞主线程；
    /// 通过 continuation 桥接为异步返回。
    private static func resolveLoginPath() async -> String {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: LoginShellPath.resolve())
            }
        }
    }

    /// 启动/恢复入口：加载或创建配置后构造运行时依赖图（严格模式，不启用 last-good 恢复）。
    private func makeRuntime(loginPath: String) async throws -> AppRuntime {
        let config = try configStore.loadOrCreate()
        return try await makeRuntime(loginPath: loginPath, config: config).runtime
    }

    private static let runtimeLogger = Logger(subsystem: "dev.polygate.app", category: "runtime")

    /// 加载内置插件目录；资源异常时回退为空目录（远端市场仍可通过签名索引提供插件）。
    /// - Returns: 内置插件索引。
    private static func loadBuiltinPluginCatalog() -> PluginCatalogIndex {
        do {
            return try BuiltinPluginCatalogLoader.load()
        } catch {
            Self.runtimeLogger.error(
                "内置插件目录加载失败，已回退为空目录：\(SensitiveText.errorDescription(error), privacy: .public)"
            )
            return PluginCatalogIndex(
                generatedAt: "1970-01-01T00:00:00Z",
                plugins: []
            )
        }
    }

    /// 构造完整运行时依赖图并返回 `AppRuntime`，不启动网关：使用给定配置 → 构造注册表 →
    /// 构造 TokenVault、EventBus、PermissionBroker、会话工厂、调用协调器与托管运行时协调器；
    /// 组装 `InvokeAgent`、`MCPServerHost`、鉴权器与 `GatewayHost`。配置损坏或注册表加载失败会抛出
    /// `ConfigStoreError`，由调用方转成横幅；此方法不修改已安装的运行时。
    private func makeRuntime(
        loginPath: String,
        config: GatewayConfig,
        recoveryPolicy: AgentFileRecoveryPolicy = .strict
    ) async throws -> RuntimeAssembly {
        let registry = try JSONAgentRegistry(configStore: configStore, recoveryPolicy: recoveryPolicy)
        let limits = GatewayLimits(settings: config.limits)

        let tokenVault = TokenVault()
        await tokenVault.addIngressToken(config.ingressToken)

        let eventBus = EventBus(historyLimit: limits.eventHistoryLimit)
        let endpoint = GatewayEndpoint()
        let permissionBroker = PermissionBroker(timeout: limits.permissionTimeout)
        let sessionFactory = ACPAgentSessionFactory(
            limits: limits,
            loginPath: loginPath,
            launchResolver: managedRuntimeCoordinator
        )
        let coordinator = InvocationCoordinator(
            limits: limits,
            registry: registry,
            sessionFactory: sessionFactory,
            tokenVault: tokenVault,
            events: eventBus,
            permissions: permissionBroker,
            endpoint: endpoint,
            history: callHistoryStore
        )
        let invokeAgent = InvokeAgent(registry: registry, coordinator: coordinator, limits: limits)
        let mcpHost = MCPServerHost(
            invokeAgent: invokeAgent,
            registry: registry,
            coordinator: coordinator,
            events: eventBus
        )
        let authenticator = IngressAuthenticator(tokenVault: tokenVault)
        let gateway = GatewayHost(
            mcpHost: mcpHost,
            authenticator: authenticator,
            endpoint: endpoint,
            events: eventBus
        )
        var notices: [FileRecoveryNotice] = []
        if let notice = await registry.consumeStartupRecoveryNotice() {
            notices.append(notice)
        }
        return RuntimeAssembly(
            runtime: AppRuntime(
                eventBus: eventBus,
                coordinator: coordinator,
                registry: registry,
                permissionBroker: permissionBroker,
                gateway: gateway,
                invokeAgent: invokeAgent,
                gatewayProbe: GatewayHTTPProbe(),
                tokenVault: tokenVault,
                history: callHistoryStore,
                limits: limits,
                config: config
            ),
            notices: notices
        )
    }
}

/// 运行时装配结果：供组合根在首次启动时读取 last-good 恢复提示。
private struct RuntimeAssembly {
    let runtime: AppRuntime
    let notices: [FileRecoveryNotice]
}
