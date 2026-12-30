import Foundation
import PolyGateDomain

/// Agent 编辑器 sheet 的会话状态：用稳定的 `id` 驱动 `.sheet(item:)`，并区分新建与编辑现有 Agent。
struct AgentEditorState: Identifiable {
    /// 每次打开编辑器生成的唯一标识，使新建模式也能被 `.sheet(item:)` 稳定呈现。
    let id = UUID()
    /// 正在编辑的原始配置；`nil` 表示新建 Agent。
    let original: AgentConfig?

    /// 创建“新建 Agent”的编辑器状态。
    static func creating() -> Self {
        Self(original: nil)
    }

    /// 创建“编辑现有 Agent”的编辑器状态，以传入配置作为表单初始值。
    init(editing agent: AgentConfig) {
        self.original = agent
    }

    private init(original: AgentConfig?) {
        self.original = original
    }
}
