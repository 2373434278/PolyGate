import Foundation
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
    /// 当前已安装并可用的运行时依赖图；构造失败或首次启动完成前为 `nil`。
    private var runtime: AppRuntime?
    /// 首次启动的异步 bootstrap 任务。持有引用仅为在容器生命周期内保持任务存活，不主动取消。
    private var bootstrapTask: Task<Void, Never>?
    /// 防止「恢复默认」被并发触发：恢复流程进行中拒绝后续调用。
    private var isRecovering = false

    /// 同步构造 `ConfigStore`、`AppModel` 并连接恢复回调，随后在独立 `Task` 中启动异步
    /// bootstrap。构造本身不抛出；所有启动失败都通过 `appModel.fatalBanner` 呈现。
    /// 仅需在 `@MainActor` 上调用，且必须保持存活直至 bootstrap 完成。
    init() {
        let store = ConfigStore(dataDirectory: AppPaths.dataDirectory())
        self.configStore = store
        let libraryStore = LibraryStore(
            onlineFetcher: LibraryOnlineFetcher(),
            sourceBuilder: SourceBuildInstaller(),
            systemProbe: SystemAgentDetector()
        )
        let model = AppModel(
            configProvider: store,
            dataDirectoryPath: store.dataDirectory.path,
            homeDirectoryPath: FileManager.default.homeDirectoryForCurrentUser.path,
            libraryStore: libraryStore
        )
        self.appModel = model
        AppDelegate.setAppearanceHandler { [weak model] in
            model?.applyStoredAppearanceToApplication()
        }
        model.recoveryHandler = { [weak self, weak model] in
            guard let self, let model else { return }
            let fileName = model.fatalBanner?.fileName
            await self.recover(model: model, fileName: fileName)
        }
        bootstrapTask = Task { [weak self] in
            await self?.bootstrap()
        }
    }

    /// 解析登录 shell 的 PATH，依次构造运行时、安装运行时并启动 `AppModel`。
    /// 配置损坏时写入可恢复的 `FatalBanner`（`canRecover: true`），其他错误（含旧网关未释放）
    /// 写入不可恢复横幅；均不抛出。启动失败后 `runtime` 保持为 `nil`，网关不会监听。
    private func bootstrap() async {
        let loginPath = await Self.resolveLoginPath()
        do {
            let runtime = try await makeRuntime(loginPath: loginPath)
            try await install(runtime)
            await appModel.start()
        } catch let error as ConfigStoreError where error.isCorrupt {
            appModel.fatalBanner = FatalBanner(
                fileName: error.fileName ?? "config.json",
                message: error.localizedDescription,
                canRecover: true
            )
        } catch {
            appModel.fatalBanner = FatalBanner(
                fileName: (error as? ConfigStoreError)?.fileName ?? "config.json",
                message: error.localizedDescription,
                canRecover: false
            )
        }
    }

    /// 「恢复默认」：把损坏文件改名为 `<name>.corrupt-<timestamp>`，写默认值，重建运行时并启动网关。
    private func recover(model: AppModel, fileName: String?) async {
        guard !isRecovering else { return }
        isRecovering = true
        defer { isRecovering = false }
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
        } catch let error as ConfigStoreError where error.isCorrupt {
            model.fatalBanner = FatalBanner(
                fileName: error.fileName ?? "config.json",
                message: error.localizedDescription,
                canRecover: true
            )
        } catch {
            model.fatalBanner = FatalBanner(
                fileName: (error as? ConfigStoreError)?.fileName ?? "config.json",
                message: error.localizedDescription,
                canRecover: false
            )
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
            try await ensureGatewayReleased(old.gateway)
        }
        self.runtime = runtime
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
            try? await Task.sleep(for: .milliseconds(50))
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

    /// 构造完整运行时依赖图并返回 `AppRuntime`，不启动网关：加载或创建配置 → 构造注册表 →
    /// 构造 TokenVault（写入入口令牌）、EventBus、PermissionBroker、会话工厂、调用协调器、
    /// `InvokeAgent`、`MCPServerHost`、鉴权器与 `GatewayHost`。配置损坏或注册表加载失败会抛出
    /// `ConfigStoreError`，由调用方转成横幅；此方法不修改已安装的运行时。
    private func makeRuntime(loginPath: String) async throws -> AppRuntime {
        let config = try configStore.loadOrCreate()
        let registry = try JSONAgentRegistry(configStore: configStore)
        let limits = GatewayLimits.default

        let tokenVault = TokenVault()
        await tokenVault.addIngressToken(config.ingressToken)

        let eventBus = EventBus(historyLimit: limits.eventHistoryLimit)
        let endpoint = GatewayEndpoint()
        let permissionBroker = PermissionBroker(timeout: limits.permissionTimeout)
        let sessionFactory = ACPAgentSessionFactory(limits: limits, loginPath: loginPath)
        let coordinator = InvocationCoordinator(
            limits: limits,
            registry: registry,
            sessionFactory: sessionFactory,
            tokenVault: tokenVault,
            events: eventBus,
            permissions: permissionBroker,
            endpoint: endpoint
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
        return AppRuntime(
            eventBus: eventBus,
            coordinator: coordinator,
            registry: registry,
            permissionBroker: permissionBroker,
            gateway: gateway,
            invokeAgent: invokeAgent,
            gatewayProbe: GatewayHTTPProbe(),
            tokenVault: tokenVault,
            limits: limits,
            config: config
        )
    }
}
