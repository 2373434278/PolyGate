import AppKit
import PolyGateDomain
import SwiftUI

/// 设置页面：集中管理网关启停、端口、端点与凭据、短时令牌审计、固定限额、数据文件预览以及外观/语言偏好。
struct SettingsScreen: View {
    /// 承载全部设置状态与操作的共享应用模型。
    @Bindable var model: AppModel
    @State private var schemaListOpen = false
    @State private var schemaCallOpen = false
    /// 当前正在进行认证探测的目标；仅对应按钮显示“验证中”，避免全局开关影响所有行。
    @State private var probingTarget: ProbeTarget?
    /// 最近一次认证探测结果所属的目标，用于把结果展示在对应卡片中。
    @State private var probeResultTarget: ProbeTarget?

    private enum ProbeTarget: Equatable {
        case ingress
        case token(String)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                header
                gatewayCard
                endpointCard
                tokenVaultCard
                limitsCard
                dataCard
                runtimeCard
                preferencesCard
                updateCard
            }
            .padding(.horizontal, 24)
            .padding(.top, 22)
            .padding(.bottom, 24)
            .frame(maxWidth: 1120, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .center)
        }
        .background(PGTheme.canvas)
        .task {
            await model.refreshTokenAudits()
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(PGI18n.t("settings"))
                .font(.system(size: 21, weight: .semibold))
                .foregroundStyle(PGTheme.ink)
            Text(PGI18n.t("the_gateway_only_listens_on_127_0_0_1_does_not_provide_tls"))
                .font(.system(size: 12))
                .foregroundStyle(PGTheme.muted)
        }
    }

    // MARK: - Gateway

    /// 网关卡片：运行中时端口只读并允许停止，未运行时允许编辑端口并保存启动。
    private var gatewayCard: some View {
        VStack(alignment: .leading, spacing: 11) {
            HStack(spacing: 9) {
                Text(PGI18n.t("gateway_status"))
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(PGTheme.ink)
                GatewayStatusPill(model: model)
                Spacer()
                ActiveInvocationCountLabel(model: model)
            }
            Rectangle().fill(PGTheme.border).frame(height: 1)
            HStack(spacing: 9) {
                Text(PGI18n.t("port"))
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(PGTheme.softCaption)
                    .frame(width: 96, alignment: .leading)
                TextField(PGI18n.t("port"), text: $model.portDraft)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12, design: .monospaced))
                    .padding(.horizontal, 9)
                    .padding(.vertical, 6)
                    .frame(width: 110)
                    .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(PGTheme.metaBackground))
                    .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(PGTheme.border, lineWidth: 1))
                    .disabled(model.isGatewayRunning)
                    .opacity(model.isGatewayRunning ? 0.6 : 1)
                    .onChange(of: model.portDraft) { _, newValue in
                        let digits = String(newValue.filter { character in
                            character.unicodeScalars.count == 1 && character.unicodeScalars.allSatisfy {
                                $0.value >= 48 && $0.value <= 57
                            }
                        })
                        if digits != newValue { model.portDraft = digits }
                    }
                if model.isGatewayRunning {
                    Text(PGI18n.t("the_port_is_read_only_while_running_stop_the_gateway_first"))
                        .font(.system(size: 11))
                        .foregroundStyle(PGTheme.muted)
                } else {
                    Text(PGI18n.t("range_1024_65535"))
                        .font(.system(size: 11))
                        .foregroundStyle(PGTheme.faint)
                }
                Spacer(minLength: 0)
            }
            HStack(spacing: 9) {
                if model.isGatewayRunning {
                    Button(PGI18n.t("stop_gateway")) {
                        Task {
                            if await model.stopGateway() {
                                model.showToast(PGI18n.t("gateway_stopped"), kind: .info)
                            } else {
                                model.showToast(PGI18n.t("gateway_is_not_running"), kind: .info)
                            }
                        }
                    }
                    .buttonStyle(PGSoftButtonStyle())
                    .disabled(model.isApplyingLimits || model.isStartingGateway || model.fatalBanner != nil)
                    Text(PGI18n.t("after_stopping_the_mcp_endpoint_rejects_new_requests_you_c"))
                        .font(.system(size: 11))
                        .foregroundStyle(PGTheme.muted)
                } else {
                    Button(PGI18n.t("save_start")) {
                        Task { await model.saveAndStart() }
                    }
                    .buttonStyle(PGPrimaryButtonStyle())
                    .disabled(model.isStartingGateway || model.isApplyingLimits || model.fatalBanner != nil)
                    if model.isStartingGateway {
                        ProgressView().controlSize(.small)
                    }
                    Text(PGI18n.t("writes_config_json_before_starting_the_gateway_a_busy_port"))
                        .font(.system(size: 11))
                        .foregroundStyle(PGTheme.muted)
                }
                Spacer(minLength: 0)
            }
            .animation(PGMotion.quick, value: model.isStartingGateway)
        }
        .pgCard(padding: 16)
        .animation(PGMotion.standard, value: model.isGatewayRunning)
    }

    // MARK: - Endpoint & credentials

    /// 端点与凭据卡片：展示 MCP URL、可显隐的 ingressToken 与 MCP 配置 JSON，并提供复制和令牌探测。
    private var endpointCard: some View {
        VStack(alignment: .leading, spacing: 11) {
            Text(PGI18n.t("endpoint_credentials"))
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(PGTheme.ink)

            HStack(spacing: 9) {
                Text(PGI18n.t("mcp_url"))
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(PGTheme.softCaption)
                    .frame(width: 96, alignment: .leading)
                Text(model.mcpURLString)
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundStyle(PGTheme.ink)
                    .lineLimit(1)
                    .textSelection(.enabled)
                Spacer(minLength: 6)
                Button(PGI18n.t("copy")) {
                    copy(model.mcpURLString, label: PGI18n.t("mcp_url"))
                }
                .buttonStyle(PGSoftButtonStyle(compact: true))
            }

            Rectangle().fill(PGTheme.border).frame(height: 1)

            HStack(spacing: 9) {
                Text("ingressToken")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(PGTheme.softCaption)
                    .frame(width: 96, alignment: .leading)
                Text(model.revealIngressToken ? model.ingressToken : String(repeating: "•", count: 32))
                    .font(.system(size: 11.5, design: .monospaced))
                    .foregroundStyle(PGTheme.ink)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
                Spacer(minLength: 6)
                Button(model.revealIngressToken ? PGI18n.t("hide") : PGI18n.t("show")) {
                    model.revealIngressToken.toggle()
                }
                .buttonStyle(PGSoftButtonStyle(compact: true))
                Button(PGI18n.t("copy")) {
                    copy(model.ingressToken, label: "ingressToken")
                }
                .buttonStyle(PGSoftButtonStyle(compact: true))
                Button(probingTarget == .ingress ? PGI18n.t("verifying") : PGI18n.t("verify_token")) {
                    probingTarget = .ingress
                    Task {
                        let previous = model.authProbe
                        defer {
                            if probingTarget == .ingress { probingTarget = nil }
                        }
                        await model.probeIngressToken()
                        if model.authProbe != previous {
                            probeResultTarget = .ingress
                        }
                    }
                }
                .buttonStyle(PGSoftButtonStyle(compact: true))
                .disabled(model.isProbing || probingTarget != nil)
                .help(PGI18n.t("send_ingresstoken_to_mcp_and_verify_200_401"))
            }

            if probeResultTarget == .ingress, let probe = model.authProbe {
                probeResultPanel(probe)
            }

            Rectangle().fill(PGTheme.border).frame(height: 1)

            VStack(alignment: .leading, spacing: 7) {
                HStack {
                    Text(PGI18n.t("mcp_config_json"))
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(PGTheme.softCaption)
                    Spacer()
                    Button(PGI18n.t("copy_mcp_config")) {
                        copy(model.mcpConfigJSON, label: PGI18n.t("mcp_config_json"))
                    }
                    .buttonStyle(PGSoftButtonStyle(compact: true))
                }
                PGCodeBlock(
                    text: model.revealIngressToken ? model.mcpConfigJSON : model.maskedMCPConfigJSON,
                    maxHeight: 130,
                    light: true,
                    onCopy: { _ in
                        copy(model.mcpConfigJSON, label: PGI18n.t("mcp_config_json"))
                    }
                )
                Text(PGI18n.t("a_missing_or_invalid_token_returns_http_401_error_unauthorized"))
                    .font(.system(size: 11))
                    .foregroundStyle(PGTheme.faint)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .pgCard(padding: 16)
    }

    // MARK: - TokenVault

    /// 短时令牌审计卡片：默认仅展示前 8 条，可展开全部；支持逐条探测并展示最近一次认证探测结果。
    private var tokenVaultCard: some View {
        let audits = model.tokenAudits
        let active = audits.filter(\.isActive).count
        let shown = model.showAllTokens ? audits : Array(audits.prefix(8))
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 7) {
                Text(PGI18n.t("tokenvault_short_lived_credential_lifecycle"))
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(PGTheme.ink)
                PGBadge(text: PGI18n.t("当前有效 \(active)"), tone: .accent)
                Spacer()
                if audits.count > 8 {
                    Button(model.showAllTokens ? PGI18n.t("collapse") : PGI18n.t("显示全部 \(audits.count) 条")) {
                        model.showAllTokens.toggle()
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(PGTheme.accent)
                }
            }
            Text(PGI18n.t("before_each_call_s_session_new_tokenvault_mintshortlived_g"))
                .font(.system(size: 11))
                .foregroundStyle(PGTheme.muted)
                .fixedSize(horizontal: false, vertical: true)

            if audits.isEmpty {
                Text(PGI18n.t("no_short_lived_tokens_minted_yet_a_nested_call_with_http_m"))
                    .font(.system(size: 11.5))
                    .foregroundStyle(PGTheme.faint)
                    .padding(.vertical, 8)
            } else {
                VStack(spacing: 0) {
                    HStack(spacing: 8) {
                        Text("Token").frame(width: 112, alignment: .leading)
                        Text(PGI18n.t("bound_agent")).frame(maxWidth: .infinity, alignment: .leading)
                        Text("path").frame(width: 130, alignment: .leading)
                        Text("invocationID").frame(width: 120, alignment: .leading)
                        Text(PGI18n.t("status")).frame(width: 66, alignment: .leading)
                        Text(PGI18n.t("verify_token")).frame(width: 186, alignment: .leading)
                    }
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(PGTheme.muted)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 7)
                    .background(PGTheme.neutralSoft.opacity(0.6))
                    Rectangle().fill(PGTheme.border).frame(height: 1)
                    ForEach(shown) { record in
                        HStack(spacing: 8) {
                            Text(maskToken(record.token))
                                .font(.system(size: 10.5, design: .monospaced))
                                .foregroundStyle(PGTheme.inkSoft)
                                .frame(width: 112, alignment: .leading)
                                .lineLimit(1)
                            Text(model.agentName(record.agentID))
                                .font(.system(size: 11))
                                .foregroundStyle(PGTheme.inkSoft)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .lineLimit(1)
                            Text("[\(record.path.map { model.agentName($0) }.joined(separator: ", "))]")
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(PGTheme.muted)
                                .frame(width: 130, alignment: .leading)
                                .lineLimit(1)
                            Text(String(record.invocationID.prefix(15)) + "…")
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(PGTheme.muted)
                                .frame(width: 120, alignment: .leading)
                                .lineLimit(1)
                            Group {
                                if record.isActive {
                                    PGBadge(text: PGI18n.t("active"), tone: .success, icon: "circle.fill")
                                } else {
                                    PGBadge(text: PGI18n.t("revoked"), tone: .gray)
                                }
                            }
                            .frame(width: 66, alignment: .leading)
                            Button(probingTarget == .token(record.id) ? PGI18n.t("verifying") : PGI18n.t("request_mcp_with_this_token")) {
                                let target = ProbeTarget.token(record.id)
                                probingTarget = target
                                Task {
                                    let previous = model.authProbe
                                    defer {
                                        if probingTarget == target { probingTarget = nil }
                                    }
                                    await model.probeToken(record)
                                    if model.authProbe != previous {
                                        probeResultTarget = target
                                    }
                                }
                            }
                            .buttonStyle(PGSoftButtonStyle(compact: true))
                            .disabled(model.isProbing || probingTarget != nil || !record.hasTokenInMemory)
                            .help(record.hasTokenInMemory
                                  ? PGI18n.t("request_mcp_with_this_token")
                                  : PGI18n.t("token_not_in_memory_cannot_verify"))
                            .frame(width: 186, alignment: .leading)
                        }
                        .padding(.horizontal, 9)
                        .padding(.vertical, 6)
                        Rectangle().fill(PGTheme.border).frame(height: 1)
                    }
                }
                .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(PGTheme.card))
                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(PGTheme.border, lineWidth: 1))
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            }

            if let target = probeResultTarget, case .token = target, let probe = model.authProbe {
                probeResultPanel(probe)
            }
        }
        .pgCard(padding: 16)
        .animation(PGMotion.standard, value: model.authProbe != nil)
        .animation(PGMotion.fade, value: model.authProbe?.isOK)
    }

    // MARK: - Tools & limits

    /// 限额与工具 schema 卡片：可调限额（写入 config.json 并重建运行时）与内部固定限制、工具 surface schema 说明。
    private var limitsCard: some View {
        let limits = model.limits
        return VStack(alignment: .leading, spacing: 10) {
            Text(PGI18n.t("mcp_tool_surface_fixed_limits"))
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(PGTheme.ink)
            Text(
                PGI18n.t("serverinfo_is_fixed_to_name_polygate_version_only_mc")
                    .replacingOccurrences(of: "{version}", with: AppVersion.currentVersionString)
            )
                .font(.system(size: 11))
                .foregroundStyle(PGTheme.muted)

            schemaDisclosure(
                open: $schemaListOpen,
                summary: PGI18n.t("polygate_list_agents_bypasses_chain_and_concurrency_slots"),
                body: """
                \(MCPToolContracts.listAgentsInputSchemaJSON)

                // 返回 enabled 且 id != 调用者自身 id 的 Agent（外部调用者不排除任何 Agent）
                // 唯一 text block 为按 name、id 排序的 [{"id","name","model","models"}] 数组；空列表为 []
                """
            )
            schemaDisclosure(
                open: $schemaCallOpen,
                summary: PGI18n.t("polygate_call_agent_enters_the_full_precheck_chain"),
                body: """
                \(MCPToolContracts.callAgentInputSchemaJSON)

                // schema 校验失败（缺字段、多余字段、prompt 为空）→ JSON-RPC -32602
                // 业务失败 → CallToolResult(isError: true)，文本 "<CODE>: <可读消息>"
                // 无文本输出成功 → "(no text output; stopReason: <stopReason>)"
                """
            )

            Rectangle().fill(PGTheme.border).frame(height: 1)
            Text(PGI18n.t("gateway_limits_configurable"))
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(PGTheme.softCaption)
            Text(PGI18n.t("gateway_limits_scope_note"))
                .font(.system(size: 11))
                .foregroundStyle(PGTheme.muted)
                .fixedSize(horizontal: false, vertical: true)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 220), spacing: 8)], spacing: 8) {
                limitInputCell(
                    "maxConcurrent",
                    text: $model.limitsDraft.maxConcurrent,
                    desc: PGI18n.t("global_active_limit_excess_immediately_returns_busy")
                )
                limitInputCell(
                    "maxDepth",
                    text: $model.limitsDraft.maxDepth,
                    desc: PGI18n.t("path_count_limit_external_root_call_has_depth_1")
                )
                limitInputCell(
                    "invocationTimeout",
                    text: $model.limitsDraft.invocationTimeout,
                    desc: PGI18n.t("invocation_idle_timeout_failed_timeout"),
                    suffix: PGI18n.pick("秒", "s")
                )
                limitInputCell(
                    "permissionTimeout",
                    text: $model.limitsDraft.permissionTimeout,
                    desc: PGI18n.t("permission_timeout_treated_as_cancelled"),
                    suffix: PGI18n.pick("秒", "s")
                )
                limitInputCell(
                    "maxPromptBytes",
                    text: $model.limitsDraft.maxPromptBytes,
                    desc: PGI18n.t("prompt_utf_8_limit_excess_prompt_too_large"),
                    suffix: "B"
                )
                limitInputCell(
                    "maxOutputCharacters",
                    text: $model.limitsDraft.maxOutputCharacters,
                    desc: PGI18n.t("output_is_truncated_with_a_fixed_marker_appended")
                )
            }
            Text(PGI18n.t("gateway_limits_ranges_hint"))
                .font(.system(size: 10.5))
                .foregroundStyle(PGTheme.faint)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 9) {
                Button(PGI18n.t("save_limits_and_apply")) {
                    Task { await model.saveGatewayLimits() }
                }
                .buttonStyle(PGPrimaryButtonStyle())
                .disabled(model.activeInvocationCount > 0 || model.isApplyingLimits || model.fatalBanner != nil)
                if model.isApplyingLimits {
                    ProgressView().controlSize(.small)
                    Text(PGI18n.t("saving"))
                        .font(.system(size: 11))
                        .foregroundStyle(PGTheme.muted)
                }
                Spacer(minLength: 0)
            }
            Text(model.activeInvocationCount > 0
                 ? PGI18n.t("gateway_limits_active_calls_block")
                 : PGI18n.t("gateway_limits_save_hint"))
                .font(.system(size: 11))
                .foregroundStyle(PGTheme.muted)
                .fixedSize(horizontal: false, vertical: true)

            Rectangle().fill(PGTheme.border).frame(height: 1)
            Text(PGI18n.t("gateway_limits_internal_fixed"))
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(PGTheme.softCaption)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 200), spacing: 8)], spacing: 8) {
                limitCell("eventHistoryLimit", "\(limits.eventHistoryLimit)", PGI18n.t("recent_events_retained_by_eventbus"))
                limitCell("finishedRootLimit", "\(limits.finishedRootLimit)", PGI18n.t("max_terminal_root_call_trees_retained"))
                limitCell(PGI18n.t("single_line_stdout"), formatBytes(limits.maxLineBytes), PGI18n.t("exceeding_it_triggers_protocol_error_and_kills_the_process"))
                limitCell(PGI18n.t("stderr_buffer"), formatBytes(limits.stderrRingBytes), PGI18n.t("on_failure_only_the_last_2_000_characters_are_shown"))
                limitCell(
                    PGI18n.t("cancel_teardown"),
                    "\(GatewayTeardown.cancelWaitSeconds)s→\(GatewayTeardown.stdinCloseWaitSeconds)s→\(GatewayTeardown.terminateWaitSeconds)s",
                    PGI18n.t("cancel_wait_stdin_close_sigterm_sigkill")
                )
                limitCell(
                    PGI18n.t("app_exit_teardown"),
                    "\(GatewayTeardown.appShutdownSeconds) s",
                    PGI18n.t("close_all_active_calls_in_parallel_then_force_kill_the_res")
                )
            }
        }
        .pgCard(padding: 16)
    }

    /// 可展开的工具 schema 说明：展开后显示只读代码块，复制内容时弹出提示。
    /// - Parameters:
    ///   - open: 控制展开状态的绑定。
    ///   - summary: 折叠时显示的一行摘要。
    ///   - body: 展开后显示的原始文本。
    private func schemaDisclosure(open: Binding<Bool>, summary: String, body: String) -> some View {
        DisclosureGroup(isExpanded: open) {
            PGCodeBlock(text: body, maxHeight: 220, light: true, onCopy: { _ in
                copy(body, label: PGI18n.t("tool_schema"))
            })
            .padding(.top, 7)
            .transition(.opacity.combined(with: .move(edge: .top)))
        } label: {
            Text(summary)
                .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                .foregroundStyle(PGTheme.softCaption)
        }
        .padding(11)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(PGTheme.metaBackground))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(PGTheme.border, lineWidth: 1))
        .animation(PGMotion.standard, value: open.wrappedValue)
    }

    private func limitCell(_ name: String, _ value: String, _ desc: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text(name)
                    .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                    .foregroundStyle(PGTheme.muted)
                Spacer(minLength: 4)
                Text(value)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(PGTheme.ink)
            }
            Text(desc)
                .font(.system(size: 10))
                .foregroundStyle(PGTheme.faint)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(PGTheme.metaBackground))
        .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(PGTheme.border, lineWidth: 1))
    }

    /// 可调限额输入单元格：标签 + 数字输入框（可选单位）+ 说明。
    private func limitInputCell(_ name: String, text: Binding<String>, desc: String, suffix: String? = nil) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Text(name)
                    .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                    .foregroundStyle(PGTheme.muted)
                Spacer(minLength: 4)
                HStack(spacing: 4) {
                    TextField(name, text: text)
                        .textFieldStyle(.plain)
                        .font(.system(size: 12, design: .monospaced))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .frame(width: 100)
                        .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(PGTheme.metaBackground))
                        .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(PGTheme.border, lineWidth: 1))
                        .onChange(of: text.wrappedValue) { _, newValue in
                            let digits = String(newValue.filter { character in
                                character.unicodeScalars.count == 1 && character.unicodeScalars.allSatisfy {
                                    $0.value >= 48 && $0.value <= 57
                                }
                            })
                            if digits != newValue { text.wrappedValue = digits }
                        }
                    if let suffix {
                        Text(suffix)
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(PGTheme.muted)
                    }
                }
            }
            Text(desc)
                .font(.system(size: 10))
                .foregroundStyle(PGTheme.faint)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(PGTheme.metaBackground))
        .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(PGTheme.border, lineWidth: 1))
    }

    /// 把字节上限格式化为 KiB / MiB，用于限额卡片展示。
    private func formatBytes(_ bytes: Int) -> String {
        if bytes >= 1024 * 1024, bytes % (1024 * 1024) == 0 {
            return "\(bytes / (1024 * 1024)) MiB"
        }
        if bytes >= 1024, bytes % 1024 == 0 {
            return "\(bytes / 1024) KiB"
        }
        return "\(bytes) B"
    }

    // MARK: - Data directory & files

    /// 数据目录卡片：展示数据目录路径，并并排预览 `config.json`（可在令牌隐藏时脱敏）与 `agents.json`。
    private var dataCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(PGI18n.t("data_directory_files"))
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(PGTheme.ink)
            HStack(spacing: 9) {
                Text(PGI18n.t("data_directory"))
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(PGTheme.softCaption)
                    .frame(width: 96, alignment: .leading)
                Text(model.dataDirectoryPath)
                    .font(.system(size: 11.5, design: .monospaced))
                    .foregroundStyle(PGTheme.ink)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
                Spacer(minLength: 6)
                Button(PGI18n.t("copy")) {
                    copy(model.dataDirectoryPath, label: PGI18n.t("data_directory"))
                }
                .buttonStyle(PGSoftButtonStyle(compact: true))
            }
            Text(PGI18n.t("directory_permissions_0700_config_json_and_agents_json_0600"))
                .font(.system(size: 11))
                .foregroundStyle(PGTheme.faint)
                .fixedSize(horizontal: false, vertical: true)

            HStack(alignment: .top, spacing: 12) {
                filePreview(
                    title: "config.json",
                    content: model.revealIngressToken ? model.configJSONPreview : model.maskedConfigJSONPreview,
                    copyContent: model.configJSONPreview
                )
                filePreview(title: "agents.json", content: model.agentsJSONPreview, copyContent: model.agentsJSONPreview)
            }
        }
        .pgCard(padding: 16)
    }

    // MARK: - 外观与语言

    /// 外观与语言偏好卡片：通过分段按钮即时应用主题与界面语言。
    private var preferencesCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(PGI18n.t("appearance_language"))
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(PGTheme.ink)
            Text(PGI18n.t("choose_the_interface_theme_and_display_language_preference"))
                .font(.system(size: 11))
                .foregroundStyle(PGTheme.faint)
                .fixedSize(horizontal: false, vertical: true)

            prefRow(title: PGI18n.t("theme"), copy: PGI18n.t("automatically_follows_the_macos_light_dark_appearance")) {
                HStack(spacing: 2) {
                    ForEach(PGAppearance.allCases) { mode in
                        prefSegment(mode.label, isActive: model.appearance == mode) {
                            model.applyAppearance(mode)
                        }
                    }
                }
                .padding(2)
                .background(
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .fill(PGTheme.neutralSoft)
                )
                .animation(PGMotion.quick, value: model.appearance)
                .accessibilityElement(children: .contain)
                .accessibilityLabel(PGI18n.t("theme"))
            }

            Rectangle()
                .fill(PGTheme.border)
                .frame(height: 1)

            prefRow(title: PGI18n.t("language"), copy: PGI18n.t("interface_copy_switches_instantly_resource_names_and_demo")) {
                HStack(spacing: 2) {
                    ForEach(PGLanguage.allCases) { lang in
                        prefSegment(lang.label, isActive: model.language == lang) {
                            model.applyLanguage(lang)
                        }
                    }
                }
                .padding(2)
                .background(
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .fill(PGTheme.neutralSoft)
                )
                .animation(PGMotion.quick, value: model.language)
                .accessibilityElement(children: .contain)
                .accessibilityLabel(PGI18n.t("language"))
            }
        }
        .pgCard(padding: 16)
    }

    // MARK: - 托管 Bun 运行时

    /// 托管运行时状态卡片：组合根注入托管运行时服务后展示。
    @ViewBuilder
    private var runtimeCard: some View {
        if let controller = model.runtimeController {
            RuntimeStatusCard(controller: controller)
        }
    }

    // MARK: - 应用更新

    /// 应用更新卡片：当前版本、自动更新开关、状态文本与手动检查按钮。
    private var updateCard: some View {
        let controller = model.updateController
        return VStack(alignment: .leading, spacing: 12) {
            Text(PGI18n.t("update_card_title"))
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(PGTheme.ink)

            HStack(alignment: .center, spacing: 16) {
                Text(PGI18n.t("update_current_version"))
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(PGTheme.ink)
                Spacer(minLength: 12)
                Text(controller.currentVersionText)
                    .font(.system(size: 12, weight: .medium, design: .monospaced))
                    .foregroundStyle(PGTheme.ink)
                    .textSelection(.enabled)
            }

            prefRow(
                title: PGI18n.t("update_auto_title"),
                copy: PGI18n.t("update_auto_description")
            ) {
                Toggle(
                    PGI18n.t("update_auto_title"),
                    isOn: Binding(
                        get: { controller.isAutoUpdateEnabled },
                        set: { controller.setAutomaticUpdatesEnabled($0) }
                    )
                )
                .labelsHidden()
                .toggleStyle(.switch)
                .accessibilityLabel(PGI18n.t("update_auto_title"))
                .disabled(!controller.canToggleAutoUpdate)
            }

            Rectangle()
                .fill(PGTheme.border)
                .frame(height: 1)

            HStack(alignment: .center, spacing: 12) {
                if controller.isWorking {
                    ProgressView()
                        .controlSize(.small)
                }
                Text(controller.statusText)
                    .font(.system(size: 11))
                    .foregroundStyle(PGTheme.muted)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 12)
                Button(PGI18n.t("update_check_button")) {
                    Task { await controller.checkForUpdates() }
                }
                .buttonStyle(PGSoftButtonStyle(compact: true))
                .disabled(!controller.canCheckForUpdates)
            }
        }
        .pgCard(padding: 16)
    }

    /// 偏好设置行：左侧展示标题与说明，右侧由 `control` 闭包提供交互控件。
    private func prefRow<Content: View>(
        title: String,
        copy: String,
        @ViewBuilder control: () -> Content
    ) -> some View {
        HStack(alignment: .center, spacing: 16) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(PGTheme.ink)
                Text(copy)
                    .font(.system(size: 11))
                    .foregroundStyle(PGTheme.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            control()
        }
    }

    /// 分段选择按钮；激活项高亮并附带 `.isSelected` 无障碍特征。
    private func prefSegment(_ label: String, isActive: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(label)
                .font(.system(size: 12, weight: isActive ? .semibold : .medium))
                .foregroundStyle(isActive ? PGTheme.ink : PGTheme.muted)
                .padding(.horizontal, 12)
                .frame(minWidth: 62, minHeight: 24)
                .background {
                    if isActive {
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .fill(PGTheme.cardRaised)
                            .shadow(color: Color.black.opacity(0.14), radius: 1, x: 0, y: 1)
                    }
                }
                .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isActive ? [.isSelected] : [])
    }

    /// 文件预览块：`content` 用于展示（可脱敏），`copyContent` 始终是复制到剪贴板的完整内容。
    private func filePreview(title: String, content: String, copyContent: String) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text(title)
                    .font(.system(size: 11, weight: .bold, design: .monospaced))
                    .foregroundStyle(PGTheme.softCaption)
                Spacer()
                Button(PGI18n.t("copy")) {
                    copy(copyContent, label: title)
                }
                .buttonStyle(PGSoftButtonStyle(compact: true))
            }
            PGCodeBlock(text: content, maxHeight: 240, light: true, onCopy: { _ in
                copy(copyContent, label: title)
            })
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// 认证探测结果面板：展示状态码、响应体与补充说明，供端点卡片与令牌库卡片共用。
    private func probeResultPanel(_ probe: AuthProbeResult) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Image(systemName: probe.isOK ? "checkmark.circle.fill" : "xmark.octagon.fill")
                    .foregroundStyle(probe.isOK ? PGTheme.success : PGTheme.danger)
                Text(probe.statusCode.map { "HTTP/1.1 \($0) \(HTTPURLResponse.localizedString(forStatusCode: $0).localizedCapitalized)" } ?? PGI18n.t("request_failed"))
                    .font(.system(size: 11, weight: .bold, design: .monospaced))
                    .foregroundStyle(probe.isOK ? PGTheme.success : PGTheme.danger)
            }
            Text(PGI18n.t(probe.body))
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(PGTheme.softCaption)
                .lineLimit(3)
                .textSelection(.enabled)
            Text(PGI18n.t(probe.note))
                .font(.system(size: 11))
                .foregroundStyle(PGTheme.muted)
        }
        .padding(11)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(probe.isOK ? PGTheme.successSoft.opacity(0.65) : PGTheme.dangerSoft.opacity(0.6))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder((probe.isOK ? PGTheme.success : PGTheme.danger).opacity(0.28), lineWidth: 1)
        )
        .transition(.opacity.combined(with: .move(edge: .top)))
    }

    /// 将文本写入系统剪贴板，并按写入结果弹出成功或失败 Toast。
    private func copy(_ text: String, label: String) {
        if copyToPasteboard(text) {
            model.showToast(PGI18n.t("已复制 \(label)"), kind: .success)
        } else {
            model.showToast(PGI18n.pick("复制失败：\(label)", "Failed to copy: \(label)"), kind: .error)
        }
    }
}

/// 仅观察并渲染运行中调用计数的子视图，避免调用事件刷新整个设置页。
private struct ActiveInvocationCountLabel: View {
    let model: AppModel

    var body: some View {
        Text(PGI18n.t("\(model.activeInvocationCount) 个运行中"))
            .font(.system(size: 11.5))
            .foregroundStyle(PGTheme.muted)
    }
}
