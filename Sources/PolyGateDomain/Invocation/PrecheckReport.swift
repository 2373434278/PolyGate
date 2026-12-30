import Foundation

/// 发起调用弹窗的预检步骤结果。
public struct PrecheckStep: Codable, Sendable, Equatable, Identifiable {
    /// 步骤稳定标识（如 targetValidation/recursionGuard/concurrencyGate）。
    public var key: String
    /// 步骤展示标题。
    public var title: String
    /// 步骤展示副标题。
    public var subtitle: String
    /// 本步骤是否通过；尚未执行的步骤为 false 且 `code` 为 nil。设为 true 会清空 `code`。
    public var passed: Bool {
        didSet { if passed { code = nil } }
    }
    /// 失败时对应的网关错误码；通过或尚未执行时为 nil。设为非 nil 会令 `passed` 为 false。
    public var code: GatewayErrorCode? {
        didSet { if code != nil { passed = false } }
    }
    /// 失败详情或补充说明；默认为空串。
    public var detail: String

    /// `Identifiable` id，等于 `key`。
    public var id: String { key }

    /// 创建预检步骤；默认通过步骤不带错误码。
    public init(
        key: String,
        title: String,
        subtitle: String,
        passed: Bool,
        code: GatewayErrorCode? = nil,
        detail: String = ""
    ) {
        self.key = key
        self.title = title
        self.subtitle = subtitle
        self.passed = passed
        self.code = passed ? nil : code
        self.detail = detail
    }

    private enum CodingKeys: String, CodingKey {
        case key, title, subtitle, passed, code, detail
    }

    /// 反序列化预检步骤：同样归一化 `passed`/`code`，拒绝通过步骤携带错误码。
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            key: try container.decode(String.self, forKey: .key),
            title: try container.decode(String.self, forKey: .title),
            subtitle: try container.decode(String.self, forKey: .subtitle),
            passed: try container.decode(Bool.self, forKey: .passed),
            code: try container.decodeIfPresent(GatewayErrorCode.self, forKey: .code),
            detail: try container.decodeIfPresent(String.self, forKey: .detail) ?? ""
        )
    }
}

/// 预检链（TargetValidation → RecursionGuard → ConcurrencyGate → Execute）的无副作用结果。
public struct InvokePrecheckReport: Codable, Sendable, Equatable {
    /// 是否可继续执行：仅当所有步骤通过且 `code == nil` 时为 true。
    /// 步骤全部通过但 `code` 非 nil 表示预检通过后在启动前被取消/拒绝（如弹窗关闭）。
    public let ok: Bool
    /// 按执行顺序排列的预检步骤结果。
    public let steps: [PrecheckStep]
    /// 首个失败步骤或取消原因的错误码；`ok == true` 时为 nil。
    public let code: GatewayErrorCode?
    /// 总体说明消息。
    public let message: String
    /// 校验后解析出的绝对工作目录；预检失败前未解析时为 nil。
    public let resolvedCwd: String?
    /// 含目标在内的调用链；用于递归与深度检查展示。
    public let path: [String]

    /// 创建预检报告。
    public init(
        ok: Bool,
        steps: [PrecheckStep],
        code: GatewayErrorCode? = nil,
        message: String,
        resolvedCwd: String? = nil,
        path: [String] = []
    ) {
        let firstFailureCode = steps.first(where: { !$0.passed && $0.code != nil })?.code
        let effectiveCode = code ?? firstFailureCode
        self.steps = steps
        self.code = effectiveCode
        self.ok = ok && effectiveCode == nil && steps.allSatisfy(\.passed)
        self.message = message
        self.resolvedCwd = resolvedCwd
        self.path = path
    }

    private enum CodingKeys: String, CodingKey {
        case ok, steps, code, message, resolvedCwd, path
    }

    /// 反序列化预检报告：归一化 `ok`/`code` 与步骤的一致性。
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            ok: try container.decode(Bool.self, forKey: .ok),
            steps: try container.decode([PrecheckStep].self, forKey: .steps),
            code: try container.decodeIfPresent(GatewayErrorCode.self, forKey: .code),
            message: try container.decode(String.self, forKey: .message),
            resolvedCwd: try container.decodeIfPresent(String.self, forKey: .resolvedCwd),
            path: try container.decodeIfPresent([String].self, forKey: .path) ?? []
        )
    }
}
