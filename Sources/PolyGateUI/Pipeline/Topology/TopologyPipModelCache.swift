import Foundation
import PolyGateDomain

/// 菜单栏拓扑小窗缓存：仅在调用快照、Agent 展示名或语言变化时重建聚合。
final class TopologyPipModelCache {
    private struct SnapshotSignature: Hashable {
        let id: String
        let targetAgentID: String
        let callerAgentID: String?
        let state: String
        let createdAt: Date
        let model: String?
        let modelExplicit: Bool
    }

    private struct AgentSignature: Hashable {
        let id: String
        let name: String
    }

    private struct Key: Hashable {
        let snapshots: [SnapshotSignature]
        let agents: [AgentSignature]
        let language: String
    }

    private var cachedKey: Key?
    private var cachedModel: TopologyPipModel?

    /// 返回按当前可见输入缓存的菜单栏拓扑小窗模型；输入未变化时复用上次聚合结果。
    @MainActor
    func model(for model: AppModel) -> TopologyPipModel {
        let orderedSnapshots = model.snapshots.values.sorted { lhs, rhs in
            if lhs.createdAt != rhs.createdAt {
                return lhs.createdAt < rhs.createdAt
            }
            return lhs.id < rhs.id
        }
        let snapshots = orderedSnapshots.map { snapshot in
            SnapshotSignature(
                id: snapshot.id,
                targetAgentID: snapshot.targetAgentID,
                callerAgentID: snapshot.callerAgentID,
                state: snapshot.state.rawValue,
                createdAt: snapshot.createdAt,
                model: snapshot.model,
                modelExplicit: snapshot.modelExplicit
            )
        }
        let agents = model.agents.map { agent in
            AgentSignature(id: agent.id, name: agent.name)
        }
        let key = Key(
            snapshots: snapshots,
            agents: agents,
            language: PGI18n.state.language.rawValue
        )
        if key == cachedKey, let cachedModel {
            return cachedModel
        }
        let built = TopologyPipModel(model: model)
        cachedKey = key
        cachedModel = built
        return built
    }
}
