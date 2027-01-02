import Foundation

/// 终端与显示安全文本处理。
///
/// 用于去除不可信文本中的 ANSI/CSI/OSC 终端序列、bidi 覆盖/隔离与零宽不可见字符，
/// 并把危险控制字符替换为可见替换符，避免日志、横幅或工具错误载荷发生终端注入。
public enum TermSafeText {
    /// 移除 ANSI/CSI/OSC 等终端序列、bidi 覆盖/隔离、零宽与不可见格式字符，并删除
    /// 除换行/制表外的 C0/C1 控制字符；`\r\n` 与孤立 `\r` 归一为换行。
    ///
    /// - Parameter text: 待处理的不可信文本。
    /// - Returns: 去除控制序列与不可见字符后的文本；普通可见字符与多语言文字保持不变。
    public static func stripControls(_ text: String) -> String {
        let scalars = Array(text.unicodeScalars)
        var output = String.UnicodeScalarView()
        output.reserveCapacity(scalars.count)
        var index = 0
        while index < scalars.count {
            let scalar = scalars[index]
            if scalar.value == 0x1B {
                index = skipEscapeSequence(in: scalars, startingAt: index)
                continue
            }
            if scalar.value == 0x9B || scalar.value == 0x9D {
                // C1 CSI/OSC 与 ESC [/ESC ] 等价，需连同参数/载荷一起跳过，避免残留字节切分或污染正文。
                index = skipC1Sequence(in: scalars, startingAt: index + 1, isOSC: scalar.value == 0x9D)
                continue
            }
            if isRemovedInvisible(scalar) {
                index += 1
                continue
            }
            if scalar.value == 0x0D {
                if index + 1 < scalars.count, scalars[index + 1].value == 0x0A {
                    index += 1
                }
                output.append("\n")
                index += 1
                continue
            }
            if scalar.value == 0x0A || scalar.value == 0x09 {
                output.append(scalar)
                index += 1
                continue
            }
            if scalar.value < 0x20 || scalar.value == 0x7F || (0x80...0x9F).contains(scalar.value) {
                index += 1
                continue
            }
            output.append(scalar)
            index += 1
        }
        return String(output)
    }

    /// 在 `stripControls` 基础上把换行和制表替换为单个空格，用于单行日志/横幅/错误载荷。
    ///
    /// 不合并普通空格；`\r\n`、`\r`、`\n` 与 `\t` 均各自变为一个空格。
    ///
    /// - Parameter text: 待处理的不可信文本。
    /// - Returns: 不包含换行、制表或终端控制序列的单行文本。
    public static func singleLine(_ text: String) -> String {
        let normalized = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let stripped = stripControls(normalized)
        return stripped
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\t", with: " ")
            .replacingOccurrences(of: "\u{2028}", with: " ")
            .replacingOccurrences(of: "\u{2029}", with: " ")
    }

    /// 跳过从 `startingAt` 开始的 ESC 控制序列，返回下一个待处理标量下标。
    private static func skipEscapeSequence(in scalars: [Unicode.Scalar], startingAt index: Int) -> Int {
        var cursor = index + 1
        guard cursor < scalars.count else { return cursor }
        let next = scalars[cursor].value
        if next == 0x5B {
            // CSI: ESC [ 仅接受参数字节 0x20...0x3F 与终止字节 0x40...0x7E；
            // 遇到其它字符（C0、Unicode 分隔符等）即中止，避免吞掉后续正文。
            return skipCSI(in: scalars, startingAt: cursor + 1)
        }
        if next == 0x5D {
            // OSC: ESC ] 至 BEL、ST（ESC \）或 C1 ST（0x9C）。
            return skipOSCPayload(in: scalars, startingAt: cursor + 1)
        }
        // 其余 ESC 加单字符序列；下一字符为 C0 控制字符时只移除 ESC，保留后续正文。
        if next < 0x20 {
            return cursor
        }
        return cursor + 1
    }

    /// 跳过 C1 CSI（0x9B）或 OSC（0x9D）序列；后续语义与 ESC `[` / `]` 一致。
    private static func skipC1Sequence(
        in scalars: [Unicode.Scalar],
        startingAt index: Int,
        isOSC: Bool
    ) -> Int {
        if isOSC {
            return skipOSCPayload(in: scalars, startingAt: index)
        }
        return skipCSI(in: scalars, startingAt: index)
    }

    /// 跳过 OSC 载荷：BEL、C1 ST（0x9C）或 ST（ESC \）终止；仅接受可打印 ASCII（0x20...0x7E），
    /// 遇到 C0 控制字符、其它 Unicode（含 CJK/emoji 与行分隔符）立即中止并交回主循环，
    /// 与 `skipCSI` 的越界保护一致，避免未终止 OSC 吞掉后续正文。
    private static func skipOSCPayload(in scalars: [Unicode.Scalar], startingAt index: Int) -> Int {
        var cursor = index
        while cursor < scalars.count {
            let value = scalars[cursor].value
            if value == 0x07 || value == 0x9C {
                return cursor + 1
            }
            if value == 0x1B, cursor + 1 < scalars.count, scalars[cursor + 1].value == 0x5C {
                return cursor + 2
            }
            if value < 0x20 || value > 0x7E {
                return cursor
            }
            cursor += 1
        }
        return cursor
    }

    /// 跳过 CSI 参数与终止字节；仅接受 0x20...0x3F 的参数/中间字节，遇到其它字符立即停止，
    /// 返回下一个待处理标量下标，确保未终止序列不会吞掉正文或 Unicode 行分隔符。
    private static func skipCSI(in scalars: [Unicode.Scalar], startingAt index: Int) -> Int {
        var cursor = index
        while cursor < scalars.count {
            let value = scalars[cursor].value
            if (0x40...0x7E).contains(value) {
                return cursor + 1
            }
            if (0x20...0x3F).contains(value) {
                cursor += 1
                continue
            }
            return cursor
        }
        return cursor
    }

    /// 判断标量是否为必须删除的 bidi 覆盖/隔离、零宽、不可见格式字符或空白填充符；
    /// 保留 U+200C/U+200D（ZWNJ/ZWJ）与变体选择符，避免破坏脚本连写与 emoji 组合。
    private static func isRemovedInvisible(_ scalar: Unicode.Scalar) -> Bool {
        if scalar.value == 0x200C || scalar.value == 0x200D {
            return false
        }
        if scalar.properties.generalCategory == .format {
            return true
        }
        switch scalar.value {
        case 0x034F, 0x2800, 0x3164, 0x2065, 0xFFA0, 0xFFF9...0xFFFB:
            return true
        default:
            return false
        }
    }
}
