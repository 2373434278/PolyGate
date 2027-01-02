import Foundation
import PolyGateCore
import PolyGateDomain

/// 可编程的插件物化 fake，记录调用参数并回放预设结果或错误。
public actor FakePluginMaterializer: PluginMaterializing {
    /// 物化时抛出的错误；`nil` 表示成功。
    public var error: PluginManagementError?
    /// 预设物化结果；`nil` 时按清单入口生成默认摘要。
    public var result: VerifiedPluginMaterialization?
    /// 可选暂停门；物化开始后挂起直到放行。
    public let pauseGate: PauseGate?
    /// 物化次数。
    public private(set) var callCount = 0
    /// 最近一次调用的清单 id。
    public private(set) var lastManifestID: String?
    /// 最近一次调用的暂存目录。
    public private(set) var lastStagingDirectory: URL?
    /// 最近一次调用的缓存目录。
    public private(set) var lastCacheDirectory: URL?

    /// 创建 fake。
    public init(
        result: VerifiedPluginMaterialization? = nil,
        error: PluginManagementError? = nil,
        pauseGate: PauseGate? = nil
    ) {
        self.result = result
        self.error = error
        self.pauseGate = pauseGate
    }

    /// 设置错误。
    public func setError(_ error: PluginManagementError?) {
        self.error = error
    }

    /// 物化插件。
    public func materialize(
        manifest: PluginManifest,
        runtimeBinaryURL: URL,
        stagingDirectory: URL,
        cacheDirectory: URL,
        onStage: @escaping @Sendable (PluginInstallStage) async -> Void
    ) async throws -> VerifiedPluginMaterialization {
        callCount += 1
        lastManifestID = manifest.id
        lastStagingDirectory = stagingDirectory
        lastCacheDirectory = cacheDirectory
        await onStage(.downloadingDependencies)
        if let pauseGate {
            await pauseGate.hold()
        }
        await onStage(.verifyingEntry)
        if let error {
            throw error
        }
        if let result {
            return result
        }
        let digest = (try? PluginManifestDigest.digest(of: manifest)) ?? String(repeating: "a", count: 64)
        return VerifiedPluginMaterialization(
            manifestDigest: digest,
            entryRelativePath: manifest.entry
        )
    }
}

/// 可编程的 npm 依赖安全检查 fake：记录检查参数并回放预设错误。
public actor FakePluginPackageSecurityChecker: PluginPackageSecurityChecking {
    /// 检查时抛出的错误；`nil` 表示通过。
    public var error: PluginManagementError?
    /// 是否抛出取消错误以模拟调用方取消。
    public var throwsCancellation = false
    /// 可选暂停门；安全检查开始后挂起直到放行。
    public var pauseGate: PauseGate?
    /// 已检查的包（`package@version`）。
    public private(set) var checkedSpecs: [String] = []

    /// 创建 fake。
    public init(error: PluginManagementError? = nil, pauseGate: PauseGate? = nil) {
        self.error = error
        self.pauseGate = pauseGate
    }

    /// 设置错误。
    public func setError(_ error: PluginManagementError?) {
        self.error = error
    }

    /// 设置是否抛出取消错误。
    public func setThrowsCancellation(_ value: Bool) {
        throwsCancellation = value
    }

    /// 记录并回放检查结果。
    public func verifyPackage(package: String, version: String) async throws {
        checkedSpecs.append("\(package)@\(version)")
        if let pauseGate {
            await pauseGate.hold()
        }
        if throwsCancellation {
            throw CancellationError()
        }
        if let error {
            throw error
        }
    }
}

/// 可编程的插件市场索引 fake。
public actor FakePluginIndexClient: PluginIndexFetching {
    /// 拉取时抛出的错误；`nil` 表示成功。
    public var fetchError: PluginManagementError?
    /// 拉取成功的快照；`nil` 时返回空索引。
    public var snapshot: PluginMarketplaceSnapshot?
    /// 缓存回退快照。
    public var cached: PluginMarketplaceSnapshot?
    /// 可选暂停门；拉取开始后挂起直到放行。
    public let pauseGate: PauseGate?
    /// 拉取次数。
    public private(set) var fetchCount = 0

    /// 创建 fake。
    public init(
        snapshot: PluginMarketplaceSnapshot? = nil,
        cached: PluginMarketplaceSnapshot? = nil,
        fetchError: PluginManagementError? = nil,
        pauseGate: PauseGate? = nil
    ) {
        self.snapshot = snapshot
        self.cached = cached
        self.fetchError = fetchError
        self.pauseGate = pauseGate
    }

    /// 设置下拉快照与缓存。
    public func setSnapshot(
        _ snapshot: PluginMarketplaceSnapshot?,
        cached: PluginMarketplaceSnapshot? = nil
    ) {
        self.snapshot = snapshot
        self.cached = cached
    }

    /// 设置拉取错误；`nil` 表示成功。
    public func setFetchError(_ error: PluginManagementError?) {
        fetchError = error
    }

    /// 拉取并校验索引。
    public func fetchIndex() async throws -> PluginMarketplaceSnapshot {
        fetchCount += 1
        if let pauseGate {
            await pauseGate.hold()
        }
        if let fetchError {
            throw fetchError
        }
        if let snapshot {
            return snapshot
        }
        return PluginMarketplaceSnapshot(
            index: PluginCatalogIndex(
                generatedAt: "2027-01-01T00:00:00Z",
                plugins: []
            ),
            verifiedAt: Date(timeIntervalSince1970: 1_000),
            isStale: false
        )
    }

    /// 读取缓存。
    public func loadCachedIndex() async -> PluginMarketplaceSnapshot? {
        cached
    }
}
