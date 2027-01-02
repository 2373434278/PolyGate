import Foundation
import PolyGateDomain
import SwiftUI

/// 拓扑图缓存：仅在行快照、上下文用量或 Agent 展示配置变化时重建聚合。
final class TopologyGraphCache {
    private struct SnapshotSignature: Hashable {
        let id: String
        let targetAgentID: String
        let callerAgentID: String?
        let depth: Int
        let state: String
        let createdAt: Date
    }

    private struct ContextSignature: Hashable {
        let invocationID: String
        let used: Int?
        let size: Int?
        let model: String?
    }

    private struct AgentSignature: Hashable {
        let id: String
        let name: String
        let supportsHTTPMCP: Bool
        let currentModel: String
        let isLoading: Bool
    }

    private struct Key: Hashable {
        let snapshots: [SnapshotSignature]
        let contexts: [ContextSignature]
        let agents: [AgentSignature]
        let language: String
    }

    private struct Entry {
        /// 构建该变体时使用的输入签名。
        let key: Key
        /// 缓存的拓扑图。
        let graph: TopologyGraph
    }

    private var cachedEntries: [Bool: Entry] = [:]

    /// 返回按当前可见输入缓存的拓扑图；`activeOnly` 为 `true` 时仅聚合未结束调用。
    @MainActor
    func graph(rows: [PipelineRow], model: AppModel, activeOnly: Bool = false) -> TopologyGraph {
        let sourceRows = activeOnly ? rows.filter { $0.snapshot.state.isActive } : rows
        let snapshots = sourceRows.map { row in
            let snapshot = row.snapshot
            return SnapshotSignature(
                id: snapshot.id,
                targetAgentID: snapshot.targetAgentID,
                callerAgentID: snapshot.callerAgentID,
                depth: snapshot.path.count,
                state: snapshot.state.rawValue,
                createdAt: snapshot.createdAt
            )
        }
        let contexts = sourceRows.map { row in
            let usage = model.contextUsage(for: row.snapshot.id)
            return ContextSignature(
                invocationID: row.snapshot.id,
                used: usage?.used,
                size: usage?.size,
                model: usage?.model
            )
        }
        // 仅对行快照引用到的调用方/目标 Agent 纳入签名：聚合只读取这些 ID 的状态，
        // 无关 Agent 的模型发现/加载状态变化不再触发拓扑重建。
        var referencedAgentIDs = Set<String>()
        for row in sourceRows {
            referencedAgentIDs.insert(row.snapshot.targetAgentID)
            if let callerAgentID = row.snapshot.callerAgentID, !callerAgentID.isEmpty {
                referencedAgentIDs.insert(callerAgentID)
            }
        }
        let agentsByID = Dictionary(model.agents.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
        let agents = referencedAgentIDs.sorted().compactMap { id -> AgentSignature? in
            guard let agent = agentsByID[id] else { return nil }
            return AgentSignature(
                id: agent.id,
                name: agent.name,
                supportsHTTPMCP: model.observedInfo(for: agent.id)?.supportsHTTPMCP == true,
                currentModel: model.currentModel(forAgentID: agent.id),
                isLoading: model.isLoadingModels(forAgentID: agent.id)
            )
        }
        let key = Key(
            snapshots: snapshots,
            contexts: contexts,
            agents: agents,
            language: PGI18n.state.language.rawValue
        )
        if let entry = cachedEntries[activeOnly], entry.key == key {
            return entry.graph
        }
        let graph = TopologyGraph(rows: sourceRows, model: model)
        cachedEntries[activeOnly] = Entry(key: key, graph: graph)
        return graph
    }
}
