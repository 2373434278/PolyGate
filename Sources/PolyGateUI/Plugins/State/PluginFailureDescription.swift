import Foundation
import PolyGateDomain

/// 运行时与插件操作的统一错误展示格式：稳定错误码 + 本地化消息 + 可选结构化诊断。
enum PluginFailureDescription {
    /// 将错误字段格式化为界面文本。
    /// - Parameters:
    ///   - code: 稳定错误码。
    ///   - message: 可读错误消息。
    ///   - diagnostic: 可选结构化诊断。
    /// - Returns: 展示文本。
    static func format(
        code: String,
        message: String,
        diagnostic: RuntimeFailureDiagnostic?
    ) -> String {
        let codeLabel = PGI18n.t(code)
        let prefix = codeLabel == code ? code : "\(code) (\(codeLabel))"
        let safeMessage = SensitiveText.singleLineRedacted(message)
        var text = "\(prefix): \(PGI18n.t(safeMessage))"
        if let diagnostic {
            let diagnosticLabel = PGI18n.t(diagnostic.localizationKey)
            if !diagnosticLabel.isEmpty, diagnosticLabel != diagnostic.localizationKey {
                text += " · \(diagnosticLabel)"
            }
        }
        return SensitiveText.singleLineRedacted(text)
    }
}
