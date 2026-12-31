import Foundation
import Observation
import PolyGateCore
import PolyGateDomain

/// `InvokeDraft` 构造真实命令的结果：成功得到命令，失败则携带预检报告。
enum CommandBuildResult {
    case success(InvokeAgentCommand)
    case failure(InvokePrecheckReport)
}

/// 发起调用弹窗流程控制器：管理草稿生命周期、调用命令构建、预检与拦截记录；
/// 运行时、快照、Agent 列表等通过注入闭包读取，不直接持有网关。
@MainActor
@Observable
public final class InvokeFlowController {
    /// 「发起调用」弹窗的草稿；nil 表示弹窗关闭。
    public var draft: InvokeDraft?
    /// 被预检拦截的调用草稿记录（最新在前，最多保留 8 条）。
    public var precheckRejects: [PrecheckReject] = []

    /// 默认工作目录（由组合根注入）。
    @ObservationIgnored private let homeDirectoryPath: String
    /// 读取当前调用快照（用于解析父调用与终态）。
    @ObservationIgnored private let snapshots: () -> [String: InvocationSnapshot]
    /// 读取当前 Agent 列表（用于选择默认目标）。
    @ObservationIgnored private let agents: () -> [AgentConfig]
    /// 解析目标 Agent 的模型选择。
    @ObservationIgnored private let resolveModelChoice: (String, String?) -> ModelChoice
    /// 读取 Agent 显示名。
    @ObservationIgnored private let agentName: (String) -> String
    /// 读取当前运行时（未装配时为 nil）。
    @ObservationIgnored private let runtime: () -> AppRuntime?

    /// 创建流程控制器。
    /// - Parameters:
    ///   - homeDirectoryPath: 新建草稿的默认工作目录。
    ///   - snapshots: 当前调用快照读取器。
    ///   - agents: 当前 Agent 列表读取器。
    ///   - resolveModelChoice: 模型选择解析器。
    ///   - agentName: Agent 名称读取器。
    ///   - runtime: 当前运行时读取器。
    public init(
        homeDirectoryPath: String,
        snapshots: @escaping () -> [String: InvocationSnapshot],
        agents: @escaping () -> [AgentConfig],
        resolveModelChoice: @escaping (String, String?) -> ModelChoice,
        agentName: @escaping (String) -> String,
        runtime: @escaping () -> AppRuntime?
    ) {
        self.homeDirectoryPath = homeDirectoryPath
        self.snapshots = snapshots
        self.agents = agents
        self.resolveModelChoice = resolveModelChoice
        self.agentName = agentName
        self.runtime = runtime
    }

    /// 打开「发起调用」弹窗：`replay` 时复制草稿（清空预检结果），否则创建新草稿并选择默认目标。
    public func open(targetAgentID: String? = nil, replay: InvokeDraft? = nil) {
        if let replay {
            let fresh = InvokeDraft(
                targetAgentID: replay.targetAgentID,
                modelId: replay.modelId,
                approvalMode: replay.approvalMode,
                caller: replay.caller,
                prompt: replay.prompt,
                cwd: replay.cwd
            )
            draft = fresh
            return
        }
        let preferred = targetAgentID
            ?? agents().first(where: \.enabled)?.id
            ?? agents().first?.id
            ?? ""
        draft = InvokeDraft(
            targetAgentID: preferred,
            caller: .external,
            prompt: "",
            cwd: homeDirectoryPath
        )
    }

    /// 关闭「发起调用」弹窗并丢弃草稿。
    public func close() {
        draft = nil
    }

    /// 构造真实调用命令；父调用不存在或已终态时明确失败，不静默降级为外部调用。
    func buildCommand(for draft: InvokeDraft) -> CommandBuildResult {
        let caller: CallerContext
        switch draft.caller {
        case .external:
            caller = .external
        case .parentInvocation(let parentID):
            guard let parent = snapshots()[parentID], !parent.isTerminal else {
                return .failure(InvokePrecheckReport(
                    ok: false,
                    steps: [],
                    code: .cancelled,
                    message: PGI18n.t("父调用已结束或已被清除：\(parentID)")
                ))
            }
            caller = CallerContext(
                source: .agent(parent.targetAgentID),
                parentInvocationID: parent.id,
                path: parent.path
            )
        }
        let trimmedCWD = draft.cwd.trimmingCharacters(in: .whitespacesAndNewlines)
        var cwd: String?
        if !trimmedCWD.isEmpty {
            cwd = trimmedCWD.hasPrefix("~")
                ? (trimmedCWD as NSString).expandingTildeInPath
                : trimmedCWD
        }
        let trimmedModel = (draft.modelId ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let model: String?
        if !trimmedModel.isEmpty {
            let choice = resolveModelChoice(draft.targetAgentID, trimmedModel)
            if !choice.ok {
                let available = choice.options.map(\.id).joined(separator: ", ")
                return .failure(InvokePrecheckReport(
                    ok: false,
                    steps: [],
                    code: .modelUnavailable,
                    message: PGI18n.t("目标「\(agentName(draft.targetAgentID))」未上报模型：\(trimmedModel)（可用模型：\(available.isEmpty ? "无" : available)）")
                ))
            }
            model = trimmedModel
        } else {
            model = nil
        }
        return .success(InvokeAgentCommand(
            caller: caller,
            targetAgentID: draft.targetAgentID,
            prompt: draft.prompt,
            cwd: cwd,
            model: model,
            approvalMode: draft.approvalMode
        ))
    }

    /// 弹窗内「运行预检」：无副作用，与真实 Chain 顺序一致；失败也记录到预检拦截条。
    public func precheck(_ draft: InvokeDraft) async -> InvokeDraft {
        var copy = draft
        // 调用来自已打开弹窗时，只在该草稿仍然打开且任务未取消时记录拦截；直接调用（测试/无弹窗）不限制。
        let wasOpen = self.draft?.id == draft.id
        let shouldRecord = { [weak self] in
            guard !Task.isCancelled else { return false }
            guard wasOpen else { return true }
            return self?.draft?.id == draft.id
        }
        guard let runtime = runtime() else {
            let report = InvokePrecheckReport(
                ok: false,
                steps: [],
                code: .agentError,
                message: PGI18n.t("runtime_not_ready_yet")
            )
            copy.precheck = report
            if shouldRecord() {
                recordReject(draft: draft, code: .agentError, message: report.message)
            }
            return copy
        }
        let cmd: InvokeAgentCommand
        switch buildCommand(for: draft) {
        case .success(let value):
            cmd = value
        case .failure(let report):
            copy.precheck = report
            if shouldRecord(), let code = report.code {
                recordReject(draft: draft, code: code, message: report.message)
            }
            return copy
        }
        let report = await runtime.invokeAgent.precheck(cmd)
        if !report.ok, shouldRecord(), let code = report.code {
            recordReject(draft: draft, code: code, message: report.message)
        }
        copy.precheck = report
        return copy
    }

    /// 记录一次预检拦截（去除重复项，保留最新 8 条）。
    public func recordReject(draft: InvokeDraft, code: GatewayErrorCode, message: String) {
        var clean = draft
        clean.precheck = nil
        precheckRejects.removeAll { existing in
            existing.code == code
                && existing.message == message
                && existing.draft.targetAgentID == draft.targetAgentID
                && existing.draft.prompt == draft.prompt
                && existing.draft.cwd == draft.cwd
                && (existing.draft.modelId ?? "") == (draft.modelId ?? "")
                && existing.draft.approvalMode == draft.approvalMode
                && existing.draft.caller == draft.caller
        }
        precheckRejects.insert(
            PrecheckReject(code: code, message: message, draft: clean),
            at: 0
        )
        if precheckRejects.count > 8 {
            precheckRejects.removeLast(precheckRejects.count - 8)
        }
    }

    /// 用被拦截草稿重新打开「发起调用」弹窗。
    public func replay(_ reject: PrecheckReject) {
        open(replay: reject.draft)
    }

    /// 移除指定预检拦截记录。
    public func removeReject(id: UUID) {
        precheckRejects.removeAll { $0.id == id }
    }

    /// 清空全部预检拦截记录。
    public func clearRejects() {
        precheckRejects.removeAll()
    }
}
