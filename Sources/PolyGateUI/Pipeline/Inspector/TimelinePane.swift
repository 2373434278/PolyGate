import PolyGateDomain
import SwiftUI

// MARK: - 时间线

/// 时间线面板：按类别筛选并展示该调用的工具、权限、生命周期、错误与子调用事件。
struct TimelinePane: View {
    /// 应用模型，提供调用时间线数据。
    @Bindable var model: AppModel
    /// 当前展示的调用快照。
    let snapshot: InvocationSnapshot

    /// 当前选中的时间线过滤维度。
    @State private var filter: TimelineFilter = .all

    /// 时间线条目的过滤维度，将多种 TimelineKind 归并到展示类别。
    private enum TimelineFilter: String, CaseIterable, Identifiable {
        /// 全部事件。
        case all
        /// 工具调用、计划与更新。
        case tool
        /// 权限事件。
        case permission
        /// 生命周期与模型事件。
        case lifecycle
        /// 错误事件。
        case error
        /// 子调用事件。
        case child

        /// 用于列表迭代的稳定标识。
        var id: String { rawValue }
        var title: String {
            switch self {
            case .all: return PGI18n.t("all")
            case .tool: return PGI18n.t("tool")
            case .permission: return PGI18n.t("permission")
            case .lifecycle: return PGI18n.t("lifecycle")
            case .error: return PGI18n.t("error")
            case .child: return PGI18n.t("subcall")
            }
        }

        /// 将时间线事件种类映射到唯一过滤维度。
        static func category(for kind: TimelineKind) -> TimelineFilter {
            switch kind {
            case .toolCall, .plan, .update: return .tool
            case .permission: return .permission
            case .lifecycle, .model: return .lifecycle
            case .error: return .error
            case .childCall: return .child
            }
        }

        /// 判断时间线事件种类是否属于当前过滤维度。
        func matches(_ kind: TimelineKind) -> Bool {
            self == .all || Self.category(for: kind) == self
        }
    }

    /// 单次遍历计算各过滤维度计数与当前可见条目，避免对全部条目重复 filter。
    private func filteredTimeline(_ all: [TimelineEntry]) -> (counts: [String: Int], entries: [TimelineEntry]) {
        var counts = Dictionary(uniqueKeysWithValues: TimelineFilter.allCases.map { ($0.rawValue, 0) })
        counts["all"] = all.count
        var visible: [TimelineEntry] = []
        for entry in all {
            let category = TimelineFilter.category(for: entry.kind)
            counts[category.rawValue, default: 0] += 1
            if filter.matches(entry.kind) {
                visible.append(entry)
            }
        }
        return (counts, visible)
    }

    /// 仅本地化 PolyGate 自身生成的审批模式时间线模板，避免改写嵌入的第三方或用户内容。
    private func timelineDisplayText(_ text: String) -> String {
        if text.hasPrefix("权限模式：") {
            return PGI18n.t(text)
        }
        return text
    }

    var body: some View {
        let all = model.timeline(for: snapshot.id)
        let summary = filteredTimeline(all)
        let counts = summary.counts
        let entries = summary.entries
        VStack(spacing: 0) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 2) {
                    ForEach(TimelineFilter.allCases) { option in
                        let active = filter == option
                        Button {
                            withAnimation(PGMotion.quick) {
                                filter = option
                            }
                        } label: {
                            Text("\(option.title) \(counts[option.rawValue] ?? 0)")
                                .font(.system(size: 10.5, weight: active ? .semibold : .medium))
                                .foregroundStyle(active ? PGTheme.ink : PGTheme.muted)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4.5)
                                .background {
                                    if active {
                                        RoundedRectangle(cornerRadius: 5.5, style: .continuous)
                                            .fill(PGTheme.card)
                                            .shadow(color: Color.black.opacity(0.09), radius: 1.5, x: 0, y: 0.5)
                                    }
                                }
                                .contentShape(RoundedRectangle(cornerRadius: 5.5, style: .continuous))
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(2.5)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(PGTheme.neutralSoft)
                )
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
            }
            .background(PGTheme.metaBackground.opacity(0.65))
            Rectangle().fill(PGTheme.border).frame(height: 1)
            if entries.isEmpty {
                if all.isEmpty {
                    emptyHint
                } else {
                    filteredEmptyHint
                }
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(entries) { entry in
                            HStack(alignment: .top, spacing: 8) {
                                Text(shortTime(entry.timestamp))
                                    .font(.system(size: 10, design: .monospaced))
                                    .foregroundStyle(PGTheme.faint)
                                    .frame(width: 56, alignment: .leading)
                                PGKeyValuePill(text: timelineKindTitle(entry.kind))
                                Text(timelineDisplayText(entry.text))
                                    .font(.system(size: 12))
                                    .foregroundStyle(timelineTextColor(entry.kind))
                                    .textSelection(.enabled)
                                    .fixedSize(horizontal: false, vertical: true)
                                Spacer(minLength: 0)
                            }
                            .padding(.horizontal, 13)
                            .padding(.vertical, 8)
                            Rectangle().fill(PGTheme.border).frame(height: 1).padding(.leading, 78)
                        }
                    }
                }
            }
        }
        .onChange(of: snapshot.id) { _, _ in
            filter = .all
        }
    }

    /// 无时间线事件时的空态提示。
    private var emptyHint: some View {
        VStack(spacing: 9) {
            ZStack {
                Circle().fill(PGTheme.neutralSoft).frame(width: 40, height: 40)
                Image(systemName: "clock")
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(PGTheme.faint)
            }
            Text(PGI18n.t("no_timeline_events_yet"))
                .font(.system(size: 12))
                .foregroundStyle(PGTheme.muted)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// 当前筛选维度下没有匹配条目、但调用存在时间线事件时的空态提示。
private extension TimelinePane {
    var filteredEmptyHint: some View {
        VStack(spacing: 9) {
            ZStack {
                Circle().fill(PGTheme.neutralSoft).frame(width: 40, height: 40)
                Image(systemName: "line.3.horizontal.decrease.circle")
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(PGTheme.faint)
            }
            Text(PGI18n.t("no_items_under_current_filter"))
                .font(.system(size: 12))
                .foregroundStyle(PGTheme.muted)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
