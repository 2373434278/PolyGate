import Foundation

/// 单次调用的状态。终态（`completed` / `failed` / `cancelled`）不可再迁移；不设排队状态。
public enum InvocationState: String, Codable, Sendable, Equatable, CaseIterable {
    /// 调用已创建，尚未开始与目标 Agent 握手。
    case starting
    /// 正在执行 ACP `initialize`。
    case initializing
    /// 正在创建或加载 ACP 会话。
    case creatingSession
    /// 正在执行 `session/prompt` 并接收更新。
    case prompting
    /// 目标 Agent 发起权限请求，等待用户解决；解决后回到 `.prompting`。
    case waitingForPermission
    /// 正常完成（终态）。
    case completed
    /// 因错误失败（终态）。
    case failed
    /// 被取消（终态）。
    case cancelled

    /// 是否为终态（`completed` / `failed` / `cancelled`）。
    public var isTerminal: Bool {
        self == .completed || self == .failed || self == .cancelled
    }

    /// 是否仍处于活动状态（非终态）。
    public var isActive: Bool { !isTerminal }
}

/// 非法状态迁移。`InvocationStateMachine` 抛出此错误且不改变原状态。
public struct InvalidStateTransition: Error, LocalizedError, Sendable, Equatable, CustomStringConvertible {
    /// 迁移前的状态。
    public let from: InvocationState
    /// 被拒绝的目标状态。
    public let to: InvocationState

    /// 创建非法迁移错误。
    public init(from: InvocationState, to: InvocationState) {
        self.from = from
        self.to = to
    }

    /// 中文错误描述，包含源状态与目标状态原始值。
    public var description: String {
        "非法状态迁移：\(from.rawValue) → \(to.rawValue)"
    }

    /// `LocalizedError` 描述，与 `description` 相同。
    public var errorDescription: String? { description }
}

/// 纯值类型状态机。唯一合法迁移表见 `allowedTransitions(from:)`。
public struct InvocationStateMachine: Sendable, Equatable {
    /// 当前状态；只能通过 `transition(to:)` 修改。
    public private(set) var state: InvocationState

    /// 创建状态机；默认从 `.starting` 开始，调用方必须传入合法初始状态。
    public init(initial: InvocationState = .starting) {
        self.state = initial
    }

    /// 唯一允许的迁移表：
    /// - starting → initializing | failed | cancelled
    /// - initializing → creatingSession | failed | cancelled
    /// - creatingSession → prompting | failed | cancelled
    /// - prompting → waitingForPermission | completed | failed | cancelled
    /// - waitingForPermission → prompting | failed | cancelled
    /// - completed / failed / cancelled → 无（终态）
    public static func allowedTransitions(from state: InvocationState) -> [InvocationState] {
        switch state {
        case .starting:
            return [.initializing, .failed, .cancelled]
        case .initializing:
            return [.creatingSession, .failed, .cancelled]
        case .creatingSession:
            return [.prompting, .failed, .cancelled]
        case .prompting:
            return [.waitingForPermission, .completed, .failed, .cancelled]
        case .waitingForPermission:
            return [.prompting, .failed, .cancelled]
        case .completed, .failed, .cancelled:
            return []
        }
    }

    /// 判断从 `state` 到 `next` 是否为允许的迁移。
    public static func allows(from state: InvocationState, to next: InvocationState) -> Bool {
        allowedTransitions(from: state).contains(next)
    }

    /// 执行迁移；非法迁移抛 `InvalidStateTransition` 且状态保持不变。
    public mutating func transition(to next: InvocationState) throws {
        guard Self.allows(from: state, to: next) else {
            throw InvalidStateTransition(from: state, to: next)
        }
        state = next
    }
}
