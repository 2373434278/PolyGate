import Foundation
import PolyGateCore
import PolyGateDomain

extension UpdateController {
    /// 设置页“当前版本”展示文本：打包应用为 `vX.Y.Z`，开发构建显示本地化标签。
    public var currentVersionText: String {
        guard let currentVersion else {
            return PGI18n.t("update_development_build")
        }
        return "v\(currentVersion)"
    }

    /// 设置页更新状态文本；失败原因映射为本地化文案，不直接暴露诊断字符串。
    public var statusText: String {
        switch state {
        case .idle:
            return PGI18n.t("update_idle")
        case .checking:
            return PGI18n.t("update_checking")
        case .upToDate(let version):
            return String(format: PGI18n.t("update_status_up_to_date"), "\(version)")
        case .preparing(let version):
            return String(format: PGI18n.t("update_status_preparing"), "\(version)")
        case .readyToInstall(let version):
            return String(format: PGI18n.t("update_status_ready"), "\(version)")
        case .installing(let version):
            return String(format: PGI18n.t("update_status_installing"), "\(version)")
        case .failed(.service(let error)):
            return String(format: PGI18n.t("update_status_failed_service"), Self.serviceFailureReason(error))
        case .failed(.install(let failure, let version)):
            return String(format: PGI18n.t("update_status_failed_install"), "\(version)", Self.installFailureReason(failure))
        case .unsupported(let support):
            return Self.unavailableReason(support)
        }
    }

    /// 不支持自动更新时的本地化原因。
    private static func unavailableReason(_ support: UpdateInstallSupport) -> String {
        switch support {
        case .developmentBuild:
            return PGI18n.t("update_unavailable_development_build")
        case .readOnlyLocation:
            return PGI18n.t("update_unavailable_read_only")
        case .supported:
            return PGI18n.t("update_error_unsupported")
        }
    }

    /// 服务错误 → 本地化原因。
    private static func serviceFailureReason(_ error: AppUpdateError) -> String {
        switch error {
        case .network:
            return PGI18n.t("update_error_network")
        case .invalidRelease:
            return PGI18n.t("update_error_invalid_release")
        case .missingAsset:
            return PGI18n.t("update_error_missing_asset")
        case .checksumMismatch:
            return PGI18n.t("update_error_checksum")
        case .invalidPackage:
            return PGI18n.t("update_error_invalid_package")
        case .unsupported:
            return PGI18n.t("update_error_unsupported")
        case .incompatibleSystem:
            return PGI18n.t("update_error_incompatible")
        case .io:
            return PGI18n.t("update_error_io")
        case .installer:
            return PGI18n.t("update_error_installer")
        }
    }

    /// 安装失败代码 → 本地化原因。
    private static func installFailureReason(_ failure: UpdateInstallFailure) -> String {
        switch failure {
        case .timeout:
            return PGI18n.t("update_failure_timeout")
        case .copyFailed:
            return PGI18n.t("update_failure_copy")
        case .backupFailed:
            return PGI18n.t("update_failure_backup")
        case .replaceFailed:
            return PGI18n.t("update_failure_replace")
        case .launchFailed:
            return PGI18n.t("update_failure_launch")
        case .startupFailed:
            return PGI18n.t("update_failure_startup")
        case .unknown:
            return PGI18n.t("update_failure_unknown")
        }
    }
}
