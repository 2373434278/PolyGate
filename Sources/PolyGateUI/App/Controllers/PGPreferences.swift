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

    /// 当前语言下的展示名称。
    public var label: String { PGI18n.t(zhLabel) }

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
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(PGTheme.softCaption)
                .frame(width: 28, height: 26)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(PGTheme.neutralSoft)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .strokeBorder(PGTheme.border, lineWidth: 1)
                )
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help(PGI18n.t("主题：" + model.appearance.zhLabel))
        .accessibilityLabel(PGI18n.t("切换主题"))
        .accessibilityValue(PGI18n.t("主题：" + model.appearance.zhLabel))
    }
}

/// 顶栏语言菜单（对应原型 `#lang-menu-btn` + `#lang-menu`）。
struct LanguageMenuButton: View {
    /// 持有语言偏好与语言切换方法的根模型。
    @Bindable var model: AppModel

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
            HStack(spacing: 4) {
                Image(systemName: "globe")
                    .font(.system(size: 12, weight: .semibold))
                Text(model.language.shortCode)
                    .font(.system(size: 10.5, weight: .bold, design: .monospaced))
            }
            .foregroundStyle(PGTheme.softCaption)
            .padding(.horizontal, 7)
            .frame(height: 26)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(PGTheme.neutralSoft)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .strokeBorder(PGTheme.border, lineWidth: 1)
            )
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help(PGI18n.t("语言：" + model.language.label))
        .accessibilityLabel(PGI18n.t("切换语言"))
        .accessibilityValue(PGI18n.t("语言：" + model.language.label))
    }
}
