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

    /// 按文件出现顺序提取扁平 JSON 目录的顶层键，用于检测重复键与两份目录的顺序漂移。
    private func catalogKeysInFileOrder(_ name: String) throws -> [String] {
        let text = try String(contentsOf: catalogURL(name), encoding: .utf8)
        let regex = try NSRegularExpression(pattern: #"(?m)^  "([^"]+)":"#)
        let range = NSRange(text.startIndex..., in: text)
        return regex.matches(in: text, range: range).compactMap { match in
            guard let keyRange = Range(match.range(at: 1), in: text) else { return nil }
            return String(text[keyRange])
        }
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

    func testEnglishAndChineseCatalogsKeepIdenticalKeyOrderWithoutDuplicates() throws {
        let enKeys = try catalogKeysInFileOrder("en")
        let zhKeys = try catalogKeysInFileOrder("zh-CN")
        XCTAssertGreaterThan(enKeys.count, 900, "应按行解析到全部顶层键")
        XCTAssertEqual(enKeys.count, Set(enKeys).count, "en.json 存在重复键")
        XCTAssertEqual(zhKeys.count, Set(zhKeys).count, "zh-CN.json 存在重复键")
        XCTAssertEqual(enKeys, zhKeys, "en.json 与 zh-CN.json 的键顺序应完全一致")
    }

    @MainActor
    func testDynamicRulesPreferSpecificModelAndTokenSuffixPatterns() {
        let previous = PGI18n.language
        defer { PGI18n.language = previous }
        PGI18n.language = .en

        XCTAssertEqual(PGI18n.t("模型 未上报"), "Model not reported")
        XCTAssertEqual(
            PGI18n.t("短期 token abc123：无效或已撤销，返回 401（无 WWW-Authenticate）"),
            "Short-lived token abc123: invalid or revoked, 401 returned (no WWW-Authenticate)"
        )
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
    func testSourceLookupAndDynamicMessagesLocalizeAcrossLanguageSwitch() {
        let previous = PGI18n.language
        defer { PGI18n.language = previous }

        PGI18n.language = .zhCN
        XCTAssertEqual(PGI18n.source("runtime_not_ready_yet"), "运行时尚未就绪")
        XCTAssertEqual(PGI18n.source("未知键"), "未知键")
        XCTAssertEqual(PGI18n.language, .zhCN)

        PGI18n.language = .en
        XCTAssertEqual(PGI18n.t(PGI18n.source("runtime_not_ready_yet")), "Runtime not ready yet")
        XCTAssertEqual(
            PGI18n.source("port_in_use_restart_hint"),
            "，请修改端口后重新保存并启动。"
        )
        XCTAssertEqual(
            PGI18n.t("端口 17432 已被占用") + PGI18n.t("port_in_use_restart_hint"),
            "Port 17432 is already in use; change the port, then save and start again."
        )
        XCTAssertEqual(
            PGI18n.source("missing_or_invalid_token_returns_http_401"),
            "缺失或无效 token 返回 HTTP 401"
        )
        XCTAssertEqual(
            PGI18n.t("网关正在停止"),
            "Gateway is stopping"
        )
        XCTAssertEqual(
            PGI18n.t("网关启动失败：未获取监听地址"),
            "Gateway failed to start: no listening address was obtained"
        )
        XCTAssertEqual(
            PGI18n.t("网关启动失败：boom"),
            "Gateway failed to start: boom"
        )
        XCTAssertEqual(
            PGI18n.t("旧网关未能释放端口 7432，无法切换运行时"),
            "The old gateway did not release port 7432, so the runtime could not be switched"
        )
        XCTAssertEqual(
            PGI18n.t("短期 token demo / abc12345：网关未就绪，无法发送 /mcp 请求"),
            "Short-lived token demo / abc12345: gateway is not ready yet; cannot send /mcp request"
        )
        XCTAssertEqual(
            PGI18n.t("短期 token demo / abc12345: 缺失或无效 token 返回 HTTP 401"),
            "Short-lived token demo / abc12345: Missing or invalid token returns HTTP 401"
        )
        XCTAssertEqual(
            PGI18n.t("ingressToken: 缺失或无效 token 返回 HTTP 401"),
            "ingressToken: Missing or invalid token returns HTTP 401"
        )
        XCTAssertEqual(
            PGI18n.t("config.json 无法解析：bad json"),
            "config.json could not be parsed: bad json"
        )
        XCTAssertEqual(
            PGI18n.t("限额已写入 config.json，但应用失败：运行时尚未就绪"),
            "Limits were saved to config.json, but applying failed: Runtime not ready yet"
        )
        XCTAssertEqual(
            PGI18n.t("网关未能及时停止"),
            "Gateway did not stop in time"
        )
        XCTAssertEqual(
            PGI18n.t("最近失败: 运行时尚未就绪"),
            "Last failure: Runtime not ready yet"
        )
        PGI18n.state.language = .zhCN
        XCTAssertEqual(PGI18n.language, .zhCN)
        XCTAssertEqual(PGI18n.t("最近失败: 运行时尚未就绪"), "最近失败: 运行时尚未就绪")
        PGI18n.language = .en
        XCTAssertEqual(
            PGI18n.t("网关异常退出：boom"),
            "Gateway exited unexpectedly: boom"
        )
        XCTAssertEqual(
            PGI18n.t("Agent 配置变更应用失败：agents.json 写入失败：disk full"),
            "Agent config change could not be applied: Failed to write agents.json: disk full"
        )

        PGI18n.language = .zhCN
        XCTAssertEqual(PGI18n.t("port_in_use_restart_hint"), "，请修改端口后重新保存并启动。")
        XCTAssertEqual(
            PGI18n.t("端口 17432 已被占用") + PGI18n.t("port_in_use_restart_hint"),
            "端口 17432 已被占用，请修改端口后重新保存并启动。"
        )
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

    @MainActor
    func testRecoveryBannerTranslatesMultilineAndKeepsZhSource() {
        let previous = PGI18n.language
        defer { PGI18n.language = previous }

        let configNotice = PGI18n.source("config_recovered_last_good") + "config.json.corrupt-20260102-010101"
        let agentsNotice = PGI18n.source("agents_recovered_last_good") + "agents.json.corrupt-20260102-010102"
        let banner = configNotice + "\n" + agentsNotice

        PGI18n.language = .zhCN
        XCTAssertEqual(PGI18n.t(banner), banner)

        PGI18n.language = .en
        XCTAssertEqual(
            PGI18n.t(banner),
            """
            config.json was corrupt; restored the last valid configuration; original backed up as: config.json.corrupt-20260102-010101
            agents.json was corrupt; restored the last valid configuration; original backed up as: agents.json.corrupt-20260102-010102
            """
        )
    }
}
