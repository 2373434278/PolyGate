import Foundation
import Observation
import PolyGateCore
import PolyGateDomain

/// 联网资源库界面状态与筛选逻辑（对应原型 `PG.state.library` + `filterResources` / `isInstalled` / `computeCounts`）。
@MainActor
@Observable
public final class LibraryStore {
    /// 搜索框内容（多 token 为 AND 语义）。
    public var query: String = ""
    /// 当前分类。
    public var category: LibraryCategory = .all
    /// 详情侧边表单打开的条目 id；nil 表示关闭。
    public var sheetItemID: String? = nil
    /// 同步索引中（同步按钮置灰并显示进度）；由同步控制器独占维护。
    public var syncing: Bool { syncController.syncing }
    /// 上次成功联网同步的时间；nil 表示本次启动后尚未同步。
    public var lastSyncAt: Date? { syncController.lastSyncAt }
    /// 上次同步时间文案（按当前界面语言实时取值）。
    public var lastSync: String {
        guard let lastSyncAt else { return "" }
        let elapsed = Date().timeIntervalSince(lastSyncAt)
        if elapsed < 60 { return PGI18n.t("just_now") }
        if Calendar.current.isDate(lastSyncAt, inSameDayAs: Date()) {
            return shortTime(lastSyncAt)
        }
        return shortDate(lastSyncAt)
    }
    /// 已接入的 MCP 服务 id 清单；初始值为 `LibraryCatalog.defaultMCPInstalled`。
    ///
    /// 该状态仅保存在当前进程内，不会在此类中落盘；ACP 的持久化接入状态由传入的 `AgentConfig` 列表表达。
    public var mcpInstalled: [String] = LibraryCatalog.defaultMCPInstalled
    /// 资源目录（可注入用于测试）。
    public var catalog: [LibraryItem]
    /// 在线最新版本来源（正式走官方注册表 / 包源，测试注入桩）。
    private let onlineFetcher: any LibraryOnlineFetching

    /// 联网同步状态与编排。
    private let syncController: LibraryOnlineSyncController
    /// 源码构建状态与生命周期。
    private let sourceBuildController: LibrarySourceBuildController
    /// 本机可执行文件探测器（由组合根注入，UI 不直接依赖具体实现）。
    private let systemProbe: any SystemAgentDetecting
    /// 可选的本机探测搜索目录（测试注入确定性目录；nil 时走真实登录 shell PATH）。
    private let systemSearchPaths: [String]?

    // MARK: - 本机系统安装探测

    /// 最近一次探测结果（ACP 资源 id → 本机安装情况）。
    public private(set) var systemInstallations: [String: SystemAgentInstallation] = [:]
    /// 正在探测本机安装情况。
    public private(set) var isDetectingSystemAgents: Bool = false
    /// 最近一次探测完成时间；nil 表示尚未探测。
    public private(set) var lastSystemDetection: Date?
    /// 正在等待探测完成的调用方（按等待者 id 索引）；并发调用时排队等待，取消时可单独唤醒。
    @ObservationIgnored private var detectionWaiters: [UUID: CheckedContinuation<Void, Never>] = [:]

    /// 创建资源库界面状态存储。
    ///
    /// - Parameters:
    ///   - catalog: 初始目录；默认使用 `LibraryCatalog.items`。
    ///   - onlineFetcher: 在线版本来源；由组合根注入具体实现，测试可注入桩。
    ///   - sourceBuilder: 源码构建器；由组合根注入具体实现，测试可注入桩。
    ///   - systemProbe: 本机可执行文件探测器；由组合根注入具体实现，测试可注入桩。
    ///   - systemSearchPaths: 本机探测目录；`nil` 时通过登录 shell PATH 与常见目录实时发现，传入非 `nil` 值时用于确定性测试。
    public init(
        catalog: [LibraryItem] = LibraryCatalog.items,
        onlineFetcher: any LibraryOnlineFetching,
        sourceBuilder: any LibrarySourceBuilding,
        systemProbe: any SystemAgentDetecting,
        systemSearchPaths: [String]? = nil
    ) {
        self.catalog = catalog
        self.onlineFetcher = onlineFetcher
        self.syncController = LibraryOnlineSyncController()
        self.sourceBuildController = LibrarySourceBuildController(builder: sourceBuilder)
        self.systemProbe = systemProbe
        self.systemSearchPaths = systemSearchPaths
    }

    /// 推荐位条目随目录在线更新保持最新版本。
    public var heroPicks: [LibraryItem] {
        catalog.filter(\.heroPick)
    }

    // MARK: - 详情

    /// 当前详情表单对应的条目；`sheetItemID` 为 `nil` 或指向不存在的 id 时返回 `nil`。
    public var sheetItem: LibraryItem? {
        guard let id = sheetItemID else { return nil }
        return catalog.first { $0.id == id }
    }

    /// 打开 / 关闭详情表单。未知 id 忽略（与原型 `openSheet` 一致）；nil 关闭。
    public func selectSheet(_ id: String?) {
        guard let id else {
            sheetItemID = nil
            return
        }
        guard catalog.contains(where: { $0.id == id }) else { return }
        sheetItemID = id
    }

    // MARK: - 安装状态

    /// 某 ACP 资源对应的本机 Agents 登记：优先 seed agent（按 id 精确命中），其次按 `libraryId` 命中。
    public func installedAgents(for item: LibraryItem, agents: [AgentConfig]) -> [AgentConfig] {
        guard item.kind == .acp else { return [] }
        var matches: [AgentConfig] = []
        if let seedID = item.seedAgentId, let seed = agents.first(where: { $0.id == seedID }) {
            matches.append(seed)
        }
        for agent in agents where agent.libraryId == item.id {
            if !matches.contains(where: { $0.id == agent.id }) {
                matches.append(agent)
            }
        }
        return matches
    }

    /// 是否已接入：ACP 看首个匹配的登记（seed 优先）是否启用；MCP 看 `mcpInstalled`；文档永远 false。
    public func isInstalled(_ item: LibraryItem, agents: [AgentConfig]) -> Bool {
        switch item.kind {
        case .acp:
            return installedAgents(for: item, agents: agents).first?.enabled ?? false
        case .mcp:
            return mcpInstalled.contains(item.id)
        case .doc:
            return false
        }
    }

    /// 各分类计数（对应原型 `computeCounts`）；`excluding` 为被托管插件覆盖而隐藏的条目 id。
    /// - Parameters:
    ///   - agents: 当前 Agent 登记列表。
    ///   - excluding: 需要从计数与总数中排除的目录条目 id。
    /// - Returns: 分类计数快照。
    public func counts(agents: [AgentConfig], excluding: Set<String> = []) -> LibraryCounts {
        let visible = catalog.filter { !excluding.contains($0.id) }
        var result = LibraryCounts(total: visible.count)
        for item in visible {
            switch item.kind {
            case .acp: result.acp += 1
            case .mcp: result.mcp += 1
            case .doc: result.doc += 1
            }
            if isInstalled(item, agents: agents) { result.installed += 1 }
        }
        return result
    }

    // MARK: - 筛选

    /// 分类 + 搜索过滤后的资源（保持目录顺序，对应原型 `filterResources`）。
    /// `.plugins` 分类的插件条目由 `LibraryScreen` 的插件市场视图单独渲染，此处返回空数组。
    /// - Parameters:
    ///   - agents: 当前 Agent 登记列表。
    ///   - excluding: 需要隐藏的目录条目 id。
    /// - Returns: 过滤后的资源列表。
    public func filteredItems(agents: [AgentConfig], excluding: Set<String> = []) -> [LibraryItem] {
        let tokens = LibraryCatalog.tokens(for: query)
        return catalog.filter { item in
            if excluding.contains(item.id) { return false }
            switch category {
            case .all:
                break
            case .installed:
                if !isInstalled(item, agents: agents) { return false }
            case .acp:
                if item.kind != .acp { return false }
            case .mcp:
                if item.kind != .mcp { return false }
            case .plugins:
                return false
            case .doc:
                if item.kind != .doc { return false }
            }
            return item.matches(tokens: tokens)
        }
    }

    /// 清除搜索与筛选（空状态按钮）。
    public func clearFilters() {
        query = ""
        category = .all
    }

    // MARK: - 本机系统安装探测

    /// 某个资源对应的本机安装情况；非 ACP 或尚未探测时为 nil。
    public func systemInstallation(for item: LibraryItem) -> SystemAgentInstallation? {
        guard item.kind == .acp else { return nil }
        return systemInstallations[item.id]
    }

    /// 已检测到 ACP 适配器的数量。
    public var installedSystemAgentCount: Int {
        catalog.reduce(into: 0) { count, item in
            guard item.kind == .acp else { return }
            if systemInstallations[item.id]?.isSystemInstalled == true {
                count += 1
            }
        }
    }

    // MARK: - 源码构建与安装

    /// 某个资源当前的源码构建状态；非源码构建项或尚未构建时为 nil。
    public func sourceBuildPhase(for item: LibraryItem) -> LibrarySourceBuildPhase? {
        sourceBuildController.phase(for: item)
    }

    /// 该资源当前是否处于源码构建流程中（`sourceBuildPhase` 为 `.running`）。
    public func isBuildingSource(_ item: LibraryItem) -> Bool {
        sourceBuildController.isBuilding(item)
    }

    /// 后台下载源码、编译并安装到托管 Agents 目录；同一资源的并发构建会被拒绝（返回 nil）。
    /// 成功后重新探测本机安装情况，并在返回前把 phase 置为 `.completed`。
    ///
    /// 非 `sourceBuildSpec` 条目返回 `nil`；构建进度通过 `sourceBuildPhases` 反映。失败时返回 `.failure` 并把 phase 置为 `.failed`；非 `LibrarySourceBuildFailure` 的异常按当前运行阶段映射为 `.commandFailed(stage: <当前阶段>, exitCode: -1)`；任务取消恢复进入构建前的阶段并返回 `nil`。失败状态保留到重新构建成功为止。
    @discardableResult
    public func buildAndInstallSource(
        _ item: LibraryItem
    ) async -> Result<SourceBuildInstalledBinaries, LibrarySourceBuildFailure>? {
        await sourceBuildController.buildAndInstall(item) { [weak self] in
            await self?.detectSystemAgents(force: true)
        }
    }

    // MARK: - 联网索引同步

    /// 后台联网查询各资源的最新版本，替换安装命令 / MCP 配置 / 说明，并重新探测本机 Agents。
    /// 已处于同步中或抓取后任务已取消时返回 nil；否则返回本次检查统计（供 toast 与测试断言）。
    @discardableResult
    public func syncOnlineIndex() async -> LibraryOnlineSyncOutcome? {
        await syncOnlineIndex(using: onlineFetcher)
    }

    /// 使用指定抓取器执行在线索引同步。
    ///
    /// 已处于同步中时返回 `nil`；抓取返回后检测到任务取消也返回 `nil`（不合并、不探测）。仅合并目录快照中已知且未被抓取器列入 `failedIDs` 的发布信息，`succeededCount` 为可合并条目数（不代表字段一定变化）。同步完成后强制重新探测本机 Agents，且仅在至少有一个成功结果时刷新 `lastSyncAt`；进入探测阶段后的取消不会中止后续步骤。
    ///
    /// - Parameter fetcher: 本次使用的在线来源；可为测试桩。
    /// - Returns: 检查/成功/更新/失败统计；同步已在进行，或抓取结束前任务已取消时为 `nil`。
    @discardableResult
    public func syncOnlineIndex(using fetcher: any LibraryOnlineFetching) async -> LibraryOnlineSyncOutcome? {
        await syncController.sync(
            using: fetcher,
            catalog: catalog,
            applyReleases: { [weak self] releases in
                self?.applyOnlineReleases(releases) ?? []
            },
            redetectSystemAgents: { [weak self] in
                await self?.detectSystemAgents(force: true)
            }
        )
    }

    /// 把在线发布信息合并进目录，返回字段确有变化的条目 id（保持目录顺序）。
    ///
    /// 仅处理目录中已存在的 id。`version`、`installCommand`、`mcpConfigJSON` 为空字符串时忽略；`agentArgs` 与 `note` 仅在发布信息为 `nil` 时保留原值（允许替换为空）。版本不符合 `normalizedReleaseVersion` 或源码构建条目（`sourceBuildSpec != nil`）无法按最终 `version` 重建 `installCommand` 时跳过该条，避免半更新状态。最终条目与合并前相等时不计入返回值。本方法不校验发布来源、包签名或安装命令安全性，调用方需保证输入来自预期抓取流程；`syncOnlineIndex` 仅过滤已知 id 与 `failedIDs`。
    @discardableResult
    public func applyOnlineReleases(_ releases: [String: LibraryOnlineRelease]) -> [String] {
        var updatedIDs: [String] = []
        for index in catalog.indices {
            guard let release = releases[catalog[index].id] else { continue }
            var candidate = catalog[index]
            if let version = release.version, !version.isEmpty {
                guard LibraryCatalog.normalizedReleaseVersion(version) != nil else { continue }
                candidate.version = version
            }
            if let command = release.installCommand, !command.isEmpty {
                candidate.installCommand = command
            }
            if let agentArgs = release.agentArgs {
                candidate.agentArgs = agentArgs
            }
            if let config = release.mcpConfigJSON, !config.isEmpty {
                candidate.mcpConfigJSON = config
            }
            if let note = release.note {
                candidate.note = note
            }
            if candidate.sourceBuildSpec != nil {
                guard let command = LibraryCatalog.sourceBuildInstallCommand(version: candidate.version) else {
                    continue
                }
                candidate.installCommand = command
            }
            guard candidate != catalog[index] else { continue }
            catalog[index] = candidate
            updatedIDs.append(candidate.id)
        }
        return updatedIDs
    }

    /// 首次进入页面时探测一次；已有结果时跳过（强制刷新走 `detectSystemAgents(force:)`）。
    ///
    /// 并发调用不会并行执行探测：若已有探测进行中，本调用会挂起等待其结束后再按 `force` 决定是否重新探测（因此 `force == true` 的并发调用可能串行再跑一轮）。任务取消会立即结束等待并跳过本轮（含 `force` 重探测），不再被挂起的探测长期占用。探测会读取 `catalog` 快照；注入 `systemSearchPaths` 时同步查找，否则后台读取登录 shell PATH。已开始的探测若被取消，禁止应用其空结果（`detectInSystem` 取消时返回空字典，套用会误判为“全部未安装”），但 `defer` 仍会翻转 `isDetectingSystemAgents` 并唤醒并发等待者。
    public func detectSystemAgents(force: Bool = false) async {
        while isDetectingSystemAgents {
            if Task.isCancelled { return }
            await waitForSystemDetection()
            if Task.isCancelled { return }
        }
        if Task.isCancelled { return }
        if !force, lastSystemDetection != nil { return }
        isDetectingSystemAgents = true
        defer {
            isDetectingSystemAgents = false
            resumeDetectionWaiters()
        }
        let entries = catalog.filter { $0.kind == .acp }.map(\.systemAgentCatalogEntry)
        let installations: [String: SystemAgentInstallation]
        if let systemSearchPaths {
            installations = systemProbe.detect(catalog: entries, searchPaths: systemSearchPaths)
        } else {
            installations = await systemProbe.detectInSystem(catalog: entries)
        }
        if Task.isCancelled { return }
        applySystemInstallations(installations)
    }

    /// 应用一轮探测结果并刷新 `lastSystemDetection`。失败源码构建必须由重新构建成功解除，
    /// 不能仅凭探测到任意可用产物就视为完整安装，避免半更新状态被误判为完成。
    private func applySystemInstallations(_ installations: [String: SystemAgentInstallation]) {
        systemInstallations = installations
        lastSystemDetection = Date()
    }

    /// 等待进行中的探测结束；等待期间任务被取消时立即恢复，避免挂起的探测长期占用已取消任务。
    ///
    /// 登记 continuation 前重新检查取消状态与 `isDetectingSystemAgents`，避免探测在存储 continuation 之前已经结束（或已被取消）而丢失唤醒、导致等待者永久挂起。
    private func waitForSystemDetection() async {
        let waiterID = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                if Task.isCancelled || !isDetectingSystemAgents {
                    continuation.resume()
                    return
                }
                detectionWaiters[waiterID] = continuation
            }
        } onCancel: { [weak self] in
            _ = Task { @MainActor [weak self] in
                self?.resumeDetectionWaiter(waiterID)
            }
        }
    }

    /// 唤醒所有等待探测结束的调用方。
    private func resumeDetectionWaiters() {
        let waiters = detectionWaiters
        detectionWaiters.removeAll()
        for waiter in waiters.values { waiter.resume() }
    }

    /// 唤醒指定等待者（若已因探测结束被唤醒则无操作）。
    private func resumeDetectionWaiter(_ id: UUID) {
        guard let waiter = detectionWaiters.removeValue(forKey: id) else { return }
        waiter.resume()
    }
}
