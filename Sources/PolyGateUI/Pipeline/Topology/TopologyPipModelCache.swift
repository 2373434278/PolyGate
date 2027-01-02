import Foundation
import PolyGateDomain

/// 菜单栏拓扑小窗缓存：仅在调用快照、Agent 展示名或语言变化时重建聚合。
@MainActor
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

    private struct Entry {
        /// 构建该变体时使用的输入签名。
        let key: Key
        /// 缓存的聚合模型。
        let pipModel: TopologyPipModel
    }

    private var cachedEntries: [Bool: Entry] = [:]
    /// 上次排序得到的快照 id 顺序；集合未变时复用顺序，避免每次查询都排序。
    private var orderedSnapshotIDs: [String] = []

    /// 返回按当前可见输入缓存的拓扑小窗模型；`activeOnly` 为 `true` 时仅聚合未结束调用。
    func model(for model: AppModel, activeOnly: Bool = false) -> TopologyPipModel {
        let orderedSnapshots: [InvocationSnapshot]
        if orderedSnapshotIDs.count == model.snapshots.count,
           orderedSnapshotIDs.allSatisfy({ model.snapshots[$0] != nil }) {
            orderedSnapshots = orderedSnapshotIDs.compactMap { model.snapshots[$0] }
        } else {
            let sorted = model.snapshots.values.sorted { lhs, rhs in
                if lhs.createdAt != rhs.createdAt {
                    return lhs.createdAt < rhs.createdAt
                }
                return lhs.id < rhs.id
            }
            orderedSnapshotIDs = sorted.map(\.id)
            orderedSnapshots = sorted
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
        if let entry = cachedEntries[activeOnly], entry.key == key {
            return entry.pipModel
        }
        let built = TopologyPipModel(model: model, activeOnly: activeOnly)
        cachedEntries[activeOnly] = Entry(key: key, pipModel: built)
        return built
    }
}
