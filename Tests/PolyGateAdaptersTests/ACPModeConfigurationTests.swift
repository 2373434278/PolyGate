import XCTest
@testable import PolyGateAdapters
import PolyGateDomain

final class ACPModeConfigurationTests: XCTestCase {
    func testParsesModeSelectOptionAndIgnoresModelOptions() {
        let options: [[String: Any]] = [
            [
                "id": "model",
                "name": "Model",
                "category": "model",
                "type": "select",
                "currentValue": "claude-sonnet",
                "options": [
                    ["value": "claude-sonnet", "name": "Sonnet"]
                ]
            ],
            [
                "id": "mode",
                "name": "Mode",
                "category": "mode",
                "type": "select",
                "currentValue": "auto",
                "options": [
                    ["value": "default", "name": "Manual"],
                    ["value": "acceptEdits", "name": "Accept Edits"],
                    ["value": "plan", "name": "Plan"],
                    ["value": "auto", "name": "Auto"]
                ]
            ]
        ]

        let configuration = ACPModeConfigurationParser.parseModeConfiguration(from: options, expectedConfigID: "mode")

        XCTAssertEqual(configuration?.configID, "mode")
        XCTAssertEqual(configuration?.currentModeID, "auto")
        XCTAssertEqual(configuration?.options ?? [], [
            .init(id: "default", name: "Manual"),
            .init(id: "acceptEdits", name: "Accept Edits"),
            .init(id: "plan", name: "Plan"),
            .init(id: "auto", name: "Auto")
        ])
    }

    func testFlattensGroupedOptionsAndDeduplicatesValues() {
        let options: [[String: Any]] = [
            [
                "id": "mode",
                "category": "mode",
                "currentValue": "",
                "options": [
                    ["value": "default", "name": "Manual"],
                    [
                        "name": "Group",
                        "options": [
                            ["value": "ask", "name": "   "],
                            ["value": "default", "name": "Duplicate Manual"]
                        ]
                    ],
                    ["value": "plan", "name": "Plan"]
                ]
            ]
        ]

        let configuration = ACPModeConfigurationParser.parseModeConfiguration(from: options, expectedConfigID: "mode")

        XCTAssertEqual(configuration?.configID, "mode")
        XCTAssertNil(configuration?.currentModeID)
        XCTAssertEqual(configuration?.options ?? [], [
            .init(id: "default", name: "Manual"),
            .init(id: "ask", name: "ask"),
            .init(id: "plan", name: "Plan")
        ])
    }

    func testReturnsNilWithoutModeOption() {
        let options: [[String: Any]] = [
            [
                "id": "model",
                "category": "model",
                "currentValue": "sonnet",
                "options": [
                    ["value": "sonnet", "name": "Sonnet"]
                ]
            ]
        ]

        XCTAssertNil(ACPModeConfigurationParser.parseModeConfiguration(from: options, expectedConfigID: "mode"))
    }

    func testParsesBySpecificConfigIDNotCategory() {
        let options: [[String: Any]] = [
            [
                "id": "executor",
                "category": "mode",
                "type": "select",
                "currentValue": "auto",
                "options": [["value": "auto", "name": "Auto"]]
            ],
            [
                "id": "permission",
                "category": "mode",
                "type": "select",
                "currentValue": "default",
                "options": [
                    ["value": "default", "name": "Default"],
                    ["value": "bypass", "name": "Bypass"]
                ]
            ],
            [
                "id": "mode",
                "category": "mode",
                "type": "select",
                "currentValue": "build",
                "options": [["value": "build", "name": "Build"]]
            ]
        ]

        let permission = ACPModeConfigurationParser.parseModeConfiguration(from: options, expectedConfigID: "permission")
        XCTAssertEqual(permission?.configID, "permission")
        XCTAssertEqual(permission?.currentModeID, "default")
        XCTAssertEqual(permission?.options.map(\.id), ["default", "bypass"])

        let mode = ACPModeConfigurationParser.parseModeConfiguration(from: options, expectedConfigID: "mode")
        XCTAssertEqual(mode?.configID, "mode")
        XCTAssertEqual(mode?.currentModeID, "build")

        XCTAssertNil(ACPModeConfigurationParser.parseModeConfiguration(from: options, expectedConfigID: "missing"))
    }

    func testApprovalModeSelectionUsesExactPolicyIDNotDisplayName() {
        let options: [ACPModeConfiguration.Option] = [
            .init(id: "ask", name: "Manual"),
            .init(id: "default", name: "Manual")
        ]
        XCTAssertEqual(ACPModeConfigurationParser.approvalModeOption(in: options, expectedModeID: "default")?.id, "default")
        XCTAssertEqual(ACPModeConfigurationParser.approvalModeOption(in: options, expectedModeID: "ask")?.id, "ask")
        XCTAssertNil(ACPModeConfigurationParser.approvalModeOption(in: options, expectedModeID: "manual"))

        let autoOnly: [ACPModeConfiguration.Option] = [
            .init(id: "acceptEdits", name: "Accept Edits"),
            .init(id: "plan", name: "Plan"),
            .init(id: "auto", name: "Auto")
        ]
        XCTAssertNil(ACPModeConfigurationParser.approvalModeOption(in: autoOnly, expectedModeID: "default"))
    }

    func testValidateModeSwitchResponseRequiresExpectedCurrentModeForConfigOption() throws {
        let matching: [String: Any] = [
            "configOptions": [
                [
                    "id": "mode",
                    "category": "mode",
                    "type": "select",
                    "currentValue": "default",
                    "options": [
                        ["value": "default", "name": "Manual"],
                        ["value": "auto", "name": "Auto"]
                    ]
                ]
            ]
        ]
        let configuration = try ACPModeConfigurationParser.validateModeSwitchResponse(
            result: matching,
            method: "session/set_config_option",
            expectedConfigID: "mode",
            expectedModeID: "default"
        )
        XCTAssertEqual(configuration?.currentModeID, "default")

        var mismatch = matching
        var modeOptions = mismatch["configOptions"] as? [[String: Any]] ?? []
        modeOptions[0]["currentValue"] = "auto"
        mismatch["configOptions"] = modeOptions
        XCTAssertThrowsError(try ACPModeConfigurationParser.validateModeSwitchResponse(
            result: mismatch,
            method: "session/set_config_option",
            expectedConfigID: "mode",
            expectedModeID: "default"
        )) { error in
            XCTAssertEqual((error as? GatewayError)?.code, .permissionModeUnavailable)
            XCTAssertTrue((error as? GatewayError)?.message.contains("auto") == true, "\(error)")
            XCTAssertTrue((error as? GatewayError)?.message.contains("default") == true, "\(error)")
        }

        XCTAssertThrowsError(try ACPModeConfigurationParser.validateModeSwitchResponse(
            result: ["configOptions": []],
            method: "session/set_config_option",
            expectedConfigID: "mode",
            expectedModeID: "default"
        )) { error in
            XCTAssertEqual((error as? GatewayError)?.code, .permissionModeUnavailable)
        }
    }

    func testValidateLegacySetModeResponseAcceptsEmptyAndRejectsMismatch() throws {
        let accepted = try ACPModeConfigurationParser.validateModeSwitchResponse(
            result: [String: Any](),
            method: "session/set_mode",
            expectedConfigID: "mode",
            expectedModeID: "default"
        )
        XCTAssertNil(accepted)

        XCTAssertThrowsError(try ACPModeConfigurationParser.validateModeSwitchResponse(
            result: ["modes": ["currentModeId": "auto"]],
            method: "session/set_mode",
            expectedConfigID: "mode",
            expectedModeID: "default"
        )) { error in
            XCTAssertEqual((error as? GatewayError)?.code, .permissionModeUnavailable)
        }
    }

    func testPolicyTableResolvesSpecificIdentifiersAndSupportFlags() {
        let claude = PermissionModePolicy.policy(for: AgentConfig(
            name: "Claude", command: "/opt/homebrew/bin/claude-agent-acp", arguments: [],
            environment: [:], enabled: true
        ))
        XCTAssertEqual(claude, PermissionModePolicy(configID: "mode", modeID: "default", isSupported: true))

        let gemini = PermissionModePolicy.policy(for: AgentConfig(
            name: "Gemini", command: "gemini", arguments: ["--acp"],
            environment: [:], enabled: true, libraryId: "acp-gemini"
        ))
        XCTAssertEqual(gemini, PermissionModePolicy(configID: "mode", modeID: "default", isSupported: true))
        XCTAssertEqual(gemini?.requiresManualApprovalMode, true)

        let goose = PermissionModePolicy.policy(for: AgentConfig(
            name: "Goose", command: "goose", arguments: ["acp"],
            environment: [:], enabled: true
        ))
        XCTAssertEqual(goose, PermissionModePolicy(configID: "mode", modeID: "approve", isSupported: true))
        XCTAssertEqual(goose?.requiresManualApprovalMode, true)

        let codex = PermissionModePolicy.policy(for: AgentConfig(
            name: "Codex", command: "codex-acp", arguments: [],
            environment: [:], enabled: true, libraryId: "acp-codex"
        ))
        XCTAssertEqual(codex, PermissionModePolicy(
            configID: "mode",
            modeID: "read-only",
            isSupported: true,
            minimumAgentVersion: "2.0.0"
        ))

        let amp = PermissionModePolicy.policy(for: AgentConfig(
            name: "Amp", command: "amp-acp", arguments: [],
            environment: [:], enabled: true, libraryId: "acp-amp"
        ))
        XCTAssertEqual(amp, PermissionModePolicy(configID: "permission", modeID: nil, isSupported: false))
        XCTAssertEqual(amp?.requiresManualApprovalMode, false)

        let qwen = PermissionModePolicy.policy(for: AgentConfig(
            name: "Qwen Code", command: "qwen", arguments: ["--acp"],
            environment: [:], enabled: true, libraryId: "acp-qwen"
        ))
        XCTAssertEqual(qwen, PermissionModePolicy(configID: "mode", modeID: "default", isSupported: true))
        XCTAssertEqual(qwen?.requiresManualApprovalMode, true)

        let opencode = PermissionModePolicy.policy(for: AgentConfig(
            name: "OpenCode", command: "opencode", arguments: ["acp"],
            environment: [:], enabled: true, libraryId: "acp-opencode"
        ))
        XCTAssertEqual(opencode, PermissionModePolicy(configID: nil, modeID: nil, isSupported: false))

        let plain = PermissionModePolicy.policy(for: AgentConfig(
            name: "Plain", command: "/usr/bin/true", arguments: [],
            environment: [:], enabled: true
        ))
        XCTAssertNil(plain)
    }

    func testCodexPolicyMinimumVersionParsing() {
        let codex = PermissionModePolicy.policy(for: AgentConfig(
            name: "Codex", command: "codex-acp", arguments: [],
            environment: [:], enabled: true
        ))
        XCTAssertEqual(codex?.minimumAgentVersion, "2.0.0")
        XCTAssertTrue(AgentVersion.meetsMinimum("2.0.0", minimumVersion: "2.0.0"))
        XCTAssertTrue(AgentVersion.meetsMinimum("2.0.1", minimumVersion: "2.0.0"))
        XCTAssertTrue(AgentVersion.meetsMinimum("v2.1.0", minimumVersion: "2.0.0"))
        XCTAssertTrue(AgentVersion.meetsMinimum("2.0.0+build.7", minimumVersion: "2.0.0"))
        XCTAssertFalse(AgentVersion.meetsMinimum("1.13.1", minimumVersion: "2.0.0"))
        XCTAssertFalse(AgentVersion.meetsMinimum("2.0.0-beta.1", minimumVersion: "2.0.0"))
        XCTAssertFalse(AgentVersion.meetsMinimum(nil, minimumVersion: "2.0.0"))
        XCTAssertFalse(AgentVersion.meetsMinimum("unknown", minimumVersion: "2.0.0"))
    }

    func testApprovalModeVersionErrorFailsClosedForMissingOrOldCodexVersion() {
        let codex = PermissionModePolicy(
            configID: "mode",
            modeID: "read-only",
            isSupported: true,
            minimumAgentVersion: "2.0.0"
        )
        XCTAssertNil(ACPModeConfigurationParser.approvalModeVersionError(
            policy: codex,
            observedInfo: AgentObservedInfo(agentVersion: "2.0.0")
        ))
        XCTAssertNil(ACPModeConfigurationParser.approvalModeVersionError(
            policy: codex,
            observedInfo: AgentObservedInfo(agentVersion: "2.1.0")
        ))
        let versions: [String?] = [nil, "1.13.1", "2.0.0-beta.1", "unknown"]
        for version in versions {
            let error = ACPModeConfigurationParser.approvalModeVersionError(
                policy: codex,
                observedInfo: AgentObservedInfo(agentVersion: version)
            )
            XCTAssertEqual(error?.code, .permissionModeUnavailable, "版本 \(version ?? "nil") 应被拒绝")
            XCTAssertTrue(error?.message.contains("2.0.0") == true, "\(error?.message ?? "")")
            XCTAssertTrue(error?.message.contains(version ?? "未知") == true, "\(error?.message ?? "")")
        }
        let claude = PermissionModePolicy(configID: "mode", modeID: "default", isSupported: true)
        XCTAssertNil(ACPModeConfigurationParser.approvalModeVersionError(
            policy: claude,
            observedInfo: AgentObservedInfo(agentVersion: "1.0.0")
        ))
    }

    func testApprovalModeVersionErrorAppliesToExplicitPolicyModeSelection() {
        let codex = PermissionModePolicy(
            configID: "mode",
            modeID: "read-only",
            isSupported: true,
            minimumAgentVersion: "2.0.0"
        )
        let oldVersion = AgentObservedInfo(agentVersion: "1.13.1")
        let supportedVersion = AgentObservedInfo(agentVersion: "2.0.0")

        let explicitOld = ACPModeConfigurationParser.approvalModeVersionError(
            policy: codex,
            selection: .mode("read-only"),
            observedInfo: oldVersion
        )
        XCTAssertEqual(explicitOld?.code, .permissionModeUnavailable, "显式选择策略模式也必须执行最低版本守卫")
        XCTAssertNil(ACPModeConfigurationParser.approvalModeVersionError(
            policy: codex,
            selection: .mode("read-only"),
            observedInfo: supportedVersion
        ))
        XCTAssertNil(ACPModeConfigurationParser.approvalModeVersionError(
            policy: codex,
            selection: .mode("workspace-write"),
            observedInfo: oldVersion
        ), "非策略声明模式不套用策略模式的最低版本限制")
        XCTAssertNotNil(ACPModeConfigurationParser.approvalModeVersionError(
            policy: codex,
            selection: .manual,
            observedInfo: oldVersion
        ))
        XCTAssertNil(ACPModeConfigurationParser.approvalModeVersionError(
            policy: codex,
            selection: .agentDefault,
            observedInfo: oldVersion
        ))
        XCTAssertNil(ACPModeConfigurationParser.approvalModeVersionError(
            policy: nil,
            selection: .mode("read-only"),
            observedInfo: oldVersion
        ))
    }

    func testPolicyAliasMatchingIgnoresArbitraryArgumentValuesAndFlags() {
        let modelFlag = PermissionModePolicy.policy(for: AgentConfig(
            name: "Custom", command: "/usr/local/bin/my-acp",
            arguments: ["--model", "gemini-2.5-pro"],
            environment: [:], enabled: true
        ))
        XCTAssertNil(modelFlag)

        let configFlag = PermissionModePolicy.policy(for: AgentConfig(
            name: "Custom", command: "my-acp",
            arguments: ["--config", "/opt/codex-acp/config.json"],
            environment: [:], enabled: true
        ))
        XCTAssertNil(configFlag)

        let extensionFlag = PermissionModePolicy.policy(for: AgentConfig(
            name: "Custom", command: "my-acp",
            arguments: ["--extension", "claude-code-acp"],
            environment: [:], enabled: true
        ))
        XCTAssertNil(extensionFlag)

        let unrelatedRunner = PermissionModePolicy.policy(for: AgentConfig(
            name: "Custom", command: "npx",
            arguments: ["-y", "some-other-agent", "--model", "gemini-2.5-pro"],
            environment: [:], enabled: true
        ))
        XCTAssertNil(unrelatedRunner)

        let unrelatedExplicitPackage = PermissionModePolicy.policy(for: AgentConfig(
            name: "Custom", command: "npx",
            arguments: ["--package=some-other-agent", "gemini", "--acp"],
            environment: [:], enabled: true
        ))
        XCTAssertNil(unrelatedExplicitPackage)
    }

    func testPolicyAliasMatchingRecognizesExecutableAndPackageNames() {
        let gemini = PermissionModePolicy.policy(for: AgentConfig(
            name: "Gemini", command: "npx",
            arguments: ["-y", "@google/gemini-cli@latest", "--acp"],
            environment: [:], enabled: true
        ))
        XCTAssertEqual(gemini, PermissionModePolicy(configID: "mode", modeID: "default", isSupported: true))

        let explicitGemini = PermissionModePolicy.policy(for: AgentConfig(
            name: "Gemini", command: "npx",
            arguments: ["--package=@google/gemini-cli@latest", "gemini", "--acp"],
            environment: [:], enabled: true
        ))
        XCTAssertEqual(explicitGemini, gemini)

        let codex = PermissionModePolicy.policy(for: AgentConfig(
            name: "Codex", command: "bunx",
            arguments: ["@agentclientprotocol/codex-acp@2.0.0"],
            environment: [:], enabled: true
        ))
        XCTAssertEqual(codex, PermissionModePolicy(
            configID: "mode",
            modeID: "read-only",
            isSupported: true,
            minimumAgentVersion: "2.0.0"
        ))

        let goose = PermissionModePolicy.policy(for: AgentConfig(
            name: "Goose", command: "pnpm",
            arguments: ["dlx", "goose@latest", "acp"],
            environment: [:], enabled: true
        ))
        XCTAssertEqual(goose, PermissionModePolicy(configID: "mode", modeID: "approve", isSupported: true))

        let qwen = PermissionModePolicy.policy(for: AgentConfig(
            name: "Qwen Code", command: "npx",
            arguments: ["-y", "@qwen-code/qwen-code@0.35.1", "--acp"],
            environment: [:], enabled: true
        ))
        XCTAssertEqual(qwen, PermissionModePolicy(configID: "mode", modeID: "default", isSupported: true))

        let direct = PermissionModePolicy.policy(for: AgentConfig(
            name: "Claude", command: "/opt/homebrew/bin/claude-agent-acp",
            arguments: [],
            environment: [:], enabled: true
        ))
        XCTAssertEqual(direct, PermissionModePolicy(configID: "mode", modeID: "default", isSupported: true))
    }

    func testPolicyAliasMatchingRejectsUnrelatedScopedAndBareNames() {
        let unrelatedScopedGemini = PermissionModePolicy.policy(for: AgentConfig(
            name: "Other", command: "npx",
            arguments: ["-y", "@other/gemini-cli@latest", "--acp"],
            environment: [:], enabled: true
        ))
        XCTAssertNil(unrelatedScopedGemini)

        for command in ["gemini-cli", "kimi-code", "cli"] {
            let bare = PermissionModePolicy.policy(for: AgentConfig(
                name: "Other", command: command,
                arguments: [],
                environment: [:], enabled: true
            ))
            XCTAssertNil(bare, command)
        }

        let scopedKilocode = PermissionModePolicy.policy(for: AgentConfig(
            name: "Kilo", command: "npx",
            arguments: ["-y", "@kilocode/cli@7.8.32", "acp"],
            environment: [:], enabled: true
        ))
        XCTAssertNotNil(scopedKilocode)
        XCTAssertFalse(scopedKilocode?.isSupported ?? true)
    }

    func testPolicyWithoutConfigIDSkipsModeOptionParsing() {
        let options: [[String: Any]] = [
            [
                "id": "mode",
                "category": "mode",
                "type": "select",
                "currentValue": "build",
                "options": [["value": "build", "name": "Build"], ["value": "plan", "name": "Plan"]]
            ]
        ]
        let opencode = PermissionModePolicy.policy(for: AgentConfig(
            name: "OpenCode", command: "opencode", arguments: ["acp"],
            environment: [:], enabled: true, libraryId: "acp-opencode"
        ))
        XCTAssertNil(ACPModeConfigurationParser.parseModeConfiguration(from: options, policy: opencode))

        let claude = PermissionModePolicy.policy(for: AgentConfig(
            name: "Claude", command: "claude-agent-acp", arguments: [],
            environment: [:], enabled: true, libraryId: "acp-claude"
        ))
        let parsed = ACPModeConfigurationParser.parseModeConfiguration(from: options, policy: claude)
        XCTAssertEqual(parsed?.configID, "mode")
        XCTAssertEqual(parsed?.currentModeID, "build")

        let unmapped = ACPModeConfigurationParser.parseModeConfiguration(from: options, policy: nil)
        XCTAssertEqual(unmapped?.configID, "mode")
    }

    func testParseModeConfigurationRejectsEmptyOptionList() {
        let options: [[String: Any]] = [[
            "id": "mode",
            "name": "Mode",
            "category": "mode",
            "type": "select",
            "currentValue": "default",
            "options": []
        ]]
        XCTAssertNil(ACPModeConfigurationParser.parseModeConfiguration(from: options, expectedConfigID: "mode"))
    }

    func testParseModelConfigPreservesObservedEmptyOptionsList() {
        let result: [String: Any] = [
            "configOptions": [[
                "id": "model",
                "name": "Model",
                "type": "select",
                "currentValue": "old-model",
                "options": []
            ]]
        ]
        let parsed = ACPModeConfigurationParser.parseModelConfig(result)
        XCTAssertEqual(parsed?.info.models, [], "显式空 options 数组表示已观测且无可用模型，不能当作未观测 nil")
        XCTAssertEqual(parsed?.info.modelOptions, [])
    }

    func testParseModelConfigLeavesMissingOptionsUnobserved() {
        let result: [String: Any] = [
            "configOptions": [[
                "id": "model",
                "name": "Model",
                "type": "select",
                "currentValue": "m"
            ]]
        ]
        let parsed = ACPModeConfigurationParser.parseModelConfig(result)
        XCTAssertNil(parsed?.info.models, "缺少 options 字段应视为未观测")
        XCTAssertNil(parsed?.info.modelOptions)
    }
}
