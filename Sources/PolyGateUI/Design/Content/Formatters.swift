import Foundation

private let pgShortTimeFormatter: DateFormatter = {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.dateFormat = "HH:mm:ss"
    return formatter
}()

private let pgShortDateFormatter: DateFormatter = {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.dateFormat = "MM-dd HH:mm"
    return formatter
}()

/// 以 `HH:mm:ss` 格式输出时间。
func shortTime(_ date: Date) -> String {
    pgShortTimeFormatter.string(from: date)
}

/// 以 `MM-dd HH:mm` 格式输出日期时间。
func shortDate(_ date: Date) -> String {
    pgShortDateFormatter.string(from: date)
}

private let pgShortDateTimeFormatter: DateFormatter = {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.dateFormat = "MM-dd HH:mm:ss"
    return formatter
}()

/// 以 `MM-dd HH:mm:ss` 格式输出日期时间（含秒），区别于只到分钟的 `shortDate`。
func shortDateTime(_ date: Date) -> String {
    pgShortDateTimeFormatter.string(from: date)
}

/// 把秒数格式化为 `Xs` 或 `Xm YYs` 的耗时文本；负值按 0 处理。
func durationLabel(_ interval: TimeInterval) -> String {
    let seconds = max(0, interval)
    if seconds < 60 {
        return String(format: "%.1fs", seconds)
    }
    let minutes = Int(seconds) / 60
    let rest = Int(seconds) % 60
    return String(format: "%dm %02ds", minutes, rest)
}

/// 把 token 数量格式化为紧凑文本（`K` / `M` 后缀）；负值按 0 处理。
func formatTokenCount(_ value: Int) -> String {
    let n = max(0, value)
    if n >= 1_000_000 {
        let m = Double(n) / 1_000_000
        let rounded = m.rounded()
        if abs(m - rounded) < 0.005 { return "\(Int(rounded))M" }
        return trimmedDecimal(m, fractionDigits: 2) + "M"
    }
    if n >= 1_000 {
        let k = Double(n) / 1_000
        let roundedK = k.rounded()
        if roundedK >= 1_000 {
            return "1M"
        }
        if k >= 100 { return "\(Int(roundedK))K" }
        return trimmedDecimal(k, fractionDigits: 1) + "K"
    }
    return "\(n)"
}

/// 去除定点小数末尾多余的 0 与小数点，避免为格式化反复编译正则。
private func trimmedDecimal(_ value: Double, fractionDigits: Int) -> String {
    guard fractionDigits > 0 else { return String(format: "%.0f", value) }
    var text = String(format: "%.\(fractionDigits)f", value)
    while text.hasSuffix("0"), text.contains(".") { text.removeLast() }
    if text.hasSuffix(".") { text.removeLast() }
    return text
}

private let pgIntegerFormatter: NumberFormatter = {
    let formatter = NumberFormatter()
    formatter.numberStyle = .decimal
    formatter.locale = Locale.current
    return formatter
}()

/// 按当前区域设置给整数添加千分位分隔。
func formatInt(_ value: Int) -> String {
    pgIntegerFormatter.string(from: NSNumber(value: value)) ?? "\(value)"
}

/// 脱敏 token：保留前缀 `keep` 位与后 4 位，并至少隐藏 4 位；过短时整体替换为圆点。
func maskToken(_ token: String, keep: Int = 7) -> String {
    guard token.count > keep + 4 + 3 else { return "••••••••" }
    return "\(token.prefix(keep))…\(token.suffix(4))"
}
