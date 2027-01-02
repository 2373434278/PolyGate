import Foundation

/// stderr 环形尾部缓冲：仅保留最近 `maxBytes` 字节，按字符上限输出尾部文本。
struct ACPStderrTailBuffer {
    /// 保留的原始字节上限。
    private let maxBytes: Int
    /// 当前保留的字节。
    private var buffer = Data()

    /// 创建环形缓冲。
    /// - Parameter maxBytes: 最多保留的 stderr 字节数。
    init(maxBytes: Int) {
        self.maxBytes = max(0, maxBytes)
    }

    /// 追加新读入的 stderr 字节；超过 `maxBytes` 且超出量大于 `maxBytes` 时才压缩一次，摊薄整窗拷贝。
    mutating func append(_ chunk: Data) {
        guard maxBytes > 0 else { return }
        buffer.append(chunk)
        if buffer.count > maxBytes, buffer.count - maxBytes > maxBytes {
            buffer = Data(buffer.suffix(maxBytes))
        }
    }

    /// 返回最近 `maxBytes` 字节对应的尾部 UTF-8 文本（最多 `characterLimit` 个字符）；
    /// 无输出或上限非正时返回 `nil`。
    func tail(characterLimit: Int) -> String? {
        guard !buffer.isEmpty, characterLimit > 0 else { return nil }
        let byteLimit = maxBytes
        var start = buffer.startIndex
        if buffer.count > byteLimit {
            start = buffer.index(buffer.endIndex, offsetBy: -byteLimit)
        }
        // 跳过被截断的多字节序列残留的续字节，避免解码出 U+FFFD。
        while start < buffer.endIndex, (buffer[start] & 0xC0) == 0x80 {
            start = buffer.index(after: start)
        }
        guard start < buffer.endIndex else { return nil }
        let text = String(decoding: buffer[start...], as: UTF8.self)
        if text.count <= characterLimit {
            return text
        }
        return String(text.suffix(characterLimit))
    }
}
