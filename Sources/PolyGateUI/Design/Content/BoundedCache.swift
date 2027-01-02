import Foundation

/// 固定容量、按插入顺序淘汰最旧条目的内存缓存；同时支持条目数与总成本上限。
struct BoundedCache<Key: Hashable, Value> {
    private struct Entry {
        let value: Value
        let cost: Int
        let token: Int
    }

    private struct OrderSlot {
        let key: Key
        let token: Int
    }

    private var entries: [Key: Entry] = [:]
    private var order: [OrderSlot] = []
    private var head = 0
    private var nextToken = 0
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
            entries[key] = Entry(value: value, cost: cost, token: existing.token)
            totalCost += cost
        } else {
            nextToken += 1
            entries[key] = Entry(value: value, cost: cost, token: nextToken)
            order.append(OrderSlot(key: key, token: nextToken))
            totalCost += cost
        }
        while entries.count > maxEntries || totalCost > maxCost {
            while head < order.count, entries[order[head].key]?.token != order[head].token {
                head += 1
            }
            guard head < order.count else { break }
            let oldest = order[head]
            head += 1
            if let removed = entries.removeValue(forKey: oldest.key) {
                totalCost -= removed.cost
            }
            if head > 64, head * 2 >= order.count {
                order.removeFirst(head)
                head = 0
            }
        }
    }

    /// 当前缓存条目数。
    var count: Int { entries.count }

    /// 清空所有条目。
    mutating func removeAll() {
        entries.removeAll()
        order.removeAll()
        head = 0
        nextToken = 0
        totalCost = 0
    }
}
