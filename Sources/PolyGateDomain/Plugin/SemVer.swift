import Foundation

/// 严格语义化版本（`major.minor.patch[-prerelease][+build]`），仅接受 ASCII 数字与标识符。
public struct SemVer: Hashable, Sendable, Comparable, CustomStringConvertible {
    /// 主版本号。
    public let major: Int
    /// 次版本号。
    public let minor: Int
    /// 修订号。
    public let patch: Int
    /// 预发布标识符列表；空表示正式版。
    public let prerelease: [String]

    /// 直接构造版本（调用方需保证各段非负且预发布标识符合法）；解析外部输入请使用 `init?(_:)`。
    public init(major: Int, minor: Int, patch: Int, prerelease: [String] = []) {
        self.major = major
        self.minor = minor
        self.patch = patch
        self.prerelease = prerelease
    }

    /// 解析语义化版本字符串；非法格式返回 `nil`。
    ///
    /// 拒绝前导 `v`、空白、缺段、数字前导零（`01`）、越界数字与非法标识符字符。
    /// - Parameter raw: 待解析字符串。
    public init?(_ raw: String) {
        guard !raw.isEmpty, raw.utf8.count <= 128, !raw.contains(where: { $0.isWhitespace }) else {
            return nil
        }
        var mainAndPrerelease = raw
        if let plusIndex = mainAndPrerelease.firstIndex(of: "+") {
            let build = mainAndPrerelease[mainAndPrerelease.index(after: plusIndex)...]
            guard Self.isValidIdentifiers(build, allowNumericLeadingZeros: true) else { return nil }
            mainAndPrerelease = String(mainAndPrerelease[..<plusIndex])
        }
        var core = mainAndPrerelease
        var prereleaseParts: [String] = []
        if let dashIndex = mainAndPrerelease.firstIndex(of: "-") {
            let pre = mainAndPrerelease[mainAndPrerelease.index(after: dashIndex)...]
            guard Self.isValidIdentifiers(pre, allowNumericLeadingZeros: false) else { return nil }
            prereleaseParts = pre.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
            core = String(mainAndPrerelease[..<dashIndex])
        }
        let numericParts = core.split(separator: ".", omittingEmptySubsequences: false)
        guard numericParts.count == 3 else { return nil }
        var numbers: [Int] = []
        for part in numericParts {
            guard let number = Self.parseNumericIdentifier(String(part), allowLeadingZeros: false) else {
                return nil
            }
            numbers.append(number)
        }
        self.major = numbers[0]
        self.minor = numbers[1]
        self.patch = numbers[2]
        self.prerelease = prereleaseParts
    }

    /// 规范字符串描述（保留预发布标识符）。
    public var description: String {
        let base = "\(major).\(minor).\(patch)"
        return prerelease.isEmpty ? base : "\(base)-\(prerelease.joined(separator: "."))"
    }

    /// 语义化版本比较：正式版高于预发布版；预发布标识符按数字/字典序逐段比较。
    public static func < (lhs: SemVer, rhs: SemVer) -> Bool {
        if lhs.major != rhs.major { return lhs.major < rhs.major }
        if lhs.minor != rhs.minor { return lhs.minor < rhs.minor }
        if lhs.patch != rhs.patch { return lhs.patch < rhs.patch }
        if lhs.prerelease.isEmpty && rhs.prerelease.isEmpty { return false }
        if lhs.prerelease.isEmpty { return false }
        if rhs.prerelease.isEmpty { return true }
        for (left, right) in zip(lhs.prerelease, rhs.prerelease) {
            if left == right { continue }
            let leftNumeric = Self.isNumericIdentifier(left)
            let rightNumeric = Self.isNumericIdentifier(right)
            if leftNumeric && rightNumeric {
                return Self.numericIdentifierIsLess(left, right)
            }
            if leftNumeric != rightNumeric {
                return leftNumeric
            }
            return left < right
        }
        return lhs.prerelease.count < rhs.prerelease.count
    }

    /// 校验点分隔标识符序列。
    private static func isValidIdentifiers(_ text: Substring, allowNumericLeadingZeros: Bool) -> Bool {
        guard !text.isEmpty else { return false }
        for identifier in text.split(separator: ".", omittingEmptySubsequences: false) {
            guard !identifier.isEmpty else { return false }
            for scalar in identifier.unicodeScalars {
                let isDigit = scalar.value >= 48 && scalar.value <= 57
                let isUpper = scalar.value >= 65 && scalar.value <= 90
                let isLower = scalar.value >= 97 && scalar.value <= 122
                let isHyphen = scalar.value == 45
                guard isDigit || isUpper || isLower || isHyphen else { return false }
            }
            if isNumericIdentifier(String(identifier)) {
                guard parseNumericIdentifier(String(identifier), allowLeadingZeros: allowNumericLeadingZeros) != nil else {
                    return false
                }
            }
        }
        return true
    }

    /// 数字标识符解析：按 semver 规则拒绝前导零（除 `"0"` 本身）与超出 `Int` 的值。
    private static func parseNumericIdentifier(_ text: String, allowLeadingZeros: Bool) -> Int? {
        guard !text.isEmpty, text.allSatisfy({ $0 >= "0" && $0 <= "9" }) else { return nil }
        if !allowLeadingZeros && text.count > 1 && text.hasPrefix("0") { return nil }
        guard let value = Int(text), value >= 0 else { return nil }
        return value
    }

    /// 比较两个数字标识符：按长度再按字典序，避免超出 `Int` 的大数字触发溢出。
    private static func numericIdentifierIsLess(_ left: String, _ right: String) -> Bool {
        if left.count != right.count { return left.count < right.count }
        return left < right
    }

    /// 是否为纯数字标识符。
    private static func isNumericIdentifier(_ text: String) -> Bool {
        !text.isEmpty && text.allSatisfy({ $0 >= "0" && $0 <= "9" })
    }
}

/// 版本约束解析错误。
public enum VersionConstraintError: Error, Equatable, Sendable, LocalizedError {
    /// 约束为空。
    case empty
    /// 约束语法非法（不支持的运算符或分隔符）。
    case invalidSyntax(String)
    /// 版本号非法。
    case invalidVersion(String)
    /// 比较项数量超过上限。
    case tooManyTerms

    /// 可读错误描述。
    public var errorDescription: String? {
        switch self {
        case .empty: return "版本约束不能为空"
        case .invalidSyntax(let token): return "不支持的版本约束语法：\(token)"
        case .invalidVersion(let text): return "非法版本号：\(text)"
        case .tooManyTerms: return "版本约束比较项过多"
        }
    }
}

/// 版本约束（仅支持 `>=`、`>`、`<=`、`<`、`=` 与 `&&`/空白分隔的组合）。非法语法一律拒绝。
public struct VersionConstraint: Sendable, Equatable, Hashable {
    /// 单个比较项。
    public struct Term: Sendable, Equatable, Hashable {
        /// 比较运算符。
        public enum Operator: String, Sendable, Equatable, Hashable {
            /// `=`
            case equal = "="
            /// `>`
            case greaterThan = ">"
            /// `>=`
            case greaterThanOrEqual = ">="
            /// `<`
            case lessThan = "<"
            /// `<=`
            case lessThanOrEqual = "<="
        }

        /// 运算符。
        public let op: Operator
        /// 比较版本。
        public let version: SemVer

        /// 创建比较项。
        public init(op: Operator, version: SemVer) {
            self.op = op
            self.version = version
        }

        /// 判断给定版本是否满足该比较项。
        public func isSatisfied(by version: SemVer) -> Bool {
            switch op {
            case .equal: return version == self.version
            case .greaterThan: return version > self.version
            case .greaterThanOrEqual: return version >= self.version
            case .lessThan: return version < self.version
            case .lessThanOrEqual: return version <= self.version
            }
        }
    }

    /// 约束比较项最大数量，避免超长约束拖慢/绕过校验。
    public static let maxTerms = 16

    /// 全部比较项；所有比较项必须同时满足。
    public let terms: [Term]

    /// 解析版本约束字符串。
    ///
    /// 支持空白或 `&&` 分隔的比较项，例如 `>=1.5.0 <2.0.0`、`>=1.5.0&&<2.0.0`、`=1.5.0`。
    /// 运算符与版本号之间允许空白；不支持的语法（`^`、`~`、`||`、通配符）立即失败。
    /// - Parameter raw: 约束字符串。
    /// - Throws: `VersionConstraintError`（空约束、非法语法、非法版本、比较项过多）。
    public init(_ raw: String) throws {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw VersionConstraintError.empty }
        guard !trimmed.hasPrefix("&&"), !trimmed.hasSuffix("&&") else {
            throw VersionConstraintError.invalidSyntax(raw)
        }
        var normalized = trimmed.replacingOccurrences(of: "&&", with: " ")
        guard !normalized.contains("&"), !normalized.contains("|") else {
            throw VersionConstraintError.invalidSyntax(raw)
        }
        // 按任意 Unicode 空白切分，兼容 CRLF、换页符与 NBSP 等分隔符。
        let tokens = normalized.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard !tokens.isEmpty else { throw VersionConstraintError.empty }
        var parsed: [Term] = []
        var index = 0
        while index < tokens.count {
            let token = tokens[index]
            index += 1
            var opText = ""
            var versionText = token
            for candidate in [">=", "<=", ">", "<", "="] where token.hasPrefix(candidate) {
                opText = candidate
                versionText = String(token.dropFirst(candidate.count))
                break
            }
            if versionText.isEmpty {
                guard index < tokens.count else { throw VersionConstraintError.invalidSyntax(raw) }
                versionText = tokens[index]
                index += 1
            }
            guard let version = SemVer(versionText) else {
                throw VersionConstraintError.invalidVersion(versionText)
            }
            let op: Term.Operator
            switch opText {
            case "", "=": op = .equal
            case ">": op = .greaterThan
            case ">=": op = .greaterThanOrEqual
            case "<": op = .lessThan
            case "<=": op = .lessThanOrEqual
            default: throw VersionConstraintError.invalidSyntax(token)
            }
            parsed.append(Term(op: op, version: version))
            guard parsed.count <= Self.maxTerms else { throw VersionConstraintError.tooManyTerms }
        }
        self.terms = parsed
    }

    /// 判断给定语义化版本是否满足全部比较项。
    /// - Parameter version: 待检查版本。
    /// - Returns: 全部比较项满足返回 `true`。
    public func isSatisfied(by version: SemVer) -> Bool {
        !terms.isEmpty && terms.allSatisfy { $0.isSatisfied(by: version) }
    }

    /// 解析版本字符串并判断是否满足约束；版本字符串非法返回 `false`。
    /// - Parameter versionString: 版本号字符串。
    public func isSatisfied(by versionString: String) -> Bool {
        guard let version = SemVer(versionString) else { return false }
        return isSatisfied(by: version)
    }
}
