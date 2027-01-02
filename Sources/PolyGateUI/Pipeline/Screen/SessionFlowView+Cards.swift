import PolyGateDomain
import SwiftUI

extension SessionFlowView {
    /// 用户 prompt 卡片：展示来源徽标、Markdown 正文与执行目录。
    func userPromptCard(_ item: SessionItem) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(PGTheme.violetSoft)
                    .frame(width: 22, height: 22)
                    .overlay(
                        Image(systemName: "person.fill")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(PGTheme.violet)
                    )
                Text(PGI18n.t("user_prompt"))
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(PGTheme.ink)
                PGBadge(text: snapshot.callerAgentID == nil ? PGI18n.t("external_mcp") : PGI18n.t("agent_subcall"), tone: .gray)
                Spacer()
                Text(shortTime(item.timestamp))
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(PGTheme.faint)
            }
            MarkdownLiteView(text: item.text, onCopyCode: { code in
                copyToPasteboard(code)
                model.showToast(PGI18n.t("code_copied"), kind: .success)
            })
            HStack(spacing: 5) {
                Image(systemName: "folder")
                    .font(.system(size: 9.5))
                Text(snapshot.cwd)
                    .font(.system(size: 10, design: .monospaced))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
            }
            .foregroundStyle(PGTheme.faint)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(PGTheme.violetSoft.opacity(0.9))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(PGTheme.violet.opacity(0.22), lineWidth: 1)
        )
    }

    /// 思考卡片：折叠时截断两行，点击展开完整 Markdown；展开状态按条目 ID 记录。
    func thoughtCard(_ item: SessionItem) -> some View {
        let expanded = expandedThoughts.contains(item.id)
        let tokens = formatTokenCount(tokenCountCache.approximateTokens(for: item.id, text: item.text))
        return VStack(alignment: .leading, spacing: 0) {
            Button {
                withAnimation(PGMotion.standard) {
                    if expanded { expandedThoughts.remove(item.id) } else { expandedThoughts.insert(item.id) }
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "lightbulb.fill")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(PGTheme.violet)
                        .frame(width: 22, height: 22)
                        .background(Circle().fill(PGTheme.violetSoft))
                    Text(PGI18n.t("thinking_process"))
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(PGTheme.ink)
                    Text(PGI18n.pick("约 \(tokens) tokens", "~\(tokens) tokens"))
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(PGTheme.faint)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    Text(shortTime(item.timestamp))
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(PGTheme.faint)
                    Image(systemName: "chevron.down")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(PGTheme.faint)
                        .rotationEffect(.degrees(expanded ? 180 : 0))
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if expanded {
                MarkdownLiteView(text: item.text, onCopyCode: { code in
                    copyToPasteboard(code)
                    model.showToast(PGI18n.t("code_copied"), kind: .success)
                })
                .padding(.top, 8)
                .transition(.opacity.combined(with: .move(edge: .top)))
            } else {
                Text(item.text)
                    .font(.system(size: 11.5))
                    .foregroundStyle(PGTheme.muted)
                    .lineLimit(2)
                    .padding(.top, 6)
                    .transition(.opacity)
            }
        }
        .padding(11)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(PGTheme.metaBackground)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(PGTheme.border, lineWidth: 1)
        )
    }

    /// 助手消息卡片：展示消息 ID 与 Markdown 正文。
    func messageCard(_ item: SessionItem) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(PGTheme.runningSoft)
                    .frame(width: 22, height: 22)
                    .overlay(
                        Image(systemName: "cpu")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(PGTheme.accent)
                    )
                Text(PGI18n.t("assistant_message"))
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(PGTheme.ink)
                if let messageID = item.messageID {
                    Text(messageID.prefix(18))
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(PGTheme.faint)
                        .lineLimit(1)
                }
                Spacer()
                Text(shortTime(item.timestamp))
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(PGTheme.faint)
            }
            MarkdownLiteView(text: item.text, onCopyCode: { code in
                copyToPasteboard(code)
                model.showToast(PGI18n.t("code_copied"), kind: .success)
            })
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(PGTheme.card)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(PGTheme.border, lineWidth: 1)
        )
        .shadow(color: Color.black.opacity(0.04), radius: 5, x: 0, y: 2)
    }

    /// 会话消息卡片：展示消息元数据与正文；空内容显示占位。
    func sessionMessageCard(_ item: SessionItem) -> some View {
        let metadata = item.sessionMessage
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(PGTheme.runningSoft)
                    .frame(width: 22, height: 22)
                    .overlay(
                        Image(systemName: "bubble.left.and.bubble.right")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(PGTheme.accent)
                    )
                if let metadata {
                    Text(metadata.messageID)
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(PGTheme.muted)
                        .lineLimit(1)
                }
                Spacer()
                Text(shortTime(item.timestamp))
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(PGTheme.faint)
            }
            if let metadata {
                VStack(alignment: .leading, spacing: 2) {
                    sessionMessageMetadataLine("session_message_id", metadata.messageID)
                    if let sender = metadata.senderSessionID {
                        sessionMessageMetadataLine("session_message_sender", sender)
                    }
                    if let recipient = metadata.recipientSessionID {
                        sessionMessageMetadataLine("session_message_recipient", recipient)
                    }
                    if let senderMessage = metadata.senderMessageID {
                        sessionMessageMetadataLine("session_message_sender_message", senderMessage)
                    }
                    if let recipientMessage = metadata.recipientMessageID {
                        sessionMessageMetadataLine("session_message_recipient_message", recipientMessage)
                    }
                }
            }
            Text(item.text.isEmpty ? PGI18n.t("session_message_empty") : item.text)
                .font(.system(size: 11.5))
                .foregroundStyle(PGTheme.ink)
                .textSelection(.enabled)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(PGTheme.card)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(PGTheme.border, lineWidth: 1)
        )
        .shadow(color: Color.black.opacity(0.04), radius: 5, x: 0, y: 2)
    }

    private func sessionMessageMetadataLine(_ labelKey: String, _ value: String) -> some View {
        Text("\(PGI18n.t(labelKey)): \(value)")
            .font(.system(size: 9.5, design: .monospaced))
            .foregroundStyle(PGTheme.faint)
            .lineLimit(1)
            .truncationMode(.middle)
            .textSelection(.enabled)
    }

    /// 计划卡片：展示完成进度条及各步骤状态与高优先级标记。
    func planCard(_ item: SessionItem) -> some View {
        let steps = item.planSteps ?? []
        let done = steps.filter { $0.status == "completed" }.count
        return VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 6) {
                Image(systemName: "list.number")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(PGTheme.accent)
                Text(PGI18n.t("plan"))
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(PGTheme.ink)
                Spacer()
                Text(PGI18n.pick("\(done)/\(steps.count) 已完成", "\(done)/\(steps.count) completed"))
                    .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                    .foregroundStyle(PGTheme.muted)
            }
            ProgressView(value: steps.isEmpty ? 0 : Double(done) / Double(steps.count))
                .tint(PGTheme.accent)
            ForEach(Array(steps.enumerated()), id: \.offset) { _, step in
                HStack(alignment: .top, spacing: 7) {
                    Image(systemName: planIcon(step.status))
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(planColor(step.status))
                        .frame(width: 14)
                    Text(step.content)
                        .font(.system(size: 11))
                        .foregroundStyle(step.status == "completed" ? PGTheme.muted : PGTheme.inkSoft)
                        .strikethrough(step.status == "completed")
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 4)
                    if let priority = step.priority, priority == "high" {
                        PGBadge(text: PGI18n.t("high_priority"), tone: .amber)
                    }
                }
            }
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(PGTheme.runningSoft.opacity(0.55))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(PGTheme.accent.opacity(0.2), lineWidth: 1)
        )
    }

    /// 计划步骤状态对应的 SF Symbol 名称。
    func planIcon(_ status: String?) -> String {
        switch status {
        case "completed": return "checkmark.circle.fill"
        case "in_progress": return "circle.inset.filled"
        default: return "circle"
        }
    }

    /// 计划步骤状态对应的强调色。
    func planColor(_ status: String?) -> Color {
        switch status {
        case "completed": return PGTheme.success
        case "in_progress": return PGTheme.accent
        default: return PGTheme.faint
        }
    }

    /// 权限条目的渲染逻辑：已解析时展示结果；未解析但请求仍存在时提供选项；请求已消失则视作取消。
    func permissionItemCard(_ item: SessionItem) -> some View {
        let resolution: PermissionResolution? = item.permissionResolution
        let pendingRequest: PermissionRequest? = {
            guard resolution == nil, let permissionID = item.permissionID else { return nil }
            return model.pendingPermissions.first(where: { $0.id == permissionID })
        }()
        // 只有调用已进入终态时，请求消失才可视为取消；正常解析事件到达的短暂窗口保持等待态，
        // 避免权限卡在 selected/cancelled 之间闪现错误徽标。
        let effectiveResolution: PermissionResolution? = resolution ?? ((pendingRequest == nil && snapshot.isTerminal) ? .cancelled : nil)
        let selectedOptionName: String? = {
            guard case .selected(let optionId) = effectiveResolution else { return nil }
            guard let names = item.permissionID.flatMap({ resolvedPermissionOptionNames[$0] }) else { return nil }
            return names[optionId]
        }()
        let backgroundFill: Color = effectiveResolution == nil ? PGTheme.waitingSoft : PGTheme.metaBackground
        let borderColor: Color = effectiveResolution == nil ? PGTheme.waiting.opacity(0.4) : PGTheme.border
        return VStack(alignment: .leading, spacing: 7) {
            permissionHeader(effectiveResolution, selectedOptionName: selectedOptionName)
            Text(item.text)
                .font(.system(size: 11.5))
                .foregroundStyle(PGTheme.inkSoft)
                .textSelection(.enabled)
            if let pendingRequest {
                permissionOptions(pendingRequest)
            }
        }
        .padding(11)
        .background(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .fill(backgroundFill)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .strokeBorder(borderColor, lineWidth: 1)
        )
        .task(id: pendingRequest?.id) {
            // 待处理请求会随解析事件从 model.pendingPermissions 移除；先缓存选项名称，
            // 已选徽标才能在请求消失后显示选项名而不是原始 optionId。
            guard let pendingRequest else { return }
            resolvedPermissionOptionNames[pendingRequest.id] = Dictionary(
                pendingRequest.options.map { ($0.optionId, $0.name) },
                uniquingKeysWith: { _, latest in latest }
            )
        }
    }

    /// 权限条目标题行，按解析结果展示已选择、已取消或等待选择徽标。
    @ViewBuilder
    func permissionHeader(_ resolution: PermissionResolution?, selectedOptionName: String?) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "shield.lefthalf.filled")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(PGTheme.waiting)
            Text(PGI18n.t("permission_request"))
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(PGTheme.ink)
            Spacer()
            if let resolution {
                switch resolution {
                case .cancelled:
                    PGBadge(text: PGI18n.t("cancelled"), tone: .gray)
                case .selected(let optionId):
                    let name = selectedOptionName ?? optionId
                    PGBadge(text: PGI18n.pick("已选择 · \(name)", "Selected · \(name)"), tone: .success)
                }
            } else {
                PGBadge(text: PGI18n.t("waiting_for_selection"), tone: .amber)
            }
        }
    }

    /// 为待处理权限请求渲染各选项按钮，点击后异步提交解析；提交期间禁用全部选项以防重复提交。
    func permissionOptions(_ request: PermissionRequest) -> some View {
        let isResolving = permissionTask != nil
        return HStack(spacing: 6) {
            ForEach(Array(request.options.enumerated()), id: \.element.id) { index, option in
                Button(option.name) {
                    submitPermission(permissionID: request.id, optionId: option.optionId)
                }
                .buttonStyle(permissionOptionStyle(option, index: index))
                .disabled(isResolving)
                .animation(PGMotion.quick, value: isResolving)
            }
        }
    }

    /// 启动一次权限解析任务；已有任务进行中时忽略，避免快速双击重复提交。
    private func submitPermission(permissionID: String, optionId: String) {
        guard permissionTask == nil else { return }
        resolvingPermissionOptionID = optionId
        permissionTask = Task {
            await model.resolvePermission(permissionID: permissionID, optionId: optionId)
            guard !Task.isCancelled else { return }
            permissionTask = nil
            resolvingPermissionOptionID = nil
        }
    }

    /// 通知卡片，按 severity 着色展示标题与可选详情。
    func noticeCard(_ item: SessionItem) -> some View {
        let severity = item.noticeSeverity ?? "info"
        let color: Color = severity == "error" ? PGTheme.danger : (severity == "warning" ? PGTheme.waiting : PGTheme.accent)
        return HStack(alignment: .top, spacing: 7) {
            Image(systemName: "info.circle.fill")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(color)
            VStack(alignment: .leading, spacing: 2) {
                Text(item.text.isEmpty ? PGI18n.t("notice") : item.text)
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(PGTheme.ink)
                if let detail = item.noticeDetail, !detail.isEmpty {
                    Text(detail)
                        .font(.system(size: 11))
                        .foregroundStyle(PGTheme.softCaption)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(11)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(color.opacity(0.09)))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(color.opacity(0.24), lineWidth: 1))
    }
}
