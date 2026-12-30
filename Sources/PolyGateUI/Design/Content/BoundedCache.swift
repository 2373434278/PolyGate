import Foundation

/// 固定容量、按插入顺序淘汰最旧条目的内存缓存；同时支持条目数与总成本上限。
struct BoundedCache<Key: Hashable, Value> {
    private struct Entry {
        let value: Value
        let cost: Int
    }

    private var entries: [Key: Entry] = [:]
    private var order: [Key] = []
    private var totalCost = 0
    /// 最多保留的条目数；为 0 时不缓存任何条目。
    let maxEntries: Int
    /// 所有条目成本之和的上限；单条成本超过该值时不会写入。
    let maxCost: Int

    /// 创建缓存。
    /// - Parameters:
    ///   - maxEntries: 最多保留的条目数。
    ///   - maxCost: 总成本上限，默认不限制。
    init(maxEntries: Int, maxCost: Int = .max) {
        self.maxEntries = max(0, maxEntries)
        self.maxCost = max(0, maxCost)
    }

    /// 读取命中条目，不改变淘汰顺序。
    func get(_ key: Key) -> Value? {
        entries[key]?.value
    }

    /// 写入条目并按插入顺序淘汰最旧条目，直到满足条目数与总成本上限。
    mutating func set(_ key: Key, _ value: Value, cost: Int) {
        guard maxEntries > 0, cost >= 0, cost <= maxCost else { return }
        if let existing = entries[key] {
            totalCost -= existing.cost
            entries[key] = Entry(value: value, cost: cost)
            totalCost += cost
        } else {
            entries[key] = Entry(value: value, cost: cost)
            order.append(key)
            totalCost += cost
        }
        while entries.count > maxEntries || totalCost > maxCost {
            guard !order.isEmpty else { break }
            let oldest = order.removeFirst()
            if let removed = entries.removeValue(forKey: oldest) {
                totalCost -= removed.cost
            }
        }
    }

    /// 当前缓存条目数。
    var count: Int { entries.count }

    /// 清空所有条目。
    mutating func removeAll() {
        entries.removeAll()
        order.removeAll()
        totalCost = 0
    }
}
