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
        let enabled: Bool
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

    private var cachedKey: Key?
    private var cachedGraph: TopologyGraph?

    /// 返回按当前可见输入缓存的拓扑图；输入未变化时复用上次聚合结果。
    @MainActor
    func graph(rows: [PipelineRow], model: AppModel) -> TopologyGraph {
        let snapshots = rows.map { row in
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
        let contexts = rows.map { row in
            let usage = model.contextUsage(for: row.snapshot.id)
            return ContextSignature(
                invocationID: row.snapshot.id,
                used: usage?.used,
                size: usage?.size,
                model: usage?.model
            )
        }
        let agents = model.agents.map { agent in
            AgentSignature(
                id: agent.id,
                name: agent.name,
                enabled: agent.enabled,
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
        if key == cachedKey, let cachedGraph {
            return cachedGraph
        }
        let graph = TopologyGraph(rows: rows, model: model)
        cachedKey = key
        cachedGraph = graph
        return graph
    }
}
