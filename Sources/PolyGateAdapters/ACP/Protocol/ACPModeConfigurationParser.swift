import Foundation
import PolyGateDomain

/// 从 ACP `configOptions`（或 legacy `modes`）解析出的权限模式配置。
struct ACPModeConfiguration: Sendable, Equatable {
    struct Option: Sendable, Equatable {
        let id: String
        let name: String?
    }
    var configID: String?
    var options: [Option]
    var currentModeID: String?
}

/// 纯解析/校验逻辑：从 ACP 响应中提取模型与权限模式配置，不持有会话状态。
enum ACPModeConfigurationParser {
    struct ModelConfigParseResult: Sendable {
        let configID: String
        let info: AgentObservedInfo
    }

    /// 策略显式声明 `configID: nil` 时，该 Agent 的会话 `mode`/`modes` 不是权限审批配置，应跳过模式解析。
    static func allowsModeConfigurationParsing(policy: PermissionModePolicy?) -> Bool {
        guard let policy else { return true }
        guard let configID = policy.configID?.trimmingCharacters(in: .whitespacesAndNewlines) else {
            return false
        }
        return !configID.isEmpty
    }

    /// 校验策略要求的最低 Agent 版本；版本缺失或低于最低版本时返回 `.permissionModeUnavailable`。
    static func approvalModeVersionError(
        policy: PermissionModePolicy,
        observedInfo: AgentObservedInfo?
    ) -> GatewayError? {
        guard let minimumVersion = policy.minimumAgentVersion else { return nil }
        let reportedVersion = observedInfo?.agentVersion?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard AgentVersion.meetsMinimum(reportedVersion, minimumVersion: minimumVersion) else {
            let displayVersion = reportedVersion.flatMap { $0.isEmpty ? nil : $0 } ?? "未知"
            return GatewayError(
                code: .permissionModeUnavailable,
                message: "目标 Agent 版本 \(displayVersion) 不满足手动权限审批模式的最低版本要求 \(minimumVersion)"
            )
        }
        return nil
    }

    /// 按审批模式选择校验策略要求的最低 Agent 版本。
    ///
    /// `manual` 与 `mode:<policy modeID>` 都会切换到策略声明的受保护模式，必须执行版本守卫；
    /// `agent-default` 与其他自定义模式不适用该守卫。
    static func approvalModeVersionError(
        policy: PermissionModePolicy?,
        selection: ApprovalMode,
        observedInfo: AgentObservedInfo?
    ) -> GatewayError? {
        guard let policy else { return nil }
        switch selection {
        case .manual:
            return approvalModeVersionError(policy: policy, observedInfo: observedInfo)
        case .mode(let rawModeID):
            let modeID = rawModeID.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !modeID.isEmpty, modeID == policy.modeID else { return nil }
            return approvalModeVersionError(policy: policy, observedInfo: observedInfo)
        case .agentDefault:
            return nil
        }
    }

    /// 从 `configOptions` 数组（或单个配置项对象）中解析模型项。
    static func parseModelConfig(_ result: [String: Any]) -> ModelConfigParseResult? {
        let candidates: [[String: Any]]
        if let options = result["configOptions"] as? [[String: Any]] {
            candidates = options
        } else if result["id"] != nil || result["name"] != nil || result["configId"] != nil {
            candidates = [result]
        } else {
            return nil
        }
        for option in candidates {
            let rawProtocolID = (option["id"] as? String) ?? (option["configId"] as? String)
            let normalizedProtocolID = rawProtocolID?.trimmingCharacters(in: .whitespacesAndNewlines)
            let optionID = (normalizedProtocolID?.isEmpty == false) ? normalizedProtocolID : nil
            let displayName = (option["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let optionID else { continue }
            let matchKeys = [optionID, displayName].compactMap { $0?.lowercased() }
            guard matchKeys.contains(where: { $0.contains("model") }) else { continue }
            let rawCurrent = (option["currentValue"] as? String) ?? (option["value"] as? String)
            let normalizedCurrent = rawCurrent?.trimmingCharacters(in: .whitespacesAndNewlines)
            let current: String? = (normalizedCurrent?.isEmpty == false) ? normalizedCurrent : nil
            var modelOptions: [ModelInfo] = []
            var seenModels = Set<String>()
            func appendChoice(_ choice: [String: Any]) {
                if let grouped = choice["options"] as? [[String: Any]] {
                    grouped.forEach(appendChoice)
                    return
                }
                // 可选模型必须带有可用于 set_config_option 的 value；显示名不能当作 id。
                guard let rawValue = choice["value"] as? String else { return }
                let value = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !value.isEmpty, seenModels.insert(value).inserted else { return }
                let description = choice["description"] as? String
                let contextLimit = (choice["contextLimit"] as? Int)
                    ?? (choice["contextLimit"] as? NSNumber)?.intValue
                modelOptions.append(ModelInfo(
                    id: value,
                    name: choice["name"] as? String,
                    description: description,
                    contextLimit: contextLimit
                ))
            }
            if let choices = option["options"] as? [[String: Any]] {
                choices.forEach(appendChoice)
            }
            return ModelConfigParseResult(
                configID: optionID,
                info: AgentObservedInfo(
                    currentModel: current,
                    models: modelOptions.isEmpty ? nil : modelOptions.map(\.id),
                    modelOptions: modelOptions.isEmpty ? nil : modelOptions
                )
            )
        }
        return nil
    }

    /// 解析 `configOptions` 中指定 id 的配置项（按具体 id 精确选取，不按 category 猜测）。
    /// - Parameters:
    ///   - options: `session/new` / `session/set_config_option` / `config_option_update` 返回的配置项数组。
    ///   - expectedConfigID: 要选取的具体 configId。
    /// - Returns: 找到匹配 id 的配置项时返回解析结果；否则返回 `nil`。
    static func parseModeConfiguration(
        from options: [[String: Any]],
        expectedConfigID: String
    ) -> ACPModeConfiguration? {
        let targetID = expectedConfigID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !targetID.isEmpty else { return nil }
        let option = options.first { candidate in
            let rawID = (candidate["id"] as? String) ?? (candidate["configId"] as? String)
            guard let configID = rawID?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !configID.isEmpty else { return false }
            return configID.lowercased() == targetID.lowercased()
        }
        guard let option else { return nil }
        let configID = (option["id"] as? String) ?? (option["configId"] as? String)
        var parsedOptions: [ACPModeConfiguration.Option] = []
        var seen = Set<String>()
        func append(_ entry: [String: Any]) {
            guard let value = entry["value"] as? String, !value.isEmpty else { return }
            let trimmedName = (entry["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let name = trimmedName.isEmpty ? value : trimmedName
            if seen.contains(value) { return }
            seen.insert(value)
            parsedOptions.append(ACPModeConfiguration.Option(id: value, name: name))
        }
        if let rawChoices = option["options"] as? [[String: Any]] {
            for choice in rawChoices {
                if let grouped = choice["options"] as? [[String: Any]] {
                    grouped.forEach(append)
                } else {
                    append(choice)
                }
            }
        }
        let rawCurrent = (option["currentValue"] as? String) ?? (option["value"] as? String)
        let current = rawCurrent?.trimmingCharacters(in: .whitespacesAndNewlines)
        let currentModeID: String? = (current?.isEmpty == false) ? current : nil
        return ACPModeConfiguration(configID: configID, options: parsedOptions, currentModeID: currentModeID)
    }

    /// 按策略解析会话模式配置。无策略时保持旧 `"mode"` 默认；显式策略声明 `configID: nil` 时跳过，
    /// 避免把主 Agent 模式（如 OpenCode build/plan）误当作权限审批模式配置。
    static func parseModeConfiguration(
        from options: [[String: Any]],
        policy: PermissionModePolicy?
    ) -> ACPModeConfiguration? {
        guard let policy else {
            return parseModeConfiguration(from: options, expectedConfigID: "mode")
        }
        guard let configID = policy.configID?.trimmingCharacters(in: .whitespacesAndNewlines),
              !configID.isEmpty else { return nil }
        return parseModeConfiguration(from: options, expectedConfigID: configID)
    }

    /// 解析 legacy `modes` 字典；没有可用模式时返回 `nil`。
    static func parseLegacyModeConfiguration(from modesDict: [String: Any]?) -> ACPModeConfiguration? {
        let options: [ACPModeConfiguration.Option] = (modesDict?["availableModes"] as? [[String: Any]] ?? []).compactMap { entry in
            guard let id = entry["id"] as? String, !id.isEmpty else { return nil }
            return ACPModeConfiguration.Option(id: id, name: entry["name"] as? String)
        }
        guard !options.isEmpty else { return nil }
        let rawCurrent = modesDict?["currentModeId"] as? String
        let current = rawCurrent?.trimmingCharacters(in: .whitespacesAndNewlines)
        return ACPModeConfiguration(
            configID: nil,
            options: options,
            currentModeID: (current?.isEmpty == false) ? current : nil
        )
    }

    /// 按模式 id 精确选择审批模式选项；缺失或只有显示名相似时返回 `nil`。
    static func approvalModeOption(
        in options: [ACPModeConfiguration.Option],
        expectedModeID: String
    ) -> ACPModeConfiguration.Option? {
        options.first(where: { $0.id == expectedModeID })
    }

    /// 校验模式切换响应：`session/set_config_option` 必须返回目标模式配置且当前值等于期望模式；
    /// legacy `session/set_mode` 的 `{}` 响应视为成功，若显式返回 configOptions/currentModeId 也需一致。
    /// - Throws: 响应缺失或不一致时抛出 `PERMISSION_MODE_UNAVAILABLE`。
    static func validateModeSwitchResponse(
        result: Any,
        method: String,
        expectedConfigID: String?,
        expectedModeID: String
    ) throws -> ACPModeConfiguration? {
        let dict = result as? [String: Any]
        var rawConfigOptions = dict?["configOptions"] as? [[String: Any]]
        if rawConfigOptions == nil, let dict,
           dict["id"] != nil || dict["configId"] != nil {
            // 兼容把更新后的配置项作为单个对象返回的 Agent。
            rawConfigOptions = [dict]
        }
        let expectedMode = expectedModeID.trimmingCharacters(in: .whitespacesAndNewlines)
        let parsed = rawConfigOptions.flatMap { rawOptions -> ACPModeConfiguration? in
            guard let configID = expectedConfigID?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !configID.isEmpty else { return nil }
            return parseModeConfiguration(from: rawOptions, expectedConfigID: configID)
        }
        func mismatch(_ actual: String?) -> GatewayError {
            GatewayError(
                code: .permissionModeUnavailable,
                message: "切换审批模式失败：Agent 返回当前模式 \(actual ?? "空")（期望 \(expectedMode)）"
            )
        }
        if method == "session/set_config_option" {
            guard let parsed, let actual = parsed.currentModeID, !actual.isEmpty else {
                throw GatewayError(
                    code: .permissionModeUnavailable,
                    message: "切换审批模式失败：Agent 响应未返回模式配置（期望 \(expectedMode)）"
                )
            }
            guard actual == expectedMode else { throw mismatch(actual) }
            return parsed
        }
        if let rawConfigOptions, !rawConfigOptions.isEmpty {
            guard let parsed, let actual = parsed.currentModeID, !actual.isEmpty, actual == expectedMode else {
                throw mismatch(parsed?.currentModeID)
            }
            return parsed
        }
        if let modes = dict?["modes"] as? [String: Any],
           let rawActual = modes["currentModeId"] as? String {
            let actual = rawActual.trimmingCharacters(in: .whitespacesAndNewlines)
            if !actual.isEmpty, actual != expectedMode {
                throw mismatch(actual)
            }
        }
        return nil
    }
}
