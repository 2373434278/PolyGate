import AppKit
import Foundation
import Observation
import PolyGateCore
import PolyGateDomain

/// `@MainActor @Observable` 界面模型：订阅 EventBus、合并事件、驱动管道/检查器/Agents/设置。
@MainActor
@Observable
public final class AppModel {
    // MARK: - 可观察状态

    /// 网关当前运行状态（停止 / 运行中及实际端口 / 失败原因）。
    public var gatewayStatus: GatewayStatus = .stopped
    /// 网关失败的详细原因；成功启动或停止时清空。
    public var gatewayFailureReason: String?
    /// 已注册的 Agent 列表，按名称、id 排序（`refreshAgents` 后更新）。
    public var agents: [AgentConfig] = [] {
        didSet {
            if agents != oldValue {
                agentNameCache = nil
                visibleRowsCacheRevision = nil
            }
        }
    }
    /// Agent id → 名称缓存；由 `agents` 变更时失效，避免渲染循环内反复线性扫描。
    @ObservationIgnored var agentNameCache: [String: String]?
    /// `rows` 每次被替换时递增，用于派生结果缓存的键。
    @ObservationIgnored var rowsRevision = 0
    /// 最近一次 `visibleRows` 计算对应的 `rowsRevision`。
    @ObservationIgnored var visibleRowsCacheRevision: Int?
    /// 最近一次 `visibleRows` 计算结果；筛选输入或 `rows` 变化时失效。
    @ObservationIgnored var visibleRowsCacheValue: [PipelineRow] = []
    /// 历史刷新请求序号；仅最新一次刷新可以结束 loading 或写入结果。
    @ObservationIgnored var historyRefreshSequence = 0
    /// 当前生效的网关配置；运行时未装配时为 nil。
    public var config: GatewayConfig?
    /// 设置页端口输入框草稿；「保存并启动」时校验并写回配置。
    public var portDraft: String = String(GatewayConfig.defaultPort)
    /// 设置页可调网关限额输入草稿；「保存限额并应用」时校验并写回配置。
    public var limitsDraft: GatewayLimitsDraft = GatewayLimitsDraft()
    /// 调用快照表（调用 ID → 快照），由 `PipelineProjection` 同步投影。
    public var snapshots: [String: InvocationSnapshot] = [:]
    /// 管道行（快照对应行数据），与 `snapshots` 同步更新。
    public var rows: [PipelineRow] = []
    /// 每个调用的时间线条目列表（调用 ID → 条目）。
    public var timelines: [String: [TimelineEntry]] = [:]
    /// 尚未答复的 ACP 权限请求；答复后由事件归约移除。
    public var pendingPermissions: [PermissionRequest] = []
    /// 是否允许「清除已结束调用」按钮（由管道状态投影）。
    public var clearFinishedEnabled = false
    /// 检查器当前选中的调用 ID；nil 表示无选中。
    public var selectedInvocationID: String?
    /// 当前侧边栏页面。
    public var selectedPage: SidebarPage = .pipeline
    /// 配置或 agents 文件损坏时的阻断横幅；存在时网关不启动。
    public var fatalBanner: FatalBanner?
    /// 端口占用横幅（持久，问题解决前不可关闭）。
    public var portInUseMessage: String?
    /// 其它错误横幅（可关闭）。
    public var errorBanner: String?
    /// 是否正在执行网关启动流程（防重入）。
    public var isStartingGateway = false
    /// 是否正在保存并应用限额（防重入）。
    public var isApplyingLimits = false

    // MARK: - 会话流 / 协议 / 上下文 / Token 审计

    /// 每个调用的会话条目流（调用 ID → 条目列表）。
    public var sessionItems: [String: [SessionItem]] = [:]
    /// 每个调用的子代理会话记录（调用 ID → 记录列表，保持首次出现顺序）。
    public var subagents: [String: [SubagentSessionRecord]] = [:]
    /// 每个调用的 ACP 协议帧记录（调用 ID → 帧列表）。
    public var protocolFrames: [String: [ProtocolFrame]] = [:]
    /// 每个调用的上下文用量快照（调用 ID → 快照）。
    public var contextUsage: [String: ContextUsageSnapshot] = [:]
    /// 每个 Agent 的观测信息（模型列表、当前模型等，Agent id → 信息）。
    public var observedAgents: [String: AgentObservedInfo] {
        get { modelCatalog.observedAgents }
        set { modelCatalog.mergeObservedAgents(newValue) }
    }
    /// 正在探测模型列表的 Agent（仅含探测任务进行中的 Agent，见 `ModelCatalogController.loadingAgents`）。
    public var modelLoadingAgents: Set<String> { modelCatalog.loadingAgents }
    /// 最近一次模型探测失败原因（Agent id → 可读错误）。
    public var modelLoadErrors: [String: String] { modelCatalog.loadErrors }
    /// Token 审计记录（活动记录优先、创建时间倒序），由事件与 `refreshTokenAudits` 合并更新。
    public var tokenAudits: [TokenAuditRecord] = []
    /// 已通过裁剪事件淘汰的审计记录 id；用于阻止刷新期间拿到的旧快照将被裁剪记录重新合并回来。
    var prunedTokenAuditIDs: Set<String> = []
    /// 每个目标 Agent 的累计运行统计（调用数、成败数、总耗时、最近错误）。
    public var agentStats: [String: AgentRunStats] = [:]

    // MARK: - 管道交互状态

    /// 右侧检查器是否展开。
    public var inspectorOpen = false
    /// 检查器当前标签页（默认会话）。
    public var inspectorTab: InspectorTab = .session
    /// 管道聚焦（放大查看）的调用 ID；nil 表示未聚焦。
    public var focusInvocationID: String?
    /// 管道视图模式（拓扑图 / 列表等）。
    public var pipeViewMode: PipelineViewMode = .topo
    /// 管道搜索框文本（按 Agent 名、提示词、调用 ID、路径匹配）。
    public var pipeSearchText: String = "" {
        didSet { if pipeSearchText != oldValue { visibleRowsCacheRevision = nil } }
    }
    /// 管道状态筛选条件。
    public var pipeStateFilter: InvocationFilter = .all {
        didSet { if pipeStateFilter != oldValue { visibleRowsCacheRevision = nil } }
    }
    /// 管道按目标 Agent 筛选；nil 表示不筛选。
    public var pipeAgentFilter: String? {
        didSet { if pipeAgentFilter != oldValue { visibleRowsCacheRevision = nil } }
    }
    /// 被预检拦截的调用草稿记录（最新在前，最多保留 8 条）。
    public var precheckRejects: [PrecheckReject] {
        get { invokeFlow.precheckRejects }
        set { invokeFlow.precheckRejects = newValue }
    }
    /// 「发起调用」弹窗的草稿；nil 表示弹窗关闭。
    public var invokeDraft: InvokeDraft? {
        get { invokeFlow.draft }
        set { invokeFlow.draft = newValue }
    }
    /// 最近一次验票结果。
    public var authProbe: AuthProbeResult? {
        get { tokenProbe.authProbe }
        set { tokenProbe.authProbe = newValue }
    }
    /// 是否正在执行验票请求（防重入）。
    public var isProbing: Bool {
        get { tokenProbe.isProbing }
        set { tokenProbe.isProbing = newValue }
    }
    /// 当前 toast 状态；约 2.4 秒后自动清空。
    public var toast: ToastState?
    /// 是否明文显示 ingressToken。
    public var revealIngressToken = false
    /// 是否显示全部 token（关闭后仅显示活动 token）。
    public var showAllTokens = false

    // MARK: - 界面偏好与联网资源库

    /// 界面主题（auto / light / dark），通过 `applyAppearance` 修改。
    public var appearance: PGAppearance {
        preferences.appearance
    }
    /// 界面语言（zh-CN / en），通过 `applyLanguage` 修改。
    public var language: PGLanguage {
        preferences.language
    }
    /// 联网资源库状态（搜索、分类、详情表、MCP 接入清单）。
    public let libraryStore: LibraryStore
    /// 调用历史页状态：已加载记录、筛选条件与选中项。
    public let callHistory = CallHistoryController()

    // MARK: - 非观察依赖与内部状态

    /// 持久化界面偏好（主题、语言）的 UserDefaults。
    @ObservationIgnored public let defaults: UserDefaults

    /// 配置读写提供者（「保存并启动」写配置、启动时读配置）。
    @ObservationIgnored public let configProvider: any GatewayConfigurationProviding
    /// 更新服务（查询 GitHub 正式版、下载校验与安装辅助），由组合根注入。
    @ObservationIgnored private let updateService: any AppUpdateServicing
    /// 托管 Bun 运行时服务；由组合根注入，测试可省略。
    @ObservationIgnored private let managedRuntimeService: (any ManagedRuntimeServicing)?
    /// 应用数据目录路径（供资源库、恢复流程等使用）。
    @ObservationIgnored public let dataDirectoryPath: String
    /// 默认工作目录（模型探测与发起调用草稿使用）。
    @ObservationIgnored public let homeDirectoryPath: String
    /// 配置损坏时由 Composition Root 注入的恢复流程。
    @ObservationIgnored public var recoveryHandler: (@MainActor () async -> Void)?
    /// 保存限额后由 Composition Root 注入的运行时重建流程；返回 nil 表示成功，否则返回可读失败原因。
    @ObservationIgnored public var limitsApplyHandler: (@MainActor () async -> String?)?
    /// 自动退出前由 Composition Root 注入的安装闸门；返回当前可安装状态或阻塞原因。
    @ObservationIgnored public var updateInstallGate: (@MainActor () async -> UpdateInstallAvailability)?
    /// 已装配的运行时依赖；nil 表示尚未启动或运行时不可用。
    @ObservationIgnored var runtime: AppRuntime?
    /// 事件归约内部存储，持有快照、行、时间线等原始集合与修订号。
    @ObservationIgnored var store = PipelineProjection()
    /// 拓扑聚合缓存：顶部状态栏与完整拓扑画布共享同一实例，避免重复聚合。
    @ObservationIgnored let topologyGraphCache = TopologyGraphCache()
    /// 菜单栏拓扑小窗缓存：悬停/点击面板与状态项共享同一实例，避免每次渲染重复聚合。
    @ObservationIgnored let topologyPipModelCache = TopologyPipModelCache()
    /// 模型探测、加载状态与观测缓存控制器。
    @ObservationIgnored let modelCatalog: ModelCatalogController
    /// 发起调用弹窗流程控制器（草稿、命令构建、预检与拦截记录）。
    @ObservationIgnored private lazy var invokeFlow: InvokeFlowController = {
        InvokeFlowController(
            homeDirectoryPath: self.homeDirectoryPath,
            snapshots: { [weak self] in self?.snapshots ?? [:] },
            agents: { [weak self] in self?.agents ?? [] },
            resolveModelChoice: { [weak self] agentID, modelID in
                guard let self else {
                    return ModelChoice(ok: false, model: nil, defaultId: "", isDefault: false, options: [], requested: modelID ?? "")
                }
                return self.resolveModelChoice(agentID: agentID, modelID: modelID)
            },
            agentName: { [weak self] id in self?.agentName(id) ?? id },
            runtime: { [weak self] in self?.runtime }
        )
    }()
    /// 界面偏好控制器（主题 / 语言）。
    @ObservationIgnored private lazy var preferences: PreferencesController = {
        PreferencesController(
            defaults: self.defaults,
            showToast: { [weak self] text, kind in self?.showToast(text, kind: kind) }
        )
    }()
    /// 托管运行时界面控制器；组合根注入服务后创建，否则为 nil。
    @ObservationIgnored public private(set) lazy var runtimeController: PluginRuntimeController? = {
        guard let service = self.managedRuntimeService else { return nil }
        let hooks = PluginAgentBindingHooks(
            listAgents: { [weak self] in self?.agents ?? [] },
            bindAgent: { [weak self] manifest in
                guard let self else { throw AgentEditError.notReady }
                if let existing = self.agents.first(where: {
                    $0.pluginID == manifest.id
                        || ($0.libraryId == manifest.id
                            && $0.command.hasPrefix(AgentConfig.pluginCommandSentinelPrefix))
                }) {
                    var updated = existing
                    updated.command = AgentConfig.pluginCommandSentinel(for: manifest.id)
                    updated.enabled = true
                    updated.icon = manifest.icon ?? existing.icon
                    updated.libraryId = manifest.id
                    updated.pluginID = manifest.id
                    if updated != existing {
                        guard !self.hasActiveInvocation(agentID: existing.id) else {
                            throw AgentEditError.activeInvocation
                        }
                        try await self.updateAgent(updated)
                    }
                    return updated
                }
                return try await self.addAgent(
                    name: manifest.name,
                    command: AgentConfig.pluginCommandSentinel(for: manifest.id),
                    arguments: [],
                    enabled: true,
                    icon: manifest.icon,
                    libraryId: manifest.id,
                    pluginID: manifest.id
                )
            },
            unbindAgents: { [weak self] pluginID in
                guard let self else { throw AgentEditError.notReady }
                let bound = self.agents.filter {
                    $0.pluginID == pluginID
                        || ($0.libraryId == pluginID
                            && $0.command.hasPrefix(AgentConfig.pluginCommandSentinelPrefix))
                }
                if bound.contains(where: { self.hasActiveInvocation(agentID: $0.id) }) {
                    throw AgentEditError.activeInvocation
                }
                for agent in bound {
                    try await self.deleteAgent(id: agent.id)
                }
            },
            openInvokeDraft: { [weak self] agentID in
                self?.openInvokeDraft(targetAgentID: agentID)
            }
        )
        return PluginRuntimeController(
            service: service,
            showToast: { [weak self] text, kind in self?.showToast(text, kind: kind) },
            agentHooks: hooks
        )
    }()
    /// 启动托管运行时控制器并订阅快照流；未注入服务时为空操作。
    public func startRuntimeController() async {
        await runtimeController?.start()
    }

    /// 取消托管运行时快照订阅；运行时重建或退出时调用。
    public func stopRuntimeController() {
        runtimeController?.stop()
    }
    /// 自动更新控制器（版本检查、暂存、等待空闲、安装重启与自动调度）。
    @ObservationIgnored public lazy var updateController: UpdateController = {
        UpdateController(
            service: self.updateService,
            defaults: self.defaults,
            canInstallNow: { [weak self] in
                guard let self else { return .blocked }
                return await self.canInstallUpdateNow()
            },
            requestRelaunch: {
                // 必须脱离当前 MainActor 任务再调用 terminate：applicationShouldTerminate
                // 返回 .terminateLater 后需要主 actor 运行收尾任务并回复系统，若在主 actor
                // 任务内同步调用，嵌套等待循环会阻塞该任务而无法执行回复。使用 common 模式，
                // 避免菜单/窗口事件追踪期间默认模式回调被延迟。
                RunLoop.main.perform(inModes: [.common]) {
                    MainActor.assumeIsolated {
                        NSApp.terminate(nil)
                    }
                }
            },
            showToast: { [weak self] text, kind in self?.showToast(text, kind: kind) }
        )
    }()
    /// Token 验票控制器（依赖通过闭包注入）。
    @ObservationIgnored private lazy var tokenProbe: TokenProbeController = {
        TokenProbeController(
            runtime: { [weak self] in self?.runtime },
            ingressToken: { [weak self] in self?.ingressToken ?? "" },
            mcpURLString: { [weak self] in self?.mcpURLString ?? "" },
            isGatewayRunning: { [weak self] in self?.isGatewayRunning ?? false },
            agentName: { [weak self] agentID in self?.agentName(agentID) ?? agentID },
            showToast: { [weak self] text, kind in self?.showToast(text, kind: kind) },
            runtimeGeneration: { [weak self] in self?.runtimeGeneration ?? 0 }
        )
    }()
    /// EventBus 实时流订阅任务。
    @ObservationIgnored private var subscriptionTask: Task<Void, Never>?
    /// 待执行的文本合并刷新任务（约 20 Hz）。
    @ObservationIgnored var textFlushTask: Task<Void, Never>?
    /// 文本合并刷新间隔（默认 50 毫秒）。
    @ObservationIgnored let textFlushInterval: Duration
    /// 是否已订阅事件流并启动网关（`start()` 防重入）。
    @ObservationIgnored private var didStart = false
    /// 已计入 `agentStats` 的终态调用 ID，避免重复计数。
    @ObservationIgnored var countedTerminalIDs: Set<String> = []
    /// 是否已完成首次管道自动选中。
    @ObservationIgnored var didAutoSelect = false
    /// 真实调用启动后、快照到达前待选中的调用 ID。
    @ObservationIgnored var pendingSelectInvocationID: String?
    /// 运行时代际；重装运行时后递增，用于忽略旧异步结果。
    @ObservationIgnored var runtimeGeneration = 0
    /// Agents 刷新序号；保证同一运行时内后发起的刷新结果不被旧快照覆盖。
    @ObservationIgnored var agentRefreshSequence = 0
    /// `install` 后异步刷新 Agents 与 Token 审计的任务。
    @ObservationIgnored private var refreshTask: Task<Void, Never>?
    /// 调用历史刷新任务；运行时切换或退出时取消。
    @ObservationIgnored var historyRefreshTask: Task<Void, Never>?
    /// 进行中的真实调用任务（任务 ID → 任务），`install`/`shutdown` 时取消。
    @ObservationIgnored private var invokeTasks: [UUID: Task<Void, Never>] = [:]
    /// 资源库动作控制器（安装、卸载、同步、调用、复制）；初始化末尾装配。
    @ObservationIgnored private var libraryActionsController: LibraryActionsController?
    /// 上次从 `store` 投影到可观察状态时各集合的修订号，用于增量同步。
    @ObservationIgnored var syncedRevisions = PipelineCollectionRevisions()
    /// toast 自动清除任务。
    @ObservationIgnored private var toastTask: Task<Void, Never>?
    /// 文本合并发布次数（测试用）。
    @ObservationIgnored var textFlushCount = 0

    /// 初始化界面模型：读取已保存的主题/语言偏好并注入运行时（如有）。
    /// - Parameters:
    ///   - configProvider: 配置读写提供者。
    ///   - dataDirectoryPath: 应用数据目录路径。
    ///   - runtime: 可选的已装配运行时；提供时立即同步配置与端口草稿。
    ///   - textFlushInterval: 高频文本事件的合并发布间隔。
    ///   - defaults: 偏好存储，默认 `.standard`。
    ///   - homeDirectoryPath: 默认工作目录（模型探测与调用草稿使用）。
    ///   - libraryStore: 资源库存储，必须由组合根注入。
    public init(
        configProvider: any GatewayConfigurationProviding,
        dataDirectoryPath: String,
        homeDirectoryPath: String,
        runtime: AppRuntime? = nil,
        textFlushInterval: Duration = .milliseconds(50),
        defaults: UserDefaults = .standard,
        libraryStore: LibraryStore,
        updateService: any AppUpdateServicing,
        managedRuntimeService: (any ManagedRuntimeServicing)? = nil
    ) {
        self.configProvider = configProvider
        self.updateService = updateService
        self.managedRuntimeService = managedRuntimeService
        self.dataDirectoryPath = dataDirectoryPath
        self.homeDirectoryPath = homeDirectoryPath
        self.modelCatalog = ModelCatalogController(homeDirectoryPath: homeDirectoryPath)
        self.textFlushInterval = textFlushInterval
        self.defaults = defaults
        let resolvedLibraryStore = libraryStore
        self.libraryStore = resolvedLibraryStore
        _ = self.preferences
        applyStoredAppearanceToApplication()
        if let runtime {
            self.runtime = runtime
            self.config = runtime.config
            self.portDraft = String(runtime.config.port)
            self.limitsDraft = GatewayLimitsDraft(config: runtime.config)
        }
        self.libraryActionsController = LibraryActionsController(
            libraryStore: resolvedLibraryStore,
            listAgents: { [weak self] in self?.agents ?? [] },
            addAgent: { [weak self] name, command, arguments, icon, libraryId in
                guard let self else { throw AgentEditError.notReady }
                return try await self.addAgent(
                    name: name,
                    command: command,
                    arguments: arguments,
                    enabled: true,
                    icon: icon,
                    libraryId: libraryId
                )
            },
            updateAgent: { [weak self] config in
                guard let self else { throw AgentEditError.notReady }
                try await self.updateAgent(config)
            },
            deleteAgent: { [weak self] id in
                guard let self else { throw AgentEditError.notReady }
                try await self.deleteAgent(id: id)
            },
            hasActiveInvocation: { [weak self] agentID in self?.hasActiveInvocation(agentID: agentID) ?? false },
            openInvokeDraft: { [weak self] agentID in self?.openInvokeDraft(targetAgentID: agentID) },
            showToast: { [weak self] text, kind in self?.showToast(text, kind: kind) }
        )
        if runtime != nil {
            scheduleHistoryRefresh()
        }
    }

    // MARK: - 界面偏好（主题 / 语言）

    /// 把当前已保存的外观应用到 NSApp；启动早期 NSApp 尚未就绪时为空操作，由 AppDelegate 启动回调再次调用。
    public func applyStoredAppearanceToApplication() {
        preferences.applyStoredAppearanceToApplication()
    }

    /// 切换主题：写偏好、应用 NSApp 外观并 toast（对应原型 `Prefs.applyTheme`）。
    public func applyAppearance(_ mode: PGAppearance) {
        preferences.applyAppearance(mode)
    }

    /// 切换界面语言：写偏好并 toast（对应原型 `Prefs.applyLanguage`）。
    public func applyLanguage(_ lang: PGLanguage) {
        preferences.applyLanguage(lang)
    }

    // MARK: - 联网资源库动作

    /// 绑定给资源库视图的交互动作闭包集合（安装、卸载、同步、调用、复制等）。
    public var libraryActions: LibraryActions {
        libraryActionsController?.actions ?? LibraryActions()
    }

    // MARK: - 模型选择 / 切换

    /// 目标 Agent 在 ACP 会话中上报的可选模型（仅有 models id 时按 id 兜底合成）。
    public func modelOptions(forAgentID agentID: String) -> [ModelInfo] {
        modelCatalog.modelOptions(forAgentID: agentID)
    }

    /// 是否正在等待/执行模型列表探测（用于 New Call 弹窗的加载态）。
    public func isLoadingModels(forAgentID agentID: String) -> Bool {
        let isEnabled = agents.first(where: { $0.id == agentID })?.enabled ?? false
        return modelCatalog.isLoading(forAgentID: agentID, isEnabled: isEnabled)
    }

    /// 最近一次模型探测失败原因；无失败时为 nil。
    public func modelLoadError(forAgentID agentID: String) -> String? {
        modelCatalog.loadError(forAgentID: agentID)
    }

    /// Agent 当前模型（已上报的 currentModel，过滤占位值 unknown）。
    public func currentModel(forAgentID agentID: String) -> String {
        modelCatalog.currentModel(forAgentID: agentID)
    }

    /// 从 Agent 会话探测模型列表。同一 Agent 只自动探测一次；`force` 用于失败后重试。
    public func loadModels(forAgentID agentID: String, force: Bool = false) async {
        guard let runtime else { return }
        let coordinator = runtime.coordinator
        await modelCatalog.loadModels(
            forAgentID: agentID,
            force: force,
            enabledAgentIDs: Set(agents.lazy.filter(\.enabled).map(\.id)),
            probe: { agentID, cwd in
                await coordinator.probeAgentObservation(agentID: agentID, cwd: cwd)
            }
        )
    }

    /// 为所有已启用且尚未探测的 Agent 预取模型列表（启动、刷新 Agent 后调用）。
    public func prefetchAgentModels() {
        guard let runtime else { return }
        let coordinator = runtime.coordinator
        modelCatalog.prefetchAgentModels(
            agentIDs: agents.filter(\.enabled).map(\.id),
            probe: { agentID, cwd in
                await coordinator.probeAgentObservation(agentID: agentID, cwd: cwd)
            }
        )
    }

    /// 解析模型选择（对应原型 `PG.resolveModelChoice`）。
    public func resolveModelChoice(agentID: String, modelID: String?) -> ModelChoice {
        modelCatalog.resolveModelChoice(agentID: agentID, modelID: modelID)
    }

    /// 主动切换活动调用的模型（仅本次调用生效）；守卫与 toast 文案对应原型 `switchInvocationModel`。
    public func switchInvocationModel(invocationID: String, modelID: String) async {
        guard let snapshot = snapshots[invocationID] else { return }
        if snapshot.isTerminal {
            showToast(PGI18n.t("call_finished_the_model_can_no_longer_be_switched"), kind: .warning)
            return
        }
        let target = modelID.trimmingCharacters(in: .whitespacesAndNewlines)
        if target.isEmpty || target == snapshot.model { return }
        let choice = resolveModelChoice(agentID: snapshot.targetAgentID, modelID: target)
        if !choice.ok {
            showToast(PGI18n.t("模型不可用：\(target)（目标 Agent 未上报该模型）"), kind: .error)
            return
        }
        guard let runtime else { return }
        let generation = runtimeGeneration
        let oldLabel = snapshot.model ?? PGI18n.t("not_reported")
        let newLabel = choice.model?.name ?? target
        do {
            _ = try await runtime.coordinator.switchModel(invocationID: invocationID, modelID: target)
            guard !Task.isCancelled, runtimeGeneration == generation else { return }
            showToast(PGI18n.t("已为「\(agentName(snapshot.targetAgentID))」切换模型：\(oldLabel) → \(newLabel)"), kind: .success)
        } catch let error as GatewayError {
            guard !Task.isCancelled, runtimeGeneration == generation else { return }
            switch error.code {
            case .invalidArgument, .modelUnavailable:
                showToast(SensitiveText.singleLineRedacted(error.message), kind: .warning)
            default:
                showToast(SensitiveText.singleLineRedacted(error.message), kind: .error)
            }
        } catch {
            guard !Task.isCancelled, runtimeGeneration == generation else { return }
            showToast(SensitiveText.errorDescription(error), kind: .error)
        }
    }

    // MARK: - 装配与启动

    /// 查询当前是否可安全退出并安装更新；只转发组合根注入的闸门，无闸门时返回 `.blocked`。
    public func canInstallUpdateNow() async -> UpdateInstallAvailability {
        guard let updateInstallGate else { return .blocked }
        return await updateInstallGate()
    }

    /// 安装运行时（首次启动或损坏文件恢复后）。
    public func install(runtime: AppRuntime) {
        subscriptionTask?.cancel()
        subscriptionTask = nil
        textFlushTask?.cancel()
        textFlushTask = nil
        refreshTask?.cancel()
        refreshTask = nil
        historyRefreshTask?.cancel()
        historyRefreshTask = nil
        libraryActionsController?.cancelSync()
        for task in invokeTasks.values { task.cancel() }
        invokeTasks = [:]
        syncedRevisions = PipelineCollectionRevisions()
        runtimeGeneration += 1
        didStart = false
        isStartingGateway = false
        prunedTokenAuditIDs = []
        modelCatalog.resetAll()

        self.runtime = runtime
        self.config = runtime.config
        self.portDraft = String(runtime.config.port)
        self.limitsDraft = GatewayLimitsDraft(config: runtime.config)
        self.store = PipelineProjection()
        self.snapshots = [:]
        self.rows = []
        self.rowsRevision += 1
        self.timelines = [:]
        self.pendingPermissions = []
        self.clearFinishedEnabled = false
        self.selectedInvocationID = nil
        self.inspectorOpen = false
        self.inspectorTab = .session
        self.focusInvocationID = nil
        self.pipeViewMode = .topo
        self.pipeSearchText = ""
        self.pipeStateFilter = .all
        self.pipeAgentFilter = nil
        self.precheckRejects = []
        self.invokeDraft = nil
        self.authProbe = nil
        self.isProbing = false
        self.toast = nil
        self.sessionItems = [:]
        self.subagents = [:]
        self.protocolFrames = [:]
        self.contextUsage = [:]
        self.tokenAudits = []
        self.agentStats = [:]
        self.callHistory.reset()
        self.countedTerminalIDs = []
        self.didAutoSelect = false
        self.pendingSelectInvocationID = nil
        self.gatewayStatus = .stopped
        self.gatewayFailureReason = nil
        self.portInUseMessage = nil
        self.errorBanner = nil
        let generation = runtimeGeneration
        refreshTask?.cancel()
        refreshTask = Task { [weak self] in
            guard let self else { return }
            await self.refreshAgents()
            guard !Task.isCancelled, self.runtimeGeneration == generation else { return }
            await self.refreshTokenAudits()
            guard !Task.isCancelled, self.runtimeGeneration == generation else { return }
            self.refreshTask = nil
        }
        scheduleHistoryRefresh()
    }

    /// 先订阅 EventBus（快照 + 实时流），再按需启动网关。
    /// - Parameter autoStartGateway: 为 false 时只订阅事件与刷新 Agents，不自动启动网关（用于限额应用后保持原停止状态）。
    public func start(autoStartGateway: Bool = true) async {
        guard let runtime, !didStart else { return }
        let generation = runtimeGeneration
        didStart = true
        await refreshAgents()
        if Task.isCancelled {
            didStart = false
            return
        }
        guard runtimeGeneration == generation else { return }
        // 先订阅再启动：先取快照与游标，再接实时流，避免丢事件
        let subscription = await runtime.eventBus.subscribe()
        if Task.isCancelled {
            didStart = false
            return
        }
        guard runtimeGeneration == generation else { return }
        for event in subscription.snapshot {
            guard runtimeGeneration == generation else { return }
            ingest(event)
        }
        let stream = subscription.stream
        subscriptionTask = Task { [weak self] in
            for await event in stream {
                guard !Task.isCancelled else { break }
                guard let self else { break }
                self.ingest(event)
            }
        }
        if autoStartGateway {
            await startGateway()
        }
    }

    /// 取消全部订阅与子任务并作废运行时代际；不停止网关本身。
    public func shutdown() async {
        subscriptionTask?.cancel()
        subscriptionTask = nil
        textFlushTask?.cancel()
        textFlushTask = nil
        refreshTask?.cancel()
        refreshTask = nil
        historyRefreshTask?.cancel()
        historyRefreshTask = nil
        libraryActionsController?.cancelSync()
        stopRuntimeController()
        for task in invokeTasks.values { task.cancel() }
        invokeTasks = [:]
        runtimeGeneration += 1
        didStart = false
        isStartingGateway = false
        modelCatalog.invalidateInFlight()
    }

    // MARK: - 选中 / 聚焦 / Toast

    /// 选中调用并展开检查器；传 nil 等价于关闭检查器。
    public func selectInvocation(_ id: String?) {
        pendingSelectInvocationID = nil
        selectedInvocationID = id
        inspectorOpen = id != nil
    }

    /// 关闭检查器并清空选中。
    public func closeInspector() {
        pendingSelectInvocationID = nil
        selectedInvocationID = nil
        inspectorOpen = false
    }

    /// 打开完整拓扑画布：切到管道页并进入拓扑模式；传入 ID 时选中该调用并展开检查器，否则关闭检查器。
    public func openTopology(selecting invocationID: String? = nil) {
        selectedPage = .pipeline
        pipeViewMode = .topo
        focusInvocationID = nil
        if let invocationID {
            selectInvocation(invocationID)
        } else {
            closeInspector()
        }
    }

    /// 进入指定调用的聚焦（放大）视图。
    public func openFocus(_ id: String) {
        focusInvocationID = id
    }

    /// 退出聚焦视图。
    public func closeFocus() {
        focusInvocationID = nil
    }

    /// 展示一条 toast，并在约 2.4 秒后自动清除；新 toast 会取消上一个定时器。
    public func showToast(_ text: String, kind: ToastKind = .info) {
        let state = ToastState(text: text, kind: kind)
        self.toast = state
        toastTask?.cancel()
        toastTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2.4))
            guard !Task.isCancelled else { return }
            if self?.toast?.id == state.id {
                self?.toast = nil
            }
        }
    }

    // MARK: - 发起调用 / 预检

    /// 打开「发起调用」弹窗：`replay` 时复制草稿（清空预检结果），否则创建新草稿并选择默认目标。
    public func openInvokeDraft(targetAgentID: String? = nil, replay: InvokeDraft? = nil) {
        invokeFlow.open(targetAgentID: targetAgentID, replay: replay)
    }

    /// 关闭「发起调用」弹窗并丢弃草稿。
    public func closeInvokeDraft() {
        invokeFlow.close()
    }

    /// 弹窗内「运行预检」：无副作用，与真实 Chain 顺序一致；失败也记录到预检拦截条。
    public func precheck(_ draft: InvokeDraft) async -> InvokeDraft {
        await invokeFlow.precheck(draft)
    }

    /// 确认发起：先预检；失败记录拦截并保留弹窗，成功关闭弹窗、切到管道并选中新调用。
    @discardableResult
    public func submitInvoke(_ draft: InvokeDraft) async -> InvokePrecheckReport {
        guard let runtime else {
            return InvokePrecheckReport(
                ok: false,
                steps: [],
                code: .agentError,
                message: "runtime_not_ready_yet"
            )
        }
        let cmd: InvokeAgentCommand
        switch invokeFlow.buildCommand(for: draft) {
        case .success(let value):
            cmd = value
        case .failure(let report):
            if let code = report.code {
                recordPrecheckReject(draft: draft, code: code, message: report.message)
            }
            showToast(PGI18n.t(report.message), kind: .error)
            return report
        }
        let report = await runtime.invokeAgent.precheck(cmd)
        guard report.ok else {
            if let code = report.code {
                recordPrecheckReject(draft: draft, code: code, message: report.message)
            }
            showToast(PGI18n.t(report.message), kind: .error)
            return report
        }
        // 预检期间弹窗被取消/替换时不再启动真实调用。
        guard invokeDraft?.id == draft.id else {
            return InvokePrecheckReport(ok: false, steps: report.steps, code: .cancelled, message: "dialog_closed_invocation_cancelled")
        }
        invokeDraft = nil
        selectedPage = .pipeline
        showToast(PGI18n.t("已发起调用：\(agentName(draft.targetAgentID))"), kind: .success)
        let targetID = draft.targetAgentID
        let taskID = UUID()
        let generation = runtimeGeneration
        let task = Task { [weak self] in
            defer { self?.invokeTasks.removeValue(forKey: taskID) }
            guard !Task.isCancelled else { return }
            do {
                _ = try await runtime.invokeAgent.call(cmd) { invocationID in
                    await MainActor.run {
                        guard let self, !Task.isCancelled, self.runtimeGeneration == generation else { return }
                        self.pendingSelectInvocationID = invocationID
                        self.selectedPage = .pipeline
                        self.selectedInvocationID = invocationID
                        self.inspectorOpen = true
                        self.inspectorTab = .session
                        self.focusInvocationID = nil
                        if self.snapshots[invocationID] != nil {
                            self.pendingSelectInvocationID = nil
                        }
                    }
                }
            } catch let error as GatewayError {
                await MainActor.run {
                    guard let self, !Task.isCancelled, self.runtimeGeneration == generation else { return }
                    self.errorBanner = "\(targetID)：\(error.code.rawValue): \(SensitiveText.singleLineRedacted(error.message))"
                    self.showToast(PGI18n.t("调用失败：\(error.code.rawValue)"), kind: .error)
                }
            } catch {
                await MainActor.run {
                    guard let self, !Task.isCancelled, self.runtimeGeneration == generation else { return }
                    let description = SensitiveText.errorDescription(error)
                    self.errorBanner = description
                    self.showToast(description, kind: .error)
                }
            }
        }
        invokeTasks[taskID] = task
        return report
    }

    /// 记录一次预检拦截（去除重复项，保留最新 8 条）。
    public func recordPrecheckReject(draft: InvokeDraft, code: GatewayErrorCode, message: String) {
        invokeFlow.recordReject(draft: draft, code: code, message: message)
    }

    /// 用被拦截草稿重新打开「发起调用」弹窗。
    public func replayPrecheck(_ reject: PrecheckReject) {
        invokeFlow.replay(reject)
    }

    /// 移除指定预检拦截记录。
    public func removePrecheckReject(id: UUID) {
        invokeFlow.removeReject(id: id)
    }

    /// 清空全部预检拦截记录。
    public func clearPrecheckRejects() {
        invokeFlow.clearRejects()
    }

    // MARK: - Token 审计与验票

    /// 从 TokenVault 读取全部审计记录并与现有列表合并（按活动优先、时间倒序）。
    public func refreshTokenAudits() async {
        let generation = runtimeGeneration
        guard let runtime else { return }
        let records = await runtime.tokenVault.allAuditRecords()
        guard !Task.isCancelled, runtimeGeneration == generation else { return }
        // 合并快照与 await 期间新到的事件记录；已裁剪 id 从两者剔除，防止旧快照复活已淘汰记录。
        var merged: [String: TokenAuditRecord] = [:]
        for record in tokenAudits where !prunedTokenAuditIDs.contains(record.id) {
            merged[record.id] = record
        }
        for record in records where !prunedTokenAuditIDs.contains(record.id) {
            if let existing = merged[record.id], existing.revokedAt != nil, record.revokedAt == nil {
                continue
            }
            merged[record.id] = record
        }
        tokenAudits = merged.values.sorted { lhs, rhs in
            if lhs.isActive != rhs.isActive { return lhs.isActive }
            return lhs.createdAt > rhs.createdAt
        }
    }

    /// 对指定短期 token 记录发起一次 `/mcp` initialize 验票。
    public func probeToken(_ record: TokenAuditRecord) async {
        await tokenProbe.probeToken(record)
    }

    /// 对当前 ingressToken 发起一次 `/mcp` initialize 验票。
    public func probeIngressToken() async {
        await tokenProbe.probeIngressToken()
    }
}
