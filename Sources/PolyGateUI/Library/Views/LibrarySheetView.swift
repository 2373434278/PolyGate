import SwiftUI
import PolyGateCore
import PolyGateDomain

/// 资源详情侧边表单浮层（对应原型 `#lib-sheet` / `renderSheet`）。
struct LibrarySheetView: View {
    /// 当前在浮层中展示的资源条目。
    let item: LibraryItem
    /// 资源库状态容器，读取安装 / 本机探测 / 源码构建状态。
    @Bindable var store: LibraryStore
    /// 当前 Agents 登记列表，用于判定 ACP 资源是否已接入。
    let agents: [AgentConfig]
    /// 由父层注入的动作回调（安装、卸载、复制、跳转、关闭等）。
    let actions: LibraryActions
    /// 是否禁用过渡动画。
    let reduceMotion: Bool

    /// 该资源是否已接入（ACP 看启用的登记、MCP 看接入清单、文档恒为 false）。
    private var installed: Bool {
        store.isInstalled(item, agents: agents)
    }

    /// 首个匹配的 Agents 登记（seed agent 优先），用于提示当前登记名。
    private var installedAgent: AgentConfig? {
        store.installedAgents(for: item, agents: agents).first
    }

    /// 本机探测结果；仅 ACP 资源且探测完成后非 nil。
    private var systemInstallation: SystemAgentInstallation? {
        store.systemInstallation(for: item)
    }

    var body: some View {
        ZStack(alignment: .trailing) {
            Color.black.opacity(0.38)
                .ignoresSafeArea()
                .contentShape(Rectangle())
                .onTapGesture { actions.closeSheet() }

            panel
                .frame(width: 460)
                .frame(maxHeight: .infinity)
        }
    }

    // MARK: 面板

    private var panel: some View {
        VStack(spacing: 0) {
            header
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    factsGrid
                    callouts
                    if item.sourceBuildSpec != nil {
                        sourceBuildSection
                    }
                    if !item.codeText.isEmpty || !item.codeTitle.isEmpty {
                        codeSection
                    }
                    linksSection
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 14)
                .padding(.bottom, 16)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .scrollIndicators(.automatic)
            footer
        }
        .background(PGTheme.canvas)
        .overlay(alignment: .leading) {
            Rectangle()
                .fill(PGTheme.border.opacity(0.9))
                .frame(width: 1)
        }
        .shadow(color: Color.black.opacity(0.30), radius: 30, x: -16, y: 0)
        .background(
            // 隐藏按钮承载 Esc 快捷键（取消动作 / cancelAction）。
            Button("", action: actions.closeSheet)
                .keyboardShortcut(.cancelAction)
                .opacity(0)
                .frame(width: 0, height: 0)
                .accessibilityHidden(true)
        )
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                LibraryKindBadge(kind: item.kind)
                if installed {
                    LibraryInstalledPill()
                } else if item.kind == .doc {
                    LibraryTagChip(text: PGI18n.t("no_install_needed"))
                }
                if item.kind == .acp {
                    LibrarySystemBadge(
                        installation: systemInstallation,
                        detecting: store.isDetectingSystemAgents
                    )
                    .fixedSize()
                }
                Spacer(minLength: 0)
                Button(action: actions.closeSheet) {
                    Image(systemName: "xmark")
                        .font(.system(size: 12, weight: .semibold))
                }
                .buttonStyle(PGIconButtonStyle())
                .help(PGI18n.t("close"))
                .accessibilityLabel(PGI18n.t("close_resource_details"))
            }

            HStack(alignment: .center, spacing: 12) {
                LibraryLogoTile(item: item, size: 52)
                VStack(alignment: .leading, spacing: 3) {
                    Text(PGI18n.t(item.name))
                        .font(.system(size: 19, weight: .bold))
                        .foregroundStyle(PGTheme.ink)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(PGI18n.t(item.author))
                        .font(.system(size: 11.5))
                        .foregroundStyle(PGTheme.muted)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }

            Text(PGI18n.t(item.summary))
                .font(.system(size: 12.5))
                .foregroundStyle(PGTheme.softCaption)
                .lineSpacing(3)
                .fixedSize(horizontal: false, vertical: true)

            PGFlowLayout(spacing: 5) {
                ForEach(Array(item.tags.enumerated()), id: \.offset) { _, tag in
                    LibraryTagChip(text: tag)
                }
            }
        }
        .padding(.horizontal, 18)
        .padding(.top, 14)
        .padding(.bottom, 16)
        .background(PGTheme.surface)
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(PGTheme.hairline)
                .frame(height: 1)
        }
    }

    // MARK: 事实 grid

    private var factsGrid: some View {
        LazyVGrid(columns: [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)], spacing: 8) {
            ForEach(item.facts) { fact in
                VStack(alignment: .leading, spacing: 3) {
                    Text(fact.label)
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(PGTheme.faint)
                    Text(PGI18n.t(fact.value))
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(PGTheme.ink.opacity(0.86))
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 10)
                .padding(.vertical, 9)
                .background(RoundedRectangle(cornerRadius: 11, style: .continuous).fill(PGTheme.surface))
                .overlay(
                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                        .strokeBorder(PGTheme.border, lineWidth: 1)
                )
            }
        }
    }

    // MARK: 提示横幅（对应原型 callout）

    @ViewBuilder
    private var callouts: some View {
        switch item.kind {
        case .doc:
            callout(
                icon: "info.circle",
                title: PGI18n.t("official_docs"),
                message: item.link == nil
                    ? PGI18n.pick(
                        "资料来自 \(item.publisher ?? item.author)。当前条目没有可用链接，无法打开原始页面；本应用不内嵌抓取正文。",
                        "Published by \(item.publisher ?? item.author). This entry has no available link, so the original page cannot be opened; the app does not embed or fetch its contents."
                    )
                    : PGI18n.pick(
                        "资料来自 \(item.publisher ?? item.author)。点击底部按钮会在新标签页打开原始页面；本应用不内嵌抓取正文。",
                        "Published by \(item.publisher ?? item.author). The footer button opens the original page in a new tab; the app does not embed or fetch its contents."
                    ),
                success: false
            )
        case .acp:
            if installed {
                let agentName = installedAgent?.name
                callout(
                    icon: "checkmark.circle.fill",
                    title: PGI18n.t("registered_in_local_agents"),
                    message: agentName.map {
                        PGI18n.pick(
                            PGI18n.t("当前登记为「\($0)」。安装动作只更新 Agents 登记表，不会自动启动子进程，首次调用前请准备对应账号或 API Key。"),
                            "Currently registered as “\($0)”. Installing only updates the Agents registry; it does not spawn the process. Prepare the account or API key before the first call."
                        )
                    } ?? PGI18n.t("this_resource_is_registered_in_local_agents_installing_onl"),
                    success: true
                )
            }
            if !installed {
                if item.sourceBuildSpec != nil {
                    sourceBuildCallout
                } else {
                    systemInstallationCallout
                }
            }
        case .mcp:
            if installed {
                callout(
                    icon: "checkmark.circle.fill",
                    title: PGI18n.t("connected_to_local_gateway"),
                    message: PGI18n.t("mcp_services_currently_connected_to_the_local_gateway_remo"),
                    success: true
                )
            }
        }
    }

    @ViewBuilder
    private var systemInstallationCallout: some View {
        if !installed, let installation = systemInstallation {
            switch installation.status {
            case .installed:
                if let path = installation.adapter?.path {
                    callout(
                        icon: "checkmark.circle.fill",
                        title: PGI18n.t("system_installation_detected"),
                        message: PGI18n.pick(
                            "已在本机检测到可执行文件：\(path)。点击底部按钮即可登记到 Agents，之后可在 PolyGate 中发起调用。",
                            "Detected executable on this Mac: \(path). Use the footer button to register it in Agents, then invoke it from PolyGate."
                        ),
                        success: true
                    )
                }
            case .incomplete:
                let adapters = installation.adapterNames.joined(separator: " / ")
                let runtimes = installation.cliNames.joined(separator: " / ")
                callout(
                    icon: "exclamationmark.triangle.fill",
                    title: PGI18n.t("missing_runtime_component"),
                    message: PGI18n.pick(
                        "已检测到 ACP 适配器（\(adapters)），但缺少配套运行组件（\(runtimes)）。请按下方前置说明完成安装后，点击「同步索引」重新检测。",
                        "Found the ACP adapter (\(adapters)), but its runtime (\(runtimes)) is missing. Complete the prerequisite below, then click Sync Index to re-check."
                    ),
                    success: false
                )
            case .cliOnly:
                let path = installation.cli?.path ?? ""
                let adapters = installation.adapterNames.joined(separator: " / ")
                callout(
                    icon: "exclamationmark.triangle.fill",
                    title: PGI18n.t("only_cli_detected"),
                    message: PGI18n.pick(
                        "发现 CLI：\(path)。但未找到 ACP 适配器（\(adapters)）。请复制下方安装命令，在终端执行后点击「同步索引」重新检测。",
                        "Found the CLI at \(path), but the ACP adapter (\(adapters)) is missing. Copy the install command below, run it in Terminal, then click Sync Index to re-check."
                    ),
                    success: false
                )
            case .missing:
                let adapters = installation.adapterNames.joined(separator: " / ")
                callout(
                    icon: "info.circle",
                    title: PGI18n.t("system_installation_not_detected"),
                    message: PGI18n.pick(
                        "未在登录 shell PATH 或 PolyGate Agents 目录中找到 \(adapters)。请复制下方安装命令，在终端执行后点击「同步索引」重新检测。",
                        "No \(adapters) executable was found in the login shell PATH or the PolyGate Agents directory. Copy the install command below, run it in Terminal, then click Sync Index to re-check."
                    ),
                    success: false
                )
            }
        }
    }

    /// 源码构建进度 / 失败面板；仅构建中或失败时显示，空闲 / 完成不显示。
    @ViewBuilder
    private var sourceBuildSection: some View {
        if let phase = store.sourceBuildPhase(for: item), phase.isRunning || phase.failure != nil {
            SourceBuildPanel(phase: phase, reduceMotion: reduceMotion)
        }
    }

    /// 源码构建提示横幅：本机已装则提示可直接登记；构建中 / 失败时让位给进度面板；否则展示构建说明。
    @ViewBuilder
    private var sourceBuildCallout: some View {
        if systemInstallation?.isSystemInstalled == true {
            callout(
                icon: "checkmark.circle.fill",
                title: PGI18n.t("source_build_detected_title"),
                message: PGI18n.t("source_build_ready_hint"),
                success: true
            )
        } else if store.sourceBuildPhase(for: item)?.isRunning == true
                    || store.sourceBuildPhase(for: item)?.failure != nil {
            EmptyView()
        } else {
            callout(
                icon: "hammer.fill",
                title: PGI18n.t("source_build_title"),
                message: PGI18n.t("source_build_intro") + "\n" + PGI18n.t("source_build_requires_tools"),
                success: false
            )
        }
    }

    private func callout(icon: String, title: String, message: String, success: Bool) -> some View {
        HStack(alignment: .top, spacing: 9) {
            Image(systemName: icon)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(success ? PGTheme.success : PGTheme.accent)
                .padding(.top, 1)
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(success ? PGTheme.success : PGTheme.ink)
                Text(message)
                    .font(.system(size: 11.5))
                    .foregroundStyle(success ? PGTheme.ink.opacity(0.82) : PGTheme.muted)
                    .lineSpacing(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 11)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(success ? PGTheme.successSoft : PGTheme.surface)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(success ? PGTheme.success.opacity(0.32) : PGTheme.border, lineWidth: 1)
        )
    }

    // MARK: 代码井

    private var codeSection: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 8) {
                Text(item.codeTitle)
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(PGTheme.muted)
                Spacer(minLength: 0)
                Button {
                    actions.copy(item)
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "doc.on.doc")
                            .font(.system(size: 10, weight: .semibold))
                        Text(PGI18n.t("copy"))
                            .font(.system(size: 10.5, weight: .semibold))
                    }
                }
                .buttonStyle(PGSoftButtonStyle(compact: true))
                .help(item.kind == .mcp ? PGI18n.t("copy_mcp_config_2") : PGI18n.t("copy_install_command"))
            }

            PGCodeBlock(
                text: item.codeText,
                maxHeight: 280,
                light: false,
                language: item.kind == .mcp ? "json" : nil
            )
            .frame(maxWidth: .infinity, alignment: .leading)

            HStack(alignment: .top, spacing: 7) {
                Image(systemName: "info.circle")
                    .font(.system(size: 11.5))
                    .foregroundStyle(PGTheme.accent)
                    .padding(.top, 1)
                Text(PGI18n.t(item.note))
                    .font(.system(size: 11.5))
                    .foregroundStyle(PGTheme.muted)
                    .lineSpacing(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 12)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(PGTheme.surface))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(PGTheme.border, lineWidth: 1)
        )
    }

    // MARK: 来源与链接

    @ViewBuilder
    private var linksSection: some View {
        if !item.links.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                Text(PGI18n.t("source_links"))
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(PGTheme.muted)
                    .padding(.leading, 2)
                ForEach(item.links) { link in
                    Button {
                        actions.openLink(link.url)
                    } label: {
                        HStack(spacing: 9) {
                            ZStack {
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .fill(PGTheme.neutralSoft)
                                Image(systemName: "arrow.up.right.square")
                                    .font(.system(size: 12, weight: .medium))
                                    .foregroundStyle(PGTheme.softCaption)
                            }
                            .frame(width: 28, height: 28)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(link.label)
                                    .font(.system(size: 12, weight: .semibold))
                                    .foregroundStyle(PGTheme.ink)
                                    .lineLimit(1)
                                Text(link.subtitle)
                                    .font(.system(size: 10.5))
                                    .foregroundStyle(PGTheme.faint)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }
                            Spacer(minLength: 0)
                            Image(systemName: "arrow.up.right")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(PGTheme.faint)
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 7)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(PGI18n.t("open_in_browser") + " " + link.url)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 11)
            .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(PGTheme.surface))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(PGTheme.border, lineWidth: 1)
            )
        }
    }

    // MARK: 底部动作栏

    /// 源码构建资源的底部动作栏状态机：构建中禁用 → 失败可重试 → 本机已装可登记 → 探测中禁用 → 否则构建安装。
    @ViewBuilder
    private var sourceBuildFooterContent: some View {
        if store.sourceBuildPhase(for: item)?.isRunning == true {
            footerHint(PGI18n.t("source_build_running_footer"))
            Button {
            } label: {
                HStack(spacing: 5) {
                    ProgressView()
                        .controlSize(.small)
                        .scaleEffect(0.65)
                    Text(PGI18n.t("building_and_installing"))
                        .font(.system(size: 13, weight: .semibold))
                }
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(PGPrimaryButtonStyle())
            .disabled(true)
        } else if store.sourceBuildPhase(for: item)?.failure != nil {
            footerHint(PGI18n.t("source_build_failed_footer"))
            Button {
                actions.install(item)
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 11, weight: .semibold))
                    Text(PGI18n.t("rebuild_and_install"))
                        .font(.system(size: 13, weight: .semibold))
                }
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(PGPrimaryButtonStyle())
        } else if systemInstallation?.isSystemInstalled == true {
            footerHint(PGI18n.t("source_build_ready_footer"))
            Button {
                actions.install(item)
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "plus")
                        .font(.system(size: 11, weight: .semibold))
                    Text(PGI18n.t("register_in_agents_button"))
                        .font(.system(size: 13, weight: .semibold))
                }
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(PGPrimaryButtonStyle())
        } else if systemInstallation == nil && store.isDetectingSystemAgents {
            footerHint(PGI18n.t("checking_system_installation"))
            Button {
            } label: {
                HStack(spacing: 5) {
                    ProgressView()
                        .controlSize(.small)
                        .scaleEffect(0.65)
                    Text(PGI18n.t("detecting"))
                        .font(.system(size: 13, weight: .semibold))
                }
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(PGPrimaryButtonStyle())
            .disabled(true)
        } else {
            footerHint(PGI18n.t("source_build_idle_footer"))
            Button {
                actions.install(item)
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "hammer.fill")
                        .font(.system(size: 11, weight: .semibold))
                    Text(PGI18n.t("build_and_install"))
                        .font(.system(size: 13, weight: .semibold))
                }
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(PGPrimaryButtonStyle())
        }
    }

    private var footer: some View {
        HStack(spacing: 8) {
            switch item.kind {
            case .acp:
                if installed {
                    Button(PGI18n.t("remove")) {
                        actions.uninstall(item)
                    }
                    .buttonStyle(PGDangerButtonStyle())
                    Button {
                        actions.invoke(item)
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "paperplane.fill")
                                .font(.system(size: 11, weight: .semibold))
                            Text(PGI18n.t("new_call"))
                                .font(.system(size: 13, weight: .semibold))
                        }
                        .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(PGPrimaryButtonStyle())
                } else if item.sourceBuildSpec != nil {
                    sourceBuildFooterContent
                } else if systemInstallation?.isSystemInstalled == true {
                    footerHint(PGI18n.t("registers_in_agents_after_install_does_not_auto_start"))
                    Button {
                        actions.install(item)
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "plus")
                                .font(.system(size: 11, weight: .semibold))
                            Text(PGI18n.t("install_in_polygate"))
                                .font(.system(size: 13, weight: .semibold))
                        }
                        .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(PGPrimaryButtonStyle())
                } else if systemInstallation == nil && store.isDetectingSystemAgents {
                    footerHint(PGI18n.t("checking_system_installation"))
                    Button {
                    } label: {
                        HStack(spacing: 5) {
                            ProgressView()
                                .controlSize(.small)
                                .scaleEffect(0.65)
                            Text(PGI18n.t("detecting"))
                                .font(.system(size: 13, weight: .semibold))
                        }
                        .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(PGPrimaryButtonStyle())
                    .disabled(true)
                } else {
                    footerHint(PGI18n.t("copy_the_install_command_run_it_in_terminal_then_sync_the_index_to_recheck"))
                    Button {
                        actions.copy(item)
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "doc.on.doc")
                                .font(.system(size: 11, weight: .semibold))
                            Text(PGI18n.t("copy_install_command"))
                                .font(.system(size: 13, weight: .semibold))
                        }
                        .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(PGPrimaryButtonStyle())
                }
            case .mcp:
                if installed {
                    Button(PGI18n.t("remove")) {
                        actions.uninstall(item)
                    }
                    .buttonStyle(PGDangerButtonStyle())
                    Spacer(minLength: 0)
                    Button {
                        actions.closeSheet()
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "checkmark")
                                .font(.system(size: 11, weight: .semibold))
                            Text(PGI18n.t("done"))
                                .font(.system(size: 13, weight: .semibold))
                        }
                    }
                    .buttonStyle(PGPrimaryButtonStyle())
                } else {
                    footerHint(PGI18n.t("added_to_the_gateway_s_mcp_connection_list"))
                    Button {
                        actions.install(item)
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "plus")
                                .font(.system(size: 11, weight: .semibold))
                            Text(PGI18n.t("connect_mcp_service"))
                                .font(.system(size: 13, weight: .semibold))
                        }
                        .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(PGPrimaryButtonStyle())
                }
            case .doc:
                let link = item.link
                Button {
                    actions.copy(item)
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "doc.on.doc")
                            .font(.system(size: 11, weight: .semibold))
                        Text(PGI18n.t("copy_link"))
                            .font(.system(size: 13, weight: .semibold))
                    }
                }
                .buttonStyle(PGSoftButtonStyle())
                .disabled(link == nil)
                Button {
                    if let link {
                        actions.openLink(link)
                    }
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "arrow.up.right.square")
                            .font(.system(size: 11, weight: .semibold))
                        Text(PGI18n.t("open_official_docs"))
                            .font(.system(size: 13, weight: .semibold))
                    }
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(PGPrimaryButtonStyle())
                .disabled(link == nil)
                .modifier(OptionalHelpTooltip(
                    text: link == nil ? PGI18n.pick("该文档没有可用链接", "This document has no link") : nil
                ))
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
        .background(PGTheme.surface)
        .overlay(alignment: .top) {
            Rectangle()
                .fill(PGTheme.border)
                .frame(height: 1)
        }
    }

    /// 仅在提示文本非空时附加 `.help`，避免为可用控件渲染空白 tooltip。
    private struct OptionalHelpTooltip: ViewModifier {
        let text: String?

        func body(content: Content) -> some View {
            if let text, !text.isEmpty {
                content.help(text)
            } else {
                content
            }
        }
    }

    private func footerHint(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 11))
            .foregroundStyle(PGTheme.muted)
            .lineSpacing(2)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}
