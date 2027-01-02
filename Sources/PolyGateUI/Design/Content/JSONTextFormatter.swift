import Foundation

// MARK: - JSON 格式化

/// 标准美化 JSON：2 空格缩进、key 排序、`"key": value`（不输出 JSONSerialization 的 `"key" : value`）。
/// 解析器保留原始数字/字符串字面量，避免经 `JSONSerialization` 往返造成数字精度或格式变化。
enum JSONTextFormatter {
    /// 单次格式化的最大输入字节数；超过后不做同步解析，直接返回原文本。
    private static let maxInputBytes = 128 * 1024
    /// 格式化结果的最大字节数；超过后返回 `nil`，避免深层缩进放大导致内存膨胀。
    private static let maxOutputBytes = 1_000_000
    /// 最大嵌套容器层数；超过后解析失败并返回 `nil`，避免深层输入导致栈溢出。
    private static let maxDepth = 128
    /// 线程安全的格式化结果缓存，后台任务可与主线程并发读取。
    private static let prettyCache = PrettyCache()

    /// 以锁保护的有界格式化缓存，使 `pretty` 可在后台任务中安全调用。
    private final class PrettyCache: @unchecked Sendable {
        private let lock = NSLock()
        private var cache = BoundedCache<String, String>(maxEntries: 128, maxCost: 4_000_000)

        func get(_ key: String) -> String? {
            lock.lock()
            defer { lock.unlock() }
            return cache.get(key)
        }

        func set(_ key: String, _ value: String, cost: Int) {
            lock.lock()
            defer { lock.unlock() }
            cache.set(key, value, cost: cost)
        }
    }

    /// 快速判断首个非空白字符是否为对象/数组起始符，避免对普通文本做完整裁剪与 JSON 解析。
    static func looksLikeJSON(_ text: String) -> Bool {
        guard let first = text.first(where: { !$0.isWhitespace }) else { return false }
        return first == "{" || first == "["
    }

    /// 仅对顶层对象/数组格式化；非 JSON、顶层标量、超长或过深输入返回 nil。
    static func pretty(_ text: String) -> String? {
        guard looksLikeJSON(text), text.utf8.count <= maxInputBytes else { return nil }
        if let cached = prettyCache.get(text) { return cached }
        guard let result = computePretty(text) else { return nil }
        prettyCache.set(text, result, cost: text.utf8.count + result.utf8.count)
        return result
    }

    /// 输入任意 JSON 文本，返回美化结果；失败时返回原文本。
    static func prettyOrOriginal(_ text: String) -> String {
        pretty(text) ?? text
    }

    private static func computePretty(_ text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let first = trimmed.first, first == "{" || first == "[" else { return nil }
        var parser = Parser(bytes: Array(trimmed.utf8))
        guard let value = parser.parseDocument(maxDepth: maxDepth) else { return nil }
        var renderer = Renderer(maxBytes: maxOutputBytes)
        renderer.render(value, indent: 0)
        return renderer.exceeded ? nil : renderer.output
    }

    // MARK: 值模型

    private struct JSONString {
        /// 包含引号的原始字面量，保留所有转义写法。
        let raw: String
        /// 解码后的字符串内容，仅用于对象 key 排序。
        let decoded: String
    }

    private indirect enum JSONValue {
        struct Member {
            let key: JSONString
            let value: JSONValue
        }

        case object([Member])
        case array([JSONValue])
        case scalar(String)
    }

    // MARK: 解析

    private struct Parser {
        let bytes: [UInt8]
        var index = 0

        init(bytes: [UInt8]) {
            self.bytes = bytes
        }

        mutating func parseDocument(maxDepth: Int) -> JSONValue? {
            skipWhitespace()
            guard let value = parseValue(depth: 0, maxDepth: maxDepth) else { return nil }
            skipWhitespace()
            guard index == bytes.count else { return nil }
            return value
        }

        private mutating func skipWhitespace() {
            while index < bytes.count, isWhitespace(bytes[index]) {
                index += 1
            }
        }

        private mutating func parseValue(depth: Int, maxDepth: Int) -> JSONValue? {
            skipWhitespace()
            guard index < bytes.count else { return nil }
            switch bytes[index] {
            case 0x7B: // {
                guard depth < maxDepth else { return nil }
                return parseObject(depth: depth + 1, maxDepth: maxDepth)
            case 0x5B: // [
                guard depth < maxDepth else { return nil }
                return parseArray(depth: depth + 1, maxDepth: maxDepth)
            case 0x22: // "
                guard let string = parseString() else { return nil }
                return .scalar(string.raw)
            case 0x74: // t
                return parseLiteral("true")
            case 0x66: // f
                return parseLiteral("false")
            case 0x6E: // n
                return parseLiteral("null")
            case 0x2D, 0x30...0x39: // - or digit
                return parseNumber()
            default:
                return nil
            }
        }

        private mutating func parseObject(depth: Int, maxDepth: Int) -> JSONValue? {
            index += 1 // consume {
            skipWhitespace()
            var members: [JSONValue.Member] = []
            if index < bytes.count, bytes[index] == 0x7D { // }
                index += 1
                return .object(members)
            }
            while true {
                skipWhitespace()
                guard index < bytes.count, bytes[index] == 0x22, let key = parseString(decodeContents: true) else { return nil }
                skipWhitespace()
                guard index < bytes.count, bytes[index] == 0x3A else { return nil } // :
                index += 1
                guard let value = parseValue(depth: depth, maxDepth: maxDepth) else { return nil }
                members.append(JSONValue.Member(key: key, value: value))
                skipWhitespace()
                guard index < bytes.count else { return nil }
                if bytes[index] == 0x2C { // ,
                    index += 1
                    continue
                }
                if bytes[index] == 0x7D { // }
                    index += 1
                    return .object(members)
                }
                return nil
            }
        }

        private mutating func parseArray(depth: Int, maxDepth: Int) -> JSONValue? {
            index += 1 // consume [
            skipWhitespace()
            var values: [JSONValue] = []
            if index < bytes.count, bytes[index] == 0x5D { // ]
                index += 1
                return .array(values)
            }
            while true {
                guard let value = parseValue(depth: depth, maxDepth: maxDepth) else { return nil }
                values.append(value)
                skipWhitespace()
                guard index < bytes.count else { return nil }
                if bytes[index] == 0x2C { // ,
                    index += 1
                    continue
                }
                if bytes[index] == 0x5D { // ]
                    index += 1
                    return .array(values)
                }
                return nil
            }
        }

        private mutating func parseLiteral(_ literal: String) -> JSONValue? {
            let literalBytes = Array(literal.utf8)
            guard index + literalBytes.count <= bytes.count else { return nil }
            for offset in 0..<literalBytes.count where bytes[index + offset] != literalBytes[offset] {
                return nil
            }
            index += literalBytes.count
            return .scalar(literal)
        }

        private mutating func parseNumber() -> JSONValue? {
            let start = index
            if bytes[index] == 0x2D { // -
                index += 1
                guard index < bytes.count else { return nil }
            }
            if index < bytes.count, bytes[index] == 0x30 { // 0
                index += 1
                if index < bytes.count, isDigit(bytes[index]) { return nil }
            } else if index < bytes.count, isDigit(bytes[index]) {
                index += 1
                while index < bytes.count, isDigit(bytes[index]) {
                    index += 1
                }
            } else {
                return nil
            }
            if index < bytes.count, bytes[index] == 0x2E { // .
                index += 1
                guard index < bytes.count, isDigit(bytes[index]) else { return nil }
                while index < bytes.count, isDigit(bytes[index]) {
                    index += 1
                }
            }
            if index < bytes.count, bytes[index] == 0x65 || bytes[index] == 0x45 { // e/E
                index += 1
                if index < bytes.count, bytes[index] == 0x2B || bytes[index] == 0x2D { // +/-
                    index += 1
                }
                guard index < bytes.count, isDigit(bytes[index]) else { return nil }
                while index < bytes.count, isDigit(bytes[index]) {
                    index += 1
                }
            }
            return .scalar(String(decoding: bytes[start..<index], as: UTF8.self))
        }

        /// 解析字符串字面量；仅对象 key 需要解码内容（`decodeContents == true`），字符串值只保留原始字面量。
        private mutating func parseString(decodeContents: Bool = false) -> JSONString? {
            let start = index
            index += 1 // consume opening quote
            var decodedBytes: [UInt8] = []
            while index < bytes.count {
                let byte = bytes[index]
                if byte == 0x22 { // closing quote
                    index += 1
                    let raw = String(decoding: bytes[start..<index], as: UTF8.self)
                    let decoded = decodeContents ? String(decoding: decodedBytes, as: UTF8.self) : ""
                    return JSONString(raw: raw, decoded: decoded)
                }
                if byte == 0x5C { // backslash
                    index += 1
                    guard index < bytes.count else { return nil }
                    let escape = bytes[index]
                    index += 1
                    switch escape {
                    case 0x22: if decodeContents { decodedBytes.append(0x22) } // "
                    case 0x5C: if decodeContents { decodedBytes.append(0x5C) } // \
                    case 0x2F: if decodeContents { decodedBytes.append(0x2F) } // /
                    case 0x62: if decodeContents { decodedBytes.append(0x08) } // b
                    case 0x66: if decodeContents { decodedBytes.append(0x0C) } // f
                    case 0x6E: if decodeContents { decodedBytes.append(0x0A) } // n
                    case 0x72: if decodeContents { decodedBytes.append(0x0D) } // r
                    case 0x74: if decodeContents { decodedBytes.append(0x09) } // t
                    case 0x75: // u
                        guard let scalar = parseUnicodeEscape() else { return nil }
                        if decodeContents { decodedBytes.append(contentsOf: String(scalar).utf8) }
                    default:
                        return nil
                    }
                    continue
                }
                if byte < 0x20 { return nil }
                if decodeContents { decodedBytes.append(byte) }
                index += 1
            }
            return nil
        }

        /// 解析 `\uXXXX`（`u` 已被消费）并处理代理对；非法转义或孤立代理项返回 nil。
        private mutating func parseUnicodeEscape() -> UnicodeScalar? {
            guard let first = parseHex4() else { return nil }
            if (0xD800...0xDBFF).contains(first) {
                guard index + 2 <= bytes.count, bytes[index] == 0x5C, bytes[index + 1] == 0x75 else { return nil }
                index += 2
                guard let second = parseHex4(), (0xDC00...0xDFFF).contains(second) else { return nil }
                let combined = 0x10000 + ((first - 0xD800) << 10) + (second - 0xDC00)
                return UnicodeScalar(combined)
            }
            if (0xDC00...0xDFFF).contains(first) { return nil }
            return UnicodeScalar(first)
        }

        private mutating func parseHex4() -> UInt32? {
            guard index + 4 <= bytes.count else { return nil }
            var value: UInt32 = 0
            for _ in 0..<4 {
                let byte = bytes[index]
                index += 1
                let digit: UInt32
                switch byte {
                case 0x30...0x39: digit = UInt32(byte - 0x30)
                case 0x41...0x46: digit = UInt32(byte - 0x41 + 10)
                case 0x61...0x66: digit = UInt32(byte - 0x61 + 10)
                default: return nil
                }
                value = (value << 4) | digit
            }
            return value
        }

        private func isWhitespace(_ byte: UInt8) -> Bool {
            byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D
        }

        private func isDigit(_ byte: UInt8) -> Bool {
            byte >= 0x30 && byte <= 0x39
        }
    }

    // MARK: 渲染

    /// 流式渲染器：累积输出并在超出字节上限时停止，避免深层或超大 JSON 造成中间字符串分配与内存膨胀。
    private struct Renderer {
        let maxBytes: Int
        var output = ""
        var exceeded = false

        init(maxBytes: Int) {
            self.maxBytes = maxBytes
        }

        mutating func render(_ value: JSONValue, indent: Int) {
            guard !exceeded else { return }
            switch value {
            case .object(let members):
                guard !members.isEmpty else { append("{}"); return }
                let pad = String(repeating: " ", count: indent + 2)
                let closing = String(repeating: " ", count: indent)
                let sorted = members.enumerated().sorted { lhs, rhs in
                    if lhs.element.key.decoded != rhs.element.key.decoded {
                        return lhs.element.key.decoded < rhs.element.key.decoded
                    }
                    if lhs.element.key.raw != rhs.element.key.raw {
                        return lhs.element.key.raw < rhs.element.key.raw
                    }
                    return lhs.offset < rhs.offset
                }
                append("{\n")
                for (offset, item) in sorted.enumerated() {
                    guard !exceeded else { return }
                    if offset > 0 { append(",\n") }
                    append(pad)
                    append(item.element.key.raw)
                    append(": ")
                    render(item.element.value, indent: indent + 2)
                }
                append("\n")
                append(closing)
                append("}")
            case .array(let values):
                guard !values.isEmpty else { append("[]"); return }
                let pad = String(repeating: " ", count: indent + 2)
                let closing = String(repeating: " ", count: indent)
                append("[\n")
                for (offset, item) in values.enumerated() {
                    guard !exceeded else { return }
                    if offset > 0 { append(",\n") }
                    append(pad)
                    render(item, indent: indent + 2)
                }
                append("\n")
                append(closing)
                append("]")
            case .scalar(let raw):
                append(raw)
            }
        }

        private mutating func append(_ text: String) {
            guard !exceeded else { return }
            if output.utf8.count + text.utf8.count > maxBytes {
                exceeded = true
                return
            }
            output.append(text)
        }
    }
}
