import Foundation

/// 子会话所有权表：跟踪根会话与已声明子会话的父子关系。
/// 仅由 `ACPAgentSession` actor 持有并在串行上下文中更新。
struct ACPSubagentOwnership: Equatable, Sendable {
    enum Owner: Hashable, Equatable, Sendable {
        case root
        case child(String)
    }

    /// 根会话 id；`session/new` 成功后写入。
    var rootSessionID: String?
    /// child sessionId -> immediate parent sessionId。
    private(set) var parents: [String: String] = [:]

    mutating func setRootSessionID(_ id: String) {
        rootSessionID = id
    }

    func isDeclaredChild(_ id: String) -> Bool {
        parents[id] != nil
    }

    /// 解析 `session/update` 外层 `params.sessionId` 的归属。
    /// - Returns: `nil` 表示引用了未声明的子会话（协议违规）。
    func owner(forOuterSessionID raw: String?) -> Owner? {
        guard let raw, !raw.isEmpty else { return .root }
        guard let root = rootSessionID else { return .root }
        if raw == root { return .root }
        if parents[raw] != nil { return .child(raw) }
        return nil
    }

    /// 归属对应的父会话 id。根在 `session/new` 之前为空串（由调用方先校验）。
    func parentID(for owner: Owner) -> String {
        switch owner {
        case .root:
            return rootSessionID ?? ""
        case .child(let id):
            return id
        }
    }

    /// 仅校验声明是否合法，不修改所有权（供映射前预检，避免映射失败后残留声明）。
    func declarationError(childID: String, parentOwner: Owner) -> String? {
        validateDeclaration(childID: childID, parentOwner: parentOwner).error
    }

    /// 校验并声明（或确认已存在）一个子会话；返回协议违规文案，nil 表示成功。
    mutating func declareSubagent(childID: String, parentOwner: Owner) -> String? {
        let result = validateDeclaration(childID: childID, parentOwner: parentOwner)
        if let error = result.error {
            return error
        }
        guard let parentID = result.parentID else {
            return "subagent_update 缺少 sessionId"
        }
        parents[childID] = parentID
        return nil
    }

    private func validateDeclaration(
        childID: String,
        parentOwner: Owner
    ) -> (parentID: String?, error: String?) {
        guard let root = rootSessionID else {
            return (nil, "subagent_update 在 session/new 之前到达")
        }
        guard !childID.isEmpty else {
            return (nil, "subagent_update 缺少 sessionId")
        }
        let parentID: String
        switch parentOwner {
        case .root:
            parentID = root
        case .child(let id):
            parentID = id
        }
        if childID == parentID {
            return (nil, "subagent_update 不能声明自指子会话")
        }
        if childID == root {
            return (nil, "subagent_update 不能将根会话声明为子会话")
        }
        if !(parentOwner == .root), parents[parentID] == nil {
            return (nil, "session/update 引用了未声明的子会话：\(parentID)")
        }
        var cursor: String? = parentID
        var seen: Set<String> = []
        while let current = cursor {
            if current == childID {
                return (nil, "subagent_update 不能形成子会话环")
            }
            guard seen.insert(current).inserted else { break }
            cursor = parents[current]
        }
        if let existing = parents[childID], existing != parentID {
            return (nil, "subagent_update 不能移动已有子会话")
        }
        return (parentID, nil)
    }
}
