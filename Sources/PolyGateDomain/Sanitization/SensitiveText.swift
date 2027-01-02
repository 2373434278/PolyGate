import Foundation

/// 面向错误、横幅与日志的敏感文本清理。
///
/// 统一复用 `HistoryRedactor` 的密钥识别规则，并先执行终端安全处理，避免控制序列拆分密钥绕过匹配。
public enum SensitiveText {
    /// 先移除终端/不可见控制字符与序列，再按 `HistoryRedactor` 同一套规则脱敏；保留正常换行。
    ///
    /// 相同密钥在同一次调用内共享同一个 `[REDACTED:<KIND>:<n>]` 占位符。
    ///
    /// - Parameter text: 待清理的文本。
    /// - Returns: 去除控制序列并脱敏后的文本。
    public static func redacted(_ text: String) -> String {
        var state = SecretRedactionEngine.State()
        return SecretRedactionEngine.redact(text, state: &state)
    }

    /// 先做终端安全单行化再脱敏（与 `redacted` 一致：先归一化再匹配，避免控制字符拆分密钥绕过识别），
    /// 用于日志、错误横幅与 MCP 错误载荷。
    ///
    /// - Parameter text: 待清理的文本。
    /// - Returns: 不含换行、制表与控制序列的脱敏单行文本。
    public static func singleLineRedacted(_ text: String) -> String {
        let safe = TermSafeText.singleLine(text)
        var state = SecretRedactionEngine.State()
        return SecretRedactionEngine.redactNormalized(safe, state: &state)
    }

    /// 脱敏 `GatewayError` 的 message 与 stderr 摘要值，保持 code 不变。
    ///
    /// message 保留正常换行；stderr 摘要转为单行。两个字段共享同一次调用的占位符映射。
    ///
    /// - Parameter error: 待清理的网关错误。
    /// - Returns: 清理后的新错误值；`code` 保持不变。
    public static func redacted(_ error: GatewayError) -> GatewayError {
        var state = SecretRedactionEngine.State()
        let message = SecretRedactionEngine.redact(error.message, state: &state)
        let stderrTail = error.stderrTail.map { summary in
            SecretRedactionEngine.redactNormalized(TermSafeText.singleLine(summary), state: &state)
        }
        return GatewayError(
            code: error.code,
            message: message,
            stderrTail: stderrTail
        )
    }

    /// 任意错误的安全单行描述：`singleLineRedacted(error.localizedDescription)`。
    ///
    /// - Parameter error: 待描述的错误。
    /// - Returns: 可直接进入日志或横幅的脱敏单行文本。
    public static func errorDescription(_ error: any Error) -> String {
        singleLineRedacted(error.localizedDescription)
    }
}
