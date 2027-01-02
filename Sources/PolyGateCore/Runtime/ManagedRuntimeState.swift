import Foundation
import PolyGateDomain

/// 托管运行时对外快照（UI 与测试订阅）。
public struct ManagedRuntimeSnapshot: Sendable, Equatable {
    /// 当前运行时状态。
    public var runtimeStatus: BunRuntimeStatus
    /// 已就绪时的 `bun` 二进制绝对路径。
    public var runtimeBinaryPath: String?
    /// 最近一次操作失败的错误；新操作开始或成功后清空。
    public var runtimeError: RuntimeManagementError?
    /// 按插件 id 的当前状态；包含市场目录中的未安装插件。
    public var pluginStatuses: [String: PluginStatus] = [:]
    /// 按插件 id 的最近一次操作错误。
    public var pluginErrors: [String: PluginManagementError] = [:]
    /// 插件状态文件损坏等全局错误。
    public var pluginStateError: PluginManagementError?
    /// 当前可用插件目录（内置清单与已验证市场索引合并后的结果）。
    public var marketplacePlugins: [PluginManifest] = []
    /// 最近一次市场索引验签时间。
    public var marketplaceVerifiedAt: Date?
    /// 市场索引是否来自已验证缓存（刷新失败或尚未刷新）。
    public var marketplaceIsStale: Bool = false
    /// 最近一次市场刷新错误。
    public var marketplaceError: PluginManagementError?
    /// 最近一次检查发现且可安装的运行时更新候选。
    public var availableRuntimeUpdate: BunRuntimeUpdateDescriptor?
    /// 保留用于回退的上一版本运行时。
    public var previousRuntimeInstallation: BunRuntimeInstallation?

    /// 创建快照。
    /// - Parameters:
    ///   - runtimeStatus: 运行时状态。
    ///   - runtimeBinaryPath: 二进制路径。
    ///   - runtimeError: 最近错误。
    ///   - pluginStatuses: 插件状态表。
    ///   - pluginErrors: 插件错误表。
    ///   - pluginStateError: 插件全局错误。
    ///   - marketplacePlugins: 当前插件目录。
    ///   - marketplaceVerifiedAt: 最近验签时间。
    ///   - marketplaceIsStale: 是否来自缓存。
    ///   - marketplaceError: 最近市场刷新错误。
    ///   - availableRuntimeUpdate: 可用运行时更新候选。
    ///   - previousRuntimeInstallation: 可回退运行时。
    public init(
        runtimeStatus: BunRuntimeStatus = .notInstalled,
        runtimeBinaryPath: String? = nil,
        runtimeError: RuntimeManagementError? = nil,
        pluginStatuses: [String: PluginStatus] = [:],
        pluginErrors: [String: PluginManagementError] = [:],
        pluginStateError: PluginManagementError? = nil,
        marketplacePlugins: [PluginManifest] = [],
        marketplaceVerifiedAt: Date? = nil,
        marketplaceIsStale: Bool = false,
        marketplaceError: PluginManagementError? = nil,
        availableRuntimeUpdate: BunRuntimeUpdateDescriptor? = nil,
        previousRuntimeInstallation: BunRuntimeInstallation? = nil
    ) {
        self.runtimeStatus = runtimeStatus
        self.runtimeBinaryPath = runtimeBinaryPath
        self.runtimeError = runtimeError
        self.pluginStatuses = pluginStatuses
        self.pluginErrors = pluginErrors
        self.pluginStateError = pluginStateError
        self.marketplacePlugins = marketplacePlugins
        self.marketplaceVerifiedAt = marketplaceVerifiedAt
        self.marketplaceIsStale = marketplaceIsStale
        self.marketplaceError = marketplaceError
        self.availableRuntimeUpdate = availableRuntimeUpdate
        self.previousRuntimeInstallation = previousRuntimeInstallation
    }

    /// 是否正在安装/修复（可取消）。
    public var isInstallingRuntime: Bool {
        if case .installing = runtimeStatus { return true }
        return false
    }

    /// 是否正在卸载。
    public var isRemovingRuntime: Bool {
        runtimeStatus == .removing
    }
}
