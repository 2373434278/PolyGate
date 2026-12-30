import SwiftUI
import PolyGateCore
import PolyGateDomain

// MARK: - 推荐位条目按钮

/// 推荐位中的单个条目按钮：点击打开详情浮层，已接入时右侧显示勾。
struct HeroPickButton: View {
    let item: LibraryItem
    let installed: Bool
    let action: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovering = false

    var body: some View {
        let kicker = item.heroKicker.map { PGI18n.t($0) } ?? item.kind.label
        Button(action: action) {
            HStack(spacing: 10) {
                LibraryLogoTile(item: item, size: 30, onDark: true)
                VStack(alignment: .leading, spacing: 1) {
                    Text(kicker)
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(Color.white.opacity(0.52))
                        .lineLimit(1)
                    Text(PGI18n.t(item.name))
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(Color(red: 245 / 255, green: 245 / 255, blue: 247 / 255))
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
                ZStack {
                    Circle()
                        .fill(hovering ? Color.white.opacity(0.10) : Color.clear)
                    Image(systemName: installed ? "checkmark" : "arrow.up.right")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(installed ? Color(red: 143 / 255, green: 224 / 255, blue: 166 / 255) : Color.white.opacity(hovering ? 1 : 0.55))
                }
                .frame(width: 24, height: 24)
                .accessibilityHidden(true)
            }
            .padding(.horizontal, 10)
            .frame(height: 48)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Color.white.opacity(hovering ? 0.115 : 0.065))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(Color.white.opacity(hovering ? 0.19 : 0.10), lineWidth: 1)
            )
            .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(PGI18n.pick("查看 \(item.name) 详情", "View \(item.name) details"))
        .accessibilityValue(installed ? PGI18n.pick("已接入", "Connected") : PGI18n.pick("未接入", "Not connected"))
        .onHover { hovering = $0 }
        .animation(reduceMotion ? nil : PGMotion.quick, value: hovering)
    }
}

// MARK: - 分类筛选条（带计数）

/// 分类筛选条：按 `LibraryCategory.displayOrder` 展示「全部 / ACP / MCP / 文档 / 已接入」及各自数量，点击切换 `store.category`。
struct LibraryCategoryChips: View {
    @Bindable var store: LibraryStore
    let counts: LibraryCounts
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        LibraryFlowLayout(spacing: 2) {
            ForEach(LibraryCategory.displayOrder) { category in
                let active = store.category == category
                Button {
                    withAnimation(reduceMotion ? nil : PGMotion.quick) {
                        store.category = category
                    }
                } label: {
                    HStack(spacing: 5) {
                        Text(category.label)
                            .font(.system(size: 11.5, weight: active ? .semibold : .medium))
                            .foregroundStyle(active ? PGTheme.ink : PGTheme.muted)
                            .lineLimit(1)
                            .fixedSize()
                        Text("\(counts[category])")
                            .font(.system(size: 10, weight: .semibold))
                            .monospacedDigit()
                            .foregroundStyle(active ? PGTheme.accent : PGTheme.muted)
                            .padding(.horizontal, 4)
                            .frame(minWidth: 16, minHeight: 16)
                            .background(
                                Capsule().fill(active ? PGTheme.accent.opacity(0.14) : PGTheme.neutralSoft)
                            )
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .fixedSize()
                    .background {
                        if active {
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(PGTheme.card)
                                .shadow(color: Color.black.opacity(0.10), radius: 1.5, x: 0, y: 0.8)
                        }
                    }
                    .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(active ? .isSelected : [])
            }
        }
        .padding(2.5)
        .background(
            RoundedRectangle(cornerRadius: 8.5, style: .continuous)
                .fill(PGTheme.neutralSoft)
        )
    }
}

/// 卡片上的安装命令条：等宽显示命令，右侧按钮复制原始命令。
struct LibraryCommandStrip: View {
    let command: String
    let onCopy: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var copyHovering = false

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "terminal")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(PGTheme.muted)
            Text(command)
                .font(.system(size: 10.5, weight: .regular, design: .monospaced))
                .foregroundStyle(PGTheme.softCaption)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button(action: onCopy) {
                Image(systemName: "doc.on.doc")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(copyHovering ? PGTheme.accent : PGTheme.muted)
                    .frame(width: 22, height: 22)
                    .background(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(copyHovering ? PGTheme.accent.opacity(0.12) : Color.clear)
                    )
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { copyHovering = $0 }
            .help(PGI18n.t("copy_install_command"))
            .accessibilityLabel(PGI18n.pick("复制安装命令：\(command)", "Copy install command: \(command)"))
        }
        .padding(.leading, 8)
        .padding(.trailing, 4)
        .frame(height: 26)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(PGTheme.metaBackground)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(PGTheme.border.opacity(0.85), lineWidth: 1)
        )
        .help(command)
        .animation(reduceMotion ? nil : PGMotion.quick, value: copyHovering)
    }
}
