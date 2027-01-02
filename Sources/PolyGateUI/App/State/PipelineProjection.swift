import Foundation
import PolyGateDomain

/// 管道图的一行（一次调用）。
public struct PipelineRow: Identifiable, Sendable, Equatable {
    /// 调用的唯一标识（与 `snapshot.id` 相同）。
    public let id: String
    /// 该调用的最新快照。
    public let snapshot: InvocationSnapshot
    /// 在调用树中的层级，根调用为 0。
    public let depth: Int

    /// 创建一行管道图数据。
    public init(id: String, snapshot: InvocationSnapshot, depth: Int) {
        self.id = id
        self.snapshot = snapshot
        self.depth = depth
    }

    /// 所属根调用的标识，用于把整棵调用树归组。
    public var rootID: String { snapshot.rootID }
    /// 该调用是否已进入终态（完成、失败或取消）。
    public var isTerminal: Bool { snapshot.isTerminal }
}

/// 各集合的单调修订号，供 UI 层按需同步，避免每次事件全量深比较。
public struct PipelineCollectionRevisions: Equatable, Sendable {
    /// 调用快照集合的修订号。
    public var snapshots = 0
    /// 时间线集合的修订号。
    public var timelines = 0
    /// 待处理权限集合的修订号。
    public var permissions = 0
    /// 会话流条目集合的修订号。
    public var sessionItems = 0
    /// 协议原始帧集合的修订号。
    public var protocolFrames = 0
    /// 上下文用量集合的修订号。
    public var contextUsage = 0
    /// 子代理会话集合的修订号。
    public var subagents = 0
    /// 已观测 Agent 能力集合的修订号。
    public var observedAgents = 0
    /// token 审计记录集合的修订号。
    public var tokenAudits = 0

    /// 创建全零的初始修订号。
    public init() {}
}

/// 纯事件归约器：把 `PipelineEvent` 序列归约成管道 UI 所需状态。
/// 文本增量先进入 `pendingText`，由调用方按最高约 20 Hz 调用 `flushText()` 合并发布；
/// 状态、权限、时间线与终态在 `apply(_:)` 中立即生效。
public struct PipelineProjection: Sendable {
    /// 各集合的单调修订号，每次归约修改集合时递增，供 UI 判断是否需要重新读取。
    public private(set) var revisions = PipelineCollectionRevisions()
    /// 按调用 id 索引的最新快照。
    public private(set) var snapshots: [String: InvocationSnapshot] = [:]
    /// 调用首次出现时的创建顺序，用于稳定排序管道行。
    public private(set) var creationOrder: [String] = []
    /// 按调用 id 归集的会话时间线条目，超过 `timelineLimit` 时丢弃最旧条目。
    public private(set) var timelines: [String: [TimelineEntry]] = [:]
    /// 待处理权限，按发生顺序排列。
    public private(set) var pendingPermissions: [PermissionRequest] = []
    /// 按调用 id 缓存、尚未合并进快照的文本增量。
    public private(set) var pendingText: [String: String] = [:]
    /// 每次调用的会话流条目（同 id upsert，保持首次出现顺序）。
    public private(set) var sessionItems: [String: [SessionItem]] = [:]
    /// 检查器「协议」页按调用归集的原始帧。
    public private(set) var protocolFrames: [String: [ProtocolFrame]] = [:]
    /// 上下文用量（按调用）。
    public private(set) var contextUsage: [String: ContextUsageSnapshot] = [:]
    /// 子代理会话记录（按调用归集，保持首次出现顺序）。
    public private(set) var subagents: [String: [SubagentSessionRecord]] = [:]
    /// Agents 页观测到的运行时能力（按 agent id）。
    public private(set) var observedAgents: [String: AgentObservedInfo] = [:]
    /// 短期 token 审计记录（按记录 id）。
    public private(set) var tokenAudits: [String: TokenAuditRecord] = [:]
    /// 输出已按 `outputLimit` 截断的调用 id，后续文本增量与截断判定据此跳过。
    private var truncatedIDs: Set<String> = []
    /// 当前快照输出（含截断标记）的字符数缓存，避免文本增量热路径扫描全文。
    private var outputCounts: [String: Int] = [:]
    /// 待合并文本增量的字符数缓存。
    private var pendingCounts: [String: Int] = [:]
    /// 固定的输出截断标记；初始化时按 `outputLimit` 生成一次。
    private let truncationMarker: String
    /// 截断标记的字符数。
    private let truncationMarkerCount: Int

    /// 单次调用输出保留的最大字符数，超出部分追加截断标记。
    public let outputLimit: Int
    /// 单次调用时间线条目上限。
    public let timelineLimit: Int
    /// 单次调用会话流条目上限。
    public let sessionItemLimit: Int
    /// 单次调用协议帧条目上限。
    public let protocolFrameLimit: Int
    /// 单次调用子代理会话记录上限；超出时丢弃最旧记录。
    public let subagentLimit: Int

    /// 创建归约器并配置各集合的容量上限。
    public init(
        outputLimit: Int = 32_000,
        timelineLimit: Int = 400,
        sessionItemLimit: Int = 500,
        protocolFrameLimit: Int = 600,
        subagentLimit: Int = 256
    ) {
        self.outputLimit = outputLimit
        self.timelineLimit = timelineLimit
        self.sessionItemLimit = sessionItemLimit
        self.protocolFrameLimit = protocolFrameLimit
        self.subagentLimit = subagentLimit
        let marker = OutputBuffer(limit: outputLimit).truncationMarker
        self.truncationMarker = marker
        self.truncationMarkerCount = marker.count
    }

    /// 按 `outputLimit` 截断文本并追加固定截断标记。
    private func truncatedOutput(_ text: String) -> String {
        String(text.prefix(outputLimit)) + truncationMarker
    }

    // MARK: - 归约

    /// 归约一条管道事件：状态快照、权限、时间线与终态立即生效；
    /// 文本增量仅累积到 `pendingText`，等待 `flushText()` 合并发布。
    public mutating func apply(_ event: PipelineEvent) {
        switch event.payload {
        case .invocationUpdated(var snapshot):
            if snapshots[snapshot.id] == nil {
                creationOrder.append(snapshot.id)
            }
            // 快照是权威输出（状态迁移时由 Coordinator 生成），丢弃该调用的待合并文本
            pendingText.removeValue(forKey: snapshot.id)
            pendingCounts.removeValue(forKey: snapshot.id)
            if snapshot.isTerminal {
                let before = pendingPermissions.count
                pendingPermissions.removeAll { $0.invocationID == snapshot.id }
                if pendingPermissions.count != before {
                    revisions.permissions += 1
                }
            }
            let originalCount = snapshot.output.count
            let wasTruncated = originalCount > outputLimit
            if wasTruncated {
                snapshot.output = truncatedOutput(snapshot.output)
                outputCounts[snapshot.id] = outputLimit + truncationMarkerCount
            } else {
                outputCounts[snapshot.id] = originalCount
            }
            // 非终态快照可能替换输出（权限切换、模型切换等），需按新输出重新判定截断状态。
            if snapshot.isTerminal {
                truncatedIDs.remove(snapshot.id)
            } else if wasTruncated {
                truncatedIDs.insert(snapshot.id)
            } else {
                truncatedIDs.remove(snapshot.id)
            }
            snapshots[snapshot.id] = snapshot
            revisions.snapshots += 1

        case .textDelta(let invocationID, let text):
            guard text.isEmpty == false,
                  let current = snapshots[invocationID],
                  !current.state.isTerminal,
                  !truncatedIDs.contains(invocationID) else { return }
            // 仅保留到输出上限 + 1 个字符：足以让 flushText 检测溢出并打上截断标记。
            let currentCount = outputCounts[invocationID] ?? current.output.count
            outputCounts[invocationID] = currentCount
            let budget = max(0, outputLimit - currentCount) + 1
            let pendingCount = pendingCounts[invocationID] ?? pendingText[invocationID]?.count ?? 0
            if pendingCount < budget {
                let appended = text.prefix(budget - pendingCount)
                var buffer = pendingText[invocationID] ?? ""
                buffer.append(contentsOf: appended)
                pendingText[invocationID] = buffer
                pendingCounts[invocationID] = pendingCount + appended.count
            }

        case .timeline(let entry):
            var list = timelines[entry.invocationID] ?? []
            list.append(entry)
            if list.count > timelineLimit {
                list.removeFirst(list.count - timelineLimit)
            }
            timelines[entry.invocationID] = list
            revisions.timelines += 1

        case .sessionItem(let item):
            var list = sessionItems[item.invocationID] ?? []
            if let index = list.firstIndex(where: { $0.id == item.id }) {
                guard list[index] != item else { return }
                list[index] = item
            } else {
                list.append(item)
                if list.count > sessionItemLimit {
                    list.removeFirst(list.count - sessionItemLimit)
                }
            }
            sessionItems[item.invocationID] = list
            revisions.sessionItems += 1

        case .contextUsage(let invocationID, let usage):
            contextUsage[invocationID] = usage
            revisions.contextUsage += 1

        case .subagentUpdated(let invocationID, let subagent):
            var list = subagents[invocationID] ?? []
            if let index = list.firstIndex(where: { $0.id == subagent.id }) {
                list[index] = subagent
            } else {
                list.append(subagent)
                if list.count > subagentLimit {
                    let overflow = list.count - subagentLimit
                    // 优先淘汰非活动记录，避免丢弃仍在运行、仍可能发送更新或需要取消的子代理。
                    var evictable = list.indices.filter { index in
                        switch list[index].state {
                        case .running, .requiresAction: return false
                        default: return true
                        }
                    }
                    if evictable.count < overflow {
                        evictable = Array(list.indices)
                    }
                    for index in evictable.prefix(overflow).reversed() {
                        list.remove(at: index)
                    }
                }
            }
            subagents[invocationID] = list
            revisions.subagents += 1

        case .protocolFrame(let frame):
            guard let invocationID = frame.invocationID else { break }
            var list = protocolFrames[invocationID] ?? []
            list.append(frame)
            if list.count > protocolFrameLimit {
                list.removeFirst(list.count - protocolFrameLimit)
            }
            protocolFrames[invocationID] = list
            revisions.protocolFrames += 1

        case .agentObserved(let agentID, let info):
            if let existing = observedAgents[agentID] {
                let merged = existing.merging(info)
                guard merged != existing else { return }
                observedAgents[agentID] = merged
            } else {
                observedAgents[agentID] = info
            }
            revisions.observedAgents += 1

        case .tokenAudit(let record):
            tokenAudits[record.id] = record
            revisions.tokenAudits += 1

        case .tokenAuditsPruned(let ids):
            var changed = false
            for id in ids where tokenAudits.removeValue(forKey: id) != nil {
                changed = true
            }
            if changed {
                revisions.tokenAudits += 1
            }

        case .permissionRequested(let request):
            if let index = pendingPermissions.firstIndex(where: { $0.id == request.id }) {
                guard pendingPermissions[index] != request else { return }
                pendingPermissions.remove(at: index)
            }
            pendingPermissions.append(request)
            revisions.permissions += 1

        case .permissionResolved(let permissionID, let invocationID, let resolution):
            let before = pendingPermissions.count
            pendingPermissions.removeAll { $0.id == permissionID }
            if pendingPermissions.count != before {
                revisions.permissions += 1
            }
            if var list = sessionItems[invocationID] {
                var changed = false
                for index in list.indices where list[index].permissionID == permissionID {
                    if list[index].permissionResolution != resolution {
                        list[index].permissionResolution = resolution
                        changed = true
                    }
                }
                if changed {
                    sessionItems[invocationID] = list
                    revisions.sessionItems += 1
                }
            }

        case .cleared(let invocationIDs):
            let removed = Set(invocationIDs)
            var snapshotsChanged = false
            var timelinesChanged = false
            var sessionItemsChanged = false
            var protocolFramesChanged = false
            var contextUsageChanged = false
            var subagentsChanged = false
            for id in removed {
                if snapshots.removeValue(forKey: id) != nil { snapshotsChanged = true }
                if pendingText.removeValue(forKey: id) != nil { pendingCounts.removeValue(forKey: id) }
                if timelines.removeValue(forKey: id) != nil { timelinesChanged = true }
                truncatedIDs.remove(id)
                if sessionItems.removeValue(forKey: id) != nil { sessionItemsChanged = true }
                if protocolFrames.removeValue(forKey: id) != nil { protocolFramesChanged = true }
                if contextUsage.removeValue(forKey: id) != nil { contextUsageChanged = true }
                if subagents.removeValue(forKey: id) != nil { subagentsChanged = true }
                outputCounts.removeValue(forKey: id)
            }
            let beforeOrderCount = creationOrder.count
            creationOrder.removeAll { removed.contains($0) }
            if creationOrder.count != beforeOrderCount { snapshotsChanged = true }
            let beforePermissions = pendingPermissions.count
            pendingPermissions.removeAll { removed.contains($0.invocationID) }
            if snapshotsChanged { revisions.snapshots += 1 }
            if timelinesChanged { revisions.timelines += 1 }
            if sessionItemsChanged { revisions.sessionItems += 1 }
            if protocolFramesChanged { revisions.protocolFrames += 1 }
            if contextUsageChanged { revisions.contextUsage += 1 }
            if subagentsChanged { revisions.subagents += 1 }
            if pendingPermissions.count != beforePermissions { revisions.permissions += 1 }

        case .gatewayStatus:
            break
        }
    }

    /// 移除投影中指定 Agent 的观测条目（Agent 编辑/删除后防止旧事件投影复活缓存）。
    public mutating func removeObservedAgent(_ agentID: String) {
        if observedAgents.removeValue(forKey: agentID) != nil {
            revisions.observedAgents += 1
        }
    }

    /// 仅保留仍存在于注册表中的 Agent 观测条目。
    public mutating func retainObservedAgents(keeping validIDs: Set<String>) {
        let stale = observedAgents.keys.filter { !validIDs.contains($0) }
        guard !stale.isEmpty else { return }
        for id in stale {
            observedAgents.removeValue(forKey: id)
        }
        revisions.observedAgents += 1
    }

    /// 把累积的文本增量合并进快照（最多 `outputLimit` 个 Character + 固定截断标记）。
    /// 返回发生变化的调用 id 集合。
    @discardableResult
    public mutating func flushText() -> Set<String> {
        guard !pendingText.isEmpty else { return [] }
        let pending = pendingText
        pendingText.removeAll()
        pendingCounts.removeAll()
        var changed = Set<String>()
        for (id, delta) in pending {
            guard !delta.isEmpty,
                  !truncatedIDs.contains(id),
                  var snapshot = snapshots[id],
                  !snapshot.state.isTerminal else { continue }
            let merged = snapshot.output + delta
            let mergedCount = merged.count
            if mergedCount > outputLimit {
                snapshot.output = truncatedOutput(merged)
                outputCounts[id] = outputLimit + truncationMarkerCount
                truncatedIDs.insert(id)
            } else {
                snapshot.output = merged
                outputCounts[id] = mergedCount
            }
            snapshots[id] = snapshot
            changed.insert(id)
        }
        if !changed.isEmpty {
            revisions.snapshots += 1
        }
        return changed
    }

    // MARK: - 行顺序

    /// 行顺序：活动根调用及其后代（按创建顺序），再按创建顺序的终态根树；
    /// 根下子调用按创建顺序紧邻排列（DFS 先序）。
    ///
    /// 返回管道图当前可见的全部调用行，已按展示顺序展开层级。
    public var rows: [PipelineRow] {
        let creationIndex = Dictionary(uniqueKeysWithValues: creationOrder.enumerated().map { ($1, $0) })
        var childrenByParent: [String: [String]] = [:]
        var roots: [String] = []
        for id in creationOrder {
            guard let snapshot = snapshots[id] else { continue }
            if let parentID = snapshot.parentID, snapshots[parentID] != nil {
                childrenByParent[parentID, default: []].append(id)
            } else {
                roots.append(id)
            }
        }
        roots.sort { lhs, rhs in
            let lhsTerminal = snapshots[lhs]?.isTerminal ?? true
            let rhsTerminal = snapshots[rhs]?.isTerminal ?? true
            if lhsTerminal != rhsTerminal { return !lhsTerminal } // 活动根在前
            return (creationIndex[lhs] ?? 0) < (creationIndex[rhs] ?? 0)
        }

        var result: [PipelineRow] = []
        func append(_ id: String, depth: Int) {
            guard let snapshot = snapshots[id] else { return }
            result.append(PipelineRow(id: id, snapshot: snapshot, depth: depth))
            for child in childrenByParent[id] ?? [] {
                append(child, depth: depth + 1)
            }
        }
        for root in roots {
            append(root, depth: 0)
        }
        return result
    }

    // MARK: - 查询

    /// 可被 `clearFinished()` 清除的终态根（没有活动后代）。
    public var removableRootIDs: Set<String> {
        var activeRoots = Set<String>()
        for snapshot in snapshots.values where !snapshot.isTerminal {
            activeRoots.insert(snapshot.rootID)
        }
        var result = Set<String>()
        for snapshot in snapshots.values where snapshot.isTerminal {
            let hasParentSnapshot = snapshot.parentID.map { snapshots[$0] != nil } ?? false
            guard !hasParentSnapshot else { continue }
            if !activeRoots.contains(snapshot.rootID) {
                result.insert(snapshot.id)
            }
        }
        return result
    }

    /// 是否至少存在一个可清除的终态根调用。
    public var clearFinishedEnabled: Bool {
        !removableRootIDs.isEmpty
    }

    /// 审计记录排序：有效在前，其余按创建时间倒序。
    public var sortedTokenAudits: [TokenAuditRecord] {
        tokenAudits.values.sorted { lhs, rhs in
            if lhs.isActive != rhs.isActive { return lhs.isActive }
            return lhs.createdAt > rhs.createdAt
        }
    }
}
