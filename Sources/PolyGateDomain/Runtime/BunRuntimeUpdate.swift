import Foundation

/// 已通过发布元数据校验的托管 Bun 运行时更新候选。
public struct BunRuntimeUpdateDescriptor: Sendable, Equatable {
    /// 候选版本的完整固定计划（URL、SHA-256 与字节数与发布资产一致）。
    public let plan: BunRuntimePlan
    /// 该版本正式发布的发布时间（用于发布冷静期判断与展示）。
    public let publishedAt: Date

    /// 创建更新候选。
    /// - Parameters:
    ///   - plan: 候选版本的固定安装计划。
    ///   - publishedAt: 正式发布时间。
    public init(plan: BunRuntimePlan, publishedAt: Date) {
        self.plan = plan
        self.publishedAt = publishedAt
    }
}
