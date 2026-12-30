import Foundation

/// stdout 行分帧结果：成功切出的完整行与（可选的）超限原因。
struct ACPFramingBuffer {
    /// 单行字节上限；无换行的残余缓冲同样受此限制。
    enum Overflow: Equatable {
        /// 某条完整行超过上限。
        case line(limitBytes: Int)
        /// 累积缓冲超过上限仍无换行。
        case unterminated(limitBytes: Int)
    }

    /// 未形成完整行的残余字节。
    private var buffer = Data()
    /// 单行上限（字节）。
    private let maxLineBytes: Int

    /// 创建分帧缓冲。
    /// - Parameter maxLineBytes: 单行允许的最大字节数。
    init(maxLineBytes: Int) {
        self.maxLineBytes = maxLineBytes
    }

    /// 追加一段 stdout 字节并切出所有完整行；只保留未完成的尾部。
    /// - Parameter chunk: 新读入的字节。
    /// - Returns: 本批次切出的行（不含换行）与超限信息；超限后缓冲不再被消费。
    mutating func append(_ chunk: Data) -> (lines: [Data], overflow: Overflow?) {
        var lines: [Data] = []
        buffer.append(chunk)
        var cursor = buffer.startIndex
        while let newlineIndex = buffer[cursor...].firstIndex(of: 0x0A) {
            let lineData = Data(buffer[cursor..<newlineIndex])
            cursor = buffer.index(after: newlineIndex)
            if lineData.count > maxLineBytes {
                buffer = Data()
                return (lines, .line(limitBytes: maxLineBytes))
            }
            lines.append(lineData)
        }
        if cursor > buffer.startIndex {
            buffer = Data(buffer[cursor...])
        }
        if buffer.count > maxLineBytes {
            buffer = Data()
            return (lines, .unterminated(limitBytes: maxLineBytes))
        }
        return (lines, nil)
    }
}
