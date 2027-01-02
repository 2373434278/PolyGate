import Foundation

/// 运行时管理操作的稳定错误码（全大写字符串）。
public enum RuntimeManagementErrorCode: String, Codable, Sendable, Equatable, CaseIterable {
    /// 当前进程架构不在托管 Bun 支持范围内。
    case archUnsupported = "RUNTIME_ARCH_UNSUPPORTED"
    /// 资产下载失败（网络错误、非白名单 URL、HTTP 非 2xx、超出大小上限等）。
    case downloadFailed = "RUNTIME_DOWNLOAD_FAILED"
    /// 下载文件 SHA-256 或字节数与固定计划不一致。
    case checksumMismatch = "RUNTIME_CHECKSUM_MISMATCH"
    /// 压缩包损坏、解压失败或找不到 `bun` 可执行文件。
    case archiveInvalid = "RUNTIME_ARCHIVE_INVALID"
    /// `lipo` 架构校验与当前架构不一致。
    case archMismatch = "RUNTIME_ARCH_MISMATCH"
    /// `bun --version` 自检失败。
    case selfTestFailed = "RUNTIME_SELF_TEST_FAILED"
    /// 其他安装/提交失败。
    case installFailed = "RUNTIME_INSTALL_FAILED"
    /// 存在已安装插件或活动调用，拒绝卸载/替换。
    case inUse = "RUNTIME_IN_USE"
    /// 目标运行时版本不满足某些已安装插件的版本约束。
    case incompatibleWithPlugins = "RUNTIME_INCOMPATIBLE_WITH_PLUGINS"
    /// 已有运行时变更操作在进行中。
    case busy = "RUNTIME_BUSY"
    /// 运行时状态文件或目录损坏。
    case corruptState = "RUNTIME_CORRUPT_STATE"
    /// 托管运行时尚未安装或已损坏（插件操作前置条件不满足）。
    case notInstalled = "RUNTIME_NOT_INSTALLED"
    /// 检查托管运行时更新失败（网络、发布元数据或摘要校验失败）。
    case updateCheckFailed = "RUNTIME_UPDATE_CHECK_FAILED"
    /// 当前没有可安装的更新候选。
    case updateUnavailable = "RUNTIME_UPDATE_UNAVAILABLE"
    /// 当前没有可回退的上一版本运行时。
    case rollbackUnavailable = "RUNTIME_ROLLBACK_UNAVAILABLE"

    /// 协议边界文本格式：`<CODE>: <message>`。
    public func formatted(message: String) -> String {
        "\(rawValue): \(message)"
    }
}

/// 运行时管理错误：稳定错误码 + 可读消息 + 可选的子进程输出尾部。
public struct RuntimeManagementError: Error, Codable, Sendable, Equatable, LocalizedError, CustomStringConvertible {
    /// 稳定错误码。
    public let code: RuntimeManagementErrorCode
    /// 面向开发者/UI 的可读消息。
    public let message: String
    /// 子进程输出末尾截取（下载/解压/自检失败时附带），无则为 nil。
    public let outputTail: String?
    /// 结构化失败诊断分类（可推断时附带）。
    public let diagnostic: RuntimeFailureDiagnostic?

    /// 创建运行时管理错误。
    /// - Parameters:
    ///   - code: 稳定错误码。
    ///   - message: 可读消息。
    ///   - outputTail: 可选的输出尾部。
    ///   - diagnostic: 可选的结构化失败诊断。
    public init(
        code: RuntimeManagementErrorCode,
        message: String,
        outputTail: String? = nil,
        diagnostic: RuntimeFailureDiagnostic? = nil
    ) {
        self.code = code
        self.message = message
        self.outputTail = outputTail
        self.diagnostic = diagnostic
    }

    /// 格式化为 `<CODE>: <message>`。
    public var description: String { code.formatted(message: message) }

    /// `LocalizedError` 描述，格式为 `<CODE>: <message>`。
    public var errorDescription: String? { description }
}
