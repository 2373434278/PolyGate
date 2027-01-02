import Foundation
import PolyGateCore
import PolyGateDomain

@MainActor
extension AppModel {
    // MARK: - 调用操作

    /// 以选中的选项 ID 答复指定权限请求。
    public func resolvePermission(permissionID: String, optionId: String) async {
        guard let runtime else { return }
        await runtime.permissionBroker.resolve(
            permissionID: permissionID,
            resolution: .selected(optionId)
        )
    }

    /// 请求取消指定调用。
    public func cancelInvocation(id: String) async {
        guard let runtime else { return }
        await runtime.coordinator.cancel(invocationID: id)
    }

    /// 取消指定子代理会话；能力不支持或调用已终态时协调器侧为空操作。
    public func cancelSubagent(invocationID: String, sessionID: String) async {
        guard let runtime else { return }
        await runtime.coordinator.cancelSubagent(invocationID: invocationID, sessionID: sessionID)
    }

    /// 清除管道中所有已结束的调用。
    public func clearFinished() async {
        guard let runtime else { return }
        let removed = await runtime.coordinator.clearFinished()
        guard !removed.isEmpty else { return }
        countedTerminalIDs.subtract(removed)
    }
}
