import Foundation

/// 调用历史落盘前的密钥脱敏策略。
///
/// 仅替换规则可识别的密钥（供应商 API key、PEM 私钥、JWT、URL 密码与敏感赋值），
/// 不处理邮箱、电话、人名等个人信息。占位符格式为 `[REDACTED:<KIND>:<n>]`，
/// 其中 `<KIND>` 为 `API_KEY`、`PRIVATE_KEY`、`TOKEN` 或 `PASSWORD`，`<n>` 按
/// 同一记录内该 kind 首次出现顺序递增。同一记录内相同原始密钥共享同一个占位符，
/// 且不保留可逆映射。
public struct HistoryRedactor: Sendable {
    /// 创建脱敏策略。
    public init() {}

    /// 返回仅对 `prompt`、`output` 与错误的可读文本脱敏后的记录副本。
    ///
    /// 脱敏前由共享引擎执行终端安全归一化（移除 ANSI/CSI/OSC、bidi 与不可见控制字符，
    /// 并把 `\r` 归一为 `\n`），因此含控制字符的文本即使没有密钥匹配也会被改写；
    /// `schemaVersion`、错误码与其余字段保持不变。
    public func redact(_ record: CallHistoryRecord) -> CallHistoryRecord {
        var state = SecretRedactionEngine.State()
        let prompt = SecretRedactionEngine.redact(record.prompt, state: &state)
        let output = SecretRedactionEngine.redact(record.output, state: &state)
        let error = record.error.map { existing -> GatewayError in
            let message = SecretRedactionEngine.redact(existing.message, state: &state)
            let stderrTail = existing.stderrTail.map {
                SecretRedactionEngine.redact($0, state: &state)
            }
            return GatewayError(
                code: existing.code,
                message: message,
                stderrTail: stderrTail
            )
        }
        guard prompt != record.prompt || output != record.output || error != record.error else {
            return record
        }
        return record.replacingContent(prompt: prompt, output: output, error: error)
    }
}
