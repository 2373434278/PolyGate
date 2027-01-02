import SwiftUI
import PolyGateCore
import PolyGateDomain

/// 插件详情表单：展示清单信息、运行时约束、状态与操作。
struct PluginDetailSheet: View {
    /// 运行时界面控制器。
    @Bindable var controller: PluginRuntimeController
    /// 插件清单。
    let manifest: PluginManifest

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        ScrollView {
            content
                .padding(20)
                .frame(width: 460, alignment: .topLeading)
        }
        .frame(width: 460)
        .frame(maxHeight: 520)
        .background(PGTheme.surface)
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "puzzlepiece.extension.fill")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(PGTheme.accent)
                    .frame(width: 40, height: 40)
                    .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(PGTheme.runningSoft))
                VStack(alignment: .leading, spacing: 3) {
                    Text(manifest.name)
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(PGTheme.ink)
                    Text(manifest.summary)
                        .font(.system(size: 12))
                        .foregroundStyle(PGTheme.muted)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
                Button {
                    dismiss()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(PGTheme.muted)
                        .frame(width: 24, height: 24)
                        .background(Circle().fill(PGTheme.neutralSoft))
                }
                .buttonStyle(.plain)
                .accessibilityLabel(PGI18n.source("close"))
            }

            HStack(spacing: 6) {
                PGBadge(text: "v\(manifest.version)", tone: .gray)
                PGBadge(
                    text: manifest.source == .builtin
                        ? PGI18n.source("plugin_source_builtin")
                        : PGI18n.source("plugin_source_marketplace"),
                    tone: manifest.source == .builtin ? .cyan : .violet
                )
                PGBadge(text: controller.pluginStatusText(for: manifest.id), tone: statusTone)
                Spacer(minLength: 0)
            }

            Rectangle().fill(PGTheme.border).frame(height: 1)

            VStack(alignment: .leading, spacing: 7) {
                fact(PGI18n.source("plugin_fact_id"), manifest.id)
                fact(PGI18n.source("plugin_fact_package"), manifest.distribution.package)
                fact(PGI18n.source("plugin_fact_version"), manifest.distribution.version)
                fact(PGI18n.source("plugin_fact_entry"), manifest.entry)
                if !manifest.args.isEmpty {
                    fact(PGI18n.source("plugin_fact_args"), manifest.args.joined(separator: " "))
                }
                fact(PGI18n.source("plugin_fact_runtime"), controller.runtimeRequirementText(for: manifest))
                if !manifest.license.isEmpty {
                    fact(PGI18n.source("plugin_fact_license"), manifest.license)
                }
                if !manifest.authors.isEmpty {
                    fact(PGI18n.source("plugin_fact_authors"), manifest.authors.joined(separator: " · "))
                }
            }

            if let error = controller.pluginErrorText(for: manifest.id) {
                Text(error)
                    .font(.system(size: 11))
                    .foregroundStyle(PGTheme.danger)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if manifest.source == .marketplace, let homepage = manifest.homepage {
                Link(PGI18n.source("plugin_open_homepage"), destination: homepage)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(PGTheme.accent)
            }

            Rectangle().fill(PGTheme.border).frame(height: 1)

            actions
        }
    }

    /// 插件状态对应的徽标色调，与市场卡片保持一致。
    private var statusTone: PGBadge.Tone {
        switch controller.pluginStatus(for: manifest.id) {
        case .installed(_, let updateAvailable): return updateAvailable ? .amber : .success
        case .broken, .incompatible: return .danger
        case .installing, .updating, .uninstalling: return .accent
        case .notInstalled, .none: return .gray
        }
    }

    private func fact(_ label: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(label)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(PGTheme.muted)
                .frame(width: 110, alignment: .leading)
            Text(value)
                .font(.system(size: 11.5, design: .monospaced))
                .foregroundStyle(PGTheme.ink)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
    }

    @ViewBuilder
    private var actions: some View {
        let status = controller.pluginStatus(for: manifest.id) ?? PluginStatus.notInstalled
        switch status {
        case .installing, .updating, .uninstalling:
            HStack(spacing: 8) {
                if let stage = controller.pluginStageText(for: manifest.id) {
                    Text(stage).font(.system(size: 11.5)).foregroundStyle(PGTheme.muted)
                }
                Spacer(minLength: 0)
                PluginActionButton(
                    title: PGI18n.source("runtime_cancel"),
                    isDisabled: !controller.canCancelPlugin(manifest.id)
                ) {
                    Task { await controller.cancelPlugin(manifest.id) }
                }
            }
        case let .installed(installation, updateAvailable):
            VStack(alignment: .leading, spacing: 8) {
                Text(
                    PGI18n.pick(
                        "已安装 v\(installation.version) · 入口 \(installation.entryRelativePath)",
                        "Installed v\(installation.version) · entry \(installation.entryRelativePath)"
                    )
                )
                .font(.system(size: 11))
                .foregroundStyle(PGTheme.muted)
                HStack(spacing: 7) {
                    if controller.canOpenPluginAgent(manifest.id) {
                        PluginActionButton(title: PGI18n.source("plugin_invoke")) {
                            controller.invokePluginAgent(manifest.id)
                            dismiss()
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
        case .notInstalled:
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
