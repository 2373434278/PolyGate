import Foundation
import XCTest
@testable import PolyGateUI

final class I18nCatalogTests: XCTestCase {
    private func catalogURL(_ name: String) -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Sources/PolyGateUI/Resources/i18n/\(name).json")
    }

    func testEnglishAndChineseCatalogsHaveIdenticalMessageKeys() throws {
        let en = try JSONDecoder().decode([String: String].self, from: Data(contentsOf: catalogURL("en")))
        let zh = try JSONDecoder().decode([String: String].self, from: Data(contentsOf: catalogURL("zh-CN")))
        XCTAssertFalse(en.isEmpty)
        XCTAssertEqual(Set(en.keys), Set(zh.keys))
        XCTAssertTrue(Set(en.keys).isSuperset(of: [
            "settings", "live_pipeline", "appearance_language", "run_precheck",
            "collapse_sidebar", "expand_sidebar", "loading_models_from_the_agent", "models_loading", "retry",
        ]))
        // Both files must be real locale values, not key echoes.
        XCTAssertEqual(en["settings"], "Settings")
        XCTAssertEqual(zh["settings"], "设置")
    }

    @MainActor
    func testLanguageSwitchResolvesMessageKeysToConcreteValues() {
        let previous = PGI18n.language
        defer { PGI18n.language = previous }

        PGI18n.language = .zhCN
        XCTAssertEqual(PGI18n.t("settings"), "设置")
        XCTAssertEqual(PGI18n.t("appearance_language"), "外观与语言")
        XCTAssertEqual(PGI18n.t("missing_key"), "missing_key")

        PGI18n.language = .en
        XCTAssertEqual(PGI18n.t("settings"), "Settings")
        XCTAssertEqual(PGI18n.t("appearance_language"), "Appearance & Language")
        XCTAssertEqual(PGI18n.t("run_precheck"), "Run Precheck")
        XCTAssertEqual(PGI18n.t("collapse_sidebar"), "Collapse sidebar")
        XCTAssertEqual(PGI18n.t("loading_models_from_the_agent"), "Loading models from the Agent…")
        XCTAssertEqual(PGI18n.t("模型列表加载失败：探测模型超时（1s）"), "Failed to load models: Model discovery timed out (1s)")
        XCTAssertEqual(PGI18n.t("missing_key"), "missing_key")

        PGI18n.language = .zhCN
        XCTAssertEqual(PGI18n.t("expand_sidebar"), "展开侧栏")
        XCTAssertEqual(PGI18n.t("retry"), "重试")
    }
}
