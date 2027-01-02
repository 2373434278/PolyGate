import SwiftUI

// MARK: - 代码块

/// 始终深色的代码井（与原型保持一致）；自动美化并高亮 JSON，其他语言自动检测。
struct PGCodeBlock: View {
    /// 原始文本；若为 JSON 会被美化后展示。
    let text: String
    /// 最大高度；为 `nil` 时不限制。内容高度超出时 `ViewThatFits` 切换为双向滚动。
    var maxHeight: CGFloat? = nil
    /// 是否使用浅色表面（默认深色代码井）。
    var light: Bool = false
    /// 显式语言标识；显式为 `json` 或未指定但可解析为 JSON 时按 JSON 高亮，其余按给定语言高亮。
    var language: String? = nil
    /// 复制回调，收到实际展示的文本；为 `nil` 时不显示复制按钮。
    var onCopy: ((String) -> Void)? = nil

    /// 防抖后缓存的格式化结果；附带生成时的输入，输入变化时立即回退到原始文本。
    private struct DisplayContent: Equatable {
        let source: String
        let language: String?
        let rendered: String
        let renderedLanguage: String?
    }

    /// `.task(id:)` 的输入标识，仅包含会改变展示文本的字段。
    private struct FormatTaskKey: Hashable {
        let text: String
        let language: String?
    }

    @State private var display: DisplayContent? = nil

    /// 计算展示文本与语言：显式 `json` 或未指定语言但能成功美化时返回格式化后的 JSON，否则原样返回。
    /// 纯函数，不访问视图状态，可在后台任务中执行。
    private nonisolated static func resolvedDisplay(_ text: String, language: String?) -> (text: String, language: String?) {
        if let language {
            if language.lowercased() == "json", JSONTextFormatter.looksLikeJSON(text),
               let pretty = JSONTextFormatter.pretty(text) {
                return (pretty, "json")
            }
            return (text, language)
        }
        if JSONTextFormatter.looksLikeJSON(text), let pretty = JSONTextFormatter.pretty(text) {
            return (pretty, "json")
        }
        return (text, nil)
    }

    /// 当前展示内容：仅在缓存结果与当前输入匹配时使用格式化结果，否则先展示原文。
    private var currentContent: (text: String, language: String?) {
        if let display, display.source == text, display.language == language {
            return (display.rendered, display.renderedLanguage)
        }
        return (text, language)
    }

    var body: some View {
        let content = currentContent
        let highlightDebounce: UInt64 = (display?.source == text && display?.language == language) ? 0 : 120_000_000
        ZStack(alignment: .topTrailing) {
            ViewThatFits(in: .vertical) {
                ScrollView(.horizontal, showsIndicators: true) {
                    codeText(content, debounceNanoseconds: highlightDebounce)
                }
                .fixedSize(horizontal: false, vertical: true)
                ScrollView(.vertical, showsIndicators: true) {
                    ScrollView(.horizontal, showsIndicators: true) {
                        codeText(content, debounceNanoseconds: highlightDebounce)
                    }
                }
            }
            .padding(.top, onCopy == nil ? 0 : 22)
            .frame(maxHeight: maxHeight)
            .background(light ? PGTheme.metaBackground : PGTheme.codeBackground)
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(light ? PGTheme.border : Color.white.opacity(0.08), lineWidth: 1)
            )

            if let onCopy {
                Button {
                    onCopy(content.text)
                } label: {
                    Image(systemName: "doc.on.doc")
                }
                .buttonStyle(PGIconButtonStyle(tint: light ? PGTheme.muted : PGTheme.codeText.opacity(0.8)))
                .padding(4)
            }
        }
        .task(id: FormatTaskKey(text: text, language: language)) {
            // 流式更新期间先展示原文；停顿后再格式化完整 JSON，避免每个增量都同步解析。
            try? await Task.sleep(nanoseconds: 120_000_000)
            guard !Task.isCancelled else { return }
            let snapshotText = text
            let snapshotLanguage = language
            let rendered = await Task.detached(priority: .userInitiated) {
                Self.resolvedDisplay(snapshotText, language: snapshotLanguage)
            }.value
            guard !Task.isCancelled else { return }
            display = DisplayContent(
                source: snapshotText,
                language: snapshotLanguage,
                rendered: rendered.text,
                renderedLanguage: rendered.language
            )
        }
    }

    private func codeText(_ content: (text: String, language: String?), debounceNanoseconds: UInt64) -> some View {
        HighlightedCodeText(
            text: content.text,
            language: content.language,
            darkSurface: !light,
            baseColor: light ? PGTheme.softCaption : PGTheme.codeText,
            debounceNanoseconds: debounceNanoseconds
        )
        .padding(11)
    }
}
