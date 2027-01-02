import XCTest
@testable import PolyGateUI

@MainActor
private final class ToastRecorder {
    private(set) var toasts: [(text: String, kind: ToastKind)] = []

    func record(_ text: String, _ kind: ToastKind) {
        toasts.append((text, kind))
    }
}

@MainActor
final class PreferencesControllerTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUp() async throws {
        try await super.setUp()
        suiteName = "PreferencesControllerTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
        defaults.removePersistentDomain(forName: suiteName)
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suiteName)
        defaults = nil
        suiteName = nil
        try await super.tearDown()
    }

    func testInitFallsBackToDefaultsOnCorruptValues() {
        let previous = PGI18n.language
        defer { PGI18n.language = previous }
        defaults.set("not-a-mode", forKey: PGPreferencesKeys.appearance)
        defaults.set("xx-unknown", forKey: PGPreferencesKeys.language)

        let toasts = ToastRecorder()
        let controller = PreferencesController(defaults: defaults, showToast: { text, kind in
            toasts.record(text, kind)
        })

        XCTAssertEqual(controller.appearance, .auto)
        XCTAssertEqual(controller.language, .zhCN)
        XCTAssertEqual(PGI18n.language, .zhCN)
        XCTAssertTrue(toasts.toasts.isEmpty)
    }

    func testInitRestoresSavedPreferences() {
        let previous = PGI18n.language
        defer { PGI18n.language = previous }
        defaults.set(PGAppearance.dark.rawValue, forKey: PGPreferencesKeys.appearance)
        defaults.set(PGLanguage.en.rawValue, forKey: PGPreferencesKeys.language)

        let controller = PreferencesController(defaults: defaults, showToast: { _, _ in })

        XCTAssertEqual(controller.appearance, .dark)
        XCTAssertEqual(controller.language, .en)
        XCTAssertEqual(PGI18n.language, .en)
    }

    func testApplyLanguagePersistsLanguageAndToasts() {
        let previous = PGI18n.language
        defer { PGI18n.language = previous }
        PGI18n.language = .zhCN
        let toasts = ToastRecorder()
        let controller = PreferencesController(defaults: defaults, showToast: { text, kind in
            toasts.record(text, kind)
        })

        controller.applyLanguage(.en)

        XCTAssertEqual(controller.language, .en)
        XCTAssertEqual(PGI18n.language, .en)
        XCTAssertEqual(defaults.string(forKey: PGPreferencesKeys.language), PGLanguage.en.rawValue)
        XCTAssertEqual(toasts.toasts.count, 1)
        XCTAssertEqual(toasts.toasts.first?.kind, .success)
        XCTAssertEqual(toasts.toasts.first?.text, PGI18n.t(PGLanguage.en.switchToastKey))

        controller.applyLanguage(.en)
        XCTAssertEqual(toasts.toasts.count, 1)
    }

    func testApplyAppearancePersistsAppearanceAndToasts() {
        let toasts = ToastRecorder()
        let controller = PreferencesController(defaults: defaults, showToast: { text, kind in
            toasts.record(text, kind)
        })

        XCTAssertEqual(controller.appearance, .auto)
        controller.applyAppearance(.dark)

        XCTAssertEqual(controller.appearance, .dark)
        XCTAssertEqual(defaults.string(forKey: PGPreferencesKeys.appearance), PGAppearance.dark.rawValue)
        XCTAssertEqual(toasts.toasts.count, 1)
        XCTAssertEqual(toasts.toasts.first?.kind, .success)
        XCTAssertEqual(toasts.toasts.first?.text, "\(PGI18n.t("主题已切换为")) \(PGAppearance.dark.label)")

        controller.applyAppearance(.dark)
        XCTAssertEqual(toasts.toasts.count, 1)
    }
}
