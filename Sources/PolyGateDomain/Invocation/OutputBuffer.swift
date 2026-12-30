/// 输出缓冲：最多保留 `limit` 个 Character，超出时截断并追加固定标记。
public struct OutputBuffer: Sendable, Equatable {
    /// 保留字符数上限（按 Character/字素簇计）。
    public let limit: Int
    /// 当前已收集文本；截断后末尾包含 `truncationMarker`。
    public private(set) var text: String = ""
    /// 是否曾因超出 `limit` 截断过。
    public private(set) var isTruncated: Bool = false
    /// 已追加字符数的上界；字素合并只会让真实字符数变小，用于避免每次 append 都扫描全文。
    private var cachedCount: Int = 0

    /// 创建空缓冲；默认上限 32000 个 Character。
    public init(limit: Int = 32_000) {
        self.limit = limit
    }

    /// 比较限额、文本与截断状态，忽略内部计数缓存。
    public static func == (lhs: OutputBuffer, rhs: OutputBuffer) -> Bool {
        lhs.limit == rhs.limit && lhs.text == rhs.text && lhs.isTruncated == rhs.isTruncated
    }

    /// 追加一段文本；返回结果文本是否发生变化。截断后不再接受新文本。
    @discardableResult
    public mutating func append(_ delta: String) -> Bool {
        guard !isTruncated, !delta.isEmpty else { return false }
        let deltaCount = delta.count
        if cachedCount + deltaCount <= limit {
            text.append(contentsOf: delta)
            cachedCount += deltaCount
            return true
        }
        // 上界已超限时再精确计数，兼容组合字符与字素簇合并。
        let currentCount = text.count
        let remaining = limit - currentCount
        if deltaCount <= remaining {
            text.append(contentsOf: delta)
            cachedCount = currentCount + deltaCount
            return true
        }
        if remaining > 0 {
            text.append(contentsOf: delta.prefix(remaining))
        }
        isTruncated = true
        text.append(truncationMarker)
        return true
    }

    /// 截断时追加的固定标记，包含保留上限。
    public var truncationMarker: String {
        "\n\n[PolyGate truncated output at \(limit) characters]"
    }
}
