import Foundation
import PolyGateDomain

/// 提供当前宿主进程 CPU 架构。
public protocol HostArchitectureProviding: Sendable {
    /// 返回当前进程架构；不支持时抛出 `RuntimeManagementError(.archUnsupported, ...)`。
    func currentArchitecture() throws -> BunRuntimeArchitecture
}

/// 安装器写入 staging 并通过校验与自检的 Bun 运行时产物。
public struct VerifiedBunRuntime: Sendable, Equatable {
    /// 位于 staging 目录内、已设置可执行权限的 `bun` 二进制路径。
    public let binaryURL: URL
    /// 自检得到的 Bun 版本号。
    public let version: String

    /// 创建已验证产物。
    /// - Parameters:
    ///   - binaryURL: staging 内 `bun` 二进制路径。
    ///   - version: 自检版本号。
    public init(binaryURL: URL, version: String) {
        self.binaryURL = binaryURL
        self.version = version
    }
}

/// 下载、校验、解压并自检托管 Bun 运行时；所有写入发生在调用方给定的 staging 目录内。
public protocol BunRuntimeInstalling: Sendable {
    /// 按固定计划与当前架构安装运行时到 staging。
    /// - Parameters:
    ///   - plan: 应用内固定运行时计划。
    ///   - architecture: 当前进程架构。
    ///   - stagingDirectory: 已创建的 0700 暂存目录。
    ///   - onStage: 阶段推进回调，用于向 UI 发布进度。
    /// - Returns: 校验与自检通过的产物。
    /// - Throws: `RuntimeManagementError`（安装失败）或 `CancellationError`（取消）。
    func install(
        plan: BunRuntimePlan,
        architecture: BunRuntimeArchitecture,
        stagingDirectory: URL,
        onStage: @escaping @Sendable (BunRuntimeInstallStage) async -> Void
    ) async throws -> VerifiedBunRuntime
}

/// 检查托管 Bun 运行时更新候选：只返回经资产与发布元数据校验的正式版本。
public protocol BunRuntimeUpdateChecking: Sendable {
    /// 查询比当前版本更新的可用运行时。
    /// - Parameters:
    ///   - currentVersion: 当前使用的 Bun 版本号。
    ///   - architecture: 当前宿主架构。
    /// - Returns: 可用更新候选；无更新或未过发布冷静期时返回 `nil`。
    /// - Throws: `RuntimeManagementError(.updateCheckFailed, ...)` 或 `CancellationError`。
    func latestRuntimeUpdate(
        currentVersion: String,
        architecture: BunRuntimeArchitecture
    ) async throws -> BunRuntimeUpdateDescriptor?
}

/// 插件安装目录、状态记录与清单的持久化、一致性校验与原子提交。
public protocol PluginInstallationStoring: Sendable {
    /// 读取已安装插件记录；state 缺失返回空数组，损坏抛 `PLUGIN_CORRUPT_STATE`。
    func loadPluginInstallations() throws -> [PluginInstallation]
    /// 创建新的 0700 插件暂存目录。
    func makePluginStagingDirectory() throws -> URL
    /// 清理指定的插件暂存目录；仅接受暂存根目录内的路径，失败忽略。
    func discardPluginStagingDirectory(_ directory: URL)
    /// 清理插件 `.staging` 与 `.trash` 残留。
    func cleanupPluginTemporaryDirectories()
    /// 确保并返回受管依赖缓存目录（`BUN_INSTALL_CACHE_DIR`）。
    func pluginCacheDirectory() throws -> URL
    /// 按保留策略清理过期的依赖缓存与未完成下载残留。
    /// - Parameter now: 当前时间（测试注入）。
    func prunePluginCache(now: Date)
    /// 原子提交插件版本：写安装标记与清单、移动版本目录并更新状态文件；失败回滚旧版本。
    func commitPluginInstallation(
        _ installation: PluginInstallation,
        manifest: PluginManifest,
        stagingDirectory: URL
    ) throws
    /// 移除插件的状态记录与全部版本目录；失败回滚目录。
    func removePluginInstallation(pluginID: String) throws
    /// 校验插件目录、标记、入口文件与真实路径包含关系；返回 `nil` 表示一致。
    func validatePluginInstallation(_ installation: PluginInstallation) -> String?
    /// 读取并校验插件清单标记；清单缺失、损坏或摘要不匹配时抛错。
    func loadPluginManifest(for installation: PluginInstallation) throws -> PluginManifest
    /// 解析插件入口脚本的绝对路径；路径不安全或元数据非法时抛错。
    func pluginEntryURL(for installation: PluginInstallation) throws -> URL
}

/// 托管运行时目录的持久化、一致性校验与原子提交。
public protocol ManagedRuntimeStoring: Sendable {
    /// 读取活动运行时记录；未安装返回 `nil`，损坏抛 `RUNTIME_CORRUPT_STATE`。
    func loadRuntimeInstallation() throws -> BunRuntimeInstallation?
    /// 读取保留用于回退的上一版本运行时记录；无则返回 `nil`。
    func loadPreviousRuntimeInstallation() throws -> BunRuntimeInstallation?
    /// 原子切换到上一版本运行时（当前版本转为可回退版本），返回新的活动安装记录。
    /// - Throws: `RUNTIME_ROLLBACK_UNAVAILABLE`（无上一版本）、`RUNTIME_CORRUPT_STATE`（上一版本校验失败）。
    func activatePreviousRuntimeInstallation() throws -> BunRuntimeInstallation
    /// 创建新的 0700 暂存目录。
    func makeRuntimeStagingDirectory() throws -> URL
    /// 清理指定的暂存目录；仅接受暂存根目录内的路径，失败忽略。
    func discardRuntimeStagingDirectory(_ directory: URL)
    /// 原子提交运行时：写入标记、切换版本目录并更新状态文件；失败回滚旧版本。
    func commitRuntimeInstallation(
        _ installation: BunRuntimeInstallation,
        stagingDirectory: URL
    ) throws
    /// 移除活动运行时目录与状态记录，供卸载与破损状态清理使用。
    func removeRuntime() throws
    /// 校验安装目录、标记文件与二进制可执行性；返回 `nil` 表示一致，否则返回原因。
    func validateRuntimeInstallation(_ installation: BunRuntimeInstallation) -> String?
    /// 解析安装对应的 `bun` 二进制绝对路径；路径不安全或版本非法时抛错。
    func runtimeBinaryURL(for installation: BunRuntimeInstallation) throws -> URL
    /// 清理 `.staging` 与 `.trash` 残留。
    func cleanupRuntimeTemporaryDirectories()
    /// 清理运行时安装缓存目录。
    func cleanupRuntimeCache()
}

/// 独占变更许可：持有者承诺在释放前完成状态切换，期间阻止新的调用准入。
public struct ManagedRuntimeMutationLease: Sendable {
    /// 释放许可的异步闭包；必须且仅需调用一次（重复调用为空操作）；任何提前退出路径遗漏释放都会长期阻塞后续变更。
    public let release: @Sendable () async -> Void

    /// 创建许可。
    /// - Parameter release: 释放闭包。
    public init(release: @escaping @Sendable () async -> Void) {
        self.release = release
    }
}

/// 获取独占变更许可的结果。
public enum ManagedRuntimeMutationGateResult: Sendable {
    /// 已获取独占许可，调用方必须释放。
    case acquired(ManagedRuntimeMutationLease)
    /// 已有运行时切换或更新操作在进行中。
    case busy
    /// 存在活动调用/预占调用或已安装插件，当前不允许变更。
    case inUse
    /// 等待活动调用排空期间操作被取消。
    case cancelled
}

/// 组合根注入的独占变更许可获取闭包。
public typealias ManagedRuntimeMutationGateAcquiring = @Sendable () async -> ManagedRuntimeMutationGateResult

/// UI 层依赖的托管运行时服务端口：快照查询、状态流订阅与运行时操作。
public protocol ManagedRuntimeServicing: Sendable {
    /// 返回当前快照。
    func snapshot() async -> ManagedRuntimeSnapshot
    /// 订阅状态快照流；订阅后立即收到当前快照。
    func snapshotStream() async -> AsyncStream<ManagedRuntimeSnapshot>
    /// 启动时对账本地状态（幂等），返回对账后的快照。
    func reconcileOnLaunch() async -> ManagedRuntimeSnapshot
    /// 安装/修复当前活动运行时计划版本。
    func installRuntime() async throws -> BunRuntimeInstallation
    /// 检查受支持的更新候选并把结果发布到快照；不可用时返回 `nil`。
    func checkRuntimeUpdate() async throws -> BunRuntimeUpdateDescriptor?
    /// 安装最近一次检查发现的运行时更新；失败保留当前版本。
    func installAvailableRuntimeUpdate() async throws -> BunRuntimeInstallation
    /// 切换到保留的上一版本运行时；失败保留当前版本。
    func rollbackRuntime() async throws -> BunRuntimeInstallation
    /// 卸载托管运行时；存在活动调用或已安装插件时失败关闭。
    func uninstallRuntime() async throws
    /// 请求取消正在进行的安装；无进行中安装时为空操作。
    func cancelRuntimeOperation() async
    /// 刷新并验证远端插件市场索引；失败时可回退已验证缓存并抛出原始错误。
    func refreshPluginCatalog() async throws -> PluginMarketplaceSnapshot
    /// 安装市场中的指定插件；已安装同版本时幂等返回。
    func installPlugin(id: String) async throws -> PluginInstallation
    /// 将已安装插件更新到市场中的更高版本；失败保留旧版本。
    func updatePlugin(id: String) async throws -> PluginInstallation
    /// 卸载指定插件；存在活动调用或进行中操作时失败关闭。
    func uninstallPlugin(id: String) async throws
    /// 请求取消指定插件正在进行的安装/更新/卸载；无进行中操作时为空操作。
    func cancelPluginOperation(id: String) async
}

/// 已物化并通过入口校验的插件产物摘要。
public struct VerifiedPluginMaterialization: Sendable, Equatable {
    /// 规范化清单 JSON 的 SHA-256 十六进制摘要。
    public let manifestDigest: String
    /// 相对插件根目录的入口路径。
    public let entryRelativePath: String

    /// 创建物化结果。
    /// - Parameters:
    ///   - manifestDigest: 清单摘要。
    ///   - entryRelativePath: 入口相对路径。
    public init(manifestDigest: String, entryRelativePath: String) {
        self.manifestDigest = manifestDigest
        self.entryRelativePath = entryRelativePath
    }
}

/// 在物化 npm 插件前检查发布冷静期、弃用标记与安全公告。
public protocol PluginPackageSecurityChecking: Sendable {
    /// 校验指定 npm 包版本是否可安全安装。
    /// - Parameters:
    ///   - package: npm 包名。
    ///   - version: 精确版本号。
    /// - Throws: `PluginManagementError`（`.pluginSecurityRejected` 或 `.pluginSecurityCheckFailed`）或 `CancellationError`。
    func verifyPackage(package: String, version: String) async throws
}

/// 在 staging 目录中用托管 Bun 物化 npm 插件并校验入口。
public protocol PluginMaterializing: Sendable {
    /// 写入精确依赖清单、调用 `bun add` 拉取依赖并校验入口。
    /// - Parameters:
    ///   - manifest: 已通过校验的插件清单。
    ///   - runtimeBinaryURL: 托管 Bun 可执行文件路径。
    ///   - stagingDirectory: 已创建的 0700 插件暂存目录。
    ///   - cacheDirectory: 受管 `BUN_INSTALL_CACHE_DIR`。
    ///   - onStage: 阶段推进回调。
    /// - Returns: 校验通过的物化摘要与入口路径。
    /// - Throws: `PluginManagementError`、`CancellationError`。
    func materialize(
        manifest: PluginManifest,
        runtimeBinaryURL: URL,
        stagingDirectory: URL,
        cacheDirectory: URL,
        onStage: @escaping @Sendable (PluginInstallStage) async -> Void
    ) async throws -> VerifiedPluginMaterialization
}

/// 已通过签名校验的插件市场索引快照。
public struct PluginMarketplaceSnapshot: Sendable, Equatable {
    /// 索引内容。
    public let index: PluginCatalogIndex
    /// 验签时间（缓存回退时为上次成功验签时间）。
    public let verifiedAt: Date
    /// 是否来自本地缓存（刷新失败时展示并标注过期）。
    public let isStale: Bool

    /// 创建快照。
    /// - Parameters:
    ///   - index: 已验签索引。
    ///   - verifiedAt: 验签时间。
    ///   - isStale: 是否来自缓存。
    public init(index: PluginCatalogIndex, verifiedAt: Date, isStale: Bool) {
        self.index = index
        self.verifiedAt = verifiedAt
        self.isStale = isStale
    }
}

/// 获取并验证远端插件市场索引（Ed25519 签名），并读写已验证缓存。
public protocol PluginIndexFetching: Sendable {
    /// 拉取并校验远端索引；成功后写缓存；失败不覆盖旧缓存。
    /// - Returns: 新鲜的已验签快照。
    /// - Throws: `PluginManagementError` 或 `CancellationError`。
    func fetchIndex() async throws -> PluginMarketplaceSnapshot
    /// 读取并重新验证本地缓存索引；损坏或未通过验签时返回 `nil`。
    /// - Returns: 过期的已验签快照或 `nil`。
    func loadCachedIndex() async -> PluginMarketplaceSnapshot?
}

/// 解析 `AgentConfig.pluginID` 对应的托管启动计划；未绑定插件时返回 `nil`。
public protocol AgentLaunchResolving: Sendable {
    /// 解析插件绑定 Agent 的启动计划。
    /// - Parameter config: 目标 Agent 配置。
    /// - Returns: 托管 Bun 启动计划；未绑定插件时为 `nil`。
    /// - Throws: `GatewayError`（`RUNTIME_NOT_INSTALLED` / `PLUGIN_NOT_INSTALLED` /
    ///   `PLUGIN_INTEGRITY_FAILED` / `PLUGIN_INCOMPATIBLE`）。
    func resolveLaunchPlan(for config: AgentConfig) async throws -> AgentLaunchPlan?
}
