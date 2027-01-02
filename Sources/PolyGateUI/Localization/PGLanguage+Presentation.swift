import Foundation

/// 语言偏好的展示与切换反馈文案 key：穷举所有界面语言，避免新增语言时静默落回英文分支。
extension PGLanguage {
    /// 语言菜单的帮助与无障碍值文案 key。
    public var menuDescriptionKey: String {
        switch self {
        case .zhCN: return "language_2"
        case .en: return "language_english"
        }
    }

    /// 切换语言成功后的 toast 文案 key。
    public var switchToastKey: String {
        switch self {
        case .zhCN: return "interface_language_switched_to"
        case .en: return "interface_language_switched_to_english"
        }
    }
}
