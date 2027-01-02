import SwiftUI
import PolyGateCore
import PolyGateDomain

// MARK: - 资源卡片

/// 资源卡片：整卡点击打开详情，右下角按键根据类型 / 安装 / 构建状态切换为接入、复制命令或重试。
struct LibraryCardView: View {
    let item: LibraryItem
    let installed: Bool
    let systemInstallation: SystemAgentInstallation?
    let sourceBuildPhase: LibrarySourceBuildPhase?
    let isDetecting: Bool
    let onOpen: () -> Void
    let onInstall: () -> Void
    let onCopy: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovering = false

    var body: some View {
        ZStack(alignment: .topLeading) {
            content
        }
        .frame(maxWidth: .infinity, minHeight: 194, alignment: .topLeading)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(PGTheme.surface)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(hovering ? PGTheme.borderStrong : PGTheme.border, lineWidth: 1)
        )
        .shadow(color: Color.black.opacity(0.04), radius: 4, x: 0, y: 1)
        // 整卡点击（对应原型 .lib-card-overlay）：手势挂在卡片根视图上，内容里的操作按钮优先响应点击。
        .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .onTapGesture(perform: onOpen)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(PGI18n.pick("查看 \(item.name) 详情", "View \(item.name) details"))
        .accessibilityAddTraits(.isButton)
        .accessibilityAction(.default, onOpen)
        .onHover { hovering = $0 }
        .animation(reduceMotion ? nil : PGMotion.quick, value: hovering)
        .pgHoverLift(radius: 14, scale: 1.006, lift: 2)
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 10) {
                LibraryLogoTile(item: item, size: 38)
                VStack(alignment: .leading, spacing: 2) {
                    Text(PGI18n.t(item.name))
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(PGTheme.ink)
                        .lineLimit(1)
                    Text(PGI18n.t(item.cardAuthor))
                        .font(.system(size: 11))
                        .foregroundStyle(PGTheme.muted)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
                if item.kind == .acp {
                    LibrarySystemBadge(installation: systemInstallation, detecting: isDetecting)
                        .fixedSize()
                }
            }

            Text(PGI18n.t(item.summary))
                .font(.system(size: 12))
                .foregroundStyle(PGTheme.softCaption)
                .lineSpacing(2)
                .lineLimit(2, reservesSpace: true)
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 5) {
                LibraryKindBadge(kind: item.kind)
                ForEach(Array(item.tags.prefix(2).enumerated()), id: \.offset) { _, tag in
                    LibraryTagChip(text: tag)
                }
                Spacer(minLength: 0)
            }
            .lineLimit(1)

            if item.kind == .acp, let command = item.installCommand, !command.isEmpty {
                LibraryCommandStrip(command: command, onCopy: onCopy)
            }

            Spacer(minLength: 0)

            VStack(spacing: 0) {
                Rectangle()
                    .fill(PGTheme.hairline)
                    .frame(height: 1)
                HStack(spacing: 8) {
                    meta
                    Spacer(minLength: 0)
                    action
                }
                .padding(.top, 10)
            }
        }
        .padding(.horizontal, 14)
        .padding(.top, 14)
        .padding(.bottom, 12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    @ViewBuilder
    private var meta: some View {
        HStack(spacing: 4) {
            if !item.version.isEmpty {
                Text("v\(item.version)")
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(PGTheme.muted)
                if !item.metaTail.isEmpty {
                    dot
                    Text(PGI18n.t(item.metaTail))
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(PGTheme.muted)
                }
            } else {
                Text(PGI18n.t(item.metaLabel.isEmpty ? "official_docs" : item.metaLabel))
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(PGTheme.muted)
                if !item.metaTail.isEmpty {
                    dot
                    Text(PGI18n.t(item.metaTail))
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(PGTheme.muted)
                }
            }
        }
        .lineLimit(1)
    }

    private var dot: some View {
        Text("·")
            .font(.system(size: 10.5, weight: .medium))
            .foregroundStyle(PGTheme.faint)
    }

    private var sourceBuildActionIcon: String {
        if sourceBuildPhase?.failure != nil { return "arrow.clockwise" }
        return systemInstallation?.isSystemInstalled == true ? "plus" : "hammer.fill"
    }

    private var sourceBuildActionTitle: String {
        if sourceBuildPhase?.failure != nil { return PGI18n.t("retry_build") }
        return PGI18n.t(systemInstallation?.isSystemInstalled == true ? "connect" : "build_install_short")
    }

    private var sourceBuildActionHelp: String {
        if sourceBuildPhase?.failure != nil { return PGI18n.t("rebuild_and_install") }
        return PGI18n.t(
            systemInstallation?.isSystemInstalled == true
                ? "register_in_local_agents"
                : "source_build_idle_footer"
        )
    }

    @ViewBuilder
    private var action: some View {
        if item.kind == .doc {
            ZStack {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(hovering ? PGTheme.accent.opacity(0.12) : PGTheme.neutralSoft)
                Image(systemName: "arrow.right")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(hovering ? PGTheme.accent : PGTheme.muted)
            }
            .frame(width: 26, height: 26)
            .accessibilityHidden(true)
        } else if installed {
            LibraryInstalledPill()
        } else if item.kind == .acp {
            if systemInstallation == nil && isDetecting {
                LibraryDetectingBadge()
            } else if item.sourceBuildSpec != nil {
                if sourceBuildPhase?.isRunning == true {
                    LibraryBuildingBadge()
                } else {
                    Button(action: onInstall) {
                        HStack(spacing: 3) {
                            Image(systemName: sourceBuildActionIcon)
                                .font(.system(size: 9.5, weight: .semibold))
                            Text(sourceBuildActionTitle)
                        }
                    }
                    .buttonStyle(PGSoftButtonStyle(compact: true))
                    .help(sourceBuildActionHelp)
                }
            } else if systemInstallation?.isSystemInstalled == true {
                Button(action: onInstall) {
                    HStack(spacing: 3) {
                        Image(systemName: "plus")
                            .font(.system(size: 9.5, weight: .bold))
                        Text(PGI18n.t("connect"))
                    }
                }
                .buttonStyle(PGSoftButtonStyle(compact: true))
                .help(PGI18n.t("register_in_local_agents"))
            } else if item.installCommand?.isEmpty == false {
                // 仅在有安装命令时提供复制按钮，否则不展示该操作（复制动作为空时会静默返回）。
                Button(action: onCopy) {
                    HStack(spacing: 3) {
                        Image(systemName: "terminal")
                            .font(.system(size: 9.5, weight: .semibold))
                        Text(PGI18n.t("install_command"))
                    }
                }
                .buttonStyle(PGSoftButtonStyle(compact: true))
                .help(PGI18n.t("copy_install_command_then_run_in_terminal"))
            }
        } else {
            Button(action: onInstall) {
                HStack(spacing: 3) {
                    Image(systemName: "plus")
                        .font(.system(size: 9.5, weight: .bold))
                    Text(PGI18n.t("connect"))
                }
            }
            .buttonStyle(PGSoftButtonStyle(compact: true))
            .help(PGI18n.t("register_in_local_gateway"))
        }
    }
}
