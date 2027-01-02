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

    /// 超过该字节数的已消费前缀会在下一次追加前被压缩，避免每次追加都复制尾部。
    private static let compactionThreshold = 64 * 1024

    /// 未形成完整行的残余字节；已消费前缀保留到压缩时再丢弃。
    private var buffer = Data()
    /// `buffer` 中已切出或已丢弃的前缀字节数。
    private var consumed = 0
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
        compactIfNeeded()
        buffer.append(chunk)
        var scan = buffer.startIndex + consumed
        while let newlineIndex = buffer[scan...].firstIndex(of: 0x0A) {
            let lineData = Data(buffer[scan..<newlineIndex])
            scan = buffer.index(after: newlineIndex)
            if lineData.count > maxLineBytes {
                reset()
                return (lines, .line(limitBytes: maxLineBytes))
            }
            lines.append(lineData)
            consumed = scan - buffer.startIndex
        }
        if consumed >= buffer.count {
            reset()
        } else if consumed >= Self.compactionThreshold {
            compact()
        }
        if buffer.count - consumed > maxLineBytes {
            reset()
            return (lines, .unterminated(limitBytes: maxLineBytes))
        }
        return (lines, nil)
    }

    /// 在 stdout EOF 时切出未以换行结尾的残余行。
    /// - Returns: 残余行（不超过上限且非空）或超限原因；缓冲在调用后被清空。
    mutating func finish() -> (line: Data?, overflow: Overflow?) {
        let remaining = buffer.count - consumed
        guard remaining > 0 else {
            reset()
            return (nil, nil)
        }
        guard remaining <= maxLineBytes else {
            reset()
            return (nil, .unterminated(limitBytes: maxLineBytes))
        }
        let line = Data(buffer[(buffer.startIndex + consumed)...])
        reset()
        return (line, nil)
    }

    /// 丢弃已消费前缀，保留未完成尾部。
    private mutating func compact() {
        guard consumed > 0 else { return }
        if consumed >= buffer.count {
            reset()
        } else {
            buffer = Data(buffer[(buffer.startIndex + consumed)...])
            consumed = 0
        }
    }

    /// 仅在已消费前缀达到阈值（或缓冲已全部消费）时压缩，摊薄尾部复制开销。
    private mutating func compactIfNeeded() {
        guard consumed > 0 else { return }
        if consumed >= buffer.count || consumed >= Self.compactionThreshold {
            compact()
        }
    }

    /// 清空缓冲与游标。
    private mutating func reset() {
        buffer = Data()
        consumed = 0
    }
}
