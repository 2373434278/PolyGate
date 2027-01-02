import Foundation

/// Agent 自报版本与最低要求的语义化版本比较。
public enum AgentVersion {
    /// 判断 Agent 自报版本是否达到最低语义化版本要求；版本缺失、不可解析或为低于要求的预发布版时返回 false。
    public static func meetsMinimum(_ actualVersion: String?, minimumVersion: String) -> Bool {
        guard let actual = actualVersion.flatMap({ parseVersion($0) }),
              let minimum = parseVersion(minimumVersion) else {
            return false
        }
        return compare(actual, minimum) != .orderedAscending
    }

    private static func compare(_ lhs: ParsedVersion, _ rhs: ParsedVersion) -> ComparisonResult {
        if lhs.major != rhs.major { return lhs.major < rhs.major ? .orderedAscending : .orderedDescending }
        if lhs.minor != rhs.minor { return lhs.minor < rhs.minor ? .orderedAscending : .orderedDescending }
        if lhs.patch != rhs.patch { return lhs.patch < rhs.patch ? .orderedAscending : .orderedDescending }
        switch (lhs.prerelease, rhs.prerelease) {
        case (nil, nil): return .orderedSame
        case (nil, _): return .orderedDescending
        case (_, nil): return .orderedAscending
        case let (lhsPre?, rhsPre?): return comparePrerelease(lhsPre, rhsPre)
        }
    }

    /// SemVer 2.0 预发布优先级：点分标识逐一比较，数字按数值、字母按字典序，前缀相同时标识少者更小。
    private static func comparePrerelease(_ lhs: String, _ rhs: String) -> ComparisonResult {
        let left = lhs.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        let right = rhs.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        for (leftID, rightID) in zip(left, right) {
            let result = compareIdentifier(leftID, rightID)
            if result != .orderedSame { return result }
        }
        if left.count == right.count { return .orderedSame }
        return left.count < right.count ? .orderedAscending : .orderedDescending
    }

    private static func compareIdentifier(_ lhs: String, _ rhs: String) -> ComparisonResult {
        // 空标识符不是合法 SemVer 预发布段，`allSatisfy` 对空串恒为 true，必须显式排除。
        let leftNumeric = !lhs.isEmpty && lhs.allSatisfy { $0.isASCII && $0.isNumber }
        let rightNumeric = !rhs.isEmpty && rhs.allSatisfy { $0.isASCII && $0.isNumber }
        if leftNumeric && rightNumeric {
            let leftDigits = lhs.drop(while: { $0 == "0" })
            let rightDigits = rhs.drop(while: { $0 == "0" })
            if leftDigits.count != rightDigits.count {
                return leftDigits.count < rightDigits.count ? .orderedAscending : .orderedDescending
            }
            return leftDigits == rightDigits ? .orderedSame : (leftDigits < rightDigits ? .orderedAscending : .orderedDescending)
        }
        if leftNumeric != rightNumeric {
            return leftNumeric ? .orderedAscending : .orderedDescending
        }
        return lhs.compare(rhs, options: .literal)
    }

    private struct ParsedVersion {
        let major: Int
        let minor: Int
        let patch: Int
        let prerelease: String?
    }

    private static func parseVersion(_ raw: String) -> ParsedVersion? {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("v") || text.hasPrefix("V") {
            text.removeFirst()
        }
        guard !text.isEmpty else { return nil }
        let buildParts = text.split(separator: "+", maxSplits: 1, omittingEmptySubsequences: false)
        guard buildParts.count == 1 || !buildParts[1].isEmpty else { return nil }
        let coreParts = buildParts[0].split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        let numbers = coreParts[0].split(separator: ".", omittingEmptySubsequences: false)
        guard numbers.count == 3,
              let major = Int(numbers[0]),
              let minor = Int(numbers[1]),
              let patch = Int(numbers[2]) else {
            return nil
        }
        let prerelease: String?
        if coreParts.count > 1 {
            let suffix = String(coreParts[1])
            guard isValidPrerelease(suffix) else { return nil }
            prerelease = suffix
        } else {
            prerelease = nil
        }
        return ParsedVersion(major: major, minor: minor, patch: patch, prerelease: prerelease)
    }

    /// 校验 SemVer 2.0 预发布标识符：点分非空 ASCII 字母数字/连字符，纯数字标识不得有前导零。
    private static func isValidPrerelease(_ text: String) -> Bool {
        for identifier in text.split(separator: ".", omittingEmptySubsequences: false) {
            guard !identifier.isEmpty else { return false }
            var isNumeric = true
            for scalar in identifier.unicodeScalars {
                let isDigit = scalar.value >= 48 && scalar.value <= 57
                let isUpper = scalar.value >= 65 && scalar.value <= 90
                let isLower = scalar.value >= 97 && scalar.value <= 122
                let isHyphen = scalar.value == 45
                guard isDigit || isUpper || isLower || isHyphen else { return false }
                if !isDigit { isNumeric = false }
            }
            if isNumeric, identifier.count > 1, identifier.hasPrefix("0") { return false }
        }
        return true
    }
}
