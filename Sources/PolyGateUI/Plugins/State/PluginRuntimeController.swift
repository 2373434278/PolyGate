import Foundation
import Observation
import PolyGateCore
import PolyGateDomain

/// 插件与 Agent 登记之间的宿主闭包集合：由组合根/AppModel 注入，避免 UI 直接持有注册表。
public struct PluginAgentBindingHooks {
    /// 读取当前 Agent 列表。
    public let listAgents: @MainActor () -> [AgentConfig]
    /// 为插件登记或重新启用绑定 Agent。
    public let bindAgent: @MainActor (PluginManifest) async throws -> AgentConfig
    /// 停用或删除插件绑定的 Agent。
    public let unbindAgents: @MainActor (String) async throws -> Void
    /// 打开指定 Agent 的调用草稿。
    public let openInvokeDraft: @MainActor (String) -> Void

    /// 创建绑定钩子。
    public init(
        listAgents: @escaping @MainActor () -> [AgentConfig],
        bindAgent: @escaping @MainActor (PluginManifest) async throws -> AgentConfig,
        unbindAgents: @escaping @MainActor (String) async throws -> Void,
        openInvokeDraft: @escaping @MainActor (String) -> Void
    ) {
        self.listAgents = listAgents
        self.bindAgent = bindAgent
        self.unbindAgents = unbindAgents
        self.openInvokeDraft = openInvokeDraft
    }
}

/// 托管 Bun 运行时界面控制器：订阅协调器快照流，触发安装/修复/卸载/取消，并维护可观察状态。
@MainActor
@Observable
public final class PluginRuntimeController {
    /// 最近一次收到的运行时快照。
    public internal(set) var snapshot: ManagedRuntimeSnapshot = ManagedRuntimeSnapshot(
        runtimeStatus: .notInstalled,
        runtimeBinaryPath: nil,
        runtimeError: nil
    )
    /// 是否已开启快照订阅（`start()` 成功启动订阅后为 true）。
    public private(set) var isStarted = false
    /// 是否正在检查运行时更新。
    public private(set) var isCheckingUpdate = false
    /// 是否正在回退到上一版本运行时。
    public private(set) var isRollingBack = false
    /// 是否正在安装已发现的运行时更新。
    public private(set) var isInstallingUpdate = false
    /// 是否正在安装或修复托管 Bun 运行时（包括等待独占变更许可阶段）。
    public private(set) var isInstallingRuntime = false
    /// 是否正在卸载托管 Bun 运行时（包括等待独占变更许可阶段）。
    public private(set) var isUninstalling = false
    /// 是否正在刷新远端插件市场索引。
    public internal(set) var isRefreshingCatalog = false

    /// 托管运行时服务端口。
    @ObservationIgnored let service: any ManagedRuntimeServicing
    /// Toast 展示回调（由组合根或测试注入）。
    @ObservationIgnored let showToast: @MainActor (String, ToastKind) -> Void
    /// Agent 绑定钩子；组合根注入，测试可注入 fake。
    @ObservationIgnored let agentHooks: PluginAgentBindingHooks?
    /// 快照流订阅任务。
    @ObservationIgnored private var streamTask: Task<Void, Never>?
    /// 当前订阅会话标识；用于丢弃被 `stop()` 或后续 `start()` 取代的旧启动流程。
    @ObservationIgnored private var startToken: UUID?

    /// 创建控制器。
    /// - Parameters:
    ///   - service: 托管运行时服务端口。
    ///   - showToast: 操作失败时的提示回调。
    ///   - agentHooks: 插件绑定 Agent 的宿主闭包；nil 时仅管理插件本身。
    public init(
        service: any ManagedRuntimeServicing,
        showToast: @escaping @MainActor (String, ToastKind) -> Void,
        agentHooks: PluginAgentBindingHooks? = nil
    ) {
        self.service = service
        self.showToast = showToast
        self.agentHooks = agentHooks
    }

    /// 运行时错误的展示文本：稳定错误码 + 本地化消息，并在存在时附加结构化诊断。
    public func runtimeErrorDescription(_ error: RuntimeManagementError) -> String {
        PluginFailureDescription.format(
            code: error.code.rawValue,
            message: error.message,
            diagnostic: error.diagnostic
        )
    }

    /// 对账本地状态并开始订阅快照流（幂等）。
    public func start() async {
        guard !isStarted else { return }
        isStarted = true
        let token = UUID()
        startToken = token
        let initial = await service.reconcileOnLaunch()
        guard isStarted, startToken == token, !Task.isCancelled else {
            if startToken == token {
                isStarted = false
                startToken = nil
            }
            return
        }
        snapshot = initial
        let stream = await service.snapshotStream()
        guard isStarted, startToken == token, !Task.isCancelled else {
            // 订阅已被取消或取代：消费并取消一次，触发 AsyncStream 的 onTermination，
            // 让协调器移除该订阅者，避免 continuation 永久留在 subscribers 中。
            let discarded = Task { for await _ in stream {} }
            discarded.cancel()
            if startToken == token {
                isStarted = false
                startToken = nil
            }
            return
        }
        streamTask = Task { [weak self] in
            for await value in stream {
                guard !Task.isCancelled, let self else { break }
                self.snapshot = value
            }
        }
    }

    /// 取消快照订阅并允许之后重新 `start()`。
    public func stop() {
        startToken = nil
        streamTask?.cancel()
        streamTask = nil
        isStarted = false
    }

    /// 当前运行时状态。
    public var runtimeStatus: BunRuntimeStatus {
        snapshot.runtimeStatus
    }

    /// 是否有运行时操作（安装/卸载，包括等待独占变更许可阶段）正在进行。
    public var isWorking: Bool {
        if isInstallingRuntime || isUninstalling { return true }
        switch snapshot.runtimeStatus {
        case .installing, .removing:
            return true
        case .notInstalled, .ready, .broken:
            return false
        }
    }

    /// 安装阶段对应的本地化文本。
    public var stageText: String? {
        guard case let .installing(stage) = snapshot.runtimeStatus else { return nil }
        return Self.localizedStage(stage)
    }

    /// 状态摘要文本。
    public var statusText: String {
        switch snapshot.runtimeStatus {
        case .notInstalled:
            return PGI18n.t("runtime_status_not_installed")
        case .installing:
            return PGI18n.t("runtime_status_installing")
        case .ready:
            return PGI18n.t("runtime_status_ready")
        case .broken:
            return PGI18n.t("runtime_status_broken")
        case .removing:
            return PGI18n.t("runtime_status_removing")
        }
    }

    /// 是否允许发起安装/修复。
    public var canInstall: Bool {
        if isWorking || isCheckingUpdate || isRollingBack || isInstallingUpdate { return false }
        return true
    }

    /// 是否已就绪（允许卸载）。
    public var isReady: Bool {
        if case .ready = snapshot.runtimeStatus { return true }
        return false
    }

    /// 是否允许卸载。
    public var canUninstall: Bool {
        isReady && !isWorking && !isCheckingUpdate && !isRollingBack && !isInstallingUpdate
    }

    /// 是否允许取消安装。
    public var canCancel: Bool {
        guard !isCheckingUpdate, !isRollingBack else { return false }
        if case .installing = snapshot.runtimeStatus { return true }
        return false
    }

    /// 是否允许检查运行时更新。
    public var canCheckUpdate: Bool {
        guard !isWorking, !isCheckingUpdate, !isRollingBack, !isInstallingUpdate else { return false }
        switch snapshot.runtimeStatus {
        case .ready, .broken: return true
        case .installing, .notInstalled, .removing: return false
        }
    }

    /// 是否允许安装已发现的运行时更新。
    public var canInstallUpdate: Bool {
        !isWorking && !isCheckingUpdate && !isRollingBack && !isInstallingUpdate
            && snapshot.availableRuntimeUpdate != nil
    }

    /// 是否允许回退到上一版本运行时。
    public var canRollback: Bool {
        !isWorking && !isCheckingUpdate && !isRollingBack && !isInstallingUpdate
            && snapshot.previousRuntimeInstallation != nil
    }

    /// 安装或修复托管 Bun 运行时。
    public func install() async {
        guard !isInstallingRuntime, !isUninstalling, !isCheckingUpdate, !isRollingBack,
              !isInstallingUpdate, !isWorking else { return }
        isInstallingRuntime = true
        defer { isInstallingRuntime = false }
        do {
            _ = try await service.installRuntime()
            showToast(PGI18n.t("runtime_installed"), .success)
        } catch is CancellationError {
            // 取消不提示失败，状态由协调器回滚并通过快照发布。
        } catch let error as RuntimeManagementError {
            showToast(runtimeErrorDescription(error), .error)
        } catch {
            showToast(SensitiveText.errorDescription(error), .error)
        }
    }

    /// 卸载托管 Bun 运行时；存在占用时显示失败原因。
    public func uninstall() async {
        guard isReady, !isUninstalling, !isInstallingRuntime, !isCheckingUpdate, !isRollingBack,
              !isInstallingUpdate, !isWorking else { return }
        isUninstalling = true
        defer { isUninstalling = false }
        do {
            try await service.uninstallRuntime()
            showToast(PGI18n.t("runtime_uninstalled"), .success)
        } catch is CancellationError {
            // 取消不提示失败，状态由协调器回滚并通过快照发布。
        } catch let error as RuntimeManagementError {
            showToast(runtimeErrorDescription(error), .error)
        } catch {
            showToast(SensitiveText.errorDescription(error), .error)
        }
    }

    /// 请求取消正在进行的安装。
    public func cancel() async {
        await service.cancelRuntimeOperation()
    }

    /// 检查托管 Bun 更新并提示结果。
    public func checkForUpdate() async {
        guard !isCheckingUpdate, !isRollingBack, !isInstallingUpdate, !isWorking else { return }
        isCheckingUpdate = true
        defer { isCheckingUpdate = false }
        do {
            if let update = try await service.checkRuntimeUpdate() {
                showToast(PGI18n.t("runtime_update_found") + " " + update.plan.version, .info)
            } else {
                showToast(PGI18n.t("runtime_update_checked"), .info)
            }
        } catch is CancellationError {
            // 取消不提示失败。
        } catch let error as RuntimeManagementError {
            showToast(runtimeErrorDescription(error), .error)
        } catch {
            showToast(SensitiveText.errorDescription(error), .error)
        }
    }

    /// 安装最近一次检查发现的运行时更新。
    public func installUpdate() async {
        guard !isInstallingUpdate, !isCheckingUpdate, !isRollingBack, !isWorking,
              !isInstallingRuntime, !isUninstalling else { return }
        isInstallingUpdate = true
        defer { isInstallingUpdate = false }
        do {
            let installation = try await service.installAvailableRuntimeUpdate()
            showToast(PGI18n.t("runtime_updated") + " " + installation.version, .success)
        } catch is CancellationError {
            // 取消不提示失败，协调器已恢复原状态。
        } catch let error as RuntimeManagementError {
            showToast(runtimeErrorDescription(error), .error)
        } catch {
            showToast(SensitiveText.errorDescription(error), .error)
        }
    }

    /// 回退到保留的上一版本运行时。
    public func rollback() async {
        guard !isRollingBack, !isCheckingUpdate, !isInstallingUpdate, !isWorking else { return }
        isRollingBack = true
        defer { isRollingBack = false }
        do {
            let installation = try await service.rollbackRuntime()
            showToast(PGI18n.t("runtime_rolled_back") + " " + installation.version, .success)
        } catch is CancellationError {
            // 取消不提示失败。
        } catch let error as RuntimeManagementError {
            showToast(runtimeErrorDescription(error), .error)
        } catch {
            showToast(SensitiveText.errorDescription(error), .error)
        }
    }

    /// 运行时安装阶段本地化文本。
    /// - Parameter stage: 安装阶段。
    /// - Returns: 当前语言的阶段名称。
    static func localizedStage(_ stage: BunRuntimeInstallStage) -> String {
        switch stage {
        case .checkingEnvironment: return PGI18n.t("runtime_stage_checking_environment")
        case .downloading: return PGI18n.t("runtime_stage_downloading")
        case .verifyingChecksum: return PGI18n.t("runtime_stage_verifying_checksum")
        case .extracting: return PGI18n.t("runtime_stage_extracting")
        case .verifyingArchitecture: return PGI18n.t("runtime_stage_verifying_architecture")
        case .selfTesting: return PGI18n.t("runtime_stage_self_testing")
        case .committing: return PGI18n.t("runtime_stage_committing")
        }
    }
}
