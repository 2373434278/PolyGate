import AppKit
import Foundation
import Observation

/// 界面偏好控制器：读取/持久化主题与语言偏好，并应用到 NSApp 与 PGI18n。
@MainActor
@Observable
public final class PreferencesController {
    /// 当前主题模式（auto / light / dark）；仅由 `applyAppearance` 写入。
    public private(set) var appearance: PGAppearance
    /// 当前界面语言；仅由 `applyLanguage` 写入。
    public private(set) var language: PGLanguage

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let showToast: (String, ToastKind) -> Void

    /// 从偏好存储恢复主题与语言；语言立即写入 `PGI18n`。
    public init(defaults: UserDefaults, showToast: @escaping (String, ToastKind) -> Void) {
        self.defaults = defaults
        self.showToast = showToast
        let savedAppearance = PGAppearance(rawValue: defaults.string(forKey: PGPreferencesKeys.appearance) ?? "") ?? .auto
        let savedLanguage = PGLanguage(rawValue: defaults.string(forKey: PGPreferencesKeys.language) ?? "") ?? .zhCN
        self.appearance = savedAppearance
        self.language = savedLanguage
        PGI18n.language = savedLanguage
    }

    /// 把当前已保存的外观应用到 NSApp；启动早期 NSApp 尚未就绪时为空操作，由 AppDelegate 启动回调再次调用。
    public func applyStoredAppearanceToApplication() {
        if let name = appearance.nsAppearanceName {
            NSApp?.appearance = NSAppearance(named: name)
        } else {
            NSApp?.appearance = nil
        }
    }

    /// 切换主题：写偏好、应用 NSApp 外观并 toast（对应原型 `Prefs.applyTheme`）。
    public func applyAppearance(_ mode: PGAppearance) {
        guard appearance != mode else { return }
        appearance = mode
        defaults.set(mode.rawValue, forKey: PGPreferencesKeys.appearance)
        applyStoredAppearanceToApplication()
        showToast("\(PGI18n.t("主题已切换为")) \(mode.label)", .success)
    }

    /// 切换界面语言：写偏好并 toast（对应原型 `Prefs.applyLanguage`）。
    public func applyLanguage(_ lang: PGLanguage) {
        guard language != lang else { return }
        language = lang
        PGI18n.language = lang
        defaults.set(lang.rawValue, forKey: PGPreferencesKeys.language)
        showToast(PGI18n.t(lang.switchToastKey), .success)
    }
}
