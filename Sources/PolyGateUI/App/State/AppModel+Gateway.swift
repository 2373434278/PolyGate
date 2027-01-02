import Foundation
import PolyGateCore
import PolyGateDomain

@MainActor
extension AppModel {
    // MARK: - 网关控制

    /// 启动网关；端口占用会设置持久端口横幅，其它失败设置可关闭错误横幅。
    public func startGateway() async {
        guard let runtime else { return }
        guard !isStartingGateway, !isGatewayRunning else { return }
        let generation = runtimeGeneration
        isStartingGateway = true
        defer {
            if runtimeGeneration == generation {
                isStartingGateway = false
            }
        }
        let port = config?.port ?? runtime.config.port
        // 网关主机可能仍在监听（例如上次停止超时）。端口与配置一致时直接同步为运行中；
        // 不一致时先停止旧监听再按配置端口启动，避免把旧端口误报为运行中。
        if let runningPort = await runtime.gateway.currentPort() {
            guard runtimeGeneration == generation else { return }
            if runningPort == port {
                clearGatewayFailureBanner()
                gatewayStatus = .running(port: runningPort)
                gatewayFailureReason = nil
                portInUseMessage = nil
                return
            }
            await runtime.gateway.stop()
            guard runtimeGeneration == generation else { return }
            if await runtime.gateway.currentPort() != nil {
                clearGatewayFailureBanner()
                let message = PGI18n.pick(
                    "端口 \(runningPort) 与配置端口 \(port) 不一致，网关未能切换端口",
                    "Port \(runningPort) does not match configured port \(port); the gateway failed to switch ports"
                )
                gatewayFailureReason = message
                gatewayStatus = .failed(message: message)
                errorBanner = message
                return
            }
        }
        do {
            let actualPort = try await runtime.gateway.start(port: port)
            guard runtimeGeneration == generation else { return }
            clearGatewayFailureBanner()
            gatewayStatus = .running(port: actualPort)
            gatewayFailureReason = nil
            portInUseMessage = nil
        } catch let error as GatewayStartError {
            guard runtimeGeneration == generation else { return }
            switch error {
            case .portInUse(let occupiedPort):
                clearGatewayFailureBanner()
                let message = PGI18n.pick("端口 \(occupiedPort) 已被占用", "Port \(occupiedPort) is already in use")
                portInUseMessage = message
                gatewayFailureReason = message
                gatewayStatus = .failed(message: message)
            case .failed(let reason):
                let safeReason = SensitiveText.singleLineRedacted(reason)
                gatewayFailureReason = safeReason
                gatewayStatus = .failed(message: safeReason)
                errorBanner = safeReason
            }
        } catch {
            guard runtimeGeneration == generation else { return }
            let description = SensitiveText.errorDescription(error)
            gatewayFailureReason = description
            gatewayStatus = .failed(message: description)
            errorBanner = description
        }
    }

    /// 停止网关并清空失败原因；运行时不可用、已过期或主机未在时限内停止时返回 false。
    @discardableResult
    public func stopGateway() async -> Bool {
        guard let runtime, !isApplyingLimits else { return false }
        let generation = runtimeGeneration
        await runtime.gateway.stop()
        guard runtimeGeneration == generation else { return false }
        if await runtime.gateway.currentPort() != nil {
            clearGatewayFailureBanner()
            let message = PGI18n.pick("网关未能及时停止", "The gateway did not stop in time")
            gatewayFailureReason = message
            gatewayStatus = .failed(message: message)
            return false
        }
        gatewayStatus = .stopped
        gatewayFailureReason = nil
        return true
    }

    /// 运行中则停止网关，否则执行「保存并启动」。
    public func toggleGateway() async {
        if isGatewayRunning {
            await stopGateway()
        } else {
            await saveAndStart()
        }
    }

    /// 「保存并启动」：先校验并写配置，再启动。失败/停止状态下可用。
    public func saveAndStart() async {
        guard !isApplyingLimits else { return }
        guard var runtime else { return }
        let trimmed = portDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let port = Int(trimmed), GatewayConfig.portRange.contains(port) else {
            errorBanner = "port_must_be_an_integer_between_1024_and_65535"
            return
        }
        var newConfig = runtime.config
        newConfig.port = port
        do {
            try configProvider.saveConfiguration(newConfig)
        } catch {
            errorBanner = SensitiveText.errorDescription(error)
            return
        }
        runtime.config = newConfig
        self.runtime = runtime
        self.config = newConfig
        portInUseMessage = nil
        await startGateway()
    }

    /// 「保存限额并应用」：校验草稿并写入 config.json，再请求 Composition Root 重建运行时。
    /// 有进行中的调用或运行时/应用处理器未就绪时拒绝；应用失败保留已写入的配置并展示错误。
    public func saveGatewayLimits() async {
        guard !isApplyingLimits else { return }
        guard var runtime else {
            errorBanner = "gateway_not_ready_yet"
            return
        }
        guard let applyHandler = limitsApplyHandler else {
            errorBanner = "gateway_not_ready_yet"
            return
        }
        guard activeInvocationCount == 0 else {
            errorBanner = "gateway_limits_active_calls_block"
            return
        }
        let settings: GatewayLimitSettings
        do {
            settings = try limitsDraft.makeSettings()
        } catch let error as GatewayLimitsDraftError {
            errorBanner = SensitiveText.errorDescription(error)
            return
        } catch {
            errorBanner = "gateway_limits_out_of_range"
            return
        }
        let previousConfig = runtime.config
        var newConfig = runtime.config
        newConfig.limits = settings
        do {
            try configProvider.saveConfiguration(newConfig)
        } catch {
            errorBanner = SensitiveText.errorDescription(error)
            return
        }
        isApplyingLimits = true
        defer { isApplyingLimits = false }
        runtime.config = newConfig
        self.runtime = runtime
        self.config = newConfig
        if let failure = await applyHandler() {
            // 运行时重建失败：磁盘保留已保存的新配置，但内存回退到之前运行的配置，避免 UI/运行时
            // 把未生效的限制当作已生效；横幅明确提示已保存但尚未应用。
            runtime.config = previousConfig
            self.runtime = runtime
            self.config = previousConfig
            errorBanner = PGI18n.source("gateway_limits_saved_but_apply_failed") + SensitiveText.singleLineRedacted(failure)
            return
        }
        guard gatewayFailureReason == nil else { return }
        errorBanner = nil
        showToast(PGI18n.t("gateway_limits_saved"), kind: .success)
    }

    /// 仅清除由网关失败原因产生的错误横幅；与网关无关的横幅保持不变。
    private func clearGatewayFailureBanner() {
        if let failure = gatewayFailureReason, errorBanner == failure {
            errorBanner = nil
        }
    }

    /// 配置损坏横幅的「恢复默认」（由 Composition Root 执行改名备份 + 写默认 + 重建运行时）。
    public func recoverFromCorruption() async {
        guard let recoveryHandler else { return }
        await recoveryHandler()
    }
}
