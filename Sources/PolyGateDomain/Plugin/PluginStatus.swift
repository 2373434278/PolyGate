import Foundation

/// 插件安装/更新操作对外可见的阶段。
public enum PluginInstallStage: String, Codable, Sendable, Equatable, CaseIterable {
    /// 确认托管 Bun 运行时已安装且版本兼容。
    case ensuringRuntime = "ensuring_runtime"
    /// 正在检查 npm 发布冷静期、弃用标记与安全公告。
    case checkingPackageSecurity = "checking_package_security"
    /// 在暂存目录用托管 Bun 下载并物化 npm 依赖。
    case downloadingDependencies = "downloading_dependencies"
    /// 校验入口文件存在且真实路径位于插件根目录内。
    case verifyingEntry = "verifying_entry"
    /// 原子提交插件目录与状态记录。
    case committing = "committing"
    /// 登记或更新对应的 Agent 配置。
    case registeringAgent = "registering_agent"
}

/// 插件状态机视图（由协调器发布给 UI）。
public enum PluginStatus: Equatable, Sendable {
    /// 尚未安装。
    case notInstalled
    /// 正在安装，附带当前阶段。
    case installing(stage: PluginInstallStage)
    /// 已安装；`updateAvailable` 表示市场目录提供了更高版本。
    case installed(installation: PluginInstallation, updateAvailable: Bool)
    /// 正在更新，附带当前阶段。
    case updating(stage: PluginInstallStage)
    /// 正在卸载。
    case uninstalling
    /// 安装目录或入口损坏。
    case broken(reason: String)
    /// 当前托管 Bun 版本不满足运行时约束。
    case incompatible(required: String, current: String)
}
