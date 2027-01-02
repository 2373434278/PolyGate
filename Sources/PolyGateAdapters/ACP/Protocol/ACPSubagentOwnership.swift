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

    /// 设置根会话 id；当根会话变化时清空由旧根建立的全部子会话声明。
    mutating func setRootSessionID(_ id: String) {
        guard rootSessionID != id else { return }
        rootSessionID = id
        parents.removeAll()
    }

    func isDeclaredChild(_ id: String) -> Bool {
        parents[id] != nil
    }

    /// 解析 `session/update` 外层 `params.sessionId` 的归属。
    /// - Returns: `nil` 表示引用了未声明的子会话（协议违规）。
    func owner(forOuterSessionID raw: String?) -> Owner? {
        guard let raw, !raw.isEmpty else { return .root }
        // 根会话尚未建立时无法校验非空外层会话 id，按未声明子会话拒绝。
        guard let root = rootSessionID else { return nil }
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

    /// 声明校验结果：合法时携带父会话 id，非法时携带协议违规文案。
    private enum DeclarationValidation {
        /// 声明合法，关联到指定父会话。
        case valid(parentID: String)
        /// 声明非法，携带协议违规文案。
        case invalid(String)
    }

    /// 仅校验声明是否合法，不修改所有权（供映射前预检，避免映射失败后残留声明）。
    func declarationError(childID: String, parentOwner: Owner) -> String? {
        if case .invalid(let error) = validateDeclaration(childID: childID, parentOwner: parentOwner) {
            return error
        }
        return nil
    }

    /// 校验并声明（或确认已存在）一个子会话；返回协议违规文案，nil 表示成功。
    mutating func declareSubagent(childID: String, parentOwner: Owner) -> String? {
        switch validateDeclaration(childID: childID, parentOwner: parentOwner) {
        case .invalid(let error):
            return error
        case .valid(let parentID):
            parents[childID] = parentID
            return nil
        }
    }

    private func validateDeclaration(
        childID: String,
        parentOwner: Owner
    ) -> DeclarationValidation {
        guard let root = rootSessionID else {
            return .invalid("subagent_update 在 session/new 之前到达")
        }
        guard !childID.isEmpty else {
            return .invalid("subagent_update 缺少 sessionId")
        }
        let parentID: String
        switch parentOwner {
        case .root:
            parentID = root
        case .child(let id):
            parentID = id
        }
        if childID == parentID {
            return .invalid("subagent_update 不能声明自指子会话")
        }
        if childID == root {
            return .invalid("subagent_update 不能将根会话声明为子会话")
        }
        if !(parentOwner == .root), parents[parentID] == nil {
            return .invalid("session/update 引用了未声明的子会话：\(parentID)")
        }
        var cursor: String? = parentID
        var seen: Set<String> = []
        while let current = cursor {
            if current == childID {
                return .invalid("subagent_update 不能形成子会话环")
            }
            guard seen.insert(current).inserted else { break }
            cursor = parents[current]
        }
        if let existing = parents[childID], existing != parentID {
            return .invalid("subagent_update 不能移动已有子会话")
        }
        return .valid(parentID: parentID)
    }
}
