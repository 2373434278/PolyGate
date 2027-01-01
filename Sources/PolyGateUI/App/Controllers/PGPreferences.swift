import AppKit
import Foundation

/// 界面主题偏好（对应原型 `preferences.js` 的 `THEME_META`）。
public enum PGAppearance: String, CaseIterable, Identifiable, Sendable {
    /// 跟随系统外观。
    case auto
    /// 强制浅色外观。
    case light
    /// 强制深色外观。
    case dark

    /// 以原始值作为稳定标识。
    public var id: String { rawValue }

    /// 中文源文案（经 `PGI18n.t` 翻译）。
    public var zhLabel: String {
        switch self {
        case .auto: return "跟随系统"
        case .light: return "浅色"
        case .dark: return "深色"
        }
    }

    /// 主题菜单展示 label 的文案 key（跟随系统/浅色/深色）。
    public var labelKey: String {
        switch self {
        case .auto: return "system"
        case .light: return "light"
        case .dark: return "dark"
        }
    }

    /// 带“主题：”前缀的标题文案 key（用于悬停提示与无障碍值）。
    public var titleKey: String {
        switch self {
        case .auto: return "theme_system"
        case .light: return "theme_light"
        case .dark: return "theme_dark"
        }
    }

    /// 当前语言下的展示名称。
    public var label: String { PGI18n.t(labelKey) }

    /// 当前语言下带“主题：”前缀的标题。
    public var titleLabel: String { PGI18n.t(titleKey) }

    /// SF Symbol 名称（对应原型 `monitor` / `sun` / `moon` 图标）。
    public var systemImage: String {
        switch self {
        case .auto: return "display"
        case .light: return "sun.max"
        case .dark: return "moon"
        }
    }

    /// 应用到 AppKit 窗口的 `NSAppearance` 名称；`.auto` 返回 `nil` 表示不覆盖系统外观。
    var nsAppearanceName: NSAppearance.Name? {
        switch self {
        case .auto: return nil
        case .light: return .aqua
        case .dark: return .darkAqua
        }
    }
}

/// 偏好持久化键（与原型 localStorage 键一致，落到 UserDefaults）。
public enum PGPreferencesKeys {
    /// 外观偏好的 UserDefaults 键，值为 `PGAppearance` 原始值。
    public static let appearance = "polygate-prototype-appearance"
    /// 语言偏好的 UserDefaults 键，值为 `PGLanguage` 原始值。
    public static let language = "polygate-prototype-language"
}

// MARK: - 顶栏偏好菜单

import SwiftUI

/// 顶栏主题菜单（对应原型 `#theme-menu-btn` + `#theme-menu`）。
struct ThemeMenuButton: View {
    /// 持有外观偏好与主题应用方法的根模型。
    @Bindable var model: AppModel
    /// 悬停高亮状态。
    @State private var hovering = false

    var body: some View {
        Menu {
            ForEach(PGAppearance.allCases) { mode in
                Button {
                    model.applyAppearance(mode)
                } label: {
                    if model.appearance == mode {
                        Label(mode.label, systemImage: "checkmark")
                    } else {
                        Text(mode.label)
                    }
                }
            }
        } label: {
            Image(systemName: model.appearance.systemImage)
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(hovering ? PGTheme.ink : PGTheme.muted)
                .frame(width: 28, height: 28)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(hovering ? PGTheme.neutralSoft : Color.clear)
                )
                .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .onHover { inside in
                    withAnimation(PGMotion.quick) { hovering = inside }
                }
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help(model.appearance.titleLabel)
        .accessibilityLabel(PGI18n.t("switch_theme"))
        .accessibilityValue(model.appearance.titleLabel)
    }
}

/// 顶栏语言菜单（对应原型 `#lang-menu-btn` + `#lang-menu`）。
struct LanguageMenuButton: View {
    /// 持有语言偏好与语言切换方法的根模型。
    @Bindable var model: AppModel
    /// 悬停高亮状态。
    @State private var hovering = false

    var body: some View {
        Menu {
            ForEach(PGLanguage.allCases) { lang in
                Button {
                    model.applyLanguage(lang)
                } label: {
                    if model.language == lang {
                        Label("\(lang.shortCode) · \(lang.label)", systemImage: "checkmark")
                    } else {
                        Text("\(lang.shortCode) · \(lang.label)")
                    }
                }
            }
        } label: {
            Image(systemName: "globe")
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(hovering ? PGTheme.ink : PGTheme.muted)
                .frame(width: 28, height: 28)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(hovering ? PGTheme.neutralSoft : Color.clear)
                )
                .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .onHover { inside in
                    withAnimation(PGMotion.quick) { hovering = inside }
                }
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help(model.language == .zhCN ? PGI18n.t("language_2") : PGI18n.t("language_english"))
        .accessibilityLabel(PGI18n.t("switch_language"))
        .accessibilityValue(model.language == .zhCN ? PGI18n.t("language_2") : PGI18n.t("language_english"))
    }
}
