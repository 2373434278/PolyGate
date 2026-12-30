import Foundation

/// ACP 与 MCP 协议帧共用的载荷截断规则：单帧上限 64 KiB，超出时截断并追加说明。
enum ProtocolFramePayload {
    /// 单帧载荷上限（字节）。
    static let maxBytes = 64 * 1024

    /// 按 UTF-8 字节截断载荷；未超限时原样返回。
    static func capped(_ text: String, limit: Int = maxBytes) -> String {
        truncate(text, limit: limit) { "\n…[truncated protocol frame: \($0) bytes total]" }
    }

    /// 按 UTF-8 字节截断并追加说明文本；返回结果（含说明）不超过 `limit` 字节，
    /// 且不会切断多字节字符。
    static func truncate(_ text: String, limit: Int, note: (Int) -> String) -> String {
        let totalBytes = text.utf8.count
        guard totalBytes > limit else { return text }
        let noteText = note(totalBytes)
        let noteBytes = noteText.utf8.count
        // 说明文本本身占满预算时只保留截断前缀，保证结果仍不超过上限。
        guard limit > noteBytes else { return utf8Prefix(text, byteCount: max(0, limit)) }
        let head = utf8Prefix(text, byteCount: limit - noteBytes)
        return head + noteText
    }

    /// 取 `text` 的前 `byteCount` 个 UTF-8 字节，并回退到最近的完整标量边界。
    static func utf8Prefix(_ text: String, byteCount: Int) -> String {
        guard byteCount > 0 else { return "" }
        let utf8 = text.utf8
        let end = utf8.index(utf8.startIndex, offsetBy: byteCount, limitedBy: utf8.endIndex) ?? utf8.endIndex
        if end == utf8.endIndex { return text }
        var cut = end
        while cut > utf8.startIndex, (utf8[cut] & 0xC0) == 0x80 {
            cut = utf8.index(before: cut)
        }
        guard cut > utf8.startIndex else { return "" }
        return String(decoding: utf8[utf8.startIndex..<cut], as: UTF8.self)
    }
}
