import Foundation
import Observation
import PolyGateDomain

/// 调用历史页面状态控制器：保存已加载记录、筛选条件与当前选中项。
@MainActor @Observable
public final class CallHistoryController {
    /// 全部已加载记录（按结束时间降序，其次按 id 升序）。
    public private(set) var records: [CallHistoryRecord] = []
    /// 最近一次加载失败的错误描述；加载成功或重置后为 `nil`。
    public private(set) var loadError: String?
    /// 是否正在加载历史记录。
    public private(set) var isLoading = false
    /// 搜索框文本；命中目标 Agent 名、ID、调用方、模型、提示词、输出或错误消息。
    public var searchText = ""
    /// 按目标 Agent 筛选；`nil` 表示不筛选。
    public var agentFilter: String?
    /// 按终态状态筛选。
    public var stateFilter: HistoryStateFilter = .all
    /// 当前选中记录的 id；`nil` 表示关闭详情面板。
    public var selectedRecordID: String?

    /// 记录代数；`replace(records:)` / `reset()` 改变记录内容时递增，用于派生缓存失效判定。
    @ObservationIgnored private var recordsGeneration = 0
    /// 筛选结果缓存：仅当搜索词、Agent 筛选、状态筛选与记录代数都未变化时复用。
    @ObservationIgnored private var filteredCache: FilteredRecordsCache?
    /// 各 Agent 使用统计缓存：仅当记录代数与注册表名称表未变化时复用。
    @ObservationIgnored private var summaryCache: SummaryCache?

    /// 筛选缓存条目；保存生成时的输入与结果，避免每次视图求值都重扫全部记录字段。
    private struct FilteredRecordsCache {
        /// 生成缓存时规范化后的搜索词。
        let query: String
        /// 生成缓存时的 Agent 筛选。
        let agentFilter: String?
        /// 生成缓存时的状态筛选。
        let stateFilter: HistoryStateFilter
        /// 生成缓存时的记录代数。
        let generation: Int
        /// 生成缓存时的记录总数，仅用于在记录被替换后兜底判定。
        let recordCount: Int
        /// 缓存筛选结果。
        let records: [CallHistoryRecord]
    }

    /// 使用统计缓存条目。
    private struct SummaryCache {
        /// 生成缓存时的记录代数。
        let generation: Int
        /// 生成缓存时的注册表名称表。
        let names: [String: String]
        /// 缓存的使用统计结果。
        let summaries: [AgentUsageSummary]
    }

    /// 创建空的调用历史控制器。
    public init() {}

    /// 标记加载开始并清除上一次的错误。
    public func beginLoading() {
        isLoading = true
        loadError = nil
    }

    /// 用新加载的全部记录替换缓存，并清理失效选中项。
    public func replace(records: [CallHistoryRecord]) {
        recordsGeneration += 1
        filteredCache = nil
        summaryCache = nil
        self.records = records.sorted { lhs, rhs in
            if lhs.finishedAt != rhs.finishedAt { return lhs.finishedAt > rhs.finishedAt }
            return lhs.id < rhs.id
        }
        loadError = nil
        isLoading = false
        if let selectedRecordID, !self.records.contains(where: { $0.id == selectedRecordID }) {
            self.selectedRecordID = nil
        }
    }

    /// 仅结束加载态，不清空记录、错误与派生缓存（用于取消/过期刷新）。
    public func endLoading() {
        isLoading = false
    }

    /// 记录加载失败；保留当前记录不变。
    public func fail(_ message: String) {
        loadError = message
        isLoading = false
    }

    /// 清空记录、筛选条件与选中项。
    public func reset() {
        recordsGeneration += 1
        filteredCache = nil
        summaryCache = nil
        records = []
        loadError = nil
        isLoading = false
        selectedRecordID = nil
        searchText = ""
        agentFilter = nil
        stateFilter = .all
    }

    /// 应用状态、Agent 与搜索筛选后的记录列表。
    ///
    /// 结果会按搜索词、Agent 筛选、状态筛选与记录代数缓存；仅在输入变化后重新扫描字段。
    public var filteredRecords: [CallHistoryRecord] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        if let cache = filteredCache,
           cache.generation == recordsGeneration,
           cache.recordCount == records.count,
           cache.query == query,
           cache.agentFilter == agentFilter,
           cache.stateFilter == stateFilter {
            return cache.records
        }
        let filtered = records.filter { record in
            switch stateFilter {
            case .all:
                break
            case .completed:
                guard record.state == .completed else { return false }
            case .failed:
                guard record.state == .failed else { return false }
            case .cancelled:
                guard record.state == .cancelled else { return false }
            }
            if let agentFilter, record.targetAgentID != agentFilter { return false }
            guard !query.isEmpty else { return true }
            let fields: [String?] = [
                record.targetAgentName,
                record.targetAgentID,
                record.callerAgentID,
                record.model,
                record.prompt,
                record.output,
                record.error?.message
            ]
            return fields.contains { field in
                field?.localizedCaseInsensitiveContains(query) == true
            }
        }
        filteredCache = FilteredRecordsCache(
            query: query,
            agentFilter: agentFilter,
            stateFilter: stateFilter,
            generation: recordsGeneration,
            recordCount: records.count,
            records: filtered
        )
        return filtered
    }

    /// 按当前注册表名称汇总各 Agent 累计使用统计；记录与名称表未变化时复用上次聚合排序结果。
    /// - Parameter currentNames: 当前注册表中的 Agent id → 显示名映射。
    public func agentSummaries(currentNames: [String: String]) -> [AgentUsageSummary] {
        // 读取可观察的记录属性，确保记录替换时使用方会重新求值。
        let currentRecords = records
        if let cache = summaryCache,
           cache.generation == recordsGeneration,
           cache.names == currentNames {
            return cache.summaries
        }
        let summaries = CallHistoryAnalytics.agentSummaries(records: currentRecords, currentNames: currentNames)
        summaryCache = SummaryCache(generation: recordsGeneration, names: currentNames, summaries: summaries)
        return summaries
    }

    /// 当前选中的记录；仅在记录命中当前筛选结果时解析，避免详情面板展示被筛选隐藏的记录。
    public var selectedRecord: CallHistoryRecord? {
        guard let selectedRecordID else { return nil }
        return filteredRecords.first { $0.id == selectedRecordID }
    }

    /// 累计调用次数。
    public var totalCalls: Int {
        records.count
    }

    /// 成功完成的调用次数。
    public var succeededCount: Int {
        records.count { $0.state == .completed }
    }

    /// 全部记录累计耗时（毫秒）。
    public var totalDurationMilliseconds: Int {
        records.reduce(0) { $0 + $1.durationMilliseconds }
    }
}
