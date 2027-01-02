import Foundation
import PolyGateCore
import Observation

/// 联网索引同步的状态与编排：持有同步中标记、最近同步时间，并负责抓取、过滤与合并调用顺序。
@MainActor
@Observable
final class LibraryOnlineSyncController {
    /// 同步索引中（同步按钮置灰并显示进度）；仅由 `sync(...)` 自身维护。
    private(set) var syncing = false
    /// 上次成功联网同步的时间；nil 表示本次启动后尚未同步。
    private(set) var lastSyncAt: Date?

    /// 执行一次在线索引同步；已处于同步中或抓取后任务被取消时返回 nil。
    ///
    /// - Parameters:
    ///   - fetcher: 在线版本来源（测试可注入桩）。
    ///   - catalog: 抓取开始时的目录快照。
    ///   - applyReleases: 把过滤后的发布信息合并进目录，返回确有变化的条目 id。
    ///   - redetectSystemAgents: 同步完成后重新探测本机 Agents。
    @discardableResult
    func sync(
        using fetcher: any LibraryOnlineFetching,
        catalog: [LibraryItem],
        applyReleases: ([String: LibraryOnlineRelease]) -> [String],
        redetectSystemAgents: () async -> Void
    ) async -> LibraryOnlineSyncOutcome? {
        guard !syncing else { return nil }
        syncing = true
        defer { syncing = false }

        let snapshot = catalog
        let result = await fetcher.fetchLatestReleases(for: snapshot.map(\.libraryOnlineItem))
        if Task.isCancelled { return nil }
        let knownIDs = Set(snapshot.map(\.id))
        let failedIDSet = Set(result.failedIDs)
        let failedIDs = snapshot.map(\.id).filter { failedIDSet.contains($0) }
        let releases = result.releases.filter { knownIDs.contains($0.key) && !failedIDSet.contains($0.key) }
        let updatedIDs = applyReleases(releases)
        let succeededCount = releases.count

        await redetectSystemAgents()
        if succeededCount > 0 {
            lastSyncAt = Date()
        }
        return LibraryOnlineSyncOutcome(
            checkedCount: snapshot.count,
            succeededCount: succeededCount,
            updatedIDs: updatedIDs,
            failedIDs: failedIDs
        )
    }
}
