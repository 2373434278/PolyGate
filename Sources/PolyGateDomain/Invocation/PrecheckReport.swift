import Foundation

/// 发起调用弹窗的预检步骤结果。
public struct PrecheckStep: Codable, Sendable, Equatable, Identifiable {
    /// 预检步骤状态：尚未执行、已通过或失败（携带错误码）。
    public enum Status: Sendable, Equatable {
        /// 尚未执行。
        case pending
        /// 已通过。
        case passed
        /// 失败，关联网关错误码。
        case failed(GatewayErrorCode)
    }

    /// 步骤稳定标识（如 targetValidation/recursionGuard/concurrencyGate）。
    public var key: String
    /// 步骤展示标题。
    public var title: String
    /// 步骤展示副标题。
    public var subtitle: String
    /// 显式状态，保证 `passed` 与 `code` 始终一致、不出现顺序相关的互相覆盖。
    public var status: Status
    /// 本步骤是否通过；尚未执行的步骤与失败步骤为 false。设为 true 仅在当前不是失败状态时生效，
    /// 失败步骤不能被静默改写为通过；设为 false 在失败状态保留原错误码。
    public var passed: Bool {
        get { status == .passed }
        set {
            switch (newValue, status) {
            case (true, .failed):
                return
            case (true, _):
                status = .passed
            case (false, .failed):
                return
            case (false, _):
                status = .pending
            }
        }
    }
    /// 失败时对应的网关错误码；通过或尚未执行时为 nil。设为非 nil 进入失败状态，设为 nil 清除失败状态。
    public var code: GatewayErrorCode? {
        get {
            if case .failed(let code) = status { return code }
            return nil
        }
        set {
            if let newValue {
                status = .failed(newValue)
            } else if case .failed = status {
                status = .pending
            }
        }
    }
    /// 失败详情或补充说明；默认为空串。
    public var detail: String

    /// `Identifiable` id，等于 `key`。
    public var id: String { key }

    /// 创建预检步骤；`passed` 为 true 时归一化为通过（忽略 `code`），否则有 `code` 为失败、无 `code` 为未执行。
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
        if passed {
            self.status = .passed
        } else if let code {
            self.status = .failed(code)
        } else {
            self.status = .pending
        }
        self.detail = detail
    }

    private enum CodingKeys: String, CodingKey {
        case key, title, subtitle, passed, code, detail
    }

    /// 反序列化预检步骤：保持 JSON 形状 `{passed, code}`；拒绝通过步骤携带错误码（抛 `DecodingError.dataCorrupted`）。
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let passed = try container.decode(Bool.self, forKey: .passed)
        let code = try container.decodeIfPresent(GatewayErrorCode.self, forKey: .code)
        if passed, code != nil {
            throw DecodingError.dataCorruptedError(
                forKey: .code,
                in: container,
                debugDescription: "通过步骤不得携带错误码"
            )
        }
        self.init(
            key: try container.decode(String.self, forKey: .key),
            title: try container.decode(String.self, forKey: .title),
            subtitle: try container.decode(String.self, forKey: .subtitle),
            passed: passed,
            code: code,
            detail: try container.decodeIfPresent(String.self, forKey: .detail) ?? ""
        )
    }

    /// 编码为 `{key, title, subtitle, passed, code, detail}`，与旧版字段形状兼容。
    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(key, forKey: .key)
        try container.encode(title, forKey: .title)
        try container.encode(subtitle, forKey: .subtitle)
        try container.encode(passed, forKey: .passed)
        try container.encodeIfPresent(code, forKey: .code)
        try container.encode(detail, forKey: .detail)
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
