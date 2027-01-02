import PolyGateCore
import PolyGateDomain
import SwiftUI

/// 设置页托管 Bun 运行时状态卡：展示状态、安装信息与安装/修复/卸载/取消操作。
struct RuntimeStatusCard: View {
    /// 运行时界面控制器。
    @Bindable var controller: PluginRuntimeController

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header
            Rectangle().fill(PGTheme.border).frame(height: 1)
            content
            // broken(reason) 已在 content 中展示；仅当它与当前 runtimeError 一致时隐藏错误行，避免遮蔽后续新错误。
            if let error = controller.snapshot.runtimeError,
               brokenReason != error.description {
                Text(controller.runtimeErrorDescription(error))
                    .font(.system(size: 11))
                    .foregroundStyle(PGTheme.danger)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            actions
        }
        .pgCard(padding: 16)
    }

    private var header: some View {
        HStack(spacing: 9) {
            Text(PGI18n.t("runtime_card_title"))
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(PGTheme.ink)
            PGBadge(text: controller.statusText, tone: statusTone)
            Spacer()
            if controller.isWorking || controller.isCheckingUpdate || controller.isRollingBack
                || controller.isInstallingUpdate {
                ProgressView().controlSize(.small)
            }
        }
    }

    private var brokenReason: String? {
        if case let .broken(reason) = controller.runtimeStatus { return reason }
        return nil
    }

    private var statusTone: PGBadge.Tone {
        switch controller.runtimeStatus {
        case .ready: return .success
        case .broken: return .danger
        case .installing, .removing: return .accent
        case .notInstalled: return .gray
        }
    }

    @ViewBuilder
    private var content: some View {
        Text(PGI18n.t("runtime_desc"))
            .font(.system(size: 11))
            .foregroundStyle(PGTheme.muted)
            .fixedSize(horizontal: false, vertical: true)

        switch controller.runtimeStatus {
        case .installing:
            HStack(spacing: 8) {
                Text(controller.stageText ?? PGI18n.t("runtime_status_installing"))
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(PGTheme.ink)
                Spacer()
            }
        case let .ready(installation):
            VStack(alignment: .leading, spacing: 6) {
                infoRow("runtime_version", installation.version)
                infoRow("runtime_architecture", installation.architecture.rawValue)
                infoRow("runtime_binary_path", controller.snapshot.runtimeBinaryPath ?? "")
                infoRow(
                    "runtime_size",
                    ByteCountFormatter.string(fromByteCount: installation.byteSize, countStyle: .file)
                )
                infoRow(
                    "runtime_installed_at",
                    installation.installedAt.formatted(date: .abbreviated, time: .shortened)
                )
                if let update = controller.snapshot.availableRuntimeUpdate {
                    infoRow("runtime_update_available", update.plan.version)
                }
                if let previous = controller.snapshot.previousRuntimeInstallation {
                    infoRow("runtime_previous_version", previous.version)
                }
            }
        case let .broken(reason):
            VStack(alignment: .leading, spacing: 6) {
                Text(SensitiveText.singleLineRedacted(PGI18n.t(reason)))
                    .font(.system(size: 11.5))
                    .foregroundStyle(PGTheme.danger)
                    .fixedSize(horizontal: false, vertical: true)
                if let update = controller.snapshot.availableRuntimeUpdate {
                    infoRow("runtime_update_available", update.plan.version)
                }
                if let previous = controller.snapshot.previousRuntimeInstallation {
                    infoRow("runtime_previous_version", previous.version)
                }
            }
        case .notInstalled, .removing:
            EmptyView()
        }
    }

    private func infoRow(_ label: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 9) {
            Text(PGI18n.t(label))
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(PGTheme.softCaption)
                .frame(minWidth: 96, alignment: .leading)
            Text(value)
                .font(.system(size: 11.5, design: .monospaced))
                .foregroundStyle(PGTheme.ink)
                .textSelection(.enabled)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 0)
        }
    }

    /// 运行时更新相关操作按钮（安装更新、检查更新、回退）。
    @ViewBuilder
    private var updateActionButtons: some View {
        if controller.snapshot.availableRuntimeUpdate != nil {
            Button(PGI18n.t("runtime_install_update")) {
                Task { await controller.installUpdate() }
            }
            .buttonStyle(PGPrimaryButtonStyle())
            .disabled(!controller.canInstallUpdate)
        }
        Button(PGI18n.t("runtime_check_update")) {
            Task { await controller.checkForUpdate() }
        }
        .buttonStyle(PGSoftButtonStyle(compact: true))
        .disabled(!controller.canCheckUpdate)
        if controller.snapshot.previousRuntimeInstallation != nil {
            Button(PGI18n.t("runtime_rollback")) {
                Task { await controller.rollback() }
            }
            .buttonStyle(PGSoftButtonStyle(compact: true))
            .disabled(!controller.canRollback)
        }
    }

    @ViewBuilder
    private var actions: some View {
        VStack(alignment: .leading, spacing: 8) {
            switch controller.runtimeStatus {
            case .installing:
                HStack(spacing: 9) {
                    Button(PGI18n.t("runtime_cancel")) {
                        Task { await controller.cancel() }
                    }
                    .buttonStyle(PGSoftButtonStyle(compact: true))
                    .disabled(!controller.canCancel)
                    Spacer(minLength: 0)
                }
            case .ready:
                HStack(spacing: 9) {
                    updateActionButtons
                    Spacer(minLength: 0)
                }
                HStack(spacing: 9) {
                    Button(PGI18n.t("runtime_repair")) {
                        Task { await controller.install() }
                    }
                    .buttonStyle(PGSoftButtonStyle(compact: true))
                    .disabled(!controller.canInstall)
                    Button(PGI18n.t("runtime_uninstall")) {
                        Task { await controller.uninstall() }
                    }
                    .buttonStyle(PGSoftButtonStyle(compact: true))
                    .disabled(!controller.canUninstall)
                    Spacer(minLength: 0)
                }
            case .broken:
                HStack(spacing: 9) {
                    Button(PGI18n.t("runtime_repair")) {
                        Task { await controller.install() }
                    }
                    .buttonStyle(PGPrimaryButtonStyle())
                    .disabled(!controller.canInstall)
                    updateActionButtons
                    Spacer(minLength: 0)
                }
            case .notInstalled:
                HStack(spacing: 9) {
                    Button(PGI18n.t("runtime_install")) {
                        Task { await controller.install() }
                    }
                    .buttonStyle(PGPrimaryButtonStyle())
                    .disabled(!controller.canInstall)
                    Spacer(minLength: 0)
                }
            case .removing:
                Text(PGI18n.t("runtime_status_removing"))
                    .font(.system(size: 11.5))
                    .foregroundStyle(PGTheme.muted)
            }
        }
    }
}
