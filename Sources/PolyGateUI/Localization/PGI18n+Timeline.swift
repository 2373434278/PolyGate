import Foundation
import PolyGateDomain

/// 时间线文本本地化：仅 PolyGate 自身生成的模板进入目录翻译，嵌入外部内容的条目原样返回。
public extension PGI18n {
    /// 按 `TimelineEntry.isLocalizable` 决定是否翻译条目文本。
    ///
    /// - Parameter entry: 时间线条目；`isLocalizable == false` 时保持原文，避免改写用户或第三方内容。
    /// - Returns: 当前语言下的展示文本。
    static func timelineText(_ entry: TimelineEntry) -> String {
        entry.isLocalizable ? t(entry.text) : entry.text
    }
}
