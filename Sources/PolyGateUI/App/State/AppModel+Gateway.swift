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
        // 网关主机可能仍在监听（例如上次停止超时）；此时同步为运行中而不是再次启动。
        if let runningPort = await runtime.gateway.currentPort() {
            guard runtimeGeneration == generation else { return }
            gatewayStatus = .running(port: runningPort)
            gatewayFailureReason = nil
            portInUseMessage = nil
            errorBanner = nil
            return
        }
        let port = config?.port ?? runtime.config.port
        do {
            let actualPort = try await runtime.gateway.start(port: port)
            guard runtimeGeneration == generation else { return }
            gatewayStatus = .running(port: actualPort)
            gatewayFailureReason = nil
            portInUseMessage = nil
            errorBanner = nil
        } catch let error as GatewayStartError {
            guard runtimeGeneration == generation else { return }
            switch error {
            case .portInUse(let occupiedPort):
                let message = PGI18n.t("端口 \(occupiedPort) 已被占用")
                portInUseMessage = message
                gatewayFailureReason = message
                gatewayStatus = .failed(message: message)
            case .failed(let reason):
                gatewayFailureReason = reason
                gatewayStatus = .failed(message: reason)
                errorBanner = reason
            }
        } catch {
            guard runtimeGeneration == generation else { return }
            gatewayFailureReason = error.localizedDescription
            gatewayStatus = .failed(message: error.localizedDescription)
            errorBanner = error.localizedDescription
        }
    }

    /// 停止网关并清空失败原因；运行时不可用、已过期或主机未在时限内停止时返回 false。
    @discardableResult
    public func stopGateway() async -> Bool {
        guard let runtime else { return false }
        let generation = runtimeGeneration
        await runtime.gateway.stop()
        guard runtimeGeneration == generation else { return false }
        if await runtime.gateway.currentPort() != nil {
            let message = PGI18n.t("网关未能及时停止")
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
        guard var runtime else { return }
        let trimmed = portDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let port = Int(trimmed), GatewayConfig.portRange.contains(port) else {
            errorBanner = PGI18n.t("port_must_be_an_integer_between_1024_and_65535")
            return
        }
        var newConfig = runtime.config
        newConfig.port = port
        do {
            try configProvider.saveConfiguration(newConfig)
        } catch {
            errorBanner = error.localizedDescription
            return
        }
        runtime.config = newConfig
        self.runtime = runtime
        self.config = newConfig
        errorBanner = nil
        portInUseMessage = nil
        await startGateway()
    }

    /// 「保存限额并应用」：校验草稿并写入 config.json，再请求 Composition Root 重建运行时。
    /// 有进行中的调用或运行时/应用处理器未就绪时拒绝；应用失败保留已写入的配置并展示错误。
    public func saveGatewayLimits() async {
        guard !isApplyingLimits else { return }
        guard var runtime else {
            errorBanner = PGI18n.t("gateway_not_ready_yet")
            return
        }
        guard let applyHandler = limitsApplyHandler else {
            errorBanner = PGI18n.t("gateway_not_ready_yet")
            return
        }
        guard activeInvocationCount == 0 else {
            errorBanner = PGI18n.t("gateway_limits_active_calls_block")
            return
        }
        let settings: GatewayLimitSettings
        do {
            settings = try limitsDraft.makeSettings()
        } catch is GatewayLimitsDraftError {
            errorBanner = PGI18n.t("gateway_limits_must_be_integers")
            return
        } catch {
            errorBanner = PGI18n.t("gateway_limits_out_of_range")
            return
        }
        var newConfig = runtime.config
        newConfig.limits = settings
        do {
            try configProvider.saveConfiguration(newConfig)
        } catch {
            errorBanner = error.localizedDescription
            return
        }
        isApplyingLimits = true
        defer { isApplyingLimits = false }
        runtime.config = newConfig
        self.runtime = runtime
        self.config = newConfig
        if let failure = await applyHandler() {
            errorBanner = PGI18n.t("gateway_limits_saved_but_apply_failed") + failure
            return
        }
        guard gatewayFailureReason == nil else { return }
        errorBanner = nil
        showToast(PGI18n.t("gateway_limits_saved"), kind: .success)
    }

    /// 配置损坏横幅的「恢复默认」（由 Composition Root 执行改名备份 + 写默认 + 重建运行时）。
    public func recoverFromCorruption() async {
        guard let recoveryHandler else { return }
        await recoveryHandler()
    }
}
