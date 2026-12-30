import Foundation
import Observation
import PolyGateCore
import PolyGateDomain

/// Token 验票控制器：向本地 `/mcp` 发起 initialize 探测并记录最近一次结果。
@MainActor
@Observable
public final class TokenProbeController {
    /// 最近一次验票结果；nil 表示尚未验票。
    public var authProbe: AuthProbeResult?
    /// 是否正在验票（用于禁用按钮与展示进度）。
    public var isProbing = false

    @ObservationIgnored private let runtime: () -> AppRuntime?
    @ObservationIgnored private let ingressToken: () -> String
    @ObservationIgnored private let mcpURLString: () -> String
    @ObservationIgnored private let isGatewayRunning: () -> Bool
    @ObservationIgnored private let agentName: (String) -> String
    @ObservationIgnored private let showToast: (String, ToastKind) -> Void
    @ObservationIgnored private let runtimeGeneration: () -> Int

    /// 依赖通过闭包注入，避免控制器直接持有 AppModel。
    public init(
        runtime: @escaping () -> AppRuntime?,
        ingressToken: @escaping () -> String,
        mcpURLString: @escaping () -> String,
        isGatewayRunning: @escaping () -> Bool,
        agentName: @escaping (String) -> String,
        showToast: @escaping (String, ToastKind) -> Void,
        runtimeGeneration: @escaping () -> Int = { 0 }
    ) {
        self.runtime = runtime
        self.ingressToken = ingressToken
        self.mcpURLString = mcpURLString
        self.isGatewayRunning = isGatewayRunning
        self.agentName = agentName
        self.showToast = showToast
        self.runtimeGeneration = runtimeGeneration
    }

    /// 对指定短期 token 记录发起一次 `/mcp` initialize 验票。
    public func probeToken(_ record: TokenAuditRecord) async {
        await probeBearer(
            token: record.token,
            label: PGI18n.t("短期 token \(agentName(record.agentID)) / \(record.invocationID.prefix(8))")
        )
    }

    /// 对当前 ingressToken 发起一次 `/mcp` initialize 验票。
    public func probeIngressToken() async {
        await probeBearer(token: ingressToken(), label: "ingressToken")
    }

    /// 向本地 `/mcp` 发送 initialize 验票并记录结果；若返回 Mcp-Session-Id 则以 DELETE 回收临时会话。
    private func probeBearer(token: String, label: String) async {
        guard !isProbing else {
            showToast(PGI18n.t("verifying_token_please_wait"), .waiting)
            return
        }
        guard isGatewayRunning() else {
            authProbe = AuthProbeResult(
                statusCode: nil,
                body: PGI18n.t("gateway_is_not_running_2"),
                note: PGI18n.t("\(label)：网关未运行，无法发送 /mcp 请求")
            )
            showToast(PGI18n.t("gateway_is_not_running_2"), .waiting)
            return
        }
        guard let url = URL(string: mcpURLString()), let currentRuntime = runtime() else {
            let message = PGI18n.t("gateway_not_ready_yet")
            authProbe = AuthProbeResult(
                statusCode: nil,
                body: message,
                note: PGI18n.t("\(label)：网关未就绪，无法发送 /mcp 请求")
            )
            showToast(message, .error)
            return
        }
        let generation = runtimeGeneration()
        isProbing = true
        defer { isProbing = false }
        let outcome = await currentRuntime.gatewayProbe.probe(token: token, url: url)
        guard !Task.isCancelled, runtimeGeneration() == generation, runtime() != nil else { return }
        if let failure = outcome.failureMessage {
            authProbe = AuthProbeResult(
                statusCode: nil,
                body: failure,
                note: PGI18n.t("\(label)：请求 /mcp 失败")
            )
            showToast(PGI18n.t("验票请求失败：\(failure)"), .error)
            return
        }
        authProbe = AuthProbeResult(
            statusCode: outcome.statusCode,
            body: outcome.body,
            note: outcome.statusCode == 401
                ? label + ": " + PGI18n.t("missing_or_invalid_token_returns_http_401").trimmingCharacters(in: .whitespaces)
                : PGI18n.t("\(label)：请求 /mcp 返回 HTTP \(outcome.statusCode ?? 0)")
        )
    }
}
