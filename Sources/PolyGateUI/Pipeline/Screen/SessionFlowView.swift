import PolyGateDomain
import SwiftUI

// MARK: - 会话流

/// 会话流内容过滤维度。
enum SessionFilter: String, CaseIterable, Identifiable {
    /// 全部条目。
    case all
    /// 用户 prompt 与助手消息。
    case messages
    /// 思考过程。
    case thoughts
    /// 工具调用。
    case tools
    /// 计划。
    case plans

    /// 用于列表迭代的稳定标识。
    var id: String { rawValue }
    /// 过滤选项的本地化标题。
    var title: String {
        switch self {
        case .all: return PGI18n.t("all")
        case .messages: return PGI18n.t("messages")
        case .thoughts: return PGI18n.t("thinking")
        case .tools: return PGI18n.t("tool")
        case .plans: return PGI18n.t("plan_2")
        }
    }

    /// 判断条目种类是否属于当前过滤维度。
    func matches(_ kind: SessionItemKind) -> Bool {
        switch self {
        case .all: return true
        case .messages: return kind == .userPrompt || kind == .message || kind == .sessionMessage
        case .thoughts: return kind == .thought
        case .tools: return kind == .tool
        case .plans: return kind == .plan
        }
    }
}

/// 单次调用的会话流面板：按过滤器展示 prompt、思考、消息、工具调用、计划、权限与通知，并支持纯文本模式与自动跟随滚动。
struct SessionFlowView: View {
    /// 应用模型，提供会话条目、MCP 子调用匹配与导航。
    @Bindable var model: AppModel
    /// 当前展示的调用快照。
    let snapshot: InvocationSnapshot

    /// 当前选中的内容过滤维度。
    @State var filter: SessionFilter = .all
    /// 按条目签名与直接子调用签名缓存 MCP 子调用匹配，避免消息流式更新时反复解析 JSON。
    @State private var childMapCache = SessionChildMapCache()
    /// 按条目 id 与文本缓存思考条目的近似 token 数，避免重绘时反复扫描全文。
    @State var tokenCountCache = SessionTokenCountCache()
    /// 是否以纯文本拼接模式展示全部条目。
    @State var rawMode = false
    /// 顶部调用元信息是否展开。
    @State var metaOpen = false
    /// 是否在调用活跃时自动滚动到底部。
    @State var autoFollow = true
    /// 已展开的思考条目 ID 集合。
    @State var expandedThoughts: Set<String> = []
    /// 工具条目显式展开/收起覆盖值；缺省展开策略由工具状态决定。
    @State var expandedTools: [String: Bool] = [:]
    /// 权限解析后仍保留选项名称，供已选徽标在待处理请求移除后展示选项名。
    @State var resolvedPermissionOptionNames: [String: [String: String]] = [:]
    /// 正在提交的权限选项 ID；非空时禁用选项按钮，防止重复提交。
    @State var resolvingPermissionOptionID: String?
    /// 当前权限提交任务；用于重入保护与消失时取消。
    @State var permissionTask: Task<Void, Never>?

    /// 根会话的会话条目；无细分上报时回退为 prompt 与最终输出两项。
    private var items: [SessionItem] {
        let existing = model.rootSessionItems(for: snapshot.id)
        if !existing.isEmpty { return existing }
        // 兜底：某些 Agent 未上报细分 update 时，至少展示 prompt 与最终输出
        var fallback = [
            SessionItem(id: "prompt-\(snapshot.id)", invocationID: snapshot.id, kind: .userPrompt, text: snapshot.prompt)
        ]
        if !snapshot.output.isEmpty {
            fallback.append(SessionItem(
                id: "fallback-output-\(snapshot.id)",
                invocationID: snapshot.id,
                kind: .message,
                text: snapshot.output
            ))
        }
        return fallback
    }

    /// 按当前过滤器筛选给定条目。
    private func filtered(from items: [SessionItem]) -> [SessionItem] {
        items.filter { filter.matches($0.kind) }
    }

    /// 统计给定条目的种类数量，供过滤器计数使用。
    private func kindCounts(_ items: [SessionItem]) -> [SessionItemKind: Int] {
        var counts: [SessionItemKind: Int] = [:]
        for item in items { counts[item.kind, default: 0] += 1 }
        return counts
    }

    /// 按子会话 id 分组子会话条目，供子代理行复用。
    private func childItemsBySession() -> [String: [SessionItem]] {
        var grouped: [String: [SessionItem]] = [:]
        for item in model.sessionItems(for: snapshot.id) {
            guard let sessionID = item.sessionID else { continue }
            grouped[sessionID, default: []].append(item)
        }
        return grouped
    }

    var body: some View {
        let all = items
        let counts = kindCounts(all)
        let shown = filtered(from: all)
        let subagents = model.subagents(for: snapshot.id)
        let childItems = subagents.isEmpty ? [:] : childItemsBySession()
        let rawItems = rawMode ? all + subagents.flatMap { childItems[$0.id] ?? [] } : []
        let childMap: [String: String] = {
            guard !rawMode else { return [:] }
            let hasMCPTool = shown.contains { item in
                guard item.kind == .tool, let tool = item.tool else { return false }
                let name = tool.name ?? ""
                return name.hasPrefix("polygate_") || tool.kind == "mcp"
            }
            guard hasMCPTool else { return [:] }
            let directChildren = model.rows.compactMap { row -> InvocationSnapshot? in
                row.snapshot.parentID == snapshot.id ? row.snapshot : nil
            }
            return childMapCache.childMap(
                invocationID: snapshot.id,
                items: shown,
                children: directChildren,
                agents: model.agents,
                compute: {
                    SessionDerivation.mcpChildMap(
                        items: shown,
                        children: directChildren,
                        agentName: { model.agentName($0) }
                    )
                }
            )
        }()
        VStack(spacing: 0) {
            toolbar(counts: counts, total: all.count)
            Rectangle().fill(PGTheme.border).frame(height: 1)
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 8) {
                        metaDisclosure
                        if !rawMode {
                            if !subagents.isEmpty {
                                subagentSection(subagents, childItemsBySession: childItems, childMap: childMap)
                            }
                        }
                        if rawMode {
                            rawTextBlock(rawItems)
                        } else if shown.isEmpty {
                            Text(PGI18n.t("no_items_under_current_filter"))
                                .font(.system(size: 11.5))
                                .foregroundStyle(PGTheme.faint)
                                .frame(maxWidth: .infinity, alignment: .center)
                                .padding(.top, 18)
                        } else {
                            ForEach(shown) { item in
                                sessionItemView(item, childMap: childMap)
                                    .id(item.id)
                            }
                        }
                        Color.clear.frame(height: 1).id("session-bottom")
                    }
                    .padding(12)
                }
                .onChange(of: all.last) { _, _ in
                    guard autoFollow, snapshot.state.isActive, !rawMode else { return }
                    proxy.scrollTo("session-bottom", anchor: .bottom)
                }
                .onChange(of: all.count) { _, _ in
                    guard autoFollow, snapshot.state.isActive, !rawMode else { return }
                    proxy.scrollTo("session-bottom", anchor: .bottom)
                }
            }
        }
        .background(PGTheme.surface)
        .onDisappear {
            permissionTask?.cancel()
            permissionTask = nil
            resolvingPermissionOptionID = nil
        }
    }

    /// 顶部工具栏：过滤选项及计数占一行，自动跟随与纯文本模式切换另起一行，避免窄检查器内横向溢出。
    private func toolbar(counts: [SessionItemKind: Int], total: Int) -> some View {
        VStack(spacing: 6) {
            PGFlowLayout(spacing: 4) {
                ForEach(SessionFilter.allCases) { item in
                    let active = filter == item
                    Button {
                        withAnimation(PGMotion.quick) {
                            filter = item
                        }
                    } label: {
                        HStack(spacing: 3) {
                            Text(item.title)
                                .font(.system(size: 10.5, weight: active ? .semibold : .medium))
                                .lineLimit(1)
                            if let count = countFor(item, counts: counts, total: total), count > 0 {
                                Text("\(count)")
                                    .font(.system(size: 9, weight: .semibold, design: .monospaced))
                                    .opacity(0.8)
                                    .contentTransition(.numericText())
                            }
                        }
                        .foregroundStyle(active ? PGTheme.ink : PGTheme.muted)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 4)
                        .background {
                            if active {
                                RoundedRectangle(cornerRadius: 5.5, style: .continuous)
                                    .fill(PGTheme.card)
                                    .shadow(color: Color.black.opacity(0.09), radius: 1.5, x: 0, y: 0.5)
                            }
                        }
                        .contentShape(RoundedRectangle(cornerRadius: 5.5, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .disabled(rawMode)
                    .opacity(rawMode ? 0.45 : 1)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: 4) {
                Spacer(minLength: 0)
                Button(autoFollow ? PGI18n.t("auto_follow") : PGI18n.t("auto_follow_paused")) {
                    autoFollow.toggle()
                }
                .buttonStyle(PGSoftButtonStyle(compact: true, tint: autoFollow ? PGTheme.accent : PGTheme.muted))
                .disabled(rawMode)
                .opacity(rawMode ? 0.45 : 1)
                Button(rawMode ? PGI18n.t("conversation") : PGI18n.t("plain_text")) {
                    rawMode.toggle()
                }
                .buttonStyle(PGSoftButtonStyle(compact: true))
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(PGTheme.metaBackground.opacity(0.65))
    }

    /// 计算某过滤选项对应的条目计数。
    private func countFor(_ filter: SessionFilter, counts: [SessionItemKind: Int], total: Int) -> Int? {
        switch filter {
        case .all: return total
        case .messages: return (counts[.message] ?? 0) + (counts[.userPrompt] ?? 0) + (counts[.sessionMessage] ?? 0)
        case .thoughts: return counts[.thought] ?? 0
        case .tools: return counts[.tool] ?? 0
        case .plans: return counts[.plan] ?? 0
        }
    }

    /// 调用元信息折叠区：展示调用 ID、调用方、目标、路径、cwd、prompt 与停止原因。
    private var metaDisclosure: some View {
        DisclosureGroup(isExpanded: $metaOpen) {
            VStack(alignment: .leading, spacing: 5) {
                metaRow(PGI18n.t("invocation_id"), snapshot.id)
                metaRow(PGI18n.t("caller"), snapshot.callerAgentID == nil
                    ? PGI18n.t("your_agent_external_mcp_client")
                    : PGI18n.t("\(model.callerName(for: snapshot))（Agent 子调用）"))
                metaRow(PGI18n.t("target"), model.targetName(for: snapshot))
                metaRow(PGI18n.t("path"), "[\(snapshot.path.map { model.agentName($0) }.joined(separator: ", "))]")
                metaRow(PGI18n.t("cwd"), snapshot.cwd)
                metaRow(PGI18n.t("prompt"), snapshot.prompt)
                if let stopReason = snapshot.stopReason {
                    metaRow(PGI18n.t("stopReason"), stopReason)
                }
            }
            .padding(.top, 6)
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "list.bullet.rectangle.portrait")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(PGTheme.accent)
                Text(PGI18n.t("call_parameters_state_machine_and_credentials"))
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(PGTheme.ink)
                Spacer()
                Text(snapshot.state.rawValue)
                    .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                    .foregroundStyle(PGTheme.muted)
            }
        }
        .padding(9)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(PGTheme.metaBackground)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(PGTheme.border, lineWidth: 1)
        )
    }

    /// 元信息键值行，值区域支持文本选择。
    private func metaRow(_ label: String, _ value: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Text(label)
                .font(.system(size: 10))
                .foregroundStyle(PGTheme.faint)
                .frame(width: 68, alignment: .leading)
            Text(value)
                .font(.system(size: 10.5, design: .monospaced))
                .foregroundStyle(PGTheme.softCaption)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    /// 将所有会话条目拼接为纯文本代码块，支持一键复制全文。
    private func rawTextBlock(_ items: [SessionItem]) -> some View {
        let plain = items.map { item -> String in
            switch item.kind {
            case .userPrompt: return "\(PGI18n.t("user_prompt")):\n\(item.text)"
            case .thought: return "\(PGI18n.t("thinking_process")):\n\(item.text)"
            case .message: return "\(PGI18n.t("assistant_message")):\n\(item.text)"
            case .tool: return "\(PGI18n.t("tool")) \(item.tool?.name ?? item.tool?.title ?? ""): \(item.tool?.rawOutput ?? item.tool?.contentText ?? "")"
            case .plan: return "\(PGI18n.t("plan_2")): \((item.planSteps ?? []).map(\.content).joined(separator: "；"))"
            case .permission:
                let resolution = item.permissionResolution?.displayText ?? PGI18n.t("waiting_for_selection")
                return "\(PGI18n.t("permission")): \(item.text) → \(resolution)"
            case .notice:
                return item.text.isEmpty
                    ? PGI18n.t("notice")
                    : "\(PGI18n.t("notice")): \(item.text)"
            case .sessionMessage: return "\(PGI18n.t("session_message")):\n\(item.text)"
            }
        }.joined(separator: "\n\n————\n\n")
        return PGCodeBlock(text: plain.isEmpty ? PGI18n.t("empty") : plain, maxHeight: nil, onCopy: { value in
            copyToPasteboard(value)
            model.showToast(PGI18n.t("session_plain_text_copied"), kind: .success)
        })
    }

    /// 按条目种类分发到对应卡片，并注入 MCP 工具匹配到的子调用链接。
    @ViewBuilder
    private func sessionItemView(_ item: SessionItem, childMap: [String: String]) -> some View {
        switch item.kind {
        case .userPrompt:
            userPromptCard(item)
        case .thought:
            thoughtCard(item)
        case .message:
            messageCard(item)
        case .tool:
            if let tool = item.tool {
                ToolCallCard(
                    model: model,
                    tool: tool,
                    linkedChildID: childMap[item.id],
                    expanded: Binding(
                        get: {
                            if let explicit = expandedTools[item.id] { return explicit }
                            return tool.status == "in_progress" || tool.status == "failed"
                        },
                        set: { newValue in
                            expandedTools[item.id] = newValue
                        }
                    )
                )
            }
        case .plan:
            planCard(item)
        case .permission:
            permissionItemCard(item)
        case .notice:
            noticeCard(item)
        case .sessionMessage:
            sessionMessageCard(item)
        }
    }

    /// 子代理区：不受会话过滤器影响，按父子深度缩进展示记录及其子会话条目。
    @ViewBuilder
    private func subagentSection(
        _ records: [SubagentSessionRecord],
        childItemsBySession: [String: [SessionItem]],
        childMap: [String: String]
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(PGI18n.t("subagent_section_title"))
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(PGTheme.muted)
            ForEach(SubagentPresentation.rows(from: records)) { row in
                subagentRow(row, childItemsBySession: childItemsBySession, childMap: childMap)
            }
        }
    }

    /// 单个子代理卡片：标题/状态/取消按钮、描述与用量，以及归属于该子会话的消息/思考/工具/计划等条目。
    @ViewBuilder
    private func subagentRow(
        _ row: SubagentRow,
        childItemsBySession: [String: [SessionItem]],
        childMap: [String: String]
    ) -> some View {
        let record = row.record
        let terminal = snapshot.isTerminal
        let childItems = childItemsBySession[record.id] ?? []
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text(record.title.flatMap { $0.isEmpty ? nil : $0 } ?? record.id)
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(PGTheme.ink)
                Text(SubagentPresentation.stateText(for: record, invocationIsTerminal: terminal))
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(PGTheme.muted)
                Spacer()
                if SubagentPresentation.canCancel(record, invocationIsTerminal: terminal) {
                    Button(PGI18n.t("subagent_cancel")) {
                        Task { await model.cancelSubagent(invocationID: snapshot.id, sessionID: record.id) }
                    }
                    .buttonStyle(PGSoftButtonStyle(compact: true))
                }
            }
            if let description = record.description, !description.isEmpty {
                Text(description)
                    .font(.system(size: 10.5))
                    .foregroundStyle(PGTheme.softCaption)
            }
            if let usage = record.contextUsage {
                let prefix = usage.model.flatMap { $0.isEmpty ? nil : $0 }.map { "\($0) · " } ?? ""
                Text("\(prefix)\(PGI18n.t("subagent_context")) \(usage.used)/\(usage.size)")
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(PGTheme.faint)
            }
            if !childItems.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(childItems) { item in
                        sessionItemView(item, childMap: childMap)
                    }
                }
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(PGTheme.card)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(PGTheme.border, lineWidth: 1)
        )
        .padding(.leading, CGFloat(row.depth) * 14)
    }
}

/// MCP 子调用匹配缓存：仅在工具输入、直接子调用或 Agent 名称相关数据变化时重算。
private final class SessionChildMapCache {
    private struct ToolSignature: Hashable {
        let id: String
        let name: String
        let kind: String
        let rawInput: String
    }

    private struct ChildSignature: Hashable {
        let id: String
        let prompt: String
        let targetAgentID: String
    }

    private struct AgentSignature: Hashable {
        let id: String
        let name: String
    }

    private struct Key: Hashable {
        let invocationID: String
        let tools: [ToolSignature]
        let children: [ChildSignature]
        let agents: [AgentSignature]
    }

    private var cachedKey: Key?
    private var cachedMap: [String: String] = [:]

    /// 返回当前条目与子调用对应的 MCP 链接表；命中缓存时不执行 `compute`。
    func childMap(
        invocationID: String,
        items: [SessionItem],
        children: [InvocationSnapshot],
        agents: [AgentConfig],
        compute: () -> [String: String]
    ) -> [String: String] {
        let key = Key(
            invocationID: invocationID,
            tools: items.compactMap { item in
                guard item.kind == .tool, let tool = item.tool else { return nil }
                let name = tool.name ?? ""
                guard name.hasPrefix("polygate_") || tool.kind == "mcp" else { return nil }
                return ToolSignature(
                    id: item.id,
                    name: name,
                    kind: tool.kind ?? "",
                    rawInput: tool.rawInput ?? ""
                )
            },
            children: children.map {
                ChildSignature(id: $0.id, prompt: $0.prompt, targetAgentID: $0.targetAgentID)
            },
            agents: agents.map { AgentSignature(id: $0.id, name: $0.name) }
        )
        if key == cachedKey {
            return cachedMap
        }
        let map = key.tools.isEmpty ? [:] : compute()
        cachedKey = key
        cachedMap = map
        return map
    }
}

/// 思考条目 token 数缓存：按条目 id 与字符数复用近似计数结果，只保存计数、不保留全文副本。
final class SessionTokenCountCache {
    private struct Entry {
        let characterCount: Int
        let count: Int
    }

    /// 缓存上限：超出后按插入顺序淘汰最旧条目，避免长会话累积无限增长。
    private let maxEntries = 256
    private var entries: [String: Entry] = [:]
    private var insertionOrder: [String] = []

    /// 返回按字符长度粗略估算的 token 数；文本变化时更新缓存。
    func approximateTokens(for id: String, text: String) -> Int {
        let charCount = text.count
        if let entry = entries[id], entry.characterCount == charCount {
            return entry.count
        }
        let count = max(1, charCount / 4)
        if entries[id] == nil {
            if insertionOrder.count >= maxEntries {
                let evicted = insertionOrder.removeFirst()
                entries.removeValue(forKey: evicted)
            }
            insertionOrder.append(id)
        }
        entries[id] = Entry(characterCount: charCount, count: count)
        return count
    }
}

