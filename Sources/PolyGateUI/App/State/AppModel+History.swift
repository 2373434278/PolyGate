import Foundation
import PolyGateCore
import PolyGateDomain

extension AppModel {
    /// 取消上一次历史刷新任务并异步重新读取调用历史。
    func scheduleHistoryRefresh() {
        historyRefreshTask?.cancel()
        historyRefreshTask = Task { [weak self] in
            await self?.refreshHistory()
        }
    }

    /// 从当前运行时读取全部持久化调用历史并写入 `callHistory`。
    public func refreshHistory() async {
        let generation = runtimeGeneration
        guard let reader = runtime?.history else { return }
        historyRefreshSequence += 1
        let sequence = historyRefreshSequence
        callHistory.beginLoading()
        do {
            let records = try await reader.load()
            guard !Task.isCancelled, runtimeGeneration == generation, sequence == historyRefreshSequence else {
                finishHistoryLoadingIfCurrent(sequence)
                return
            }
            callHistory.replace(records: records)
        } catch is CancellationError {
            // 取消属于正常生命周期切换：仅结束本次刷新自己的 loading，不清空记录。
            finishHistoryLoadingIfCurrent(sequence)
        } catch {
            guard !Task.isCancelled, runtimeGeneration == generation, sequence == historyRefreshSequence else {
                finishHistoryLoadingIfCurrent(sequence)
                return
            }
            callHistory.fail(SensitiveText.errorDescription(error))
        }
    }

    /// 仅当本次刷新仍是最新请求时结束 loading，避免过期任务清掉新请求的加载态。
    private func finishHistoryLoadingIfCurrent(_ sequence: Int) {
        guard sequence == historyRefreshSequence else { return }
        callHistory.endLoading()
    }
}
