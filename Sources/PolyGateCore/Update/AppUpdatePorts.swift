import Foundation
import PolyGateDomain

// MARK: - 更新值类型

/// GitHub 最新正式发布中与更新流程相关的元数据。
public struct UpdateRelease: Sendable, Equatable {
    /// 发布标签解析出的稳定版本号。
    public let version: AppVersion
    /// 通用 zip 更新包下载地址（HTTPS、github.com）。
    public let assetURL: URL
    /// 同源 `SHA256SUMS.txt` 下载地址（HTTPS、github.com）。
    public let checksumURL: URL
    /// GitHub API 声明的 zip 字节数。
    public let assetSize: Int64

    /// 创建一次可下载的更新发布描述。
    public init(version: AppVersion, assetURL: URL, checksumURL: URL, assetSize: Int64) {
        self.version = version
        self.assetURL = assetURL
        self.checksumURL = checksumURL
        self.assetSize = assetSize
    }
}

/// 已下载、解压并完成本地校验的暂存更新。
public struct StagedUpdate: Sendable, Equatable {
    /// 暂存更新对应的目标版本。
    public let version: AppVersion
    /// 暂存目录中校验通过的 `PolyGate.app` 路径。
    public let applicationURL: URL

    /// 创建暂存更新结果。
    public init(version: AppVersion, applicationURL: URL) {
        self.version = version
        self.applicationURL = applicationURL
    }
}

/// 当前应用位置是否支持原位更新。
public enum UpdateInstallSupport: Sendable, Equatable {
    /// 应用位于可写的 `.app` 安装位置，可以原位替换并重启。
    case supported
    /// 非打包应用（开发运行）；不尝试更新。
    case developmentBuild
    /// 打包应用所在目录不可写；不提权，不尝试更新。
    case readOnlyLocation
}

/// 辅助安装脚本写入结果文件的固定失败代码。
public enum UpdateInstallFailure: String, Sendable, Equatable {
    /// 原应用未在 60 秒内退出。
    case timeout
    /// 无法复制或二次校验更新包。
    case copyFailed = "copy-failed"
    /// 无法备份当前应用。
    case backupFailed = "backup-failed"
    /// 无法把新应用替换到目标位置。
    case replaceFailed = "replace-failed"
    /// 无法自动启动更新后的应用（`open` 失败或 30 秒内未观察到新进程）。
    case launchFailed = "launch-failed"
    /// 新应用已启动但未在超时内确认启动成功，或启动后异常退出。
    case startupFailed = "startup-failed"
    /// 结果文件中的未知失败代码。
    case unknown
}

/// 一次由辅助安装脚本记录的安装结果。
public struct UpdateInstallResult: Sendable, Equatable {
    /// 本次尝试安装的目标版本。
    public let version: AppVersion
    /// 安装成功或失败原因。
    public let outcome: Outcome

    /// 安装结果分支。
    public enum Outcome: Sendable, Equatable {
        /// 新版本已替换并成功启动。
        case success
        /// 安装失败，原应用已被重新启动或保留。
        case failure(UpdateInstallFailure)
    }

    /// 创建安装结果记录。
    public init(version: AppVersion, outcome: Outcome) {
        self.version = version
        self.outcome = outcome
    }
}

/// 更新流程中的错误；关联字符串只用于诊断日志，不直接展示给用户。
public enum AppUpdateError: Error, Sendable, Equatable {
    /// 网络请求失败或返回非 200 状态。
    case network(String)
    /// GitHub Release 元数据无效（预发布、草稿、标签或资产 URL 非法）。
    case invalidRelease(String)
    /// 缺少预期资产或资产声明大小非法。
    case missingAsset(String)
    /// 下载包 SHA-256 与 `SHA256SUMS.txt` 不一致。
    case checksumMismatch
    /// 更新包解压结构、Info.plist 或代码签名校验失败。
    case invalidPackage(String)
    /// 当前应用位置或安装条件不支持自动更新。
    case unsupported
    /// 系统版本或处理器架构不满足更新包要求。
    case incompatibleSystem(String)
    /// 更新文件读写失败。
    case io(String)
    /// 无法启动安装辅助程序。
    case installer(String)
}

// MARK: - 更新服务端口

/// 自动更新服务端口：查询最新正式版、下载校验暂存、原位安装并回收安装结果。
public protocol AppUpdateServicing: Sendable {
    /// 当前运行应用的版本；非打包开发构建返回 `nil`。
    var currentVersion: AppVersion? { get }
    /// 当前应用位置支持的更新能力。
    var installSupport: UpdateInstallSupport { get }
    /// 查询 GitHub 仓库最新正式发布。
    func latestRelease() async throws -> UpdateRelease
    /// 下载、校验并暂存指定版本更新包。
    func stage(_ release: UpdateRelease) async throws -> StagedUpdate
    /// 启动辅助安装脚本替换当前应用；成功返回后调用方应请求进程退出。
    func install(_ update: StagedUpdate, currentProcessID: Int32) async throws
    /// 读取并解析上次安装结果；文件缺失或格式损坏时返回 `nil`。
    func readInstallResult() async -> UpdateInstallResult?
    /// 删除安装结果文件（清除失败抑制标记或已消费的成功结果）。
    func clearInstallResult() async
    /// 丢弃任何尚未完成的暂存下载/解压内容。
    func discardPreparedUpdate() async
}

/// 更新后启动确认端口：仅当进程由更新安装脚本启动且版本匹配时写入确认标记。
public protocol UpdateStartupConfirmationWriting: Sendable {
    /// 写入确认标记并返回被确认的版本；非更新启动返回 nil；路径非法或版本不匹配抛出错误。
    func confirmIfRequested() throws -> AppVersion?
}
