import PolyGateDomain
import SwiftUI

// MARK: - Diff

/// 行级新旧文本对照视图；总行数超过 600 时跳过 Myers diff，退化为整段删除加整段新增。
struct DiffView: View, Equatable {
    /// 变更前文本。
    let oldText: String
    /// 变更后文本。
    let newText: String

    /// 仅比较新旧文本，避免父视图重建时重复计算 diff。
    nonisolated static func == (lhs: DiffView, rhs: DiffView) -> Bool {
        lhs.oldText == rhs.oldText && lhs.newText == rhs.newText
    }

    /// 最多渲染的 diff 行数；超出时截断并显示省略提示，避免超大文件冻结界面。
    private static let maxDisplayedLines = 600

    private static let addedSignColor = Color(nsColor: NSColor(red: 0.35, green: 0.9, blue: 0.6, alpha: 1))
    private static let removedSignColor = Color(nsColor: NSColor(red: 1.0, green: 0.48, blue: 0.48, alpha: 1))
    private static let addedRowBackground = Color(nsColor: NSColor(red: 0.06, green: 0.45, blue: 0.28, alpha: 0.35))
    private static let removedRowBackground = Color(nsColor: NSColor(red: 0.55, green: 0.12, blue: 0.15, alpha: 0.38))

    /// 带稳定身份的渲染行：由行类型、内容与出现序号生成 id。
    private struct RenderedLine: Identifiable {
        let id: String
        let kind: Character
        let text: String
    }

    /// 取前 `maxDisplayedLines` 行并生成内容+出现序号身份。
    private static func displayedLines(from lines: [SessionDiffLine]) -> [RenderedLine] {
        var occurrences: [String: Int] = [:]
        var result: [RenderedLine] = []
        result.reserveCapacity(min(lines.count, maxDisplayedLines))
        for line in lines.prefix(maxDisplayedLines) {
            let key = "\(line.kind)\u{1F}\(line.text)"
            let occurrence = occurrences[key, default: 0]
            occurrences[key] = occurrence + 1
            result.append(RenderedLine(id: "\(key)#\(occurrence)", kind: line.kind, text: line.text))
        }
        return result
    }

    var body: some View {
        let allLines = SessionDerivation.diffLines(
            old: oldText,
            new: newText,
            maxLines: Self.maxDisplayedLines
        )
        let displayed = Self.displayedLines(from: allLines)
        ScrollView(.horizontal, showsIndicators: true) {
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(displayed) { line in
                    HStack(alignment: .top, spacing: 0) {
                        Text(line.kind == " " ? " " : String(line.kind))
                            .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                            .foregroundStyle(color(for: line.kind))
                            .frame(width: 16)
                        Text(line.text.isEmpty ? " " : line.text)
                            .font(.system(size: 10.5, design: .monospaced))
                            .foregroundStyle(PGTheme.codeText)
                            .textSelection(.enabled)
                    }
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1.5)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(background(for: line.kind))
                }
            }
            .padding(.vertical, 5)
        }
        .background(PGTheme.codeBackground)
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Color.white.opacity(0.08), lineWidth: 1))
    }

    /// diff 标记符号颜色：新增绿、删除红、其余中性。
    private func color(for kind: Character) -> Color {
        switch kind {
        case "+": return Self.addedSignColor
        case "-": return Self.removedSignColor
        default: return PGTheme.muted
        }
    }

    /// diff 行背景色：新增浅绿、删除浅红、上下文透明。
    private func background(for kind: Character) -> Color {
        switch kind {
        case "+": return Self.addedRowBackground
        case "-": return Self.removedRowBackground
        default: return Color.clear
        }
    }
}
