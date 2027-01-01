import Foundation
import XCTest
import PolyGateDomain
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

    func testSubagentAndSessionMessageKeysExistInBothCatalogs() throws {
        let en = try JSONDecoder().decode([String: String].self, from: Data(contentsOf: catalogURL("en")))
        let zh = try JSONDecoder().decode([String: String].self, from: Data(contentsOf: catalogURL("zh-CN")))
        let expected: [String: (en: String, zh: String)] = [
            "subagent_section_title": ("Subagents", "子代理"),
            "subagent_cancel": ("Cancel subagent", "取消子代理"),
            "subagent_disconnected": ("Disconnected", "连接已断开"),
            "subagent_last_state": ("Last state:", "最后状态："),
            "subagent_state_running": ("Running", "运行中"),
            "subagent_state_requires_action": ("Requires action", "需要操作"),
            "subagent_state_idle": ("Idle", "空闲"),
            "subagent_state_unobservable": ("State unavailable", "状态不可观测"),
            "subagent_state_unconfirmed": ("Status unconfirmed", "状态未确认"),
            "subagent_state_other": ("Unknown state", "未知状态"),
            "subagent_context": ("Context", "上下文"),
            "session_message_id": ("Message ID", "消息 ID"),
            "session_message_sender": ("Sender", "发送方"),
            "session_message_recipient": ("Recipient", "接收方"),
            "session_message_sender_message": ("Sender message", "发送方消息"),
            "session_message_recipient_message": ("Recipient message", "接收方消息"),
            "session_message_empty": ("(empty message)", "（空消息）"),
        ]
        for (key, values) in expected {
            XCTAssertEqual(en[key], values.en, "en 缺键或值不符：\(key)")
            XCTAssertEqual(zh[key], values.zh, "zh-CN 缺键或值不符：\(key)")
        }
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
        XCTAssertEqual(PGI18n.t("1 次调用"), "1 call")
        XCTAssertEqual(PGI18n.t("2 次调用"), "2 calls")
        XCTAssertEqual(PGI18n.t("1 个待处理请求"), "1 pending request")
        XCTAssertEqual(PGI18n.t("3 个待处理请求"), "3 pending requests")
        XCTAssertEqual(PGI18n.t("collapse_sidebar"), "Collapse sidebar")
        XCTAssertEqual(PGI18n.t("loading_models_from_the_agent"), "Loading models from the Agent…")
        XCTAssertEqual(PGI18n.t("模型列表加载失败：探测模型超时（1s）"), "Failed to load models: Model discovery timed out (1s)")
        XCTAssertEqual(PGI18n.t("missing_key"), "missing_key")

        PGI18n.language = .zhCN
        XCTAssertEqual(PGI18n.t("expand_sidebar"), "展开侧栏")
        XCTAssertEqual(PGI18n.t("retry"), "重试")
    }

    @MainActor
    func testTimelineLocalizationHonorsEntryOrigin() {
        let previous = PGI18n.language
        defer { PGI18n.language = previous }

        PGI18n.language = .en
        let approval = TimelineEntry(
            invocationID: "call",
            kind: .lifecycle,
            text: "权限模式：mode = default（手动审批）",
            isLocalizable: true
        )
        XCTAssertTrue(approval.isLocalizable)
        XCTAssertEqual(PGI18n.timelineText(approval), "Approval mode: mode = default (manual approval)")

        let defaultModel = TimelineEntry(
            invocationID: "call",
            kind: .lifecycle,
            text: "session/new：Agent 默认模型 model = m1",
            isLocalizable: true
        )
        XCTAssertEqual(PGI18n.timelineText(defaultModel), "session/new: Agent default model = m1")

        let switchedModel = TimelineEntry(
            invocationID: "call",
            kind: .lifecycle,
            text: "session/new：携带模型配置 model = m2（外部调用方 切换）",
            isLocalizable: true
        )
        XCTAssertEqual(
            PGI18n.timelineText(switchedModel),
            "session/new: model config model = m2 (switched by External caller)"
        )
        let customCallerSwitch = TimelineEntry(
            invocationID: "call",
            kind: .model,
            text: "调用方「重试」切换模型：m1 → m2（session/set_config_option · 仅本次调用生效）",
            isLocalizable: true
        )
        XCTAssertEqual(
            PGI18n.timelineText(customCallerSwitch),
            "Caller “重试” switched model: m1 → m2 (session/set_config_option · applies to this call only)"
        )
        for (text, expected) in [
            ("调用完成", "Call completed"),
            ("调用取消：CANCELLED", "Call cancelled: CANCELLED"),
            ("调用失败：AGENT_ERROR", "Invocation failed: AGENT_ERROR"),
            ("权限结果：cancelled", "Permission result: cancelled"),
            ("权限结果：cancelled（调用已取消）", "Permission result: cancelled (invocation cancelled)"),
            ("权限结果：cancelled（调用结束）", "Permission result: cancelled (invocation ended)"),
            ("权限结果：cancelled（子代理取消）", "Permission result: cancelled (subagent cancelled)"),
            ("ACP initialize：protocolVersion 1，clientCapabilities {}", "ACP initialize: protocolVersion 1, clientCapabilities {}"),
            ("session/update：文本块 +12 字符", "session/update: text block +12 characters"),
            ("session/update：文本块 +1 字符", "session/update: text block +1 character"),
        ] {
            let entry = TimelineEntry(invocationID: "call", kind: .lifecycle, text: text, isLocalizable: true)
            XCTAssertEqual(PGI18n.timelineText(entry), expected, "timeline text: \(text)")
        }

        let toolCall = TimelineEntry(
            invocationID: "call",
            kind: .toolCall,
            text: "tool_call Bash（completed）",
            isLocalizable: true
        )
        XCTAssertEqual(PGI18n.timelineText(toolCall), "tool_call Bash (completed)")

        let permission = TimelineEntry(
            invocationID: "call",
            kind: .permission,
            text: "session/request_permission：运行命令（2 个选项）",
            isLocalizable: true
        )
        XCTAssertEqual(
            PGI18n.timelineText(permission),
            "session/request_permission: 运行命令 (2 options)"
        )
        let singlePermission = TimelineEntry(
            invocationID: "call",
            kind: .permission,
            text: "session/request_permission：运行命令（1 个选项）",
            isLocalizable: true
        )
        XCTAssertEqual(
            PGI18n.timelineText(singlePermission),
            "session/request_permission: 运行命令 (1 option)"
        )

        let plan = TimelineEntry(
            invocationID: "call",
            kind: .plan,
            text: "plan：步骤内容（默认）",
            isLocalizable: false
        )
        XCTAssertFalse(plan.isLocalizable)
        XCTAssertEqual(PGI18n.timelineText(plan), "plan：步骤内容（默认）")

        let notice = TimelineEntry(
            invocationID: "call",
            kind: .update,
            text: "notice（warning）：第三方通知（默认）",
            isLocalizable: false
        )
        XCTAssertEqual(PGI18n.timelineText(notice), "notice（warning）：第三方通知（默认）")
    }
}
