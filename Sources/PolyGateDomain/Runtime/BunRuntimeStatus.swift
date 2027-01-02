import Foundation

/// 托管 Bun 安装/修复操作对外可见的阶段。
public enum BunRuntimeInstallStage: String, Codable, Sendable, Equatable, CaseIterable {
    /// 检查宿主架构与磁盘可用空间。
    case checkingEnvironment = "checking_environment"
    /// 下载资产压缩包到暂存目录。
    case downloading = "downloading"
    /// 校验 SHA-256 与字节数。
    case verifyingChecksum = "verifying_checksum"
    /// 解压到暂存目录。
    case extracting = "extracting"
    /// 用 `lipo` 校验可执行文件架构。
    case verifyingArchitecture = "verifying_architecture"
    /// 执行 `bun --version` 自检。
    case selfTesting = "self_testing"
    /// 原子提交版本目录与状态文件。
    case committing = "committing"
}

/// 托管 Bun 运行时状态机视图（由协调器发布给 UI）。
public enum BunRuntimeStatus: Equatable, Sendable {
    /// 尚未安装。
    case notInstalled
    /// 正在安装/修复，附带当前阶段。
    case installing(stage: BunRuntimeInstallStage)
    /// 已安装并可用。
    case ready(BunRuntimeInstallation)
    /// 安装损坏或不可用，需要修复重装。
    case broken(reason: String)
    /// 正在卸载。
    case removing
}
