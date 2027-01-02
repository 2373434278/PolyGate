import SwiftUI

// MARK: - Markdown 内联缓存

/// 按源文本缓存行内 Markdown 解析结果，正文与表格单元格共用同一份缓存。
@MainActor
private enum MarkdownInlineCache {
    private static var cache = BoundedCache<String, AttributedString>(maxEntries: 1024, maxCost: 1_000_000)

    static func attributed(_ raw: String) -> AttributedString {
        if let cached = cache.get(raw) { return cached }
        let attributed = (try? AttributedString(
            markdown: raw,
            options: AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        )) ?? AttributedString(raw)
        cache.set(raw, attributed, cost: raw.utf8.count * 2 + 16)
        return attributed
    }
}

// MARK: - Markdown 轻量渲染

/// 轻量 Markdown 渲染视图：支持围栏代码块、一到四级标题、无序列表、表格与行内 Markdown；
/// 代码块始终以深色代码井渲染，`json`/`text` 代码块先尝试美化 JSON。
struct MarkdownLiteView: View {
    /// 待渲染的 Markdown 源文本。
    let text: String
    /// 复制代码块回调，收到美化后的代码文本；为 `nil` 时不显示复制按钮。
    var onCopyCode: ((String) -> Void)? = nil

    private struct Block {
        let kind: Kind
        enum Kind {
            case text(String)
            case code(lang: String, body: String)
        }
    }

    @MainActor private static var blocksCache = BoundedCache<String, [Block]>(maxEntries: 256, maxCost: 2_000_000)
    @MainActor private static var textBlocksCache = BoundedCache<String, [MarkdownTextBlock]>(maxEntries: 512, maxCost: 2_000_000)

    /// 带稳定身份的块包装：由块内容与出现序号生成 id，避免使用数组下标。
    private struct IdentifiedBlock: Identifiable {
        let id: String
        let block: Block
    }

    /// 带稳定身份的正文块包装。
    private struct IdentifiedTextBlock: Identifiable {
        let id: String
        let block: MarkdownTextBlock
    }

    /// 为块内容键追加出现序号，生成重复内容也不冲突的稳定 id。
    private static func occurrenceIDs(for keys: [String]) -> [String] {
        var occurrences: [String: Int] = [:]
        return keys.map { key in
            let occurrence = occurrences[key, default: 0]
            occurrences[key] = occurrence + 1
            return "\(key)#\(occurrence)"
        }
    }

    /// 为内容片段生成稳定哈希标识，避免完整块文本进入 `ForEach` 的 id。
    private static func contentHashKey(_ parts: String...) -> String {
        var hasher = Hasher()
        for part in parts { hasher.combine(part) }
        return String(hasher.finalize())
    }

    private static func identifiedBlocks(_ blocks: [Block]) -> [IdentifiedBlock] {
        let keys: [String] = blocks.map { block in
            switch block.kind {
            case .text(let text): return "text:\(contentHashKey(text))"
            case .code(let lang, let body): return "code:\(lang):\(contentHashKey(body))"
            }
        }
        return zip(occurrenceIDs(for: keys), blocks).map { IdentifiedBlock(id: $0, block: $1) }
    }

    private static func identifiedTextBlocks(_ blocks: [MarkdownTextBlock]) -> [IdentifiedTextBlock] {
        let keys: [String] = blocks.map { block in
            switch block {
            case .heading(let level, let text): return "heading:\(level):\(contentHashKey(text))"
            case .bullet(let text): return "bullet:\(contentHashKey(text))"
            case .line(let text): return "line:\(contentHashKey(text))"
            case .table(let table): return "table:\(table.identityKey)"
            }
        }
        return zip(occurrenceIDs(for: keys), blocks).map { IdentifiedTextBlock(id: $0, block: $1) }
    }

    /// 按源文本缓存的块解析结果；按条目数与总字节成本淘汰最旧条目。
    @MainActor
    private var blocks: [Block] {
        if let cached = Self.blocksCache.get(text) { return cached }
        let parsed = Self.parseBlocks(text)
        Self.blocksCache.set(text, parsed, cost: text.utf8.count * 2 + 16)
        return parsed
    }

    /// 按源文本缓存正文分块解析结果，避免同一文本在多次 body 求值中反复逐行扫描；按成本限制保留量。
    @MainActor
    private func cachedTextBlocks(_ string: String) -> [MarkdownTextBlock] {
        if let cached = Self.textBlocksCache.get(string) { return cached }
        let parsed = parseTextBlocks(string.components(separatedBy: .newlines))
        Self.textBlocksCache.set(string, parsed, cost: string.utf8.count * 2 + 16)
        return parsed
    }

    private static func parseBlocks(_ source: String) -> [Block] {
        var result: [Block] = []
        let parts = source.components(separatedBy: "```")
        for (index, part) in parts.enumerated() {
            if index % 2 == 1 {
                var body = part
                var lang = "text"
                if let newline = body.firstIndex(of: "\n") {
                    let first = String(body[..<newline]).trimmingCharacters(in: .whitespaces)
                    if first.isEmpty {
                        body = String(body[body.index(after: newline)...])
                    } else if !first.contains(" ") {
                        lang = first
                        body = String(body[body.index(after: newline)...])
                    }
                }
                if body.hasSuffix("\n") { body.removeLast() }
                result.append(Block(kind: .code(lang: lang, body: body)))
            } else if !part.isEmpty {
                result.append(Block(kind: .text(part)))
            }
        }
        return result
    }

    var body: some View {
        let identified = Self.identifiedBlocks(blocks)
        VStack(alignment: .leading, spacing: 6) {
            ForEach(identified) { item in
                switch item.block.kind {
                case .code(let lang, let body):
                    MarkdownCodeBlockView(lang: lang, source: body, onCopyCode: onCopyCode)
                case .text(let string):
                    textView(string)
                }
            }
        }
    }

    @MainActor
    @ViewBuilder
    private func textView(_ string: String) -> some View {
        let parsed = Self.identifiedTextBlocks(cachedTextBlocks(string))
        VStack(alignment: .leading, spacing: 4) {
            ForEach(parsed) { item in
                blockView(item.block)
            }
        }
        .font(.system(size: 12.5))
        .foregroundStyle(PGTheme.inkSoft)
        .textSelection(.enabled)
        .fixedSize(horizontal: false, vertical: true)
    }

    @MainActor
    @ViewBuilder
    private func blockView(_ block: MarkdownTextBlock) -> some View {
        switch block {
        case .heading(let level, let text):
            let size: CGFloat = level == 1 ? 15 : (level == 2 ? 13.5 : (level == 3 ? 12.5 : 12))
            inline(text)
                .font(.system(size: size, weight: .semibold))
        case .bullet(let text):
            HStack(alignment: .top, spacing: 6) {
                Text("•").font(.system(size: 12)).foregroundStyle(PGTheme.muted)
                inline(text)
            }
        case .line(let text):
            inline(text)
        case .table(let table):
            MarkdownTableView(data: table)
                .padding(.vertical, 3)
        }
    }

    private func parseTextBlocks(_ lines: [String]) -> [MarkdownTextBlock] {
        var result: [MarkdownTextBlock] = []
        var index = 0
        while index < lines.count {
            let line = lines[index].trimmingCharacters(in: .whitespaces)
            if line.isEmpty {
                index += 1
                continue
            }
            if line.contains("|"), index + 1 < lines.count, lines[index + 1].contains("|"),
               let alignments = Self.tableAlignments(from: lines[index + 1]) {
                let headers = Self.normalizeCells(Self.tableCells(from: line), count: alignments.count)
                var rows: [[String]] = []
                var cursor = index + 2
                while cursor < lines.count {
                    let candidate = lines[cursor].trimmingCharacters(in: .whitespaces)
                    if candidate.isEmpty || !candidate.contains("|") { break }
                    if Self.tableAlignments(from: candidate) != nil { break }
                    rows.append(Self.normalizeCells(Self.tableCells(from: candidate), count: alignments.count))
                    cursor += 1
                }
                result.append(.table(MarkdownTableData(headers: headers, rows: rows, alignments: alignments)))
                index = cursor
                continue
            }
            if line.hasPrefix("# ") {
                result.append(.heading(1, String(line.dropFirst(2))))
            } else if line.hasPrefix("## ") {
                result.append(.heading(2, String(line.dropFirst(3))))
            } else if line.hasPrefix("### ") {
                result.append(.heading(3, String(line.dropFirst(4))))
            } else if line.hasPrefix("#### ") {
                result.append(.heading(4, String(line.dropFirst(5))))
            } else if line.hasPrefix("- ") || line.hasPrefix("* ") {
                result.append(.bullet(String(line.dropFirst(2))))
            } else {
                result.append(.line(line))
            }
            index += 1
        }
        return result
    }

    @MainActor
    private func inline(_ raw: String) -> Text {
        Text(MarkdownInlineCache.attributed(raw))
    }

    private static func tableAlignments(from raw: String) -> [MarkdownTableAlignment]? {
        let line = raw.trimmingCharacters(in: .whitespaces)
        guard line.contains("|") else { return nil }
        let cells = tableCells(from: line)
        guard !cells.isEmpty else { return nil }
        var alignments: [MarkdownTableAlignment] = []
        for cell in cells {
            var body = cell.trimmingCharacters(in: .whitespaces)
            guard !body.isEmpty else { return nil }
            let left = body.hasPrefix(":")
            let right = body.hasSuffix(":")
            if left { body.removeFirst() }
            if right, !body.isEmpty { body.removeLast() }
            guard body.count >= 3, body.allSatisfy({ $0 == "-" }) else { return nil }
            if left && right {
                alignments.append(.center)
            } else if right {
                alignments.append(.trailing)
            } else {
                alignments.append(.leading)
            }
        }
        return alignments
    }

    private static func tableCells(from raw: String) -> [String] {
        var line = raw.trimmingCharacters(in: .whitespaces)
        if line.hasPrefix("|") { line.removeFirst() }
        if line.hasSuffix("|"), !line.hasSuffix("\\|") { line.removeLast() }
        var cells: [String] = []
        var current = ""
        var escaped = false
        for character in line {
            if escaped {
                if character == "|" {
                    current.append("|")
                } else {
                    current.append("\\")
                    current.append(character)
                }
                escaped = false
            } else if character == "\\" {
                escaped = true
            } else if character == "|" {
                cells.append(current.trimmingCharacters(in: .whitespaces))
                current = ""
            } else {
                current.append(character)
            }
        }
        if escaped { current.append("\\") }
        cells.append(current.trimmingCharacters(in: .whitespaces))
        return cells
    }

    private static func normalizeCells(_ cells: [String], count: Int) -> [String] {
        if cells.count == count { return cells }
        if cells.count > count { return Array(cells.prefix(count)) }
        return cells + Array(repeating: "", count: count - cells.count)
    }
}

/// Markdown 围栏代码块：流式更新时先展示原文，停顿后再尝试美化 JSON。
private struct MarkdownCodeBlockView: View {
    let lang: String
    let source: String
    let onCopyCode: ((String) -> Void)?

    private struct FormattedCode: Equatable {
        let lang: String
        let body: String
        let rendered: String
    }

    private struct TaskKey: Hashable {
        let lang: String
        let body: String
    }

    @State private var formatted: FormattedCode? = nil

    /// 仅在防抖结果与当前输入匹配时使用格式化文本，否则展示原文。
    private var displayedCode: String {
        if let formatted, formatted.lang == lang, formatted.body == source {
            return formatted.rendered
        }
        return source
    }

    var body: some View {
        let code = displayedCode
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(lang)
                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                    .foregroundStyle(PGTheme.codeText.opacity(0.55))
                Spacer()
                if let onCopyCode {
                    Button {
                        onCopyCode(code)
                    } label: {
                        Label(PGI18n.t("copy"), systemImage: "doc.on.doc")
                            .font(.system(size: 10))
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(PGTheme.codeText.opacity(0.65))
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(Color.white.opacity(0.05))
            ScrollView(.horizontal, showsIndicators: false) {
                HighlightedCodeText(
                    text: code,
                    language: lang,
                    darkSurface: true,
                    baseColor: PGTheme.codeText
                )
                .padding(10)
            }
        }
        .background(PGTheme.codeBackground)
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(Color.white.opacity(0.08), lineWidth: 1)
        )
        .task(id: TaskKey(lang: lang, body: source)) {
            try? await Task.sleep(nanoseconds: 120_000_000)
            guard !Task.isCancelled else { return }
            let lower = lang.lowercased()
            let rendered = (lower == "json" || lower == "text")
                ? JSONTextFormatter.prettyOrOriginal(source) : source
            guard !Task.isCancelled else { return }
            formatted = FormattedCode(lang: lang, body: source, rendered: rendered)
        }
    }
}

private enum MarkdownTextBlock {
    case heading(Int, String)
    case bullet(String)
    case line(String)
    case table(MarkdownTableData)
}

private enum MarkdownTableAlignment {
    case leading, center, trailing

    var frameAlignment: Alignment {
        switch self {
        case .leading: return .leading
        case .center: return .center
        case .trailing: return .trailing
        }
    }

    var textAlignment: TextAlignment {
        switch self {
        case .leading: return .leading
        case .center: return .center
        case .trailing: return .trailing
        }
    }
}

private struct MarkdownTableData {
    let headers: [String]
    let rows: [[String]]
    let alignments: [MarkdownTableAlignment]
    let columnWidths: [CGFloat]

    init(headers: [String], rows: [[String]], alignments: [MarkdownTableAlignment]) {
        self.headers = headers
        self.rows = rows
        self.alignments = alignments
        self.columnWidths = Self.computeColumnWidths(headers: headers, rows: rows, count: alignments.count)
    }

    /// 内容派生的表格身份，用于稳定 `ForEach` id；显式编码对齐方式，避免依赖枚举反射描述。
    var identityKey: String {
        let alignmentKey = alignments.map { alignment -> String in
            switch alignment {
            case .leading: return "l"
            case .center: return "c"
            case .trailing: return "r"
            }
        }.joined(separator: ",")
        let headerKey = headers.joined(separator: "\u{1F}")
        let rowKey = rows.map { $0.joined(separator: "\u{1E}") }.joined(separator: "\u{1D}")
        var hasher = Hasher()
        hasher.combine(headerKey)
        hasher.combine(rowKey)
        hasher.combine(alignmentKey)
        return String(hasher.finalize())
    }

    private static func computeColumnWidths(headers: [String], rows: [[String]], count: Int) -> [CGFloat] {
        var widths = [CGFloat](repeating: 44, count: count)
        for column in 0..<count {
            var width: CGFloat = 44
            if column < headers.count {
                width = max(width, estimatedWidth(headers[column], bold: true) + 18)
            }
            for row in rows where column < row.count {
                width = max(width, estimatedWidth(row[column], bold: false) + 18)
            }
            widths[column] = min(280, width)
        }
        return widths
    }

    private static func estimatedWidth(_ text: String, bold: Bool) -> CGFloat {
        var width: CGFloat = 0
        for character in text {
            if character.unicodeScalars.contains(where: { $0.value >= 0x2E80 }) {
                width += bold ? 13.2 : 12.8
            } else if character == " " {
                width += 4
            } else {
                width += bold ? 7.8 : 7.4
            }
        }
        return width
    }
}

private struct MarkdownTableView: View {
    let data: MarkdownTableData

    var body: some View {
        let widths = data.columnWidths
        return ScrollView(.horizontal, showsIndicators: false) {
            VStack(alignment: .leading, spacing: 0) {
                rowView(data.headers, isHeader: true, rowIndex: -1, widths: widths)
                ForEach(Array(data.rows.enumerated()), id: \.offset) { index, cells in
                    rowView(cells, isHeader: false, rowIndex: index, widths: widths)
                }
            }
            .background(PGTheme.surface)
            .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .strokeBorder(PGTheme.border, lineWidth: 1)
            )
        }
    }

    @MainActor
    private func rowView(_ cells: [String], isHeader: Bool, rowIndex: Int, widths: [CGFloat]) -> some View {
        HStack(alignment: .top, spacing: 0) {
            ForEach(0..<data.alignments.count, id: \.self) { column in
                let value = column < cells.count ? cells[column] : ""
                let alignment = data.alignments[column]
                Text(MarkdownInlineCache.attributed(value))
                    .font(.system(size: 11.5, weight: isHeader ? .semibold : .regular))
                    .foregroundStyle(isHeader ? PGTheme.ink : PGTheme.inkSoft)
                    .multilineTextAlignment(alignment.textAlignment)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 6)
                    .frame(width: column < widths.count ? widths[column] : 60, alignment: alignment.frameAlignment)
            }
        }
        .background(isHeader ? PGTheme.metaBackground : (rowIndex % 2 == 1 ? PGTheme.neutralSoft.opacity(0.45) : Color.clear))
        .overlay(alignment: .bottom) {
            Rectangle().fill(PGTheme.border).frame(height: 1)
        }
    }

}
