import AppKit

/// 将文本写入系统粘贴板（先清空现有内容）。
/// - Parameter text: 要复制的字符串。
/// - Returns: 写入是否成功；失败时粘贴板已被清空。
@MainActor
@discardableResult
func copyToPasteboard(_ text: String) -> Bool {
    let pasteboard = NSPasteboard.general
    pasteboard.clearContents()
    return pasteboard.setString(text, forType: .string)
}
