import Foundation

/// 插件管理与市场操作的稳定错误码（全大写字符串）。
public enum PluginManagementErrorCode: String, Codable, Sendable, Equatable, CaseIterable {
    /// 市场索引不可达（网络失败/超时/非 2xx/响应超限）。
    case marketplaceUnavailable = "MARKETPLACE_UNAVAILABLE"
    /// 签名无效、未知 keyID、信封格式非法或内容未通过信任校验。
    case marketplaceUntrusted = "MARKETPLACE_UNTRUSTED"
    /// 已验签索引解析失败、schema 不支持、清单非法或 id 重复。
    case marketplaceInvalidIndex = "MARKETPLACE_INVALID_INDEX"
    /// 目录中找不到指定插件 id。
    case pluginNotFound = "PLUGIN_NOT_FOUND"
    /// 插件清单未通过纯校验。
    case pluginInvalidManifest = "PLUGIN_INVALID_MANIFEST"
    /// 物化 npm 依赖、入口校验或提交失败。
    case pluginInstallFailed = "PLUGIN_INSTALL_FAILED"
    /// 插件被已登记 Agent 或活动调用占用，拒绝卸载/替换。
    case pluginInUse = "PLUGIN_IN_USE"
    /// 已安装目录、入口或状态与记录不一致。
    case pluginIntegrityFailed = "PLUGIN_INTEGRITY_FAILED"
    /// 插件运行时约束与当前托管 Bun 版本不兼容。
    case pluginIncompatible = "PLUGIN_INCOMPATIBLE"
    /// 已有针对该插件的操作在进行中。
    case pluginBusy = "PLUGIN_BUSY"
    /// 插件状态文件或目录损坏。
    case pluginCorruptState = "PLUGIN_CORRUPT_STATE"
    /// 插件尚未安装（管理操作前置条件不满足）。
    case pluginNotInstalled = "PLUGIN_NOT_INSTALLED"
    /// npm 包版本未通过发布冷静期、弃用或安全公告检查。
    case pluginSecurityRejected = "PLUGIN_SECURITY_REJECTED"
    /// npm 包安全检查本身失败（网络、超时、响应非法）；失败关闭。
    case pluginSecurityCheckFailed = "PLUGIN_SECURITY_CHECK_FAILED"

    /// 协议边界文本格式：`<CODE>: <message>`。
    public func formatted(message: String) -> String {
        "\(rawValue): \(message)"
    }
}

/// 插件管理/市场错误：稳定错误码 + 可读消息 + 可选的子进程输出尾部。
public struct PluginManagementError: Error, Codable, Sendable, Equatable, LocalizedError, CustomStringConvertible {
    /// 稳定错误码。
    public let code: PluginManagementErrorCode
    /// 面向开发者/UI 的可读消息。
    public let message: String
    /// 子进程输出末尾截取（物化依赖失败时附带），无则为 nil。
    public let outputTail: String?
    /// 结构化失败诊断分类（可推断时附带）。
    public let diagnostic: RuntimeFailureDiagnostic?

    /// 创建插件管理错误。
    /// - Parameters:
    ///   - code: 稳定错误码。
    ///   - message: 可读消息。
    ///   - outputTail: 可选的输出尾部。
    ///   - diagnostic: 可选的结构化失败诊断。
    public init(
        code: PluginManagementErrorCode,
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
