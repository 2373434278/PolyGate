import Foundation

/// 已安装托管 Bun 运行时的持久化元数据（`runtimes/state.json` 与目录内标记文件共用）。
public struct BunRuntimeInstallation: Codable, Sendable, Equatable {
    /// 安装的 Bun 版本号。
    public let version: String
    /// 安装资产对应的架构。
    public let architecture: BunRuntimeArchitecture
    /// 已校验资产压缩包的 SHA-256（十六进制小写）。
    public let sha256: String
    /// 版本目录内 `bun` 可执行文件的相对路径（相对 `runtimes/bun/<version>/`）。
    public let binaryRelativePath: String
    /// 资产来源地址。
    public let sourceURL: URL
    /// 已校验资产压缩包的字节数。
    public let byteSize: Int64
    /// 安装完成时间。
    public let installedAt: Date
    /// 安装时使用的完整运行时计划（用于恢复更新/修复目标与回退）。
    public let plan: BunRuntimePlan?

    /// 创建已安装元数据。
    /// - Parameters:
    ///   - version: Bun 版本号。
    ///   - architecture: 安装架构。
    ///   - sha256: 资产摘要。
    ///   - binaryRelativePath: `bun` 可执行文件相对版本目录的路径。
    ///   - sourceURL: 资产来源地址。
    ///   - byteSize: 资产字节数。
    ///   - installedAt: 安装时间。
    ///   - plan: 安装所依据的完整运行时计划；旧状态记录缺失时为 `nil`。
    public init(
        version: String,
        architecture: BunRuntimeArchitecture,
        sha256: String,
        binaryRelativePath: String,
        sourceURL: URL,
        byteSize: Int64,
        installedAt: Date,
        plan: BunRuntimePlan? = nil
    ) {
        self.version = version
        self.architecture = architecture
        self.sha256 = sha256
        self.binaryRelativePath = binaryRelativePath
        self.sourceURL = sourceURL
        self.byteSize = byteSize
        self.installedAt = installedAt
        self.plan = plan
    }

    /// 元数据是否指向安全的相对入口路径。
    public var hasSafeBinaryPath: Bool {
        ManagedRelativePath.isSafe(binaryRelativePath)
    }

    /// 持久化运行时计划是否与安装记录及当前架构资产一致且来源可信。
    ///
    /// 旧版记录缺失 `plan` 时返回 `true`，由调用方回退应用内置计划。
    public var hasConsistentPlan: Bool {
        guard let plan else { return true }
        let asset = plan.asset(for: architecture)
        let otherAsset = architecture == .arm64 ? plan.x64 : plan.arm64
        return plan.version == version
            && Self.isPlausibleAsset(asset)
            && Self.isPlausibleAsset(otherAsset)
            && asset.sha256 == sha256
            && asset.byteSize == byteSize
            && asset.url == sourceURL
    }

    /// 判断计划内资产是否具备可信来源与合理摘要/大小。
    private static func isPlausibleAsset(_ asset: BunRuntimeAsset) -> Bool {
        asset.isTrustedSource
            && asset.sha256.count == 64
            && asset.sha256.allSatisfy { ("0"..."9").contains($0) || ("a"..."f").contains($0) }
            && asset.byteSize > 0
            && asset.byteSize <= Int64.max / 4
    }
}
