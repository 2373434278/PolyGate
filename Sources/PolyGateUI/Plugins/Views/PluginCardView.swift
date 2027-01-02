import SwiftUI
import PolyGateCore
import PolyGateDomain

/// 插件市场卡片：展示插件摘要、状态、安装阶段与快捷操作。
struct PluginCardView: View {
    /// 运行时界面控制器。
    @Bindable var controller: PluginRuntimeController
    /// 插件清单。
    let manifest: PluginManifest
    /// 打开详情。
    let onOpen: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovering = false

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            VStack(alignment: .leading, spacing: 9) {
                header
                Text(manifest.summary)
                    .font(.system(size: 12))
                    .foregroundStyle(PGTheme.softCaption)
                    .lineSpacing(2)
                    .lineLimit(2, reservesSpace: true)
                    .fixedSize(horizontal: false, vertical: true)
                meta
                if let error = controller.pluginErrorText(for: manifest.id) {
                    Text(error)
                        .font(.system(size: 10.5))
                        .foregroundStyle(PGTheme.danger)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 0)
            Rectangle().fill(PGTheme.hairline).frame(height: 1)
            actions
        }
        .padding(14)
        .frame(maxWidth: .infinity, minHeight: 190, alignment: .topLeading)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(PGTheme.surface)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(hovering ? PGTheme.borderStrong : PGTheme.border, lineWidth: 1)
        )
        .shadow(color: Color.black.opacity(0.04), radius: 4, x: 0, y: 1)
        // 整卡可点击打开详情；内部操作按钮优先接收点击，不受手势影响。
        .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .onTapGesture(perform: onOpen)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(PGI18n.pick("查看 \(manifest.name) 详情", "View \(manifest.name) details"))
        .accessibilityAddTraits(.isButton)
        .accessibilityAction(.default, onOpen)
        .onHover { hovering = $0 }
        .animation(reduceMotion ? nil : PGMotion.quick, value: hovering)
    }

    private var header: some View {
        HStack(spacing: 10) {
            Image(systemName: "puzzlepiece.extension.fill")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(PGTheme.accent)
                .frame(width: 34, height: 34)
                .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(PGTheme.runningSoft))
            VStack(alignment: .leading, spacing: 2) {
                Text(manifest.name)
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(PGTheme.ink)
                    .lineLimit(1)
                Text(manifest.authors.joined(separator: " · "))
                    .font(.system(size: 11))
                    .foregroundStyle(PGTheme.muted)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
            PGBadge(text: sourceLabel, tone: manifest.source == .builtin ? .cyan : .violet)
        }
    }

    private var sourceLabel: String {
        manifest.source == .builtin ? PGI18n.source("plugin_source_builtin") : PGI18n.source("plugin_source_marketplace")
    }

    private var meta: some View {
        HStack(spacing: 6) {
            PGBadge(text: "v\(manifest.version)", tone: .gray)
            PGBadge(text: controller.pluginStatusText(for: manifest.id), tone: statusTone)
            if controller.isPluginWorking(manifest.id) {
                ProgressView().controlSize(.mini)
            }
            Spacer(minLength: 0)
        }
    }

    private var statusTone: PGBadge.Tone {
        switch controller.pluginStatus(for: manifest.id) {
        case .installed(_, let updateAvailable): return updateAvailable ? .amber : .success
        case .broken, .incompatible: return .danger
        case .installing, .updating, .uninstalling: return .accent
        case .notInstalled, .none: return .gray
        }
    }

    @ViewBuilder
    private var actions: some View {
        switch controller.pluginStatus(for: manifest.id) {
        case .installing, .updating, .uninstalling:
            HStack(spacing: 8) {
                if let stage = controller.pluginStageText(for: manifest.id) {
                    Text(stage)
                        .font(.system(size: 11))
                        .foregroundStyle(PGTheme.muted)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
                PluginActionButton(
                    title: PGI18n.source("runtime_cancel"),
                    isDisabled: !controller.canCancelPlugin(manifest.id)
                ) {
                    Task { await controller.cancelPlugin(manifest.id) }
                }
            }
        case .installed(_, let updateAvailable):
            HStack(spacing: 7) {
                if controller.canOpenPluginAgent(manifest.id) {
                    PluginActionButton(title: PGI18n.source("plugin_invoke")) {
                        controller.invokePluginAgent(manifest.id)
                    }
                } else {
                    PluginActionButton(
                        title: PGI18n.source("plugin_register_agent"),
                        isDisabled: !controller.canRegisterAgent
                    ) {
                        Task { await controller.registerAgent(for: manifest) }
                    }
                }
                Spacer(minLength: 0)
                if updateAvailable {
                    PluginActionButton(
                        title: PGI18n.source("plugin_update"),
                        role: .primary,
                        isDisabled: !controller.canUpdatePlugin(manifest.id)
                    ) {
                        Task { await controller.updatePlugin(manifest) }
                    }
                }
                PluginActionButton(
                    title: PGI18n.source("plugin_uninstall"),
                    role: .danger,
                    isDisabled: !controller.canUninstallPlugin(manifest.id)
                ) {
                    Task { await controller.uninstallPlugin(manifest.id) }
                }
            }
        case .broken:
            HStack(spacing: 7) {
                Spacer(minLength: 0)
                PluginActionButton(
                    title: PGI18n.source("runtime_repair"),
                    role: .primary,
                    isDisabled: !controller.canInstallPlugin(manifest)
                ) {
                    Task { await controller.installPlugin(manifest) }
                }
                PluginActionButton(
                    title: PGI18n.source("plugin_uninstall"),
                    role: .danger,
                    isDisabled: !controller.canUninstallPlugin(manifest.id)
                ) {
                    Task { await controller.uninstallPlugin(manifest.id) }
                }
            }
        case .notInstalled, .none:
            HStack(spacing: 7) {
                Spacer(minLength: 0)
                PluginActionButton(
                    title: PGI18n.source("plugin_install"),
                    role: .primary,
                    isDisabled: !controller.canInstallPlugin(manifest)
                ) {
                    Task { await controller.installPlugin(manifest) }
                }
            }
        case .incompatible:
            HStack(spacing: 7) {
                Text(controller.runtimeRequirementText(for: manifest))
                    .font(.system(size: 10.5))
                    .foregroundStyle(PGTheme.danger)
                    .lineLimit(2)
                Spacer(minLength: 0)
                PluginActionButton(
                    title: PGI18n.source("plugin_uninstall"),
                    role: .danger,
                    isDisabled: !controller.canUninstallPlugin(manifest.id)
                ) {
                    Task { await controller.uninstallPlugin(manifest.id) }
                }
            }
        }
    }
}
