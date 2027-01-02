import PolyGateDomain
import SwiftUI

// MARK: - 工具调用卡片

/// 工具调用卡片：折叠态展示标题、种类、名称与状态，展开态按数据展示命令终端、输入、diff、输出、涉及文件与子调用链接。
struct ToolCallCard: View {
    /// 应用模型，用于读取子调用快照及触发导航、复制提示。
    @Bindable var model: AppModel
    /// 工具调用详情数据。
    let tool: ToolCallDetail
    /// MCP 工具通过参数匹配到的直接子调用 ID。
    let linkedChildID: String?
    /// 卡片展开状态绑定，父视图持久化用户覆盖值。
    @Binding var expanded: Bool
    /// 解析后的 shell 命令：`raw` 为真实命令（复制到剪贴板），`display` 可附带 description 注释仅用于展示。
    private struct BashCommand: Equatable {
        let raw: String
        let display: String
    }

    init(model: AppModel, tool: ToolCallDetail, linkedChildID: String?, expanded: Binding<Bool>) {
        self.model = model
        self.tool = tool
        self.linkedChildID = linkedChildID
        self._expanded = expanded
    }

    /// 当前可用的解析结果：直接按当前 `tool` 解析一次，避免流式更新时重复解析与额外状态失效。
    private var bashCommand: BashCommand? {
        Self.parseBashCommand(tool)
    }

    /// 归一化后的工具状态，缺省为 "pending"。
    private var status: String { tool.status ?? "pending" }
    /// 是否为 PolyGate MCP 网关调用：名称以 polygate_ 开头或 kind 为 mcp。
    private var isMCP: Bool {
        let name = tool.name ?? ""
        return name.hasPrefix("polygate_") || (tool.kind == "mcp")
    }

    /// 已链接且仍存在的子调用快照；非 MCP 或链接缺失时返回 nil。
    private var childInvocation: InvocationSnapshot? {
        guard isMCP, let linkedChildID else { return nil }
        return model.snapshots[linkedChildID]
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                withAnimation(PGMotion.standard) {
                    expanded.toggle()
                }
            } label: {
                HStack(spacing: 8) {
                    toolStatusIcon(status)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(tool.title.isEmpty ? (tool.name ?? "toolCall") : tool.title)
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(PGTheme.ink)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                        HStack(spacing: 5) {
                            if let kind = tool.kind {
                                Text(kindLabel(kind))
                                    .font(.system(size: 9.5, weight: .semibold))
                                    .foregroundStyle(PGTheme.accent)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1.5)
                                    .background(RoundedRectangle(cornerRadius: 4).fill(PGTheme.runningSoft))
                            }
                            if let name = tool.name, !name.isEmpty {
                                Text(name)
                                    .font(.system(size: 10, design: .monospaced))
                                    .foregroundStyle(PGTheme.faint)
                                    .lineLimit(1)
                            }
                            Text(statusLabel(status))
                                .font(.system(size: 9.5, weight: .semibold))
                                .foregroundStyle(statusColor(status))
                        }
                    }
                    Spacer(minLength: 4)
                    Image(systemName: "chevron.down")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(PGTheme.faint)
                        .rotationEffect(.degrees(expanded ? 180 : 0))
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if expanded {
                VStack(alignment: .leading, spacing: 8) {
                    if isMCP {
                        mcpBanner
                    }
                    if let command = bashCommand {
                        terminalBlock(command)
                    } else if let rawInput = tool.rawInput, !rawInput.isEmpty, rawInput != "{}" {
                        labeledBlock(PGI18n.t("input"), text: rawInput)
                    }
                    if let new = tool.diffNew {
                        let old = tool.diffOld ?? ""
                        VStack(alignment: .leading, spacing: 4) {
                            if let path = tool.diffPath {
                                Text(path)
                                    .font(.system(size: 10, design: .monospaced))
                                    .foregroundStyle(PGTheme.muted)
                                    .lineLimit(1)
                            }
                            DiffView(oldText: old, newText: new).equatable()
                        }
                    }
                    if let output = toolOutput {
                        labeledBlock(PGI18n.t("output"), text: output)
                    }
                    if !tool.locations.isEmpty {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(PGI18n.t("files_touched"))
                                .font(.system(size: 9.5, weight: .semibold))
                                .foregroundStyle(PGTheme.faint)
                            ForEach(tool.locations, id: \.self) { location in
                                HStack(spacing: 4) {
                                    Image(systemName: "doc.text")
                                        .font(.system(size: 9))
                                        .foregroundStyle(PGTheme.muted)
                                    Text(location.line.map { "\(location.path):\($0)" } ?? location.path)
                                        .font(.system(size: 10, design: .monospaced))
                                        .foregroundStyle(PGTheme.softCaption)
                                        .lineLimit(1)
                                }
                            }
                        }
                    }
                    if let child = childInvocation {
                        childLink(child)
                    }
                    if status == "in_progress" || status == "pending" {
                        HStack(spacing: 6) {
                            ProgressView().controlSize(.mini)
                            Text(PGI18n.t("tool_running"))
                                .font(.system(size: 10.5))
                                .foregroundStyle(PGTheme.muted)
                        }
                    }
                }
                .padding(.top, 10)
                .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
        .padding(11)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(isMCP ? PGTheme.violetSoft.opacity(0.6) : PGTheme.card)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(isMCP ? PGTheme.violet.opacity(0.3) : statusColor(status).opacity(0.24), lineWidth: 1)
        )
        .overlay(alignment: .leading) {
            RoundedRectangle(cornerRadius: 1.5)
                .fill(statusColor(status))
                .frame(width: 2.5)
                .padding(.vertical, 9)
        }
        .animation(PGMotion.fade, value: status)
    }

    /// MCP 网关调用的横幅说明。
    private var mcpBanner: some View {
        HStack(spacing: 8) {
            Image(systemName: "point.3.connected.trianglepath.dotted")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(Color.white)
                .frame(width: 24, height: 24)
                .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color.white.opacity(0.18)))
            VStack(alignment: .leading, spacing: 1) {
                Text(PGI18n.t("mcp_gateway_call"))
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Color.white)
                Text(PGI18n.t("spawn_subcalls_using_short_lived_tokens_injected_via_the_p"))
                    .font(.system(size: 10))
                    .foregroundStyle(Color.white.opacity(0.82))
            }
            Spacer(minLength: 0)
        }
        .padding(9)
        .background(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(LinearGradient(colors: [Color(red: 0, green: 0.44, blue: 0.92), Color(red: 0.29, green: 0.28, blue: 0.78)], startPoint: .topLeading, endPoint: .bottomTrailing))
        )
    }

    /// 解析 shell 命令：仅 execute/bash/shell 类工具返回，优先提取 JSON 的 command；
    /// `raw` 保持真实命令用于复制，`display` 在 description 非空时前置注释行仅用于展示。
    private static func parseBashCommand(_ tool: ToolCallDetail) -> BashCommand? {
        guard let raw = tool.rawInput else { return nil }
        let name = tool.name?.lowercased()
        let isShell = tool.kind == "execute" || (name?.contains("bash") == true) || (name?.contains("shell") == true)
        guard isShell else { return nil }
        if let data = raw.data(using: .utf8),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let command = obj["command"] as? String {
            var display = command
            if let desc = obj["description"] as? String, !desc.isEmpty {
                display = "# \(desc)\n" + command
            }
            return BashCommand(raw: command, display: display)
        }
        return BashCommand(raw: raw, display: raw)
    }

    /// 终端风格命令块，带复制按钮与 shell 语法高亮；展示文本有高度上限，超出时切换为纵向滚动。
    private func terminalBlock(_ command: BashCommand) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 5) {
                Text(PGI18n.t("terminal"))
                    .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                    .foregroundStyle(PGTheme.muted)
                Spacer()
                Button(PGI18n.t("copy")) {
                    copyToPasteboard(command.raw)
                    model.showToast(PGI18n.t("command_copied"), kind: .success)
                }
                .buttonStyle(.plain)
                .font(.system(size: 9.5))
                .foregroundStyle(PGTheme.muted)
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background(PGTheme.codeBackground.opacity(0.92))
            ViewThatFits(in: .vertical) {
                horizontalCommandScroll(command.display)
                    .fixedSize(horizontal: false, vertical: true)
                ScrollView(.vertical, showsIndicators: true) {
                    horizontalCommandScroll(command.display)
                }
            }
            .frame(maxHeight: 190)
            .background(PGTheme.codeBackground)
        }
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Color.white.opacity(0.08), lineWidth: 1))
    }

    /// 横向滚动的 shell 高亮命令文本；在 `ViewThatFits` 未溢出时按内容完整展示。
    private func horizontalCommandScroll(_ command: String) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HighlightedCodeText(
                text: "$ " + command,
                language: "shell",
                darkSurface: true,
                baseColor: PGTheme.codeText
            )
            .padding(9)
        }
    }

    /// 带小标题的只读代码块（输入/输出）。
    private func labeledBlock(_ label: String, text: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label)
                .font(.system(size: 9.5, weight: .semibold))
                .foregroundStyle(PGTheme.faint)
            PGCodeBlock(text: text, maxHeight: 190, light: true, onCopy: { value in
                copyToPasteboard(value)
                model.showToast(PGI18n.t("copied"), kind: .success)
            })
        }
    }

    /// 工具输出：优先取非空且非 "null" 的 rawOutput，否则回退 contentText。
    private var toolOutput: String? {
        if let raw = tool.rawOutput, !raw.isEmpty, raw != "null" { return raw }
        if let content = tool.contentText, !content.isEmpty { return content }
        return nil
    }

    /// 子调用跳转按钮：已处于 focus 模式时切换 session 标签并打开子调用，否则直接选中子调用。
    private func childLink(_ child: InvocationSnapshot) -> some View {
        Button {
            if model.focusInvocationID != nil {
                model.inspectorTab = .session
                model.openFocus(child.id)
            } else {
                model.selectInvocation(child.id)
                model.inspectorTab = .session
            }
        } label: {
            HStack(spacing: 7) {
                Image(systemName: "arrow.down.right.circle.fill")
                    .foregroundStyle(PGTheme.violet)
                VStack(alignment: .leading, spacing: 1) {
                    Text(PGI18n.t("查看子调用：\(model.targetName(for: child))"))
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(PGTheme.ink)
                    Text(child.id)
                        .font(.system(size: 9.5, design: .monospaced))
                        .foregroundStyle(PGTheme.muted)
                        .lineLimit(1)
                }
                Spacer()
                StatusBadge(state: child.state, compact: true)
            }
            .padding(9)
            .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(PGTheme.card))
            .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(PGTheme.violet.opacity(0.24), lineWidth: 1))
        }
        .buttonStyle(.plain)
    }

    /// 工具状态对应的图标与颜色。
    private func toolStatusIcon(_ status: String) -> some View {
        let name: String
        let color: Color
        switch status {
        case "completed":
            name = "checkmark.circle.fill"; color = PGTheme.success
        case "in_progress":
            name = "arrow.triangle.2.circlepath"; color = PGTheme.accent
        case "failed":
            name = "xmark.circle.fill"; color = PGTheme.danger
        case "rejected":
            name = "nosign"; color = PGTheme.waiting
        default:
            name = "circle.dashed"; color = PGTheme.faint
        }
        return Image(systemName: name)
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(color)
    }

    /// 工具状态对应的强调色。
    private func statusColor(_ status: String) -> Color {
        switch status {
        case "completed": return PGTheme.success
        case "in_progress", "pending": return PGTheme.accent
        case "failed": return PGTheme.danger
        case "rejected": return PGTheme.waiting
        default: return PGTheme.muted
        }
    }

    /// 工具状态的本地化文案。
    private func statusLabel(_ status: String) -> String {
        switch status {
        case "completed": return PGI18n.t("completed")
        case "in_progress": return PGI18n.t("executing")
        case "failed": return PGI18n.t("failed")
        case "rejected": return PGI18n.t("rejected")
        case "pending": return PGI18n.t("pending")
        default: return status
        }
    }

    /// 工具种类的本地化文案。
    private func kindLabel(_ kind: String) -> String {
        switch kind {
        case "read": return PGI18n.t("read")
        case "edit": return PGI18n.t("edit")
        case "delete": return PGI18n.t("delete")
        case "move": return PGI18n.t("move")
        case "search": return PGI18n.t("search")
        case "execute": return PGI18n.t("command")
        case "think": return PGI18n.t("reasoning")
        case "fetch": return PGI18n.t("fetch")
        case "mcp": return PGI18n.t("mcp_tools")
        default: return PGI18n.t("tool")
        }
    }

}
