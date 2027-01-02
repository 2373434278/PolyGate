import AppKit

/// 将文本写入系统粘贴板（先清空现有内容）。
/// 默认不附加剪贴板隐私标记；敏感内容（令牌、密钥、含凭证的载荷）由调用方显式传入 `concealed: true`，
/// 以附加 `org.nspasteboard.ConcealedType` 与 `org.nspasteboard.TransientType` 通知剪贴板历史工具。
/// - Parameters:
///   - text: 要复制的字符串。
///   - concealed: 是否标记为不应被剪贴板历史记录的敏感内容；默认为 `false`。
/// - Returns: 写入是否成功；失败时粘贴板已被清空。
@MainActor
@discardableResult
func copyToPasteboard(_ text: String, concealed: Bool = false) -> Bool {
    let pasteboard = NSPasteboard.general
    pasteboard.clearContents()
    let didWrite = pasteboard.setString(text, forType: .string)
    if concealed {
        pasteboard.setData(Data(), forType: NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"))
        pasteboard.setData(Data(), forType: NSPasteboard.PasteboardType("org.nspasteboard.TransientType"))
    }
    return didWrite
}
