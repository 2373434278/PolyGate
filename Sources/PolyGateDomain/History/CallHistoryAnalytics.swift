import Foundation

/// 单个 Agent 的累计使用统计。
public struct AgentUsageSummary: Identifiable, Sendable, Equatable {
    /// 目标 Agent id。
    public let agentID: String
    /// 展示名称；当前注册表存在同名时优先使用当前名称。
    public let agentName: String
    /// 累计调用次数。
    public let calls: Int
    /// 成功（`.completed`）次数。
    public let succeeded: Int
    /// 失败次数；`.failed` 记录以及非终态的历史异常记录都计入此处，保证成功/失败/取消三类之和等于 `calls`。
    public let failed: Int
    /// 取消（`.cancelled`）次数。
    public let cancelled: Int
    /// 累计耗时（毫秒）。
    public let totalDurationMilliseconds: Int
    /// 最近一次调用的结束时间。
    public let lastCallAt: Date
    /// 结束时间最新的、带错误的记录的 `error`；无错误记录时为 nil。
    public let lastError: GatewayError?

    /// 稳定标识（等于 `agentID`）。
    public var id: String { agentID }

    /// 成功率百分比（`0...100`）；无调用时为 0。
    public var successRate: Double {
        guard calls > 0 else { return 0 }
        return Double(succeeded) / Double(calls) * 100
    }

    /// 平均耗时（毫秒）；无调用时为 0。
    public var averageDurationMilliseconds: Int {
        guard calls > 0 else { return 0 }
        return totalDurationMilliseconds / calls
    }
}

/// 调用历史的纯聚合函数。
public enum CallHistoryAnalytics {
    /// 按 `targetAgentID` 聚合调用记录。
    ///
    /// 名称优先取 `currentNames` 中的当前注册名称，缺失时回退记录内保存的名称，
    /// 记录内名称也为空时回退为 Agent id。结果按调用次数降序、名称本地化升序、
    /// Agent id 升序排列。
    ///
    /// - Parameters:
    ///   - records: 全部历史记录，顺序不限。
    ///   - currentNames: 当前注册表中 `agentID -> 名称` 的映射。
    /// - Returns: 每个出现过的 Agent 一条统计。
    public static func agentSummaries(
        records: [CallHistoryRecord],
        currentNames: [String: String]
    ) -> [AgentUsageSummary] {
        var accumulators: [String: Accumulator] = [:]
        for record in records {
            accumulators[record.targetAgentID, default: Accumulator()].consume(record)
        }
        return accumulators.values.compactMap { accumulator -> AgentUsageSummary? in
            // 每个累加器都由 consume 创建，lastCallAt 必有值；守卫避免把缺失值伪造成 1970 纪元时间。
            guard let lastCallAt = accumulator.lastCallAt else { return nil }
            let id = accumulator.agentID
            let registered = currentNames[id]?.trimmingCharacters(in: .whitespacesAndNewlines)
            let name = registered.flatMap { $0.isEmpty ? nil : $0 }
                ?? accumulator.lastRecordName
                ?? id
            return AgentUsageSummary(
                agentID: id,
                agentName: name,
                calls: accumulator.calls,
                succeeded: accumulator.succeeded,
                failed: accumulator.failed,
                cancelled: accumulator.cancelled,
                totalDurationMilliseconds: accumulator.totalDuration,
                lastCallAt: lastCallAt,
                lastError: accumulator.lastError
            )
        }
        .sorted { lhs, rhs in
            if lhs.calls != rhs.calls { return lhs.calls > rhs.calls }
            let nameOrder = lhs.agentName.localizedStandardCompare(rhs.agentName)
            if nameOrder != .orderedSame { return nameOrder == .orderedAscending }
            return lhs.agentID < rhs.agentID
        }
    }

    /// 聚合中间状态。
    private struct Accumulator {
        var agentID = ""
        var calls = 0
        var succeeded = 0
        var failed = 0
        var cancelled = 0
        var totalDuration = 0
        var lastCallAt: Date?
        var lastRecordName: String?
        var lastRecordAt: Date?
        var lastError: GatewayError?
        var lastErrorAt: Date?
        var lastErrorID = ""

        mutating func consume(_ record: CallHistoryRecord) {
            agentID = record.targetAgentID
            calls += 1
            switch record.state {
            case .completed:
                succeeded += 1
            case .failed:
                failed += 1
            case .cancelled:
                cancelled += 1
            default:
                // 历史记录应为终态；来自旧/异常持久化数据的非终态记录计入失败，保证各计数划分 calls。
                failed += 1
            }
            totalDuration += record.durationMilliseconds
            if lastCallAt.map({ record.finishedAt > $0 }) ?? true {
                lastCallAt = record.finishedAt
            }
            let trimmedName = record.targetAgentName.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedName.isEmpty {
                if lastRecordAt.map({ record.finishedAt > $0 }) ?? true {
                    lastRecordName = trimmedName
                    lastRecordAt = record.finishedAt
                }
            }
            if let error = record.error {
                let isNewer = lastErrorAt.map { record.finishedAt > $0 } ?? true
                let isTieBreak = lastErrorAt == record.finishedAt && record.id > lastErrorID
                if isNewer || isTieBreak {
                    lastError = error
                    lastErrorAt = record.finishedAt
                    lastErrorID = record.id
                }
            }
        }
    }
}
