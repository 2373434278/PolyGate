import SwiftUI
import PolyGateCore

/// 详情页内的源码构建进度 / 失败日志面板。
struct SourceBuildPanel: View {
    /// 要展示的构建状态；仅 `.running` 与 `.failed` 有可见内容，`.completed` 渲染为空。
    let phase: LibrarySourceBuildPhase
    /// 是否禁用面板内的过渡与进度动画（对应系统「减弱动态效果」）。
    let reduceMotion: Bool

    var body: some View {
        Group {
            switch phase {
            case .running(let stage):
                runningPanel(stage)
                    .transition(.opacity)
            case .failed(let failure):
                failurePanel(failure)
                    .transition(.opacity)
            case .completed:
                EmptyView()
            }
        }
        .animation(reduceMotion ? nil : PGMotion.quick, value: phase)
    }

    /// 构建中面板：展示当前阶段、线性进度与全部阶段清单（已完成 / 进行中 / 未开始）。
    private func runningPanel(_ stage: LibrarySourceBuildStage) -> some View {
        let total = LibrarySourceBuildStage.allCases.count
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 7) {
                ProgressView()
                    .controlSize(.small)
                    .scaleEffect(0.65)
                    .frame(width: 14, height: 14)
                Text(PGI18n.t("source_build_running_title"))
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(PGTheme.ink)
                Spacer(minLength: 0)
                Text("\(stage.stepNumber)/\(total)")
                    .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                    .foregroundStyle(PGTheme.muted)
            }

            // 进度条按已完成阶段计数，当前阶段仍在执行时不会提前显示 100%。
            ProgressView(value: Double(stage.stepNumber - 1), total: Double(total))
                .progressViewStyle(.linear)
                .tint(PGTheme.accent)
                .animation(reduceMotion ? nil : .easeInOut(duration: 0.28), value: stage)

            VStack(alignment: .leading, spacing: 6) {
                ForEach(LibrarySourceBuildStage.allCases, id: \.self) { step in
                    HStack(spacing: 7) {
                        stepIcon(step, active: stage)
                        Text(PGI18n.t(step.titleKey))
                            .font(.system(size: 11.5, weight: step == stage ? .semibold : .regular))
                            .foregroundStyle(stepTextColor(step, active: stage))
                            .lineLimit(1)
                        Spacer(minLength: 0)
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityValue(stepState(step, active: stage))
                }
            }

            Text(PGI18n.t("source_build_requires_tools"))
                .font(.system(size: 10.5))
                .foregroundStyle(PGTheme.faint)
                .lineSpacing(1.5)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(PGTheme.surface))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(PGTheme.accent.opacity(0.30), lineWidth: 1)
        )
    }

    /// 单个阶段的图标：已完成打勾、当前阶段转圈、后续阶段为空心圆。
    @ViewBuilder
    private func stepIcon(_ step: LibrarySourceBuildStage, active: LibrarySourceBuildStage) -> some View {
        Group {
            if step.stepNumber < active.stepNumber {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(PGTheme.success)
            } else if step == active {
                ProgressView()
                    .controlSize(.small)
                    .scaleEffect(0.55)
            } else {
                Image(systemName: "circle")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(PGTheme.faint.opacity(0.6))
            }
        }
        .frame(width: 14, height: 14)
        .accessibilityHidden(true)
    }

    /// 阶段无障碍状态文案：进行中 / 已完成 / 未开始。
    private func stepState(_ step: LibrarySourceBuildStage, active: LibrarySourceBuildStage) -> String {
        if step == active { return PGI18n.pick("进行中", "In progress") }
        if step.stepNumber < active.stepNumber { return PGI18n.pick("已完成", "Done") }
        return PGI18n.pick("未开始", "Pending")
    }

    /// 阶段文字颜色：当前阶段用主色，已完成用次级色，未开始用弱化色。
    private func stepTextColor(_ step: LibrarySourceBuildStage, active: LibrarySourceBuildStage) -> Color {
        if step == active { return PGTheme.ink }
        if step.stepNumber < active.stepNumber { return PGTheme.softCaption }
        return PGTheme.muted
    }

    /// 失败面板：展示失败原因与可用的命令输出尾部日志（最多 150 高，可滚动）。
    private func failurePanel(_ failure: LibrarySourceBuildFailure) -> some View {
        let log = failure.outputTail
        return VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 7) {
                Image(systemName: "xmark.octagon.fill")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(PGTheme.danger)
                Text(PGI18n.t("source_build_failed_title"))
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(PGTheme.danger)
                Spacer(minLength: 0)
            }
            Text(failure.message)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(PGTheme.ink.opacity(0.86))
                .lineSpacing(2)
                .fixedSize(horizontal: false, vertical: true)
            if !log.isEmpty {
                VStack(alignment: .leading, spacing: 5) {
                    Text(PGI18n.t("source_build_log"))
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(PGTheme.muted)
                    PGCodeBlock(text: log, maxHeight: 150, light: false, language: nil)
                }
            }
            Text(PGI18n.t("source_build_failed_hint"))
                .font(.system(size: 10.5))
                .foregroundStyle(PGTheme.faint)
                .lineSpacing(1.5)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(PGTheme.surface))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(PGTheme.danger.opacity(0.32), lineWidth: 1)
        )
    }
}

/// 卡片操作栏内的「构建中」胶囊徽标。
struct LibraryBuildingBadge: View {
    var body: some View {
        HStack(spacing: 4) {
            ProgressView()
                .controlSize(.small)
                .scaleEffect(0.55)
                .frame(width: 11, height: 11)
            Text(PGI18n.t("building"))
                .font(.system(size: 10, weight: .semibold))
                .lineLimit(1)
        }
        .foregroundStyle(PGTheme.accent)
        .padding(.horizontal, 7)
        .padding(.vertical, 3.5)
        .background(Capsule().fill(PGTheme.accent.opacity(0.12)))
        .accessibilityElement(children: .combine)
        .accessibilityLabel(PGI18n.t("building"))
    }
}
