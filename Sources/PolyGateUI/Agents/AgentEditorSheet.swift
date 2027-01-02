import AppKit
import PolyGateDomain
import SwiftUI

/// Agent 新建/编辑 sheet：校验表单、预览将写入 `agents.json` 的 JSON，并在保存时原子写入配置。
struct AgentEditorSheet: View {
    /// 共享应用模型，用于保存、删除、活动调用检查与 Toast 提示。
    @Bindable var model: AppModel
    /// 编辑器会话状态，决定新建还是编辑以及表单初始值。
    let editor: AgentEditorState
    @Environment(\.dismiss) private var dismiss

    @State private var name: String
    @State private var command: String
    @State private var argumentsText: String
    @State private var enabled: Bool
    @State private var selectedIcon: String?
    @State private var approvalChoice: String
    @State private var customModeID: String
    @State private var errorMessage: String?
    @State private var isSaving = false
    @State private var isDeleting = false

    init(model: AppModel, editor: AgentEditorState) {
        self.model = model
        self.editor = editor
        if let agent = editor.original {
            _name = State(initialValue: agent.name)
            _command = State(initialValue: agent.command)
            _argumentsText = State(initialValue: agent.arguments.joined(separator: "\n"))
            _enabled = State(initialValue: agent.enabled)
            _selectedIcon = State(initialValue: agent.icon)
            switch agent.approvalMode {
            case .manual:
                _approvalChoice = State(initialValue: ApprovalMode.manual.rawValue)
                _customModeID = State(initialValue: "")
            case .agentDefault:
                _approvalChoice = State(initialValue: ApprovalMode.agentDefault.rawValue)
                _customModeID = State(initialValue: "")
            case .mode(let modeID):
                _approvalChoice = State(initialValue: Self.customModeChoice)
                _customModeID = State(initialValue: modeID)
            }
        } else {
            _name = State(initialValue: "")
            _command = State(initialValue: "")
            _argumentsText = State(initialValue: "")
            _enabled = State(initialValue: true)
            _selectedIcon = State(initialValue: nil)
            _approvalChoice = State(initialValue: ApprovalMode.manual.rawValue)
            _customModeID = State(initialValue: "")
        }
    }

    /// 是否处于编辑现有 Agent 模式；否则为新建模式。
    private var isEditing: Bool { editor.original != nil }
    /// 原 Agent 是否仍有活动调用；此时命令与参数锁定且禁止删除。
    private var active: Bool {
        editor.original.map { model.hasActiveInvocation(agentID: $0.id) } ?? false
    }

    /// 将参数输入按行拆分并去除首尾空白与空行，得到最终提交的参数数组。
    private var parsedArguments: [String] {
        argumentsText
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    /// 将当前表单序列化为 `agents.json` 预览；新建时 id 使用占位符，环境变量值一律脱敏为圆点。
    private var previewJSON: String {
        var object: [String: Any] = [
            "id": editor.original?.id ?? PGI18n.t("generated_on_save_lowercase_uuid"),
            "name": name.trimmingCharacters(in: .whitespacesAndNewlines),
            "command": command.trimmingCharacters(in: .whitespacesAndNewlines),
            "arguments": parsedArguments,
            "environment": (editor.original?.environment ?? [:]).mapValues { _ in "••••" },
            "enabled": enabled,
            "approvalMode": previewApprovalMode
        ]
        if let selectedIcon {
            object["icon"] = selectedIcon
        }
        guard JSONSerialization.isValidJSONObject(object),
              let data = try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys]) else {
            return "{}"
        }
        return String(decoding: data, as: UTF8.self)
    }

    /// 自定义模式 ID 选项在 Picker 与表单状态中使用的标识；其余选项直接复用 `ApprovalMode.rawValue`。
    private static let customModeChoice = "custom"

    /// 表单当前选中的审批模式预览值；自定义模式未填写 id 时展示占位前缀。
    private var previewApprovalMode: String {
        if approvalChoice == ApprovalMode.agentDefault.rawValue {
            return ApprovalMode.agentDefault.rawValue
        }
        if approvalChoice == Self.customModeChoice {
            let trimmed = customModeID.trimmingCharacters(in: .whitespacesAndNewlines)
            return ApprovalMode.mode(trimmed).rawValue
        }
        return ApprovalMode.manual.rawValue
    }

    /// 将表单选择解析为可持久化的审批模式；自定义模式 id 为空时返回 nil 以提示补全。
    private var selectedApprovalMode: ApprovalMode? {
        if approvalChoice == ApprovalMode.agentDefault.rawValue {
            return .agentDefault
        }
        if approvalChoice == Self.customModeChoice {
            let trimmed = customModeID.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : .mode(trimmed)
        }
        return .manual
    }

    /// 编辑模式下按 key 排序展示脱敏后的环境变量文本；无环境变量时显示本地化空态文案。
    private var envText: String {
        guard let env = editor.original?.environment, !env.isEmpty else { return PGI18n.t("empty_2") }
        return env.keys.sorted().map { "\($0)=••••" }.joined(separator: "\n")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top, spacing: 10) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(isEditing ? PGI18n.t("edit_agent") : PGI18n.t("add_agent"))
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(PGTheme.ink)
                    Text(PGI18n.t("atomically_writes_agents_json_0600_on_save_id_is_generated"))
                        .font(.system(size: 12))
                        .foregroundStyle(PGTheme.muted)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
                Button {
                    dismiss()
                } label: {
                    Image(systemName: "xmark")
                }
                .buttonStyle(PGIconButtonStyle())
                .disabled(isSaving || isDeleting)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 16)

            Rectangle().fill(PGTheme.border).frame(height: 1)

            ScrollView {
                HStack(alignment: .top, spacing: 16) {
                    VStack(alignment: .leading, spacing: 11) {
                        field(PGI18n.t("icon")) {
                            VStack(alignment: .leading, spacing: 6) {
                                ScrollView {
                                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 40), spacing: 7)], spacing: 7) {
                                        iconChoiceButton(icon: nil, title: PGI18n.t("default"))
                                        ForEach(AgentIconCatalog.options) { option in
                                            iconChoiceButton(icon: option.id, title: option.title)
                                        }
                                    }
                                    .padding(.vertical, 1)
                                }
                                .frame(maxHeight: 146)
                                Text(selectedIcon.flatMap { AgentIconCatalog.title(for: $0) } ?? PGI18n.t("default_generic_icon"))
                                    .font(.system(size: 10.5))
                                    .foregroundStyle(PGTheme.muted)
                            }
                        }
                        field(PGI18n.t("name_required")) {
                            TextField(PGI18n.t("e_g_claude_acp"), text: $name)
                                .textFieldStyle(.plain)
                                .padding(.horizontal, 9)
                                .padding(.vertical, 7)
                                .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(PGTheme.metaBackground))
                                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(PGTheme.border, lineWidth: 1))
                        }
                        field(active ? PGI18n.t("command_locked_while_calls_are_active") : PGI18n.t("command_required")) {
                            TextField(PGI18n.t("e_g_opt_homebrew_bin_claude_agent_acp"), text: $command)
                                .textFieldStyle(.plain)
                                .font(.system(size: 12, design: .monospaced))
                                .padding(.horizontal, 9)
                                .padding(.vertical, 7)
                                .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(PGTheme.metaBackground))
                                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(PGTheme.border, lineWidth: 1))
                                .disabled(active)
                                .opacity(active ? 0.6 : 1)
                        }
                        if active {
                            Label(PGI18n.t("this_agent_has_active_calls_command_and_arguments_are_lock"), systemImage: "info.circle")
                                .font(.system(size: 11))
                                .foregroundStyle(PGTheme.waiting)
                        }
                        field(PGI18n.t("arguments_one_per_line_not_split_on_spaces")) {
                            TextEditor(text: $argumentsText)
                                .font(.system(size: 12, design: .monospaced))
                                .frame(height: 84)
                                .scrollContentBackground(.hidden)
                                .padding(7)
                                .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(PGTheme.metaBackground))
                                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(PGTheme.border, lineWidth: 1))
                                .disabled(active)
                                .opacity(active ? 0.6 : 1)
                        }
                        Toggle(PGI18n.t("enabled_affects_new_calls_only_can_change_anytime"), isOn: $enabled)
                            .toggleStyle(.switch)
                            .controlSize(.small)
                            .font(.system(size: 12))
                        field(PGI18n.t("approval_mode")) {
                            VStack(alignment: .leading, spacing: 5) {
                                Picker("", selection: $approvalChoice) {
                                    Text(PGI18n.t("approval_mode_manual")).tag(ApprovalMode.manual.rawValue)
                                    Text(PGI18n.t("approval_mode_agent_default")).tag(ApprovalMode.agentDefault.rawValue)
                                    Text(PGI18n.t("approval_mode_custom")).tag(Self.customModeChoice)
                                }
                                .labelsHidden()
                                .pickerStyle(.menu)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                if approvalChoice == Self.customModeChoice {
                                    TextField(PGI18n.t("approval_mode_id_placeholder"), text: $customModeID)
                                        .textFieldStyle(.plain)
                                        .font(.system(size: 12, design: .monospaced))
                                        .padding(.horizontal, 9)
                                        .padding(.vertical, 7)
                                        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(PGTheme.metaBackground))
                                        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(PGTheme.border, lineWidth: 1))
                                }
                                Text(PGI18n.t("approval_mode_hint"))
                                    .font(.system(size: 10.5))
                                    .foregroundStyle(PGTheme.faint)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        if let errorMessage {
                            Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                                .font(.system(size: 11.5))
                                .foregroundStyle(PGTheme.danger)
                                .fixedSize(horizontal: false, vertical: true)
                                .transition(.opacity)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)

                    VStack(alignment: .leading, spacing: 8) {
                        Text(PGI18n.t("agents_json_live_preview"))
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(PGTheme.muted)
                        PGCodeBlock(text: previewJSON, maxHeight: 200, onCopy: { value in
                            copyToPasteboard(value)
                            model.showToast(PGI18n.t("json_preview_copied"), kind: .success)
                        })
                        if let original = editor.original {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(PGI18n.t("id") + original.id)
                                    .font(.system(size: 10, design: .monospaced))
                                    .foregroundStyle(PGTheme.muted)
                                    .textSelection(.enabled)
                                Text(PGI18n.t("environment_variables_read_only") + ": " + envText)
                                    .font(.system(size: 10, design: .monospaced))
                                    .foregroundStyle(PGTheme.faint)
                                    .textSelection(.enabled)
                                    .lineLimit(5)
                            }
                        }
                    }
                    .frame(width: 222)
                }
                .padding(20)
            }

            Rectangle().fill(PGTheme.border).frame(height: 1)

            HStack(spacing: 8) {
                if let original = editor.original {
                    Button {
                        Task { await delete(original: original) }
                    } label: {
                        Label(PGI18n.t("delete"), systemImage: "trash")
                    }
                    .buttonStyle(PGDangerButtonStyle())
                    .disabled(active || isSaving || isDeleting)
                    .help(active ? PGI18n.t("this_agent_has_active_calls_and_cannot_be_deleted_yet") : PGI18n.t("delete_agent"))
                }
                Spacer()
                Button(PGI18n.t("cancel")) {
                    dismiss()
                }
                .buttonStyle(PGSoftButtonStyle())
                .keyboardShortcut(.cancelAction)
                .disabled(isSaving || isDeleting)
                Button(isSaving ? PGI18n.t("saving") : PGI18n.t("save")) {
                    Task { await save() }
                }
                .buttonStyle(PGPrimaryButtonStyle())
                .keyboardShortcut(.defaultAction)
                .disabled(isSaving || isDeleting)
                .animation(PGMotion.quick, value: isSaving)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 13)
            .background(PGTheme.metaBackground.opacity(0.7))
        }
        .frame(width: 720, height: 590)
        .background(PGTheme.surface)
        .animation(PGMotion.quick, value: errorMessage)
    }

    @ViewBuilder
    /// 表单字段容器：上方为字段标签，下方为提供的输入控件。
    private func field<Content: View>(_ label: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(label)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(PGTheme.softCaption)
            content()
        }
    }

    /// 图标选择按钮；`icon == nil` 表示默认通用图标，选中项以强调色边框高亮。
    private func iconChoiceButton(icon: String?, title: String) -> some View {
        let selected = selectedIcon == icon
        return Button {
            selectedIcon = icon
        } label: {
            ZStack {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(selected ? PGTheme.accent.opacity(0.12) : PGTheme.metaBackground)
                AgentIconView(
                    icon: icon,
                    fallbackSymbol: "cpu",
                    fallbackTint: selected ? PGTheme.accent : PGTheme.muted,
                    size: 23
                )
            }
            .frame(width: 40, height: 40)
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(selected ? PGTheme.accent : PGTheme.border, lineWidth: selected ? 2 : 1)
            )
            .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(.plain)
        .help(title)
        .accessibilityLabel(title)
    }

    /// 校验名称与命令非空后保存表单：编辑走 `updateAgent`，新建走 `addAgent`；成功则提示并关闭，失败则在表单内展示错误。
    private func save() async {
        guard !isSaving, !isDeleting else { return }
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedCommand = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else {
            errorMessage = PGI18n.t("name_is_required")
            return
        }
        guard !trimmedCommand.isEmpty else {
            errorMessage = PGI18n.t("command_is_required")
            return
        }
        guard let approvalMode = selectedApprovalMode else {
            errorMessage = PGI18n.t("approval_mode_id_required")
            return
        }
        errorMessage = nil
        isSaving = true
        defer { isSaving = false }
        do {
            if let snapshot = editor.original {
                // 以最新注册表条目为基准，只覆盖本表单可编辑字段，避免覆盖编辑期间外部写入的 environment 等字段。
                var original = model.agents.first { $0.id == snapshot.id } ?? snapshot
                original.name = trimmedName
                // 活动调用期间命令与参数在表单中锁定；若锁定前用户已修改，明确报错而不是静默丢弃。
                if active {
                    if trimmedCommand != snapshot.command || parsedArguments != snapshot.arguments {
                        errorMessage = SensitiveText.errorDescription(AgentEditError.activeInvocation)
                        return
                    }
                } else {
                    original.command = trimmedCommand
                    original.arguments = parsedArguments
                }
                original.enabled = enabled
                original.icon = selectedIcon
                original.approvalMode = approvalMode
                try await model.updateAgent(original)
                model.showToast(PGI18n.t("已保存 Agent：\(trimmedName)"), kind: .success)
            } else {
                let created = try await model.addAgent(
                    name: trimmedName,
                    command: trimmedCommand,
                    arguments: parsedArguments,
                    enabled: enabled,
                    icon: selectedIcon,
                    approvalMode: approvalMode
                )
                model.showToast(PGI18n.t("已添加 Agent：\(created.name)"), kind: .success)
            }
            dismiss()
        } catch {
            errorMessage = SensitiveText.errorDescription(error)
        }
    }

    /// 删除原 Agent；成功后提示并关闭 sheet，失败则在表单内展示错误。
    private func delete(original: AgentConfig) async {
        guard !isSaving, !isDeleting else { return }
        errorMessage = nil
        isDeleting = true
        defer { isDeleting = false }
        do {
            try await model.deleteAgent(id: original.id)
            model.showToast(PGI18n.t("已删除 Agent：\(original.name)"), kind: .success)
            dismiss()
        } catch {
            errorMessage = SensitiveText.errorDescription(error)
        }
    }
}
