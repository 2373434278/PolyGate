import PolyGateDomain
import SwiftUI

// MARK: - 权限框

/// 权限请求审批卡片：展示工具调用标题、各选项按钮与取消按钮；提交期间禁用所有按钮以防重复提交。
struct PGPermissionBox: View {
    /// 待审批的权限请求，提供工具调用标题与可选项。
    let request: PermissionRequest
    /// 选择某个权限选项时回调（传入 optionId）。
    let onResolve: (String) async -> Void
    /// 取消当前调用时回调。
    let onCancel: () async -> Void
    /// 当前进行中的审批或取消任务；非 `nil` 时所有按钮禁用，防止重复提交。
    @State private var pendingTask: Task<Void, Never>?
    /// 提交任务代数标识；用于在任务结束时确认自己仍是当前任务，避免旧任务覆盖新状态。
    @State private var pendingGeneration = 0

    /// 是否存在进行中的请求。
    private var isResolving: Bool { pendingTask != nil }

    /// 启动一次提交任务；已有任务进行中时忽略，避免重复触发。
    private func submit(_ operation: @escaping () async -> Void) {
        guard pendingTask == nil else { return }
        let generation = pendingGeneration + 1
        pendingGeneration = generation
        pendingTask = Task {
            await operation()
            guard pendingGeneration == generation else { return }
            pendingTask = nil
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 6) {
                Image(systemName: "shield.lefthalf.filled")
                Text(PGI18n.t("agent_requests_approval"))
                    .font(.system(size: 12.5, weight: .semibold))
                Spacer(minLength: 4)
                Text(PGI18n.t("permission_timeout_treated_as_cancelled"))
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(PGTheme.waiting)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(PGTheme.card.opacity(0.65)))
            }
            .foregroundStyle(PGTheme.waiting)

            VStack(alignment: .leading, spacing: 2) {
                Text(PGI18n.t("tool_call"))
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(PGTheme.waiting)
                Text(request.toolCallTitle)
                    .font(.system(size: 12.5))
                    .foregroundStyle(PGTheme.ink)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(9)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(PGTheme.card.opacity(0.85))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(PGTheme.waiting.opacity(0.18), lineWidth: 1)
            )

            HStack(spacing: 7) {
                ForEach(Array(request.options.enumerated()), id: \.element.id) { index, option in
                    Button(option.name) {
                        submit { await onResolve(option.optionId) }
                    }
                    .buttonStyle(permissionOptionStyle(option, index: index))
                    .disabled(isResolving)
                    .animation(PGMotion.quick, value: isResolving)
                }
            }

            HStack {
                Button(PGI18n.t("cancel_call")) {
                    submit { await onCancel() }
                }
                .buttonStyle(PGSoftButtonStyle(compact: true))
                .disabled(isResolving)
                Spacer()
            }

            Text(PGI18n.t("return_the_selection_verbatim_as_selected_optionid_default"))
                .font(.system(size: 10.5))
                .foregroundStyle(PGTheme.softCaption)
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(PGTheme.waitingSoft)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(PGTheme.waiting.opacity(0.38), lineWidth: 1)
        )
        .transition(.opacity.combined(with: .scale(scale: 0.98, anchor: .top)))
        .onDisappear {
            pendingGeneration += 1
            pendingTask?.cancel()
            pendingTask = nil
        }
    }
}

/// 权限选项按钮的视觉语义（与具体 SwiftUI 样式解耦，便于测试判定逻辑）。
enum PermissionOptionStyleIntent: Equatable {
    /// 主操作按钮。
    case primary
    /// 强调描边的次要按钮。
    case accent
    /// 危险描边的次要按钮。
    case danger
}

/// 按权限选项类型与顺序判定按钮语义：先匹配否定语义（reject/deny/cancel/never/not/forbid/disallow）用危险样式，
/// 再匹配 always 用强调样式、allow/accept/approve 用主按钮；其余首项用主按钮、后续用危险样式。
/// - Parameters:
///   - option: 权限选项，依据其 `kind` 判定语义。
///   - index: 选项在列表中的位置，未识别类型时用于回退样式。
/// - Returns: 按钮语义。
func permissionOptionStyleIntent(_ option: PermissionOption, index: Int) -> PermissionOptionStyleIntent {
    let kind = option.kind?.lowercased() ?? ""
    if kind.contains("reject") || kind.contains("deny") || kind.contains("cancel")
        || kind.contains("never") || kind.contains("not")
        || kind.contains("forbid") || kind.contains("disallow") {
        return .danger
    }
    if kind.contains("always") {
        return .accent
    }
    if kind.contains("allow") || kind.contains("accept") || kind.contains("approve") {
        return .primary
    }
    return index == 0 ? .primary : .danger
}

/// 按权限选项类型与顺序选择按钮样式；语义判定委托给 `permissionOptionStyleIntent(_:index:)`。
/// - Parameters:
///   - option: 权限选项，依据其 `kind` 判定语义。
///   - index: 选项在列表中的位置，未识别类型时用于回退样式。
/// - Returns: 类型擦除后的按钮样式。
@MainActor
func permissionOptionStyle(_ option: PermissionOption, index: Int) -> AnyButtonStyle {
    switch permissionOptionStyleIntent(option, index: index) {
    case .primary:
        return AnyButtonStyle(PGPrimaryButtonStyle(compact: true))
    case .accent:
        return AnyButtonStyle(PGSoftButtonStyle(compact: true, tint: PGTheme.accent))
    case .danger:
        return AnyButtonStyle(PGSoftButtonStyle(compact: true, tint: PGTheme.danger))
    }
}
