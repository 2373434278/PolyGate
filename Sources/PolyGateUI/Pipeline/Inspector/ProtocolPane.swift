import Observation
import PolyGateDomain
import SwiftUI

// MARK: - 协议帧

/// 协议帧面板：按通道（MCP/ACP）与关键词筛选该调用的协议收发帧。
struct ProtocolPane: View {
    /// 应用模型，提供协议帧数据。
    @Bindable var model: AppModel
    /// 当前展示的调用快照。
    let snapshot: InvocationSnapshot

    /// 当前选中的通道过滤器。
    @State private var filter: ProtocolFilter = .all
    /// 搜索关键字，忽略大小写匹配摘要与 payload。
    @State private var query: String = ""
    /// 按帧 id 缓存小写检索串；索引在渲染之外更新，避免在 body 中修改状态。
    @State private var searchIndex = ProtocolFrameSearchIndex()

    /// 协议帧通道过滤维度。
    private enum ProtocolFilter: String, CaseIterable, Identifiable {
        /// 全部通道。
        case all
        /// 仅 MCP 通道。
        case mcp
        /// 仅 ACP 通道。
        case acp

        /// 用于列表迭代的稳定标识。
        var id: String { rawValue }
        /// 过滤维度标题。
        var title: String { self == .all ? PGI18n.t("all") : self.rawValue.uppercased() }
    }

    /// 当前帧用于忽略大小写检索的拼接文本。
    private static func searchText(for frame: ProtocolFrame) -> String {
        (frame.summary + " " + frame.payload).lowercased()
    }

    /// 检索索引任务标识：仅在关键词激活或帧集合变化时重建索引，避免空查询时为每帧小写化 payload。
    private static func indexTaskID(query: String, frames: [ProtocolFrame]) -> String {
        let queryActive = query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "0" : "1"
        return "\(queryActive)|\(frames.count)|\(frames.first?.id ?? "")|\(frames.last?.id ?? "")"
    }

    /// 按当前通道过滤与关键词筛选协议帧；命中索引时复用缓存检索串，未命中时仅即时计算不写回状态。
    private func filteredFrames(from all: [ProtocolFrame]) -> [ProtocolFrame] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let index = searchIndex
        return all.filter { frame in
            if filter == .mcp && frame.channel != .mcp { return false }
            if filter == .acp && frame.channel != .acp { return false }
            if !q.isEmpty {
                let haystack = index.cachedHaystack(for: frame.id) ?? Self.searchText(for: frame)
                if !haystack.contains(q) { return false }
            }
            return true
        }
    }

    var body: some View {
        let allFrames = model.protocolFrames(for: snapshot.id)
        let shown = filteredFrames(from: allFrames)
        VStack(spacing: 0) {
            VStack(spacing: 6) {
                HStack(spacing: 6) {
                    PGFilterChips(
                        options: ProtocolFilter.allCases.map { ($0, $0.title) },
                        selection: $filter
                    )
                    Spacer(minLength: 4)
                    Text(PGI18n.t("\(shown.count)/\(allFrames.count) 帧"))
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(PGTheme.faint)
                }
                PGSearchField(placeholder: PGI18n.t("search_method_or_payload"), text: $query)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(PGTheme.metaBackground.opacity(0.65))
            Rectangle().fill(PGTheme.border).frame(height: 1)
            if shown.isEmpty {
                VStack(spacing: 9) {
                    ZStack {
                        Circle().fill(PGTheme.neutralSoft).frame(width: 40, height: 40)
                        Image(systemName: "arrow.left.arrow.right.square")
                            .font(.system(size: 16, weight: .medium))
                            .foregroundStyle(PGTheme.faint)
                    }
                    Text(allFrames.isEmpty ? PGI18n.t("no_protocol_frames_yet_call_may_not_have_started") : PGI18n.t("no_matching_protocol_frames"))
                        .font(.system(size: 12))
                        .foregroundStyle(PGTheme.muted)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 7) {
                        ForEach(shown) { frame in
                            ProtocolFrameCard(model: model, frame: frame)
                        }
                    }
                    .padding(11)
                }
            }
        }
        .task(id: Self.indexTaskID(query: query, frames: allFrames)) {
            guard !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
            searchIndex.update(frames: allFrames)
        }
    }
}

/// 单条协议帧卡片：折叠态显示方向、通道、摘要与时间，展开态显示完整 payload。
private struct ProtocolFrameCard: View {
    /// 应用模型，用于复制 payload 后弹出提示。
    @Bindable var model: AppModel
    /// 协议帧数据。
    let frame: ProtocolFrame
    /// 是否展开完整 payload。
    @State private var expanded = false

    /// 通道对应的强调色。
    private var channelColor: Color {
        switch frame.channel {
        case .mcp: return PGTheme.cyan
        case .acp: return PGTheme.accent
        }
    }

    /// 帧方向对应的箭头图标名称。
    private var dirIcon: String {
        frame.direction == .send ? "arrow.up.right" : "arrow.down.left"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                withAnimation(PGMotion.standard) {
                    expanded.toggle()
                }
            } label: {
                HStack(spacing: 7) {
                    Image(systemName: dirIcon)
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(frame.direction == .send ? PGTheme.accent : PGTheme.success)
                        .frame(width: 18, height: 18)
                        .background(
                            RoundedRectangle(cornerRadius: 5, style: .continuous)
                                .fill((frame.direction == .send ? PGTheme.accent : PGTheme.success).opacity(0.11))
                        )
                    Text(frame.channel.rawValue.uppercased())
                        .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                        .foregroundStyle(channelColor)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1.5)
                        .background(RoundedRectangle(cornerRadius: 4).fill(channelColor.opacity(0.12)))
                    Text(frame.summary.isEmpty ? (frame.direction == .send ? PGI18n.pick("发送", "send") : PGI18n.pick("接收", "receive")) : frame.summary)
                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                        .foregroundStyle(PGTheme.inkSoft)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    Text(shortTime(frame.timestamp))
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(PGTheme.faint)
                    Image(systemName: "chevron.down")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(PGTheme.faint)
                        .rotationEffect(.degrees(expanded ? 180 : 0))
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if expanded {
                PGCodeBlock(text: frame.payload, maxHeight: 220, onCopy: { value in
                    copyToPasteboard(value)
                    model.showToast(PGI18n.t("protocol_frame_copied"), kind: .success)
                })
                .padding(.top, 8)
                .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 11, style: .continuous).fill(PGTheme.card))
        .overlay(RoundedRectangle(cornerRadius: 11, style: .continuous).strokeBorder(PGTheme.border, lineWidth: 1))
    }

}

/// 协议帧检索串索引：帧 id 唯一且捕获后不再修改；索引由视图在 `.task` 中同步到当前帧集合，
/// 容量随当前帧集合（受 `PipelineProjection.protocolFrameLimit` 约束）变化并裁剪已移除帧，避免固定小容量反复淘汰。
@MainActor
@Observable
private final class ProtocolFrameSearchIndex {
    private var haystacks: [String: String] = [:]

    /// 返回已缓存的检索串；未命中时返回 nil，由渲染路径即时计算而不写回。
    func cachedHaystack(for frameID: String) -> String? {
        haystacks[frameID]
    }

    /// 在渲染之外同步索引：仅小写化新帧，并裁剪已不在当前帧集合中的旧帧。
    func update(frames: [ProtocolFrame]) {
        let ids = Set(frames.map(\.id))
        haystacks = haystacks.filter { ids.contains($0.key) }
        for frame in frames where haystacks[frame.id] == nil {
            haystacks[frame.id] = (frame.summary + " " + frame.payload).lowercased()
        }
    }
}
