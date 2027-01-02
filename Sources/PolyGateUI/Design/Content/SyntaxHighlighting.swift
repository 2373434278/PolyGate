import Foundation
import SwiftUI

// MARK: - 语法着色

private struct SyntaxPalette: @unchecked Sendable {
    let key: Color
    let string: Color
    let number: Color
    let keyword: Color
    let comment: Color
    let type: Color

    /// 始终深色的代码井 / Markdown 围栏代码块。
    static let dark = SyntaxPalette(
        key: Color(red: 0.51, green: 0.78, blue: 1.00),
        string: Color(red: 0.98, green: 0.68, blue: 0.45),
        number: Color(red: 0.82, green: 0.66, blue: 1.00),
        keyword: Color(red: 1.00, green: 0.48, blue: 0.66),
        comment: Color(red: 0.55, green: 0.60, blue: 0.67),
        type: Color(red: 0.47, green: 0.85, blue: 0.78)
    )

    /// 跟随系统深浅色的工具输入/输出浅底与协议井。
    static let adaptive = SyntaxPalette(
        key: PGTheme.dynamic(light: 0x005CC5, dark: 0x79B8FF),
        string: PGTheme.dynamic(light: 0x9A3B00, dark: 0xFFAB70),
        number: PGTheme.dynamic(light: 0x6F42C1, dark: 0xD2A8FF),
        keyword: PGTheme.dynamic(light: 0xCF222E, dark: 0xFF7B72),
        comment: PGTheme.dynamic(light: 0x6E7781, dark: 0x8B949E),
        type: PGTheme.dynamic(light: 0x0A6E5A, dark: 0x56D4DD)
    )
}

/// 基于正则的轻量语法高亮器：可跨线程调用，负责语言别名解析/自动检测、着色与结果/正则缓存。
/// 缓存由内部锁保护并按条目数与总成本淘汰最旧条目；超长文本直接跳过高亮，避免阻塞与内存膨胀。
enum SyntaxHighlighter {
    private enum Language {
        case json, swift, shell, python, javascript, typescript, html, css
    }

    private struct HighlightCacheKey: Hashable, Sendable {
        let text: String
        let language: String?
        let darkSurface: Bool
    }

    /// 线程安全的高亮/正则缓存容器：所有读写都经内部锁保护，缓存读写不持有锁执行正则与渲染。
    private final class CacheStorage: @unchecked Sendable {
        private let lock = NSLock()
        private var regexCache = BoundedCache<String, NSRegularExpression>(maxEntries: 256, maxCost: 128_000)
        private var highlightCache = BoundedCache<HighlightCacheKey, AttributedString>(maxEntries: 512, maxCost: 4_000_000)
        private var unresolvedCache = BoundedCache<HighlightCacheKey, Bool>(maxEntries: 256, maxCost: 64_000)

        func regex(_ pattern: String) -> NSRegularExpression? {
            lock.lock()
            if let cached = regexCache.get(pattern) {
                lock.unlock()
                return cached
            }
            lock.unlock()
            guard let compiled = try? NSRegularExpression(pattern: pattern) else { return nil }
            lock.lock()
            regexCache.set(pattern, compiled, cost: pattern.utf8.count + 64)
            lock.unlock()
            return compiled
        }

        func cachedHighlight(_ key: HighlightCacheKey) -> AttributedString? {
            lock.lock()
            defer { lock.unlock() }
            return highlightCache.get(key)
        }

        func storeHighlight(_ result: AttributedString, for key: HighlightCacheKey) {
            lock.lock()
            defer { lock.unlock() }
            highlightCache.set(key, result, cost: key.text.utf8.count * 2 + 64)
        }

        func isUnresolved(_ key: HighlightCacheKey) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            return unresolvedCache.get(key) != nil
        }

        func storeUnresolved(_ key: HighlightCacheKey) {
            lock.lock()
            defer { lock.unlock() }
            unresolvedCache.set(key, true, cost: key.text.utf8.count + 16)
        }
    }

    private static let cache = CacheStorage()
    /// 超过该字节数的文本跳过高亮，防止超大工具输出占用主线程与内存。
    private static let maxHighlightBytes = 64 * 1024

    /// 为文本生成带前景色的 `AttributedString`；结果按文本、语言与表面类型缓存。
    /// - Parameters:
    ///   - text: 待高亮文本；为空或超长时直接返回无装饰文本（不缓存）。
    ///   - language: 语言标识或别名；为 `nil`/空/`text`/`plain`/`plaintext` 时自动检测，
    ///     无法识别到语言时返回无装饰文本，已知语言高亮失败时回退到自动检测。
    ///   - darkSurface: 为 `true` 使用深色配色（`SyntaxPalette.dark`），否则使用跟随系统深浅色的 `adaptive`。
    /// - Returns: 着色后的结果（命中缓存时直接返回缓存实例）。
    static func attributedString(
        _ text: String,
        language: String?,
        darkSurface: Bool
    ) -> AttributedString {
        var result = AttributedString(text)
        guard !text.isEmpty, text.utf8.count <= maxHighlightBytes else { return result }
        let key = HighlightCacheKey(text: text, language: language, darkSurface: darkSurface)
        if let cached = cache.cachedHighlight(key) { return cached }
        if cache.isUnresolved(key) { return result }
        let palette = darkSurface ? SyntaxPalette.dark : SyntaxPalette.adaptive
        let languageName = (language ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let resolved: Language?
        if languageName.isEmpty || languageName == "text" || languageName == "plain" || languageName == "plaintext" {
            resolved = detect(text)
        } else {
            resolved = Self.language(for: languageName) ?? detect(text)
        }
        guard let resolved else {
            cache.storeUnresolved(key)
            return result
        }
        switch resolved {
        case .json:
            highlightJSON(text, palette: palette, into: &result)
        case .swift:
            highlightCode(text, palette: palette, language: .swift, into: &result)
        case .shell:
            highlightCode(text, palette: palette, language: .shell, into: &result)
        case .python:
            highlightCode(text, palette: palette, language: .python, into: &result)
        case .javascript:
            highlightCode(text, palette: palette, language: .javascript, into: &result)
        case .typescript:
            highlightCode(text, palette: palette, language: .typescript, into: &result)
        case .html:
            highlightHTML(text, palette: palette, into: &result)
        case .css:
            highlightCSS(text, palette: palette, into: &result)
        }
        guard !Task.isCancelled else { return AttributedString(text) }
        cache.storeHighlight(result, for: key)
        return result
    }

    /// 将常见语言名称/别名映射到内部语言枚举；未识别时返回 `nil`。
    private static func language(for name: String) -> Language? {
        switch name {
        case "json", "jsonc", "json5": return .json
        case "swift": return .swift
        case "sh", "bash", "zsh", "shell", "console", "terminal": return .shell
        case "py", "python": return .python
        case "js", "javascript", "jsx", "node": return .javascript
        case "ts", "typescript", "tsx": return .typescript
        case "html", "xml", "svg", "xhtml", "plist": return .html
        case "css", "scss", "sass", "less": return .css
        default: return nil
        }
    }

    /// 按内容启发式检测语言：`{`/`[` 开头判为 JSON，含 Swift import/func 特征判为 Swift，
    /// 含 shell shebang 判为 shell，含 HTML 标签闭合特征判为 HTML；否则返回 `nil`。
    private static func detect(_ text: String) -> Language? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let first = trimmed.first else { return nil }
        if first == "{" || first == "[" { return .json }
        if trimmed.contains("import SwiftUI") || trimmed.contains("import Foundation") || trimmed.contains("func ") && trimmed.contains("->") {
            return .swift
        }
        if trimmed.hasPrefix("#!/bin/") || trimmed.hasPrefix("#!/usr/bin/env bash") || trimmed.hasPrefix("#!/bin/zsh") {
            return .shell
        }
        if trimmed.hasPrefix("<") && (trimmed.contains("</") || trimmed.contains("/>")) { return .html }
        return nil
    }

    // MARK: JSON

    /// 高亮 JSON：字符串、数字、`true`/`false`/`null`；字符串后紧跟冒号时视为键名（`palette.key`），否则为字符串值。
    private static func highlightJSON(_ text: String, palette: SyntaxPalette, into result: inout AttributedString) {
        let pattern = #""(?:\\.|[^"\\])*"(?=\s*:)|"(?:\\.|[^"\\])*"|-?\b\d+(?:\.\d+)?(?:[eE][+-]?\d+)?\b|\b(?:true|false|null)\b"#
        let ns = text as NSString
        let whitespace: Set<unichar> = [32, 9, 10, 13]
        apply(pattern, to: text, into: &result) { token, nsRange in
            if token.hasPrefix("\"") {
                var index = nsRange.location + nsRange.length
                let length = ns.length
                while index < length, whitespace.contains(ns.character(at: index)) {
                    index += 1
                }
                let isKey = index < length && ns.character(at: index) == 58
                return isKey ? palette.key : palette.string
            }
            if token == "true" || token == "false" || token == "null" {
                return palette.keyword
            }
            return palette.number
        }
    }

    // MARK: 通用代码

    /// 通用代码高亮：按语言配置注释符号、关键字与类型集合，用单个组合正则扫描注释/字符串/
    /// 变量插值/数字/标识符，再按关键字、类型、首字母大写或后跟 `(` 判定标识符颜色。
    private static func highlightCode(
        _ text: String,
        palette: SyntaxPalette,
        language: Language,
        into result: inout AttributedString
    ) {
        let lineComment: String
        let hashComment: Bool
        let keywords: Set<String>
        let types: Set<String>

        switch language {
        case .swift:
            lineComment = "//"
            hashComment = false
            keywords = [
                "import", "struct", "class", "enum", "protocol", "extension", "func", "let", "var", "if", "else",
                "switch", "case", "default", "return", "guard", "for", "in", "while", "repeat", "break", "continue",
                "defer", "throw", "throws", "try", "catch", "do", "public", "private", "fileprivate", "internal",
                "open", "static", "final", "mutating", "nonmutating", "override", "init", "deinit", "self", "Self",
                "super", "nil", "true", "false", "async", "await", "actor", "some", "any", "where", "as", "is",
                "inout", "typealias", "associatedtype", "convenience", "required", "weak", "unowned", "lazy", "get",
                "set", "willSet", "didSet", "indirect", "nonisolated", "isolated", "macro", "package", "sending",
                "consuming", "borrowing", "distributed"
            ]
            types = [
                "String", "Int", "Double", "Float", "Bool", "Array", "Dictionary", "Set", "Optional", "View",
                "Text", "Color", "Void", "Any", "Self", "Data", "URL", "Date", "Error", "Result", "UUID", "Task"
            ]
        case .shell:
            lineComment = "#"
            hashComment = true
            keywords = [
                "if", "then", "else", "elif", "fi", "for", "do", "done", "while", "until", "case", "esac", "in",
                "function", "export", "local", "readonly", "return", "exit", "set", "unset", "source", "alias",
                "sudo", "cd", "echo", "printf", "grep", "sed", "awk", "cat", "curl", "git", "swift", "npm", "node"
            ]
            types = []
        case .python:
            lineComment = "#"
            hashComment = true
            keywords = [
                "and", "as", "assert", "async", "await", "break", "class", "continue", "def", "del", "elif", "else",
                "except", "False", "finally", "for", "from", "global", "if", "import", "in", "is", "lambda", "None",
                "nonlocal", "not", "or", "pass", "raise", "return", "True", "try", "while", "with", "yield", "self"
            ]
            types = ["str", "int", "float", "bool", "list", "dict", "set", "tuple", "Any", "Optional", "None"]
        case .javascript, .typescript:
            lineComment = "//"
            hashComment = false
            var set: Set<String> = [
                "async", "await", "break", "case", "catch", "class", "const", "continue", "debugger", "default",
                "delete", "do", "else", "export", "extends", "finally", "for", "from", "function", "if", "import",
                "in", "instanceof", "let", "new", "of", "return", "static", "super", "switch", "this", "throw",
                "try", "typeof", "var", "void", "while", "with", "yield", "true", "false", "null", "undefined"
            ]
            if language == .typescript {
                set.formUnion(["interface", "type", "enum", "namespace", "declare", "implements", "public", "private", "protected", "readonly", "as", "any", "unknown", "never", "number", "string", "boolean", "object", "keyof", "infer", "is", "satisfies"])
            }
            keywords = set
            types = ["Array", "Object", "String", "Number", "Boolean", "Promise", "Map", "Set", "Record", "Partial", "Date", "Error", "JSON"]
        case .html, .css, .json:
            return
        }

        var alternatives: [String] = []
        if lineComment == "//" {
            alternatives.append(#"/\*[\s\S]*?\*/"#)
            alternatives.append(#"//[^\n]*"#)
        }
        if hashComment {
            alternatives.append(#"(?m)(?:^|(?<=\s))#[^\n]*"#)
        }
        alternatives.append(#""""[\s\S]*?""""#)
        alternatives.append(#""(?:\\.|[^"\\])*""#)
        alternatives.append(#"'(?:\\.|[^'\\])*'"#)
        if language == .javascript || language == .typescript {
            alternatives.append(#"`(?:\\.|[^`\\])*`"#)
        }
        if language == .shell {
            alternatives.append(#"\$\{?[A-Za-z_][A-Za-z0-9_]*\}?"#)
        }
        alternatives.append(#"\b\d+(?:\.\d+)?\b"#)
        alternatives.append(#"\b[A-Za-z_][A-Za-z0-9_]*\b"#)
        let pattern = alternatives.joined(separator: "|")
        let ns = text as NSString

        apply(pattern, to: text, into: &result) { token, nsRange in
            if token.hasPrefix("//") || token.hasPrefix("/*") || (hashComment && token.hasPrefix("#")) {
                return palette.comment
            }
            if token.hasPrefix("\"") || token.hasPrefix("'") || token.hasPrefix("`") {
                return palette.string
            }
            if token.hasPrefix("$") {
                return palette.type
            }
            if let first = token.first, first.isNumber {
                return palette.number
            }
            if keywords.contains(token) {
                return palette.keyword
            }
            if types.contains(token) {
                return palette.type
            }
            // 类型名（首字母大写）与函数调用
            if let first = token.first, first.isUppercase {
                return palette.type
            }
            var index = nsRange.location + nsRange.length
            while index < ns.length, ns.character(at: index) == 32 || ns.character(at: index) == 9 {
                index += 1
            }
            if index < ns.length, ns.character(at: index) == 40 {
                return palette.type
            }
            return nil
        }
    }

    // MARK: HTML / CSS

    /// 高亮 HTML/XML：标签与注释整体着色，标签内属性名与属性值分别着色。
    private static func highlightHTML(_ text: String, palette: SyntaxPalette, into result: inout AttributedString) {
        apply(#"<!--[\s\S]*?-->|</?[A-Za-z][A-Za-z0-9:_-]*|/?>"#, to: text, into: &result) { token, _ in
            token.hasPrefix("<!--") ? palette.comment : palette.type
        }
        apply(#"\s[A-Za-z_:][A-Za-z0-9_:.-]*(?=\s*=)"#, to: text, into: &result) { _, _ in palette.key }
        apply(#""(?:\\.|[^"\\])*"|'(?:\\.|[^'\\])*'"#, to: text, into: &result) { _, _ in palette.string }
    }

    /// 高亮 CSS：用单个组合正则同时匹配注释、字符串、十六进制颜色/带单位的数值、属性名与 `@` 规则，
    /// 保证字符串或注释内的内容不会被后续着色覆盖。
    private static func highlightCSS(_ text: String, palette: SyntaxPalette, into result: inout AttributedString) {
        let pattern = #"/\*[\s\S]*?\*/|"(?:\\.|[^"\\])*"|'(?:\\.|[^'\\])*'|#[0-9A-Fa-f]{3,8}\b|\b\d+(?:\.\d+)?(?:px|em|rem|%|vh|vw|pt|s|ms)?\b|[A-Za-z-]+(?=\s*:)|@[A-Za-z-]+"#
        apply(pattern, to: text, into: &result) { token, _ in
            if token.hasPrefix("/*") { return palette.comment }
            if token.hasPrefix("\"") || token.hasPrefix("'") { return palette.string }
            if token.hasPrefix("@") { return palette.keyword }
            if token.hasPrefix("#") || token.first?.isNumber == true { return palette.number }
            return palette.key
        }
    }

    // MARK: 正则辅助

    /// 对文本应用一个正则；将每个非空匹配交给 `color` 决定前景色并写入结果对应范围，
    /// `color` 返回 `nil`、范围为空或匹配边界未对齐字符边界时跳过该匹配。
    /// 每次调用只遍历一次文本与结果建立 UTF-16 偏移到 `AttributedString.Index` 的映射，
    /// 再以二分查找定位每个匹配，避免按匹配数重复从头计算索引。
    private static func apply(
        _ pattern: String,
        to text: String,
        into result: inout AttributedString,
        color: (String, NSRange) -> Color?
    ) {
        guard let regex = regex(pattern) else { return }
        let ns = text as NSString
        let matches = regex.matches(in: text, options: [], range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return }
        var utf16Offsets: [Int] = []
        var attributedIndices: [AttributedString.Index] = []
        utf16Offsets.reserveCapacity(text.count + 1)
        attributedIndices.reserveCapacity(text.count + 1)
        var offset = 0
        var characterIterator = text.makeIterator()
        var indexIterator = result.characters.indices.makeIterator()
        while let character = characterIterator.next(), let attributedIndex = indexIterator.next() {
            utf16Offsets.append(offset)
            attributedIndices.append(attributedIndex)
            offset += character.utf16.count
        }
        utf16Offsets.append(offset)
        attributedIndices.append(result.characters.endIndex)

        func boundaryIndex(forUTF16Offset target: Int) -> Int? {
            var low = 0
            var high = utf16Offsets.count - 1
            while low <= high {
                let mid = (low + high) / 2
                let value = utf16Offsets[mid]
                if value == target { return mid }
                if value < target { low = mid + 1 } else { high = mid - 1 }
            }
            return nil
        }

        for match in matches {
            if Task.isCancelled { return }
            guard match.range.length > 0 else { continue }
            let token = ns.substring(with: match.range)
            guard let color = color(token, match.range) else { continue }
            let end = match.range.location + match.range.length
            guard let lowerBoundary = boundaryIndex(forUTF16Offset: match.range.location),
                  let upperBoundary = boundaryIndex(forUTF16Offset: end),
                  lowerBoundary < upperBoundary else {
                continue
            }
            result[attributedIndices[lowerBoundary]..<attributedIndices[upperBoundary]].foregroundColor = color
        }
    }

    /// 获取编译后的正则以供复用；编译失败返回 `nil`，缓存按条目数与总成本淘汰最旧条目。
    private static func regex(_ pattern: String) -> NSRegularExpression? {
        cache.regex(pattern)
    }
}

private struct HighlightTaskKey: Hashable {
    let text: String
    let language: String?
    let darkSurface: Bool
}

/// 带语法着色的等宽文本。
struct HighlightedCodeText: View {
    /// 待展示文本；语法高亮结果按文本与配色缓存。
    let text: String
    /// 语言标识或别名；为 `nil` 时由 `SyntaxHighlighter` 自动检测。
    var language: String? = nil
    /// 是否使用深色表面配色；同时决定默认前景色。默认 `true`。
    var darkSurface: Bool = true
    /// 基础前景色；为 `nil` 时按 `darkSurface` 选用 `PGTheme.codeText` 或 `PGTheme.softCaption`。
    var baseColor: Color? = nil
    /// 高亮前的防抖等待时间（纳秒）；默认 120ms 合并流式更新，已格式化的静态代码块传 `0`。
    var debounceNanoseconds: UInt64 = 120_000_000
    @State private var highlightedKey: HighlightTaskKey?
    @State private var highlightedAttributed: AttributedString?

    var body: some View {
        let key = HighlightTaskKey(text: text, language: language, darkSurface: darkSurface)
        Group {
            if highlightedKey == key, let attributed = highlightedAttributed {
                Text(attributed)
            } else {
                Text(text)
            }
        }
        .font(.system(size: 11.5, design: .monospaced))
        .foregroundStyle(baseColor ?? (darkSurface ? PGTheme.codeText : PGTheme.softCaption))
        .textSelection(.enabled)
        .lineSpacing(2)
        .fixedSize(horizontal: true, vertical: true)
        .task(id: key) {
            // 流式更新期间先渲染纯文本；停顿后再把完整文本高亮放到后台线程，避免主线程阻塞。
            if debounceNanoseconds > 0 {
                try? await Task.sleep(nanoseconds: debounceNanoseconds)
                guard !Task.isCancelled else { return }
            }
            let snapshotText = text
            let snapshotLanguage = language
            let snapshotDarkSurface = darkSurface
            let highlightTask = Task.detached(priority: .userInitiated) {
                SyntaxHighlighter.attributedString(
                    snapshotText,
                    language: snapshotLanguage,
                    darkSurface: snapshotDarkSurface
                )
            }
            let attributed = await withTaskCancellationHandler {
                await highlightTask.value
            } onCancel: {
                highlightTask.cancel()
            }
            guard !Task.isCancelled else { return }
            highlightedAttributed = attributed
            highlightedKey = key
        }
    }
}
