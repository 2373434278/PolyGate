import SwiftUI
import PolyGateDomain

// MARK: - 状态映射

/// 调用状态的语义色调分组，供主色与浅底色共用同一份映射。
private enum PipelineStatusTone {
    case running, waiting, success, danger, neutral

    var color: Color {
        switch self {
        case .running: return PGTheme.running
        case .waiting: return PGTheme.waiting
        case .success: return PGTheme.success
        case .danger: return PGTheme.danger
        case .neutral: return PGTheme.muted
        }
    }

    var softColor: Color {
        switch self {
        case .running: return PGTheme.runningSoft
        case .waiting: return PGTheme.waitingSoft
        case .success: return PGTheme.successSoft
        case .danger: return PGTheme.dangerSoft
        case .neutral: return PGTheme.neutralSoft
        }
    }
}

private func pipelineStatusTone(_ state: InvocationState) -> PipelineStatusTone {
    switch state {
    case .starting, .initializing, .creatingSession, .prompting:
        return .running
    case .waitingForPermission:
        return .waiting
    case .completed:
        return .success
    case .failed:
        return .danger
    case .cancelled:
        return .neutral
    }
}

/// 调用状态对应的主色（运行/等待/成功/危险/中性）。
func pipelineStatusColor(_ state: InvocationState) -> Color {
    pipelineStatusTone(state).color
}

/// 调用状态对应的浅底色，用于徽标与标签背景（取消为中性底色）。
func pipelineStatusSoftColor(_ state: InvocationState) -> Color {
    pipelineStatusTone(state).softColor
}

/// 状态徽标文案（经 i18n 本地化）。
func pipelineStatusLabel(_ state: InvocationState) -> String {
    switch state {
    case .starting: return PGI18n.t("starting")
    case .initializing: return PGI18n.t("initializing")
    case .creatingSession: return PGI18n.t("creating_session")
    case .prompting: return PGI18n.t("generating")
    case .waitingForPermission: return PGI18n.t("waiting_approval")
    case .completed: return PGI18n.t("completed")
    case .failed: return PGI18n.t("failed")
    case .cancelled: return PGI18n.t("cancelled")
    }
}

/// UI 只按错误码选择本地化标题；详细消息放检查器。
func localizedErrorTitle(_ code: GatewayErrorCode) -> String {
    switch code {
    case .unauthorized: return PGI18n.t("unauthorized")
    case .agentNotFound: return PGI18n.t("agent_not_found")
    case .agentDisabled: return PGI18n.t("agent_disabled")
    case .modelUnavailable: return PGI18n.t("model_unavailable")
    case .permissionModeUnavailable: return PGI18n.t("permission_mode_unavailable")
    case .selfCallRejected: return PGI18n.t("cannot_call_itself")
    case .recursionRejected: return PGI18n.t("recursive_call_detected")
    case .depthExceeded: return PGI18n.t("call_depth_limit_exceeded")
    case .busy: return PGI18n.t("concurrency_limit_reached")
    case .invalidArgument: return PGI18n.t("invalid_argument")
    case .invalidCwd: return PGI18n.t("invalid_working_directory")
    case .promptTooLarge: return PGI18n.t("prompt_too_large")
    case .timeout: return PGI18n.t("invocation_timed_out")
    case .cancelled: return PGI18n.t("cancelled")
    case .targetExited: return PGI18n.t("target_process_exited")
    case .protocolError: return PGI18n.t("protocol_error")
    case .agentError: return PGI18n.t("agent_error")
    case .runtimeNotInstalled: return PGI18n.t("runtime_not_installed")
    case .pluginNotInstalled: return PGI18n.t("plugin_not_installed")
    case .pluginIntegrityFailed: return PGI18n.t("plugin_integrity_failed")
    case .pluginIncompatible: return PGI18n.t("plugin_incompatible")
    }
}

/// 时间线条目按类型区分的前景文字色。
func timelineTextColor(_ kind: TimelineKind) -> Color {
    switch kind {
    case .permission, .childCall:
        return PGTheme.waiting
    case .model:
        return PGTheme.accent
    case .error:
        return PGTheme.danger
    case .update, .plan, .toolCall:
        return PGTheme.muted
    case .lifecycle:
        return PGTheme.softCaption
    }
}

/// 时间线条目类型经本地化翻译后的标题。
func timelineKindTitle(_ kind: TimelineKind) -> String {
    switch kind {
    case .lifecycle: return PGI18n.t("lifecycle")
    case .update: return PGI18n.t("update")
    case .toolCall: return PGI18n.t("tool")
    case .plan: return PGI18n.t("plan_2")
    case .permission: return PGI18n.t("permission")
    case .error: return PGI18n.t("error")
    case .childCall: return PGI18n.t("subcall")
    case .model: return PGI18n.t("model_switch")
    }
}
