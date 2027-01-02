import Foundation
import Observation
import PolyGateCore
import PolyGateDomain

/// 更新失败分类：服务查询/下载/校验失败，或安装辅助脚本记录的失败。
public enum UpdateFailure: Equatable, Sendable {
    /// 更新服务错误（网络、元数据、校验、安装启动等）。
    case service(AppUpdateError)
    /// 辅助脚本记录的安装失败及目标版本。
    case install(UpdateInstallFailure, AppVersion)
}

/// 更新控制器对外展示状态。
public enum UpdateState: Equatable, Sendable {
    /// 尚未检查或已取消。
    case idle
    /// 正在查询 GitHub 最新版本。
    case checking
    /// 已是最新版本。
    case upToDate(AppVersion)
    /// 正在下载并校验更新包。
    case preparing(AppVersion)
    /// 更新包已就绪，等待进行中的调用结束。
    case readyToInstall(AppVersion)
    /// 正在安装并重启。
    case installing(AppVersion)
    /// 检查、下载或安装失败。
    case failed(UpdateFailure)
    /// 当前应用位置不支持自动更新。
    case unsupported(UpdateInstallSupport)
}

/// 安装闸门查询结果：可立即安装（携带准入租约）、暂时忙或当前启动状态无法安装。
public enum UpdateInstallAvailability: Sendable {
    /// 可安全退出并安装（无引导、无运行时切换、无活动/预占调用）；携带必须归还的准入租约。
    case available(UpdateInstallLease)
    /// 暂时不可安装（引导中、运行时切换或存在活动/预占调用），稍后可重试。
    case busy
    /// 当前启动配置异常等状态导致本次运行无法安装更新。
    case blocked
}

/// 自动更新状态机：启动检查、手动检查、暂存等待空闲、安装重启，以及失败抑制与自动调度。
///
/// 任一时刻最多运行一个检查/下载/等待任务；自动检查发起的任务在关闭自动更新时取消并丢弃暂存，
/// 手动“检查更新”发起的任务不受自动开关影响。
@MainActor
@Observable
public final class UpdateController {
    /// UserDefaults 中“自动更新”开关的持久化键。
    public nonisolated static let automaticUpdatesKey = "PolyGate.update.automatic"

    // MARK: - 可观察状态

    /// 当前更新流程状态。
    public private(set) var state: UpdateState
    /// 自动更新开关的持久化值；不支持更新时对外恒为 `false` 且不覆盖已存值。
    private var automaticEnabled: Bool

    // MARK: - 只读元数据

    /// 当前运行应用版本；开发构建为 `nil`。
    public let currentVersion: AppVersion?
    /// 当前应用位置支持的更新能力。
    public let installSupport: UpdateInstallSupport

    // MARK: - 非观察依赖与内部任务

    @ObservationIgnored private let service: any AppUpdateServicing
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let canInstallNow: @MainActor @Sendable () async -> UpdateInstallAvailability
    @ObservationIgnored private let requestRelaunch: @MainActor @Sendable () -> Void
    @ObservationIgnored private let showToast: @MainActor @Sendable (String, ToastKind) -> Void
    @ObservationIgnored private let initialCheckDelay: Duration
    @ObservationIgnored private let automaticCheckInterval: Duration
    @ObservationIgnored private let idlePollInterval: Duration
    /// 等待安装闸门空闲的最长时间；超时后放弃本轮安装并回到空闲，避免无限轮询。
    @ObservationIgnored private let installWaitTimeout: Duration
    /// 自动检查调度任务（仅自动开启时存在）。
    @ObservationIgnored private var schedulerTask: Task<Void, Never>?
    /// 手动检查任务；参与 UI 可用性计算，故保留可观察性。
    private var manualWorkTask: Task<Void, Never>?
    /// 是否有检查/下载/等待/安装流程正在执行；参与 UI 可用性计算，故保留可观察性。
    private var isOperationActive = false
    /// `start()` 初始化期间为 true，期间禁止发起新的手动检查。
    private var isStarting = false
    /// 当前执行中的流程是否由自动检查发起。
    @ObservationIgnored private var activeOperationIsAutomatic = false
    /// 上次安装失败的目标版本（自动检查在版本未变化时不重复下载）。
    @ObservationIgnored private var blockedVersion: AppVersion?
    /// 与 `blockedVersion` 对应的失败代码。
    @ObservationIgnored private var blockedFailure: UpdateInstallFailure?
    /// `start()` 只执行一次。
    @ObservationIgnored private var didStart = false
    /// 本次流程从安装闸门取得的准入租约；失败/取消时归还，成功后随进程退出。
    @ObservationIgnored private var installLease: UpdateInstallLease?

    /// 创建控制器。
    /// - Parameters:
    ///   - service: 更新服务（生产为 `GitHubAppUpdater`；测试注入 fake）。
    ///   - defaults: 持久化自动开关的 UserDefaults。
    ///   - canInstallNow: 查询当前安装闸门可用性（可安装并取得租约 / 暂时忙 / 当前无法安装）。
    ///   - requestRelaunch: 发起进程退出（生产为 `NSApp.terminate(nil)`）。
    ///   - showToast: 转发 toast 到界面模型。
    ///   - initialCheckDelay: 启动后首次自动检查延迟，默认 3 秒。
    ///   - automaticCheckInterval: 自动检查间隔，默认 24 小时。
    ///   - idlePollInterval: 等待空闲安装时的轮询间隔，默认 500 毫秒。
    ///   - installWaitTimeout: 等待安装闸门空闲的总时限，默认 600 秒。
    public init(
        service: any AppUpdateServicing,
        defaults: UserDefaults,
        canInstallNow: @escaping @MainActor @Sendable () async -> UpdateInstallAvailability,
        requestRelaunch: @escaping @MainActor @Sendable () -> Void,
        showToast: @escaping @MainActor @Sendable (String, ToastKind) -> Void,
        initialCheckDelay: Duration = .seconds(3),
        automaticCheckInterval: Duration = .seconds(86_400),
        idlePollInterval: Duration = .milliseconds(500),
        installWaitTimeout: Duration = .seconds(600)
    ) {
        self.service = service
        self.defaults = defaults
        self.currentVersion = service.currentVersion
        self.installSupport = service.installSupport
        self.canInstallNow = canInstallNow
        self.requestRelaunch = requestRelaunch
        self.showToast = showToast
        self.initialCheckDelay = initialCheckDelay
        self.automaticCheckInterval = automaticCheckInterval
        self.idlePollInterval = idlePollInterval
        self.installWaitTimeout = installWaitTimeout
        if defaults.object(forKey: Self.automaticUpdatesKey) == nil {
            self.automaticEnabled = true
        } else {
            self.automaticEnabled = defaults.bool(forKey: Self.automaticUpdatesKey)
        }
        if service.installSupport == .supported {
            self.state = .idle
        } else {
            self.state = .unsupported(service.installSupport)
        }
    }

    // MARK: - 派生状态

    /// 自动更新开关；不支持更新时对外恒为 `false`，修改委托给 `setAutomaticUpdatesEnabled`。
    public var isAutoUpdateEnabled: Bool {
        get {
            installSupport == .supported ? automaticEnabled : false
        }
        set {
            setAutomaticUpdatesEnabled(newValue)
        }
    }

    /// 是否可发起手动检查：支持更新且当前不处于检查/准备/等待安装/安装中，且没有进行中的流程。
    public var canCheckForUpdates: Bool {
        guard installSupport == .supported, manualWorkTask == nil, !isOperationActive, !isStarting else {
            return false
        }
        switch state {
        case .checking, .preparing, .readyToInstall, .installing:
            return false
        case .idle, .upToDate, .failed, .unsupported:
            return true
        }
    }

    /// 是否可切换自动更新开关：不支持更新或正在安装时不可切换。
    public var canToggleAutoUpdate: Bool {
        guard installSupport == .supported else { return false }
        if case .installing = state { return false }
        return true
    }

    /// 是否处于进行中的更新流程（用于设置页进度指示）。
    public var isWorking: Bool {
        switch state {
        case .checking, .preparing, .readyToInstall, .installing:
            return true
        case .idle, .upToDate, .failed, .unsupported:
            return false
        }
    }

    // MARK: - 启动

    /// 应用启动时调用一次：读取上次安装结果、清理暂存并按开关启动自动调度。
    public func start() async {
        guard !didStart else { return }
        didStart = true
        guard installSupport == .supported, let current = currentVersion else {
            state = .unsupported(installSupport == .supported ? .developmentBuild : installSupport)
            return
        }

        // 初始化期间禁止新的手动检查，避免读取结果/清理暂存与已启动的流程并发。
        isStarting = true
        defer { isStarting = false }
        if !isOperationActive, manualWorkTask == nil {
            await consumeInstallResult(current: current)
            await service.discardPreparedUpdate()
        }
        isStarting = false

        if isAutoUpdateEnabled {
            startAutomaticScheduler(initialDelay: initialCheckDelay)
        }
    }

    /// 读取并应用安装脚本结果；供 `start()` 已执行过的恢复路径在等待结果后消费。
    /// 无支持版本、流程进行中或无结果时为空操作；结果处理与 `start()` 一致（成功提示并清除，
    /// 更高版本失败记录阻断版本并呈示失败）。
    public func applyInstallResultIfAvailable() async {
        guard installSupport == .supported, let current = currentVersion else { return }
        guard !isOperationActive, manualWorkTask == nil, !isStarting else { return }
        isStarting = true
        defer { isStarting = false }
        await consumeInstallResult(current: current)
    }

    /// 读取并应用一次安装结果：成功版本清除并提示，失败版本在高于当前版本时记录阻断。
    private func consumeInstallResult(current: AppVersion) async {
        guard let result = await service.readInstallResult() else { return }
        switch result.outcome {
        case .success:
            if result.version == current {
                await service.clearInstallResult()
                state = .upToDate(result.version)
                showToast(
                    PGI18n.pick(
                        "已更新到 v\(result.version)",
                        "Updated to v\(result.version)"
                    ),
                    .success
                )
            } else {
                await service.clearInstallResult()
            }
        case .failure(let failure):
            if result.version > current {
                blockedVersion = result.version
                blockedFailure = failure
                state = .failed(.install(failure, result.version))
            } else {
                await service.clearInstallResult()
            }
        }
    }

    /// 等待安装辅助脚本写回目标版本的安装结果；出现有效结果或超时即返回，不清除结果。
    /// - Parameters:
    ///   - version: 期望匹配的更新版本。
    ///   - timeout: 最长等待时间，默认 2 秒。
    public func waitForInstallResult(of version: AppVersion, timeout: Duration = .seconds(2)) async {
        let deadline = ContinuousClock.now + timeout
        while true {
            if Task.isCancelled {
                return
            }
            if let result = await service.readInstallResult(), result.version == version {
                return
            }
            if ContinuousClock.now >= deadline {
                return
            }
            do {
                try await Task.sleep(for: .milliseconds(100))
            } catch {
                return
            }
        }
    }

    // MARK: - 手动检查 / 自动开关

    /// 手动“检查更新”：清除失败标记后查询并下载新版本；发现更新后同样自动安装并重启。
    ///
    /// 等待安装闸门期间会挂起，直到空闲、安装失败或被取消。当前不忙且支持更新时才执行。
    public func checkForUpdates() async {
        guard installSupport == .supported, canCheckForUpdates else { return }
        guard !isOperationActive, manualWorkTask == nil else { return }
        await service.clearInstallResult()
        // clearInstallResult 挂起期间可能有并发检查进入，必须再次校验防重入。
        guard installSupport == .supported, canCheckForUpdates else { return }
        guard !isOperationActive, manualWorkTask == nil else { return }
        blockedVersion = nil
        blockedFailure = nil
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.performCheck(automatic: false)
        }
        manualWorkTask = task
        await task.value
        manualWorkTask = nil
    }

    /// 切换自动更新开关并持久化；关闭时取消自动调度及由自动检查发起的进行中流程。
    /// - Parameter enabled: 是否开启自动更新。
    public func setAutomaticUpdatesEnabled(_ enabled: Bool) {
        guard installSupport == .supported, canToggleAutoUpdate else { return }
        if enabled {
            guard !automaticEnabled else { return }
            automaticEnabled = true
            defaults.set(true, forKey: Self.automaticUpdatesKey)
            startAutomaticScheduler(initialDelay: isOperationActive ? automaticCheckInterval : .zero)
        } else {
            guard automaticEnabled else { return }
            automaticEnabled = false
            defaults.set(false, forKey: Self.automaticUpdatesKey)
            let shouldCancelAutomaticOperation = isOperationActive && activeOperationIsAutomatic
            schedulerTask?.cancel()
            schedulerTask = nil
            if shouldCancelAutomaticOperation {
                state = .idle
            }
        }
    }

    // MARK: - 调度与流程

    /// 启动自动检查调度任务；首次延迟结束后检查，之后按固定间隔循环。
    private func startAutomaticScheduler(initialDelay: Duration) {
        schedulerTask?.cancel()
        schedulerTask = Task { @MainActor [weak self] in
            var delay = initialDelay
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: delay)
                } catch {
                    return
                }
                guard let self, !Task.isCancelled, self.isAutoUpdateEnabled else { return }
                if !self.isOperationActive, self.manualWorkTask == nil, self.canCheckForUpdates {
                    await self.performCheck(automatic: true)
                }
                guard !Task.isCancelled, self.isAutoUpdateEnabled else { return }
                delay = self.automaticCheckInterval
            }
        }
    }

    /// 若本次流程持有安装租约，则在失败/取消时归还一次。
    private func releaseInstallGateIfNeeded() async {
        guard let lease = installLease else { return }
        installLease = nil
        await lease.release()
    }

    /// 一次检查/下载/等待/安装流程；自动与手动共用。
    private func performCheck(automatic: Bool) async {
        guard let current = currentVersion else {
            state = .unsupported(installSupport == .supported ? .developmentBuild : installSupport)
            return
        }
        isOperationActive = true
        activeOperationIsAutomatic = automatic
        defer {
            isOperationActive = false
            activeOperationIsAutomatic = false
        }
        state = .checking
        do {
            let latest = try await service.latestRelease()
            try Task.checkCancellation()

            if latest.version <= current {
                if blockedVersion != nil {
                    blockedVersion = nil
                    blockedFailure = nil
                    await service.clearInstallResult()
                }
                state = .upToDate(current)
                return
            }

            if automatic, let blocked = blockedVersion {
                if latest.version == blocked {
                    state = .failed(.install(blockedFailure ?? .unknown, latest.version))
                    return
                }
                if latest.version > blocked {
                    await service.clearInstallResult()
                    blockedVersion = nil
                    blockedFailure = nil
                    try Task.checkCancellation()
                }
            }

            // 预检安装闸门：当前启动会话若明确阻止安装（无运行时且存在未恢复致命横幅），
            // 不下载整套更新；真正安装前还会重新获取租约。
            let precheck = await canInstallNow()
            switch precheck {
            case .blocked:
                await service.discardPreparedUpdate()
                state = .idle
                return
            case .available(let lease):
                await lease.release()
            case .busy:
                break
            }
            try Task.checkCancellation()

            state = .preparing(latest.version)
            let staged = try await service.stage(latest)
            try Task.checkCancellation()
            state = .readyToInstall(latest.version)

            // 等待空闲：需要连续两次确认；生产闸门首次成功时会原子关闭新调用准入。
            // 忙碌时逐步退避（上限 30 秒）避免长期 2 Hz 唤醒；当前启动状态无法安装则立即放弃。
            var pollCount = 0
            var pollDelay = idlePollInterval
            let waitDeadline = ContinuousClock.now + installWaitTimeout
            installLoop: while true {
                guard ContinuousClock.now < waitDeadline else {
                    await releaseInstallGateIfNeeded()
                    await service.discardPreparedUpdate()
                    state = .idle
                    return
                }
                let availability = await canInstallNow()
                if case .available(let lease) = availability {
                    // 闸门返回租约后立即记录所有权；即使任务此时已取消，catch 也能归还准入。
                    installLease = lease
                }
                try Task.checkCancellation()
                switch availability {
                case .available:
                    try Task.checkCancellation()
                    let confirmed = await canInstallNow()
                    try Task.checkCancellation()
                    switch confirmed {
                    case .available:
                        break installLoop
                    case .blocked:
                        await releaseInstallGateIfNeeded()
                        await service.discardPreparedUpdate()
                        state = .idle
                        return
                    case .busy:
                        await releaseInstallGateIfNeeded()
                    }
                case .blocked:
                    await service.discardPreparedUpdate()
                    state = .idle
                    return
                case .busy:
                    break
                }
                try await Task.sleep(for: pollDelay)
                try Task.checkCancellation()
                pollCount += 1
                if pollCount >= 5 {
                    pollDelay = min(pollDelay * 2, .seconds(30))
                }
            }

            state = .installing(latest.version)
            try await service.install(staged, currentProcessID: getpid())
            requestRelaunch()
        } catch is CancellationError {
            await releaseInstallGateIfNeeded()
            await service.discardPreparedUpdate()
            state = .idle
        } catch let error as AppUpdateError {
            await releaseInstallGateIfNeeded()
            await service.discardPreparedUpdate()
            state = Task.isCancelled ? .idle : .failed(.service(error))
        } catch {
            await releaseInstallGateIfNeeded()
            await service.discardPreparedUpdate()
            state = Task.isCancelled ? .idle : .failed(.service(.io(String(describing: error))))
        }
    }

    deinit {
        schedulerTask?.cancel()
    }
}
