import PolyGateDomain
import SwiftUI

/// 新建调用表单弹窗：编辑目标 Agent、本次模型、调用来源、模板、prompt 与工作目录，
/// 实时预览调用链与预计深度，运行预检并提交调用；任一输入变更都会使已展示的预检结果失效。
struct InvokeSheet: View {
    /// 应用模型：提供 Agent/模型选项、调用来源候选、预检与提交操作，并关闭弹窗时清理调用草稿。
    @Bindable var model: AppModel
    /// 打开弹窗时的初始草稿，保留如回放记录中指定的调用来源与目标。
    let initial: InvokeDraft
    @Environment(\.dismiss) private var dismiss

    @State private var draft: InvokeDraft
    @State private var callerChoiceID: String = "external"
    @State private var busy = false
    @State private var precheckTask: Task<Void, Never>?
    @State private var template: String = "custom"

    /// 以初始草稿建立本地可编辑副本；调用来源选择器的选中项在首次出现时按 `initial.caller` 同步。
    init(model: AppModel, initial: InvokeDraft) {
        self.model = model
        self.initial = initial
        _draft = State(initialValue: initial)
    }

    private var sortedAgents: [AgentConfig] {
        model.agents.sorted {
            if $0.name != $1.name { return $0.name < $1.name }
            return $0.id < $1.id
        }
    }

    /// 可选调用来源列表：若草稿的父调用已不在当前候选（如回放失效记录），追加一个标注失效的父调用项以保留选择。
    private var callerChoices: [InvokeCallerChoice] {
        var choices = model.invokeCallerChoices
        if case .parentInvocation(let id) = draft.caller,
           !choices.contains(where: { $0.id == "parent:\(id)" }) {
            choices.append(InvokeCallerChoice(
                id: "parent:\(id)",
                title: PGI18n.t("已失效的父调用：\(id.prefix(8))（回放记录）"),
                caller: .parentInvocation(id),
                pathText: "[]"
            ))
        }
        return choices
    }

    private var callerPreviewTitle: String {
        switch draft.caller {
        case .external:
            return PGI18n.t("external_mcp")
        case .parentInvocation(let parentID):
            if let parent = model.snapshots[parentID] {
                return PGI18n.t("Agent 子调用（\(model.agentName(parent.targetAgentID))）")
            }
            return PGI18n.t("stale_parent_call")
        }
    }

    /// 预计调用路径：父调用快照的路径（若有）加上当前目标 Agent，用于预览路径与预计深度。
    private var projectedPath: [String] {
        var path: [String] = []
        if case .parentInvocation(let parentID) = draft.caller,
           let parent = model.snapshots[parentID] {
            path = parent.path
        }
        if let target = draft.targetAgentID.isEmpty ? nil : draft.targetAgentID {
            path.append(target)
        }
        return path
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Rectangle().fill(PGTheme.border).frame(height: 1)
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    formGrid
                        .disabled(busy)
                    precheckSection
                        .animation(PGMotion.standard, value: draft.precheck != nil)
                        .animation(PGMotion.fade, value: draft.precheck?.ok)
                }
                .padding(20)
            }
            Rectangle().fill(PGTheme.border).frame(height: 1)
            footer
        }
                .frame(width: 700, height: 660)
        .background(PGTheme.surface)
        .onChange(of: draft.targetAgentID) { _, _ in
            draft.modelId = nil
            draft.approvalMode = nil
            invalidatePrecheck()
        }
        .onChange(of: draft.modelId) { _, _ in invalidatePrecheck() }
        .onChange(of: draft.approvalMode) { _, _ in invalidatePrecheck() }
        .onChange(of: modelOptions.map(\.id), initial: true) { _, ids in
            // 仅当已有可选项时校验，避免探针尚未完成（空列表）误清草稿的有效选择。
            guard !ids.isEmpty else { return }
            if let selected = draft.modelId, !ids.contains(selected) {
                draft.modelId = nil
            }
            invalidatePrecheck()
        }
        .onChange(of: callerChoiceID) { _, _ in invalidatePrecheck() }
        .onChange(of: draft.prompt) { _, _ in invalidatePrecheck() }
        .onChange(of: draft.cwd) { _, _ in invalidatePrecheck() }
        .onAppear {
            if case .parentInvocation(let id) = initial.caller {
                callerChoiceID = "parent:\(id)"
            } else {
                callerChoiceID = "external"
            }
            if draft.targetAgentID.isEmpty || !sortedAgents.contains(where: { $0.id == draft.targetAgentID && $0.enabled }) {
                draft.targetAgentID = sortedAgents.first(where: \.enabled)?.id
                    ?? sortedAgents.first?.id
                    ?? ""
            }
        }
        .onChange(of: sortedAgents.map { "\($0.id):\($0.enabled)" }) { _, _ in
            if draft.targetAgentID.isEmpty || !sortedAgents.contains(where: { $0.id == draft.targetAgentID && $0.enabled }) {
                draft.targetAgentID = sortedAgents.first(where: \.enabled)?.id
                    ?? sortedAgents.first?.id
                    ?? ""
            }
        }
        .task(id: draft.targetAgentID) {
            await model.loadModels(forAgentID: draft.targetAgentID)
        }
        .onDisappear {
            precheckTask?.cancel()
        }
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                Text(PGI18n.t("new_call"))
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(PGTheme.ink)
                Text(PGI18n.t("run_the_precheck_chain_first_targetvalidation_recursiongua"))
                    .font(.system(size: 12))
                    .foregroundStyle(PGTheme.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            Button {
                model.closeInvokeDraft()
                dismiss()
            } label: {
                Image(systemName: "xmark")
            }
            .buttonStyle(PGIconButtonStyle())
            .disabled(busy)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 16)
    }

    private var formGrid: some View {
        HStack(alignment: .top, spacing: 16) {
            VStack(alignment: .leading, spacing: 11) {
                field(PGI18n.t("target_agent")) {
                    Picker("", selection: $draft.targetAgentID) {
                        ForEach(sortedAgents) { agent in
                            Text(agent.enabled ? agent.name : PGI18n.t("\(agent.name)（已停用）"))
                                .tag(agent.id)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }

                modelField

                approvalField

                field(PGI18n.t("call_source")) {
                    Picker("", selection: $callerChoiceID) {
                        ForEach(callerChoices) { choice in
                            Text(choice.title).tag(choice.id)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .onChange(of: callerChoiceID) { _, newValue in
                        if let choice = callerChoices.first(where: { $0.id == newValue }) {
                            draft.caller = choice.caller
                        }
                    }
                }

                field(PGI18n.t("template")) {
                    Picker("", selection: $template) {
                        Text(PGI18n.t("custom")).tag("custom")
                        Text(PGI18n.t("minimal_connectivity_test_pong")).tag("ping")
                        Text(PGI18n.t("review_the_specified_path")).tag("review")
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .onChange(of: template) { _, newValue in
                        switch newValue {
                        case "ping":
                            draft.prompt = PGI18n.t("minimal_connectivity_test_pong_prompt")
                        case "review":
                            draft.prompt = PGI18n.t("briefly_describe_the_main_structure_and_risks_of_the_proje")
                        default:
                            break
                        }
                    }
                }

                field(PGI18n.t("prompt_required")) {
                    TextEditor(text: $draft.prompt)
                        .font(.system(size: 12))
                        .frame(height: 110)
                        .scrollContentBackground(.hidden)
                        .padding(7)
                        .background(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .fill(PGTheme.metaBackground)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .strokeBorder(PGTheme.border, lineWidth: 1)
                        )
                }

                field(PGI18n.t("working_directory_cwd_optional_absolute_blank_keeps_caller")) {
                    TextField(PGI18n.t("e_g_users_me_project"), text: $draft.cwd)
                        .textFieldStyle(.plain)
                        .font(.system(size: 12, design: .monospaced))
                        .padding(.horizontal, 9)
                        .padding(.vertical, 7)
                        .background(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .fill(PGTheme.metaBackground)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .strokeBorder(PGTheme.border, lineWidth: 1)
                        )
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            VStack(alignment: .leading, spacing: 10) {
                Text(PGI18n.t("call_chain_preview"))
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(PGTheme.muted)
                VStack(alignment: .leading, spacing: 6) {
                    let names = projectedPath.map { model.agentName($0) }
                    let rawModel = modelChoice.ok ? (modelChoice.model?.id ?? "") : (draft.modelId ?? "")
                    let shownModel = rawModel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? PGI18n.t("not_reported") : rawModel
                    Text("\(callerPreviewTitle) → PolyGate → \(model.agentName(draft.targetAgentID))")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(PGTheme.inkSoft)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(PGI18n.t("path [\(names.joined(separator: " → "))] · 预计深度 \(max(1, projectedPath.count))/\(model.limits.maxDepth)"))
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(PGTheme.softCaption)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(PGI18n.t("模型：\(shownModel)\(modelChoice.ok && !modelChoice.isDefault && modelChoice.model != nil ? "（调用方切换）" : "")"))
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(PGTheme.softCaption)
                        .lineLimit(1)
                        .animation(PGMotion.fade, value: draft.modelId)
                    Text(PGI18n.pick("权限模式：", "Approval mode: ") + approvalModeSummary)
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(PGTheme.softCaption)
                        .lineLimit(1)
                        .animation(PGMotion.fade, value: draft.approvalMode)
                    Text(PGI18n.t("cwd：\(draft.cwd.trimmingCharacters(in: .whitespaces).isEmpty ? PGI18n.pick("(继承)", "(inherited)") : draft.cwd)"))
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(PGTheme.faint)
                        .lineLimit(3)
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(PGTheme.metaBackground)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(PGTheme.border, lineWidth: 1)
                )
                .animation(PGMotion.fade, value: projectedPath.count)

                VStack(alignment: .leading, spacing: 4) {
                    Label(PGI18n.t("live_precheck"), systemImage: "checklist")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(PGTheme.muted)
                    Text(PGI18n.t("precheck_does_not_create_calls_or_start_subprocesses_confi"))
                        .font(.system(size: 11))
                        .foregroundStyle(PGTheme.faint)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(12)
                .background(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(PGTheme.runningSoft.opacity(0.6))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(PGTheme.accent.opacity(0.16), lineWidth: 1)
                )
            }
            .frame(width: 220)
        }
    }

    @ViewBuilder
    private var precheckSection: some View {
        if let report = draft.precheck {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 7) {
                    Image(systemName: report.ok ? "checkmark.seal.fill" : "xmark.octagon.fill")
                        .foregroundStyle(report.ok ? PGTheme.success : PGTheme.danger)
                    Text(report.ok ? PGI18n.t("precheck_passed") : PGI18n.t("precheck_rejected"))
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(report.ok ? PGTheme.success : PGTheme.danger)
                    if let code = report.code {
                        PGKeyValuePill(text: code.rawValue)
                    }
                    Text(PGI18n.t(report.message))
                        .font(.system(size: 11.5))
                        .foregroundStyle(PGTheme.softCaption)
                        .lineLimit(2)
                }
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 200), spacing: 8)], spacing: 8) {
                    ForEach(report.steps) { step in
                        precheckStep(step)
                    }
                }
            }
            .padding(12)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(report.ok ? PGTheme.successSoft.opacity(0.6) : PGTheme.dangerSoft.opacity(0.6))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder((report.ok ? PGTheme.success : PGTheme.danger).opacity(0.28), lineWidth: 1)
            )
            .transition(.opacity.combined(with: .move(edge: .top)))
        } else {
            HStack(spacing: 9) {
                Image(systemName: "link")
                    .foregroundStyle(PGTheme.accent)
                Text(PGI18n.t("fixed_precheck_order_targetvalidation_recursionguard_concu"))
                    .font(.system(size: 11.5))
                    .foregroundStyle(PGTheme.softCaption)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(PGTheme.metaBackground)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(PGTheme.border, lineWidth: 1)
            )
            .transition(.opacity)
        }
    }

    private func precheckStep(_ step: PrecheckStep) -> some View {
        let color: Color = step.passed ? PGTheme.success : (step.code != nil ? PGTheme.danger : PGTheme.faint)
        return VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Image(systemName: step.passed ? "checkmark.circle.fill" : (step.code != nil ? "xmark.circle.fill" : "circle.dashed"))
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(color)
                Text(step.title)
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .foregroundStyle(PGTheme.ink)
                Spacer(minLength: 2)
                if let code = step.code {
                    Text(code.rawValue)
                        .font(.system(size: 9, weight: .bold, design: .monospaced))
                        .foregroundStyle(PGTheme.danger)
                }
            }
            Text(step.subtitle)
                .font(.system(size: 10.5))
                .foregroundStyle(PGTheme.muted)
            if !step.detail.isEmpty {
                Text(step.detail)
                    .font(.system(size: 10.5))
                    .foregroundStyle(PGTheme.softCaption)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(PGTheme.card)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(color.opacity(0.24), lineWidth: 1)
        )
        .transition(.opacity.combined(with: .scale(scale: 0.98)))
    }

    // MARK: - 模型（仅本次调用）

    /// 当前目标 Agent 可选的模型列表，仅用于本次调用。
    private var modelOptions: [ModelInfo] {
        model.modelOptions(forAgentID: draft.targetAgentID)
    }

    /// 当前目标 Agent 观测到的审批模式选项；若草稿覆盖的 mode id 尚未被观测到，也一并展示以免选择丢失。
    private var approvalModeOptions: [ApprovalModeOption] {
        var options = model.observedInfo(for: draft.targetAgentID)?.modeOptions ?? []
        if case .mode(let modeID)? = draft.approvalMode,
           !options.contains(where: { $0.id == modeID }) {
            options.append(ApprovalModeOption(id: modeID, name: nil))
        }
        return options
    }

    /// 审批模式选择器绑定：nil 草稿值映射为「继承 Agent 配置」，其余映射为 `ApprovalMode.rawValue`。
    private var approvalSelection: Binding<String> {
        Binding(
            get: { draft.approvalMode?.rawValue ?? "inherit" },
            set: { newValue in
                draft.approvalMode = newValue == "inherit" ? nil : ApprovalMode(rawValue: newValue)
            }
        )
    }

    /// 调用链预览里展示的审批模式摘要。
    private var approvalModeSummary: String {
        guard let approvalMode = draft.approvalMode else {
            return PGI18n.t("approval_mode_inherit")
        }
        switch approvalMode {
        case .manual:
            return PGI18n.t("approval_mode_manual")
        case .agentDefault:
            return PGI18n.t("approval_mode_agent_default")
        case .mode(let modeID):
            return modeID
        }
    }

    @ViewBuilder
    private var approvalField: some View {
        field(PGI18n.t("approval_mode_this_call_only")) {
            Picker("", selection: approvalSelection) {
                Text(PGI18n.t("approval_mode_inherit")).tag("inherit")
                Text(PGI18n.t("approval_mode_manual")).tag(ApprovalMode.manual.rawValue)
                Text(PGI18n.t("approval_mode_agent_default")).tag(ApprovalMode.agentDefault.rawValue)
                ForEach(approvalModeOptions) { option in
                    Text(option.name == option.id ? option.id : "\(option.name) (\(option.id))")
                        .tag(ApprovalMode.mode(option.id).rawValue)
                }
            }
            .labelsHidden()
            .pickerStyle(.menu)
            .frame(maxWidth: .infinity, alignment: .leading)
            Text(PGI18n.t("approval_mode_detail"))
                .font(.system(size: 11))
                .foregroundStyle(PGTheme.faint)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    /// 结合目标 Agent 与草稿模型 ID 解析出的生效模型选择（含默认值与是否调用方切换）。
    private var modelChoice: ModelChoice {
        model.resolveModelChoice(agentID: draft.targetAgentID, modelID: draft.modelId)
    }

    /// 选择器实际展示的模型 ID：草稿值有效时用草稿值，否则回退到默认模型或首个可用模型。
    private var validModelID: String {
        if let selected = draft.modelId, modelOptions.contains(where: { $0.id == selected }) {
            return selected
        }
        if modelOptions.contains(where: { $0.id == modelChoice.defaultId }) {
            return modelChoice.defaultId
        }
        return modelOptions.first?.id ?? ""
    }

    /// 模型选择器绑定：读取生效模型 ID，写入时仅更新草稿的 `modelId`。
    private var modelSelection: Binding<String> {
        Binding(
            get: { validModelID },
            set: { newValue in
                draft.modelId = newValue
            }
        )
    }

    @ViewBuilder
    private var modelField: some View {
        let options = modelOptions
        let isLoading = model.isLoadingModels(forAgentID: draft.targetAgentID)
        let loadError = model.modelLoadError(forAgentID: draft.targetAgentID)
        field(PGI18n.t("model_this_call_only")) {
            if isLoading {
                HStack(alignment: .center, spacing: 7) {
                    ProgressView()
                        .controlSize(.small)
                    Text(PGI18n.t("loading_models_from_the_agent"))
                        .font(.system(size: 11))
                        .foregroundStyle(PGTheme.faint)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .transition(.opacity)
            } else if options.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(alignment: .center, spacing: 7) {
                        Text(PGI18n.t("not_reported"))
                            .font(.system(size: 10.5, design: .monospaced))
                            .foregroundStyle(PGTheme.muted)
                            .padding(.horizontal, 6)
                            .frame(height: 20)
                            .background(
                                RoundedRectangle(cornerRadius: 5, style: .continuous)
                                    .fill(PGTheme.neutralSoft)
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 5, style: .continuous)
                                    .strokeBorder(PGTheme.border, lineWidth: 1)
                            )
                        Text(PGI18n.t("this_agent_reported_no_selectable_models_this_call_uses_it"))
                            .font(.system(size: 11))
                            .foregroundStyle(PGTheme.faint)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if let loadError {
                        HStack(alignment: .center, spacing: 7) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(.system(size: 10.5))
                                .foregroundStyle(PGTheme.waiting)
                            Text(PGI18n.t("模型列表加载失败：\(loadError)"))
                                .font(.system(size: 11))
                                .foregroundStyle(PGTheme.danger.opacity(0.9))
                                .fixedSize(horizontal: false, vertical: true)
                            Spacer(minLength: 4)
                            Button(PGI18n.t("retry")) {
                                Task {
                                    await model.loadModels(forAgentID: draft.targetAgentID, force: true)
                                }
                            }
                            .buttonStyle(PGSoftButtonStyle(compact: true))
                            .disabled(busy)
                        }
                        .transition(.opacity)
                    }
                }
            } else {
                Picker("", selection: modelSelection) {
                    ForEach(options) { option in
                        Text(PGI18n.t(option.id == modelChoice.defaultId ? PGI18n.t("\(option.name)（默认）") : option.name))
                            .tag(option.id)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .frame(maxWidth: .infinity, alignment: .leading)
                .disabled(options.count <= 1 || busy)

                if options.count == 1 {
                    Text(PGI18n.t("this_agent_reports_only_1_available_model_this_call_uses_i"))
                        .font(.system(size: 11))
                        .foregroundStyle(PGTheme.faint)
                        .fixedSize(horizontal: false, vertical: true)
                } else if let chosen = modelChoice.model {
                    HStack(alignment: .center, spacing: 6) {
                        Text(chosen.id)
                            .font(.system(size: 10.5, design: .monospaced))
                            .foregroundStyle(PGTheme.muted)
                            .padding(.horizontal, 6)
                            .frame(height: 20)
                            .background(
                                RoundedRectangle(cornerRadius: 5, style: .continuous)
                                    .fill(PGTheme.neutralSoft)
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 5, style: .continuous)
                                    .strokeBorder(PGTheme.border, lineWidth: 1)
                            )
                        if let description = chosen.description, !description.isEmpty {
                            Text(PGI18n.t(description))
                                .font(.system(size: 11))
                                .foregroundStyle(PGTheme.muted)
                                .lineLimit(1)
                        }
                        Text(PGI18n.t("上下文 \(formatInt(chosen.contextLimit ?? 200000))"))
                            .font(.system(size: 10.5, design: .monospaced))
                            .foregroundStyle(PGTheme.faint)
                    }
                    .transition(.opacity)
                    HStack(alignment: .center, spacing: 6) {
                        Text(PGI18n.t(modelChoice.isDefault ? PGI18n.t("applies_to_this_call_only") : PGI18n.t("switched_by_caller_applies_to_this_call_only")))
                            .font(.system(size: 11))
                            .foregroundStyle(PGTheme.muted)
                        if modelChoice.isDefault {
                            Text(PGI18n.t("agent_default"))
                                .font(.system(size: 10.5, weight: .semibold))
                                .foregroundStyle(PGTheme.accent)
                                .padding(.horizontal, 6)
                                .frame(height: 20)
                                .background(
                                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                                        .fill(PGTheme.runningSoft)
                                )
                        }
                    }
                    .animation(PGMotion.quick, value: modelChoice.isDefault)
                }
            }
        }
        .animation(PGMotion.quick, value: isLoading)
    }

    /// 输入变更后清除旧预检结果，避免展示与当前表单不一致的通过/拒绝状态。
    private func invalidatePrecheck() {
        precheckTask?.cancel()
        if draft.precheck != nil { draft.precheck = nil }
    }

    /// 底部操作区：取消、运行预检与开始调用。预检和提交均以草稿快照发起，异步期间禁用按钮并显示进度；
    /// 若等待期间草稿已改动则丢弃过期结果，提交失败且草稿未变时把报告回写到预检区域展示。
    private var footer: some View {
        HStack(spacing: 9) {
            Button(PGI18n.t("cancel")) {
                model.closeInvokeDraft()
                dismiss()
            }
            .buttonStyle(PGSoftButtonStyle())
            .disabled(busy)
            Spacer()
            if busy {
                ProgressView()
                    .controlSize(.small)
                    .transition(.opacity)
            }
            Button {
                guard !busy else { return }
                precheckTask?.cancel()
                busy = true
                precheckTask = Task {
                    defer {
                        busy = false
                        precheckTask = nil
                    }
                    var snapshot = draft
                    snapshot.precheck = nil
                    draft.precheck = nil
                    let updated = await model.precheck(snapshot)
                    guard !Task.isCancelled, draft == snapshot else { return }
                    draft.precheck = updated.precheck
                }
            } label: {
                Label(PGI18n.t("run_precheck"), systemImage: "checklist")
            }
            .buttonStyle(PGSoftButtonStyle())
            .disabled(busy || model.isLoadingModels(forAgentID: draft.targetAgentID) || draft.targetAgentID.isEmpty)

            Button {
                guard !busy else { return }
                let snapshot = draft
                busy = true
                Task {
                    defer { busy = false }
                    let report = await model.submitInvoke(snapshot)
                    guard !report.ok, draft == snapshot else { return }
                    draft.precheck = report
                }
            } label: {
                Label(PGI18n.t("start_invocation"), systemImage: "paperplane.fill")
            }
            .buttonStyle(PGPrimaryButtonStyle())
            .disabled(busy || model.isLoadingModels(forAgentID: draft.targetAgentID) || draft.targetAgentID.isEmpty || draft.prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 13)
        .background(PGTheme.metaBackground.opacity(0.7))
        .animation(PGMotion.quick, value: busy)
    }

    @ViewBuilder
    private func field<Content: View>(_ label: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(PGI18n.t(label))
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(PGTheme.softCaption)
            content()
        }
    }
}
