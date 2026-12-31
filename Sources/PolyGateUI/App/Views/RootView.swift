import AppKit
import PolyGateCore
import PolyGateDomain
import SwiftUI

/// 主窗口根视图：毛玻璃侧栏 + 顶栏 + 页面内容 + 聚焦窗口/Toast 覆盖层。
public struct RootView: View {
    @Bindable private var model: AppModel
    @State private var hoveredPage: SidebarPage?
    @State private var toggleHovered = false
    @AppStorage("polygate-sidebar-collapsed") private var sidebarCollapsed = false

    /// 使用共享应用模型创建根视图；模型负责页面选择、横幅、Toast 与调用草稿等全局状态。
    public init(model: AppModel) {
        self.model = model
    }

    public var body: some View {
        ZStack {
            // 整窗毛玻璃底：侧栏与标题栏区域透出桌面模糊。
            PGVisualEffect(material: .underWindowBackground, blending: .behindWindow)
                .ignoresSafeArea()

            VStack(spacing: 0) {
                banners
                    .padding(.top, hasVisibleBanner ? 46 : 0)
                HStack(spacing: 0) {
                    sidebar
                    VStack(spacing: 0) {
                        topBar
                        TopStatusBar(model: model)
                        content
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    }
                    .background(PGTheme.canvas)
                }
            }

            if let focusID = model.focusInvocationID,
               model.snapshots[focusID] != nil {
                focusOverlay(focusID)
            }

            if let toast = model.toast {
                VStack {
                    Spacer()
                    HStack {
                        Spacer()
                        PGToastView(toast: toast)
                            .padding(20)
                            .transition(.move(edge: .bottom).combined(with: .opacity))
                    }
                }
                .animation(PGMotion.bouncy, value: toast.id)
                .allowsHitTesting(false)
                .zIndex(3)
            }
        }
        .ignoresSafeArea()
        .frame(minWidth: 1040, minHeight: 680, alignment: .topLeading)
        .animation(PGMotion.standard, value: model.selectedPage)
        .animation(PGMotion.standard, value: sidebarCollapsed)
        .animation(PGMotion.panel, value: model.focusInvocationID)
        .sheet(item: $model.invokeDraft) { draft in
            InvokeSheet(model: model, initial: draft)
        }
    }

    // MARK: - 横幅

    /// 顶部横幅栈：按优先级依次显示文件损坏（可恢复备份重置）、端口占用（跳转设置）与操作错误横幅。
    @ViewBuilder
    private var banners: some View {
        VStack(spacing: 0) {
            if let banner = model.fatalBanner {
                PGInlineBanner(
                    title: PGI18n.t("文件损坏：\(banner.fileName)"),
                    message: banner.message,
                    tone: .danger,
                    actionTitle: banner.canRecover ? PGI18n.t("restore_defaults_backup_reset") : nil,
                    action: banner.canRecover ? {
                        Task { await model.recoverFromCorruption() }
                    } : nil
                )
                .transition(.move(edge: .top).combined(with: .opacity))
            }
            if let portMessage = model.portInUseMessage {
                PGInlineBanner(
                    title: PGI18n.t("gateway_failed_to_start"),
                    message: PGI18n.t("\(portMessage)，请修改端口后重新保存并启动。"),
                    tone: .danger,
                    actionTitle: PGI18n.t("open_settings"),
                    action: { model.selectedPage = .settings }
                )
                .transition(.move(edge: .top).combined(with: .opacity))
            }
            if let error = model.errorBanner {
                PGInlineBanner(
                    title: PGI18n.t("operation_failed"),
                    message: error,
                    tone: .warning,
                    dismiss: { model.errorBanner = nil }
                )
                .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .animation(PGMotion.panel, value: model.errorBanner)
        .animation(PGMotion.panel, value: model.portInUseMessage)
        .animation(PGMotion.panel, value: model.fatalBanner != nil)
    }

    /// 是否有任意顶部横幅显示；横幅出现时由横幅自身预留标题栏高度，避免被交通灯遮挡。
    private var hasVisibleBanner: Bool {
        model.fatalBanner != nil || model.portInUseMessage != nil || model.errorBanner != nil
    }

    // MARK: - 侧栏（毛玻璃）

    /// 毛玻璃侧栏容器；宽度与内容随持久化的 `sidebarCollapsed` 在 64pt 图标模式与 226pt 完整模式间切换。
    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            Group {
                if sidebarCollapsed {
                    collapsedBrand
                } else {
                    brand
                }
            }
            .padding(.horizontal, sidebarCollapsed ? 10 : 16)
            .padding(.top, hasVisibleBanner ? 0 : 46)

            nav
                .padding(.horizontal, sidebarCollapsed ? 12 : 10)
                .padding(.top, 20)

            Spacer(minLength: 12)

            if sidebarCollapsed {
                collapsedFooter
                    .frame(maxWidth: .infinity)
                    .padding(.bottom, 12)
            } else {
                tokenCard
                    .padding(.horizontal, 12)

                footer
                    .padding(.horizontal, 16)
                    .padding(.top, 10)
                    .padding(.bottom, 12)
            }
        }
        .frame(width: sidebarCollapsed ? 64 : 226, alignment: .topLeading)
        .frame(maxHeight: .infinity, alignment: .top)
        .background(
            PGVisualEffect(material: .sidebar, blending: .behindWindow)
                .ignoresSafeArea()
        )
        .overlay(alignment: .trailing) {
            Rectangle()
                .fill(PGTheme.sidebarBorder)
                .frame(width: 1)
                .ignoresSafeArea()
        }
    }

    private var brandLogo: some View {
        RoundedRectangle(cornerRadius: 7.5, style: .continuous)
            .fill(PGTheme.brandGradient)
            .frame(width: 30, height: 30)
            .overlay(
                Image(systemName: "point.3.connected.trianglepath.dotted")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(Color.white)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 7.5, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.22), lineWidth: 0.8)
            )
            .shadow(color: PGTheme.accent.opacity(0.30), radius: 6, x: 0, y: 2)
    }

    private var brand: some View {
        HStack(spacing: 10) {
            brandLogo
            VStack(alignment: .leading, spacing: 1) {
                Text("PolyGate")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(PGTheme.sidebarText)
                Text(PGI18n.t("local_agent_gateway"))
                    .font(.system(size: 11))
                    .foregroundStyle(PGTheme.sidebarMuted)
            }
            Spacer(minLength: 0)
        }
    }

    private var collapsedBrand: some View {
        brandLogo
            .frame(maxWidth: .infinity)
    }

    /// 侧栏折叠/展开按钮，切换结果写入 `@AppStorage` 并在下次启动时保持。
    private var sidebarToggle: some View {
        let label = PGI18n.t(sidebarCollapsed ? "expand_sidebar" : "collapse_sidebar")
        return Button {
            withAnimation(PGMotion.standard) {
                sidebarCollapsed.toggle()
            }
        } label: {
            Image(systemName: "sidebar.left")
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(toggleHovered ? PGTheme.sidebarText : PGTheme.sidebarMuted)
                .frame(width: 24, height: 24)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(PGTheme.neutralSoft.opacity(toggleHovered ? 1 : 0))
                )
                .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
        .buttonStyle(.plain)
        .help(label)
        .accessibilityLabel(label)
        .onHover { inside in
            withAnimation(PGMotion.quick) { toggleHovered = inside }
        }
    }

    private var nav: some View {
        VStack(alignment: .leading, spacing: 2) {
            if sidebarCollapsed {
                sidebarButton(.pipeline)
                sidebarButton(.library)
                Rectangle()
                    .fill(PGTheme.sidebarBorder)
                    .frame(width: 26, height: 1)
                    .padding(.vertical, 6)
                    .frame(maxWidth: .infinity)
                sidebarButton(.agents)
                sidebarButton(.settings)
            } else {
                sectionLabel(PGI18n.t("workspace"))
                sidebarButton(.pipeline)
                sidebarButton(.library)
                sectionLabel(PGI18n.t("manage"))
                    .padding(.top, 14)
                sidebarButton(.agents)
                sidebarButton(.settings)
            }
        }
    }

    private func sectionLabel(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 11, weight: .semibold))
            .tracking(0.3)
            .foregroundStyle(PGTheme.sidebarMuted)
            .padding(.horizontal, 10)
            .padding(.top, 4)
            .padding(.bottom, 3)
    }

    private func sidebarButton(_ page: SidebarPage) -> some View {
        let isSelected = model.selectedPage == page
        let isHovered = hoveredPage == page
        return Button {
            withAnimation(PGMotion.standard) {
                model.selectedPage = page
            }
        } label: {
            Group {
                if sidebarCollapsed {
                    Image(systemName: page.systemImage)
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(isSelected ? Color.white : (isHovered ? PGTheme.sidebarText : PGTheme.muted))
                        .frame(width: 40, height: 32)
                        .background { sidebarButtonBackground(isSelected: isSelected, isHovered: isHovered) }
                        .overlay(alignment: .topTrailing) {
                            collapsedBadge(for: page, isSelected: isSelected)
                                .offset(x: 1, y: -2)
                        }
                        .contentShape(RoundedRectangle(cornerRadius: 7.5, style: .continuous))
                } else {
                    HStack(spacing: 9) {
                        Image(systemName: page.systemImage)
                            .font(.system(size: 13.5, weight: .medium))
                            .frame(width: 18)
                            .foregroundStyle(isSelected ? Color.white : PGTheme.muted)
                        Text(page.title)
                            .font(.system(size: 13, weight: isSelected ? .semibold : .medium))
                            .fixedSize(horizontal: true, vertical: false)
                        Spacer(minLength: 4)
                        trailingBadge(for: page, isSelected: isSelected)
                    }
                    .foregroundStyle(isSelected ? Color.white : PGTheme.sidebarText)
                    .padding(.horizontal, 10)
                    .frame(height: 32)
                    .background { sidebarButtonBackground(isSelected: isSelected, isHovered: isHovered) }
                    .contentShape(RoundedRectangle(cornerRadius: 7.5, style: .continuous))
                }
            }
        }
        .buttonStyle(.plain)
        .help(page.title)
        .accessibilityLabel(page.title)
        .onHover { inside in
            withAnimation(PGMotion.quick) {
                if inside {
                    hoveredPage = page
                } else if hoveredPage == page {
                    hoveredPage = nil
                }
            }
        }
    }

    @ViewBuilder
    private func sidebarButtonBackground(isSelected: Bool, isHovered: Bool) -> some View {
        if isSelected {
            RoundedRectangle(cornerRadius: 7.5, style: .continuous)
                .fill(PGTheme.accent)
                .shadow(color: PGTheme.accent.opacity(0.28), radius: 4, x: 0, y: 1.5)
        } else if isHovered {
            RoundedRectangle(cornerRadius: 7.5, style: .continuous)
                .fill(PGTheme.neutralSoft)
        }
    }

    /// 折叠侧栏的页内角标：流水线显示活动调用数、资源库/Agent 显示数量、设置页未运行时显示等待圆点。
    @ViewBuilder
    private func collapsedBadge(for page: SidebarPage, isSelected: Bool) -> some View {
        switch page {
        case .pipeline:
            if model.activeInvocationCount > 0 {
                Text("\(model.activeInvocationCount)")
                    .font(.system(size: 9, weight: .bold))
                    .monospacedDigit()
                    .foregroundStyle(isSelected ? PGTheme.accent : Color.white)
                    .padding(.horizontal, 3.5)
                    .frame(minWidth: 15, minHeight: 15)
                    .background(Capsule().fill(isSelected ? Color.white : PGTheme.accent))
                    .transition(.scale(scale: 0.6).combined(with: .opacity))
            }
        case .library:
            Text("\(model.libraryStore.catalog.count)")
                .font(.system(size: 9, weight: .semibold))
                .monospacedDigit()
                .foregroundStyle(isSelected ? Color.white : PGTheme.sidebarMuted)
                .padding(.horizontal, 3.5)
                .frame(minWidth: 15, minHeight: 15)
                .background(Capsule().fill(isSelected ? Color.white.opacity(0.22) : PGTheme.neutralSoft))
        case .agents:
            Text("\(model.agents.count)")
                .font(.system(size: 9, weight: .semibold))
                .monospacedDigit()
                .foregroundStyle(isSelected ? Color.white : PGTheme.sidebarMuted)
                .padding(.horizontal, 3.5)
                .frame(minWidth: 15, minHeight: 15)
                .background(Capsule().fill(isSelected ? Color.white.opacity(0.22) : PGTheme.neutralSoft))
        case .settings:
            if !model.isGatewayRunning {
                Circle()
                    .fill(isSelected ? Color.white : PGTheme.waiting)
                    .frame(width: 6, height: 6)
                    .transition(.scale.combined(with: .opacity))
            }
        }
    }

    private var collapsedFooter: some View {
        Group {
            if model.isGatewayRunning {
                PGPulseDot(color: PGTheme.success, size: 5)
            } else {
                Circle()
                    .fill(PGTheme.sidebarMuted.opacity(0.65))
                    .frame(width: 6, height: 6)
            }
        }
        .frame(width: 40, height: 24)
        .help(model.isGatewayRunning
            ? "MCP Streamable HTTP · " + PGI18n.t("running_2")
            : "MCP Streamable HTTP · " + PGI18n.t("offline_interactive"))
    }

    /// 展开侧栏的行尾角标，与折叠模式共享同一套数据来源。
    @ViewBuilder
    private func trailingBadge(for page: SidebarPage, isSelected: Bool) -> some View {
        switch page {
        case .pipeline:
            if model.activeInvocationCount > 0 {
                Text("\(model.activeInvocationCount)")
                    .font(.system(size: 10.5, weight: .bold))
                    .monospacedDigit()
                    .foregroundStyle(isSelected ? PGTheme.accent : Color.white)
                    .frame(minWidth: 18, minHeight: 18)
                    .padding(.horizontal, 4)
                    .background(Capsule().fill(isSelected ? Color.white : PGTheme.accent))
                    .transition(.scale(scale: 0.6).combined(with: .opacity))
            }
        case .library:
            Text("\(model.libraryStore.catalog.count)")
                .font(.system(size: 11.5, weight: .medium))
                .monospacedDigit()
                .foregroundStyle(isSelected ? Color.white.opacity(0.85) : PGTheme.sidebarMuted)
        case .agents:
            Text("\(model.agents.count)")
                .font(.system(size: 11.5, weight: .medium))
                .monospacedDigit()
                .foregroundStyle(isSelected ? Color.white.opacity(0.85) : PGTheme.sidebarMuted)
        case .settings:
            if !model.isGatewayRunning {
                Circle()
                    .fill(isSelected ? Color.white : PGTheme.waiting)
                    .frame(width: 6, height: 6)
                    .transition(.scale.combined(with: .opacity))
            }
        }
    }

    /// 侧栏短时令牌卡片：展示当前有效令牌数，并在存在有效令牌时高亮强调。
    private var tokenCard: some View {
        let hot = model.activeTokenCount > 0
        return VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .firstTextBaseline) {
                Text(PGI18n.t("short_lived_tokens"))
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(PGTheme.sidebarMuted)
                Spacer()
                Text("\(model.activeTokenCount)")
                    .font(.system(size: 19, weight: .semibold))
                    .foregroundStyle(PGTheme.sidebarText)
                    .monospacedDigit()
                    .contentTransition(.numericText(value: Double(model.activeTokenCount)))
            }
            HStack(spacing: 6) {
                Circle()
                    .fill(hot ? PGTheme.success : PGTheme.faint.opacity(0.55))
                    .frame(width: 6, height: 6)
                Text(PGI18n.t("auto_revoked_on_termination_instant_401"))
                    .font(.system(size: 11))
                    .foregroundStyle(PGTheme.sidebarMuted)
                    .lineLimit(1)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(hot ? PGTheme.accent.opacity(0.10) : PGTheme.neutralSoft)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(hot ? PGTheme.accent.opacity(0.30) : PGTheme.border, lineWidth: 1)
        )
        .animation(PGMotion.standard, value: hot)
        .animation(PGMotion.standard, value: model.activeTokenCount)
    }

    private var footer: some View {
        HStack(spacing: 6) {
            if model.isGatewayRunning {
                PGPulseDot(color: PGTheme.success, size: 5)
            } else {
                Circle()
                    .fill(PGTheme.sidebarMuted.opacity(0.65))
                    .frame(width: 6, height: 6)
            }
            Text("MCP Streamable HTTP")
                .font(.system(size: 11))
                .foregroundStyle(PGTheme.sidebarMuted)
                .lineLimit(1)
            Spacer(minLength: 0)
            Text(PGI18n.t(model.isGatewayRunning ? "running_2" : "offline_interactive"))
                .font(.system(size: 10.5))
                .foregroundStyle(PGTheme.faint)
                .lineLimit(1)
        }
    }

    // MARK: - 顶栏

    /// 顶栏：状态药丸、可复制 MCP URL、待授权快捷入口、主题/语言菜单、并发徽标与网关启停按钮。
    private var topBar: some View {
        HStack(spacing: 8) {
            sidebarToggle

            GatewayStatusPill(model: model)

            Button {
                copyToPasteboard(model.mcpURLString)
                model.showToast(PGI18n.t("mcp_url_copied"), kind: .success)
            } label: {
                HStack(spacing: 5) {
                    Text(model.mcpURLString)
                        .font(.system(size: 11.5, design: .monospaced))
                        .lineLimit(1)
                    Image(systemName: "doc.on.doc")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(PGTheme.faint)
                }
                .foregroundStyle(PGTheme.softCaption)
                .padding(.horizontal, 9)
                .frame(height: 26)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(PGTheme.neutralSoft)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .strokeBorder(PGTheme.border, lineWidth: 1)
                )
            }
            .buttonStyle(.plain)
            .help(PGI18n.t("copy_mcp_url"))

            Spacer(minLength: 6)

            if model.pendingPermissionCount > 0 {
                Button {
                    if let request = model.pendingPermissions.first {
                        model.selectedPage = .pipeline
                        model.selectInvocation(request.invocationID)
                        model.inspectorTab = .session
                    }
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "shield.lefthalf.filled")
                            .font(.system(size: 10.5, weight: .semibold))
                        Text(PGI18n.t("\(model.pendingPermissionCount) 个待授权"))
                            .font(.system(size: 11.5, weight: .semibold))
                            .monospacedDigit()
                    }
                    .foregroundStyle(PGTheme.waiting)
                    .padding(.horizontal, 9)
                    .frame(height: 26)
                    .background(Capsule().fill(PGTheme.waitingSoft))
                    .overlay(Capsule().strokeBorder(PGTheme.waiting.opacity(0.30), lineWidth: 1))
                }
                .buttonStyle(.plain)
                .transition(.scale(scale: 0.85, anchor: .trailing).combined(with: .opacity))
            }

            HStack(spacing: 4) {
                ThemeMenuButton(model: model)
                LanguageMenuButton(model: model)
            }

            PGBadge(
                text: concurrencyBadgeText,
                tone: concurrencyTone,
                icon: "bolt.fill"
            )

            Text(PGI18n.t("\(model.runningCount) 个运行中"))
                .font(.system(size: 12))
                .foregroundStyle(PGTheme.muted)
                .monospacedDigit()
                .contentTransition(.numericText(value: Double(model.runningCount)))

            Button(model.gatewayToggleTitle) {
                Task { await model.toggleGateway() }
            }
            .buttonStyle(model.isGatewayRunning ? AnyButtonStyle(PGSoftButtonStyle(compact: true)) : AnyButtonStyle(PGPrimaryButtonStyle(compact: true)))
            .disabled(model.isStartingGateway || model.fatalBanner != nil)
            .animation(PGMotion.quick, value: model.isGatewayRunning)
        }
        .padding(.horizontal, 16)
        .frame(height: 52)
        .background(
            PGTheme.surface.opacity(0.86)
                .overlay(alignment: .bottom) {
                    Rectangle().fill(PGTheme.border).frame(height: 1)
                }
        )
        .animation(PGMotion.bouncy, value: model.pendingPermissionCount)
        .animation(PGMotion.standard, value: model.gatewayPillText)
        .animation(PGMotion.standard, value: model.activeInvocationCount)
        .animation(PGMotion.standard, value: model.runningCount)
    }

    /// 并发徽标文案：以本地化模板替换当前计数与上限，避免动态正则写死默认上限 16。
    private var concurrencyBadgeText: String {
        let template = PGI18n.t("并发 0/16")
        return template.replacingOccurrences(
            of: "0/16",
            with: "\(model.activeInvocationCount)/\(model.limits.maxConcurrent)"
        )
    }

    /// 并发徽标色调：达到上限为危险色，达到上限 75% 为警告色，否则为强调色。
    private var concurrencyTone: PGBadge.Tone {
        let active = model.activeInvocationCount
        let limit = model.limits.maxConcurrent
        if active >= limit { return .danger }
        if active * 4 >= limit * 3 { return .amber }
        return .accent
    }

    /// 当前页面内容；以 `selectedPage` 作为身份标识触发页面切换过渡。
    @ViewBuilder
    private var content: some View {
        Group {
            switch model.selectedPage {
            case .pipeline:
                PipelineScreen(model: model)
            case .library:
                LibraryScreen(store: model.libraryStore, agents: model.agents, actions: model.libraryActions)
            case .agents:
                AgentsScreen(model: model)
            case .settings:
                SettingsScreen(model: model)
            }
        }
        .id(model.selectedPage)
        .transition(.asymmetric(
            insertion: .opacity.combined(with: .offset(y: 6)),
            removal: .opacity
        ))
    }

    // MARK: - 聚焦窗口

    /// 聚焦态调用检查器覆盖层：背景遮罩点击关闭，检查器尺寸随窗口收缩且点击不会穿透到遮罩。
    private func focusOverlay(_ id: String) -> some View {
        GeometryReader { geo in
            let width = min(940, geo.size.width - 80)
            let height = min(700, geo.size.height - 72)
            ZStack {
                Color.black.opacity(0.42)
                    .ignoresSafeArea()
                    .onTapGesture { model.closeFocus() }
                    .transition(.opacity)
                InvocationInspector(model: model, invocationID: id, scope: .focus)
                    .id("focus-\(id)")
                    .frame(width: width, height: height)
                    .background(PGTheme.surface)
                    .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .strokeBorder(PGTheme.borderStrong, lineWidth: 1)
                    )
                    .shadow(color: Color.black.opacity(0.34), radius: 40, x: 0, y: 20)
                    .onTapGesture { }
                    .transition(.scale(scale: 0.97).combined(with: .opacity))
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .transition(.opacity)
        .zIndex(2)
    }
}
