import Foundation

/// 共享密钥脱敏引擎。
///
/// 调用历史（`HistoryRedactor`）与错误/日志文本（`SensitiveText`）共用同一套模式匹配规则与
/// 占位符分配逻辑，保证两种路径识别出的敏感值类别与 `[REDACTED:<KIND>:<n>]` 格式一致。
enum SecretRedactionEngine {
    /// 脱敏占位符中的密钥类别。
    enum SecretKind: String, Sendable {
        case apiKey = "API_KEY"
        case privateKey = "PRIVATE_KEY"
        case token = "TOKEN"
        case password = "PASSWORD"
    }

    /// 单条规则产生的候选替换。
    struct Candidate: Sendable {
        /// 完整匹配区间（含键名、前缀等上下文），用于判定重叠。
        let occupiedRange: Range<String.Index>
        /// 实际替换为占位符的值区间，必须位于 `occupiedRange` 内。
        let replacementRange: Range<String.Index>
        /// 占位符类别。
        let kind: SecretKind
        /// 用于共享映射的原始密钥值。
        let secretValue: String
        /// 规则优先级；数值越小优先级越高。
        let priority: Int
    }

    /// 单次文本/记录脱敏共享的占位符映射与计数器。
    struct State {
        /// 原始密钥值到占位符的映射。
        private var placeholders: [String: String] = [:]
        /// 各 kind 已分配的占位符数量。
        private var counters: [SecretKind: Int] = [:]

        /// 创建空的占位符状态。
        init() {}

        /// 保留既有占位符时同步计数器下界，避免后续新密钥复用已占用的序号；
        /// 忽略异常大的序号，避免后续 `+ 1` 溢出。
        mutating func adoptExistingPlaceholder(kind: SecretKind, number: Int) {
            guard number > 0, number < 1_000_000 else { return }
            counters[kind] = max(counters[kind] ?? 0, number)
        }

        /// 返回密钥对应的占位符；首次出现时按 kind 递增分配。
        mutating func placeholder(for secret: String, kind: SecretKind) -> String {
            if let existing = placeholders[secret] {
                return existing
            }
            let next = (counters[kind] ?? 0) + 1
            counters[kind] = next
            let placeholder = "[REDACTED:\(kind.rawValue):\(next)]"
            placeholders[secret] = placeholder
            return placeholder
        }
    }

    /// 对单个文本字段脱敏；先执行终端安全归一化，再保留已有 `[REDACTED:<KIND>:<n>]` 占位符。
    static func redact(_ text: String, state: inout State) -> String {
        redactNormalized(TermSafeText.stripControls(text), state: &state)
    }

    /// 对已经完成终端安全归一化的文本执行脱敏，避免调用方重复遍历文本。
    static func redactNormalized(_ safeText: String, state: inout State) -> String {
        // 仅匹配 `[REDACTED:<大写类别>:<数字>]` 通用形状，再由 `SecretKind(rawValue:)` 判定类别，
        // 避免在正则里硬编码类别清单、与 `SecretKind` 形成两份必须同步的事实来源。
        let placeholderRegex = #/\[REDACTED:([A-Z_]+):([0-9]+)\]/#
        let placeholderMatches = safeText.matches(of: placeholderRegex)
        if placeholderMatches.isEmpty {
            return redactSegment(safeText, state: &state)
        }
        for match in placeholderMatches {
            if let kind = SecretKind(rawValue: String(match.output.1)),
               let number = Int(match.output.2) {
                state.adoptExistingPlaceholder(kind: kind, number: number)
            }
        }
        var result = String()
        result.reserveCapacity(safeText.count)
        var cursor = safeText.startIndex
        for match in placeholderMatches {
            if cursor < match.range.lowerBound {
                let segment = String(safeText[cursor..<match.range.lowerBound])
                result.append(redactSegment(segment, state: &state))
            }
            result.append(contentsOf: safeText[match.range])
            cursor = match.range.upperBound
        }
        if cursor < safeText.endIndex {
            let segment = String(safeText[cursor..<safeText.endIndex])
            result.append(redactSegment(segment, state: &state))
        }
        return result
    }

    /// 对不含既有占位符的普通片段执行规则匹配与替换。
    private static func redactSegment(_ segment: String, state: inout State) -> String {
        let candidates = makeCandidates(in: segment)
        guard !candidates.isEmpty else { return segment }
        let sorted = candidates.sorted { lhs, rhs in
            if lhs.priority != rhs.priority {
                return lhs.priority < rhs.priority
            }
            if lhs.occupiedRange.lowerBound != rhs.occupiedRange.lowerBound {
                return lhs.occupiedRange.lowerBound < rhs.occupiedRange.lowerBound
            }
            return lhs.occupiedRange.upperBound > rhs.occupiedRange.upperBound
        }
        var accepted: [Candidate] = []
        for candidate in sorted {
            if accepted.contains(where: { $0.occupiedRange.overlaps(candidate.occupiedRange) }) {
                continue
            }
            accepted.append(candidate)
        }
        guard !accepted.isEmpty else { return segment }
        let ordered = accepted.sorted { $0.occupiedRange.lowerBound < $1.occupiedRange.lowerBound }
        var replacements: [(range: Range<String.Index>, text: String)] = []
        replacements.reserveCapacity(ordered.count)
        for candidate in ordered {
            let placeholder = state.placeholder(for: candidate.secretValue, kind: candidate.kind)
            replacements.append((candidate.replacementRange, placeholder))
        }
        // 正向拼接输出：区间索引始终来自原始 `segment`，不依赖修改后字符串上的索引复用。
        var updated = String()
        updated.reserveCapacity(segment.count)
        var cursor = segment.startIndex
        for replacement in replacements {
            updated.append(contentsOf: segment[cursor..<replacement.range.lowerBound])
            updated.append(replacement.text)
            cursor = replacement.range.upperBound
        }
        if cursor < segment.endIndex {
            updated.append(contentsOf: segment[cursor..<segment.endIndex])
        }
        return updated
    }

    /// 汇总全部规则在片段中的候选匹配。
    private static func makeCandidates(in segment: String) -> [Candidate] {
        var candidates: [Candidate] = []

        // 优先级 0：PEM 私钥整段遮蔽；无 END 时遮蔽到文本结尾。
        let privateKeyRegex = #/(?s)-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----.*?(?:-----END [A-Z0-9 ]*PRIVATE KEY-----|$)/#
        for match in segment.matches(of: privateKeyRegex) {
            candidates.append(Candidate(
                occupiedRange: match.range,
                replacementRange: match.range,
                kind: .privateKey,
                secretValue: String(segment[match.range]),
                priority: 0
            ))
        }

        // 优先级 1：Authorization 头与独立 Bearer token，仅替换 token 本身。
        let authorizationRegex = #/(?i)\bAuthorization\s*:\s*(?:Bearer|Basic|Token)\s+([^\s"']{8,})/#
        for match in segment.matches(of: authorizationRegex) {
            appendCaptureCandidate(
                match.output.1,
                occupiedRange: match.range,
                kind: .token,
                priority: 1,
                to: &candidates
            )
        }
        let bearerRegex = #/(?i)\bBearer\s+([A-Za-z0-9._~+/=-]{16,})/#
        for match in segment.matches(of: bearerRegex) {
            appendCaptureCandidate(
                match.output.1,
                occupiedRange: match.range,
                kind: .token,
                priority: 1,
                to: &candidates
            )
        }

        // 优先级 2：URL 中的密码，保留用户名、@ 与主机路径。
        let urlPasswordRegex = #/([A-Za-z][A-Za-z0-9+.-]*://[^\s/:@]+:)([^\s/@]+)(@)/#
        for match in segment.matches(of: urlPasswordRegex) {
            appendCaptureCandidate(
                match.output.2,
                occupiedRange: match.range,
                kind: .password,
                priority: 2,
                to: &candidates
            )
        }

        // 优先级 3：常见供应商 API key 整段替换。
        let apiKeyRegex = #/(?:sk-(?:proj-|ant-)?[A-Za-z0-9_-]{20,}|(?:ghp|gho|ghu|ghs|ghr)_[A-Za-z0-9]{36,}|github_pat_[A-Za-z0-9_]{22,}|(?:AKIA|ASIA)[0-9A-Z]{16}|xox[baprs]-[A-Za-z0-9-]{10,}|AIza[0-9A-Za-z_-]{35}|(?:sk|rk)_live_[A-Za-z0-9]{16,}|whsec_[A-Za-z0-9]{16,}|glpat-[A-Za-z0-9_-]{20,}|hf_[A-Za-z0-9]{20,}|npm_[A-Za-z0-9]{36,}|pypi-[A-Za-z0-9_-]{20,})/#
        for match in segment.matches(of: apiKeyRegex) {
            candidates.append(Candidate(
                occupiedRange: match.range,
                replacementRange: match.range,
                kind: .apiKey,
                secretValue: String(segment[match.range]),
                priority: 3
            ))
        }

        // 优先级 4：JWT 整段替换。
        let jwtRegex = #/eyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}/#
        for match in segment.matches(of: jwtRegex) {
            candidates.append(Candidate(
                occupiedRange: match.range,
                replacementRange: match.range,
                kind: .token,
                secretValue: String(segment[match.range]),
                priority: 4
            ))
        }

        // 优先级 5：敏感赋值，保留键名、分隔符、引号与句末标点，仅替换值。
        let assignmentRegex = #/(?i)["']?\b((?:(?=[A-Za-z0-9.-])[A-Za-z0-9.-]*(?:_[A-Za-z0-9.-]+)*[_.-])?(?:password|passwd|pwd|api[-_]?key|access[-_]?key|access[-_]?id|secret[-_]?key|client[-_]?secret|auth[-_]?token|access[-_]?token|refresh[-_]?token|api[-_]?token|id[-_]?token|bearer[-_]?token|private[-_]?key|token|secret)(?:[_.-][A-Za-z0-9.-]+(?:_[A-Za-z0-9.-]+)*)?)["']?\s*(?::|=)\s*("[^"\n]*"|'[^'\n]*'|[^\s,;&]+)/#
        for match in segment.matches(of: assignmentRegex) {
            let keyName = String(match.output.1).lowercased()
            let valueCapture = match.output.2
            let normalizedValue = normalizedAssignmentValue(valueCapture)
            guard normalizedValue.rawCount >= 8, !normalizedValue.value.isEmpty else { continue }
            candidates.append(Candidate(
                occupiedRange: match.range,
                replacementRange: normalizedValue.range,
                kind: kind(forKeyName: keyName),
                secretValue: String(normalizedValue.value),
                priority: 5
            ))
        }

        return candidates
    }

    /// 将捕获组子串作为密钥候选加入列表；长度下限由各规则正则自行约束。
    private static func appendCaptureCandidate(
        _ capture: Substring,
        occupiedRange: Range<String.Index>,
        kind: SecretKind,
        priority: Int,
        to candidates: inout [Candidate]
    ) {
        candidates.append(Candidate(
            occupiedRange: occupiedRange,
            replacementRange: capture.startIndex..<capture.endIndex,
            kind: kind,
            secretValue: String(capture),
            priority: priority
        ))
    }

    /// 规范化敏感赋值捕获值：成对引号保留内部内容；无引号值剔除句末/代码尾部标点。
    ///
    /// `rawCount` 记录去外层引号后、剔除尾部标点前的长度，用于避免带标点的 8 字符密钥漏脱敏。
    private static func normalizedAssignmentValue(
        _ value: Substring
    ) -> (range: Range<String.Index>, value: Substring, rawCount: Int) {
        if value.first == "\"" || value.first == "'" {
            let unwrapped = unwrapQuotes(value)
            return (unwrapped.range, unwrapped.value, unwrapped.value.count)
        }
        let rawCount = value.count
        var end = value.endIndex
        while end > value.startIndex {
            let previous = value.index(before: end)
            switch value[previous] {
            case ".", "#", ":", ")", "]", "}":
                end = previous
            default:
                return (value.startIndex..<end, value[value.startIndex..<end], rawCount)
            }
        }
        return (value.startIndex..<end, value[value.startIndex..<end], rawCount)
    }

    /// 若值被成对引号包裹，返回去掉外层引号后的值及其区间；否则原样返回。
    private static func unwrapQuotes(_ value: Substring) -> (range: Range<String.Index>, value: Substring) {
        guard value.count >= 2, let first = value.first, let last = value.last else {
            return (value.startIndex..<value.endIndex, value)
        }
        guard (first == "\"" && last == "\"") || (first == "'" && last == "'") else {
            return (value.startIndex..<value.endIndex, value)
        }
        let start = value.index(after: value.startIndex)
        let end = value.index(before: value.endIndex)
        return (start..<end, value[start..<end])
    }

    /// 根据完整键名（已转小写）决定敏感赋值的占位符类别。
    private static func kind(forKeyName keyName: String) -> SecretKind {
        let normalized = keyName.replacingOccurrences(of: "-", with: "_")
        if normalized.contains("password")
            || normalized.contains("passwd")
            || normalized.contains("pwd") {
            return .password
        }
        if normalized.contains("api_key")
            || normalized.contains("apikey")
            || normalized.contains("access_key")
            || normalized.contains("accesskey")
            || normalized.contains("secret_key")
            || normalized.contains("secretkey")
            || normalized.contains("private_key")
            || normalized.contains("privatekey") {
            return .apiKey
        }
        return .token
    }
}
