import Foundation
import PolyGateDomain

/// 以 permission id 保存 continuation（actor）。超时、调用取消或 App 退出时以 `.cancelled` 结束等待，
/// 不采纳任何默认 allow。
public actor PermissionBroker: PermissionResolving {
    private struct Pending {
        let invocationID: String
        let token: UUID
        let continuation: CheckedContinuation<PermissionResolution, Never>
        var timeoutTask: Task<Void, Never>?
    }

    private var pending: [String: Pending] = [:]
    private var idsByInvocation: [String: [String]] = [:]
    /// 在等待任务尚未注册到 Broker 前就已到达的解决结果（例如极快的取消/选择/超时）。
    private var earlyResolutions: [String: PermissionResolution] = [:]
    private var earlyOrder: [String] = []
    /// 已完成（解决/超时/取消）的 permission id；迟到的 resolve 不得污染预解决缓存。
    private var settledIDs: Set<String> = []
    private var settledOrder: [String] = []
    private let earlyLimit = 256
    /// 已解决 permission id 的去重上限：仅保证最近该数量的 id 迟到 resolve 为空操作。
    private let settledLimit = 1024
    private let timeout: Duration

    /// 创建权限等待 Broker。
    /// - Parameter timeout: 单个权限请求的最长等待时间；小于等于零表示不设超时。
    public init(timeout: Duration = .seconds(120)) {
        self.timeout = timeout
    }

    /// 挂起等待该权限请求被解决；超时自动以 `.cancelled` 唤醒。
    public func request(_ request: PermissionRequest) async -> PermissionResolution {
        let token = UUID()
        let requestID = request.id
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<PermissionResolution, Never>) in
                if Task.isCancelled {
                    if self.earlyResolutions.removeValue(forKey: requestID) != nil {
                        self.earlyOrder.removeAll { $0 == requestID }
                    }
                    self.markSettled(requestID)
                    continuation.resume(returning: .cancelled)
                    return
                }
                self.clearSettled(requestID)
                if let early = self.earlyResolutions.removeValue(forKey: requestID) {
                    self.earlyOrder.removeAll { $0 == requestID }
                    self.markSettled(requestID)
                    continuation.resume(returning: early)
                    return
                }
                let timeout = self.timeout
                let timeoutTask: Task<Void, Never>? = timeout > .zero
                    ? Task { [weak self] in
                        do {
                            try await Task.sleep(for: timeout)
                        } catch {
                            return
                        }
                        await self?.resolve(
                            permissionID: requestID,
                            resolution: .cancelled,
                            expectedToken: token
                        )
                    }
                    : nil
                // 同名 id 覆盖前取消旧等待，并把它从旧 invocation 的索引里移除，避免后续 cancel 再次命中。
                if let old = pending.removeValue(forKey: requestID) {
                    old.timeoutTask?.cancel()
                    if var oldIDs = self.idsByInvocation[old.invocationID] {
                        oldIDs.removeAll { $0 == requestID }
                        if oldIDs.isEmpty {
                            self.idsByInvocation.removeValue(forKey: old.invocationID)
                        } else {
                            self.idsByInvocation[old.invocationID] = oldIDs
                        }
                    }
                    old.continuation.resume(returning: .cancelled)
                }
                pending[requestID] = Pending(
                    invocationID: request.invocationID,
                    token: token,
                    continuation: continuation,
                    timeoutTask: timeoutTask
                )
                idsByInvocation[request.invocationID, default: []].append(requestID)
            }
        } onCancel: {
            Task { await self.cancel(requestID: requestID, expectedToken: token) }
        }
    }

    /// 以外部解决结果唤醒对应的权限等待；若等待尚未注册，则暂存结果供之后的 `request` 立即取用
    /// （最多缓存 256 条，超出时淘汰最旧项）。
    public func resolve(permissionID: String, resolution: PermissionResolution) async {
        await resolve(permissionID: permissionID, resolution: resolution, expectedToken: nil)
    }

    /// 统一解决/缓存入口；`expectedToken` 非 nil 时仅当等待仍属于该 token 才生效，
    /// 避免迟到取消误伤同名的新请求；`expectedToken` 为 nil 且无等待时进入预解决缓存。
    private func resolve(
        permissionID: String,
        resolution: PermissionResolution,
        expectedToken: UUID?
    ) async {
        guard let entry = pending[permissionID] else {
            guard expectedToken == nil else { return }
            // 已解决/超时/取消的请求：迟到的 resolve（重复点击、超时后选择）必须为空操作。
            guard !settledIDs.contains(permissionID) else { return }
            // 等待任务尚未注册：记住预解决结果，避免 request 错过取消/选择。
            if earlyResolutions[permissionID] == nil {
                earlyOrder.append(permissionID)
            }
            earlyResolutions[permissionID] = resolution
            while earlyOrder.count > earlyLimit {
                let oldest = earlyOrder.removeFirst()
                earlyResolutions.removeValue(forKey: oldest)
            }
            return
        }
        if let expectedToken, entry.token != expectedToken { return }
        pending.removeValue(forKey: permissionID)
        markSettled(permissionID)
        entry.timeoutTask?.cancel()
        if var ids = idsByInvocation[entry.invocationID] {
            ids.removeAll { $0 == permissionID }
            if ids.isEmpty {
                idsByInvocation.removeValue(forKey: entry.invocationID)
            } else {
                idsByInvocation[entry.invocationID] = ids
            }
        }
        entry.continuation.resume(returning: resolution)
    }

    /// 记录 permission id 已完成，并淘汰最旧的记录以限制容量。
    private func markSettled(_ permissionID: String) {
        guard settledIDs.insert(permissionID).inserted else { return }
        settledOrder.append(permissionID)
        while settledOrder.count > settledLimit {
            settledIDs.remove(settledOrder.removeFirst())
        }
    }

    /// 清除已完成标记：同名 permission id 发起新的等待时重新允许预解决缓存。
    private func clearSettled(_ permissionID: String) {
        guard settledIDs.remove(permissionID) != nil else { return }
        settledOrder.removeAll { $0 == permissionID }
    }

    /// 取消某次调用的全部待处理权限等待（以 `.cancelled` 唤醒）。
    public func cancel(invocationID: String) async {
        guard let ids = idsByInvocation.removeValue(forKey: invocationID) else { return }
        for id in ids {
            // 仅按注册时 token 取消本调用仍持有的等待，避免误伤同名新请求或写入预解决缓存。
            guard let token = pending[id]?.token else { continue }
            await resolve(permissionID: id, resolution: .cancelled, expectedToken: token)
        }
    }

    /// 取消单个待处理权限等待；仅当仍属于该 token 注册的等待时才生效，避免迟到取消误伤同名新请求。
    private func cancel(requestID: String, expectedToken: UUID) async {
        await resolve(permissionID: requestID, resolution: .cancelled, expectedToken: expectedToken)
    }

    /// 待处理数量（测试用）。
    public func pendingCount() -> Int {
        pending.count
    }

    /// 指定权限请求当前是否已注册并在等待解决。
    public func hasPending(permissionID: String) -> Bool {
        pending[permissionID] != nil
    }
}
