import Darwin
import Foundation
import PolyGateDomain

extension ManagedRuntimeCoordinator: AgentLaunchResolving {
    /// 解析插件绑定 Agent 的托管 Bun 启动计划；入口、摘要或兼容性不满足时失败关闭。
    /// - Parameter config: 目标 Agent 配置。
    /// - Returns: 启动计划；`pluginID == nil` 时返回 `nil`。
    /// - Throws: `GatewayError`（`RUNTIME_NOT_INSTALLED` / `PLUGIN_NOT_INSTALLED` /
    ///   `PLUGIN_INTEGRITY_FAILED` / `PLUGIN_INCOMPATIBLE`）。
    public func resolveLaunchPlan(for config: AgentConfig) async throws -> AgentLaunchPlan? {
        guard let pluginID = config.pluginID else { return nil }
        if !didReconcile {
            _ = performReconcile()
        }
        guard case .ready(let runtimeInstallation) = runtimeStatus else {
            throw GatewayError(
                code: .runtimeNotInstalled,
                message: "托管 Bun 运行时尚未安装或已损坏，无法启动插件 \(pluginID)"
            )
        }
        if let stateError = pluginStateError {
            throw GatewayError(
                code: .pluginIntegrityFailed,
                message: "插件状态文件损坏，无法解析插件 \(pluginID)：\(stateError.description)"
            )
        }
        guard let installation = pluginInstallations[pluginID] else {
            throw GatewayError(
                code: .pluginNotInstalled,
                message: "插件 \(pluginID) 尚未安装或已卸载"
            )
        }
        do {
            let constraint = try VersionConstraint(installation.requiredRuntimeRange)
            guard let current = SemVer(runtimeInstallation.version) else {
                throw GatewayError(
                    code: .pluginIntegrityFailed,
                    message: "托管 Bun 版本号非法：\(runtimeInstallation.version)"
                )
            }
            if !constraint.isSatisfied(by: current) {
                throw GatewayError(
                    code: .pluginIncompatible,
                    message: "插件 \(pluginID) 需要 Bun \(installation.requiredRuntimeRange)，当前托管版本为 \(runtimeInstallation.version)"
                )
            }
        } catch let error as GatewayError {
            throw error
        } catch {
            throw GatewayError(
                code: .pluginIntegrityFailed,
                message: "插件 \(pluginID) 运行时约束非法：\(installation.requiredRuntimeRange)"
            )
        }
        if let reason = pluginStore.validatePluginInstallation(installation) {
            throw GatewayError(
                code: .pluginIntegrityFailed,
                message: "插件 \(pluginID) 安装不一致：\(reason)"
            )
        }
        let manifest: PluginManifest
        do {
            manifest = try pluginStore.loadPluginManifest(for: installation)
        } catch {
            throw GatewayError(
                code: .pluginIntegrityFailed,
                message: "插件 \(pluginID) 清单标记缺失或损坏"
            )
        }
        let runtimeBinary: URL
        do {
            runtimeBinary = try runtimeStore.runtimeBinaryURL(for: runtimeInstallation)
        } catch {
            throw GatewayError(
                code: .runtimeNotInstalled,
                message: "托管 Bun 运行时二进制不可用：\(error.localizedDescription)"
            )
        }
        let entryURL: URL
        do {
            entryURL = try pluginStore.pluginEntryURL(for: installation)
        } catch {
            throw GatewayError(
                code: .pluginIntegrityFailed,
                message: "插件 \(pluginID) 入口路径非法：\(error.localizedDescription)"
            )
        }
        guard isRegularFile(entryURL) else {
            throw GatewayError(
                code: .pluginIntegrityFailed,
                message: "插件 \(pluginID) 入口文件缺失或不是普通文件"
            )
        }
        guard FileManager.default.isExecutableFile(atPath: runtimeBinary.path) else {
            throw GatewayError(
                code: .runtimeNotInstalled,
                message: "托管 Bun 运行时二进制不可执行"
            )
        }
        return AgentLaunchPlan(
            executablePath: runtimeBinary.path,
            arguments: [entryURL.path] + manifest.args,
            environmentOverrides: [:],
            pathPrepend: runtimeBinary.deletingLastPathComponent().path
        )
    }

    /// 使用 `lstat` 判断路径本身是否为普通文件，不跟随符号链接（入口路径包含性已由存储层校验）。
    private func isRegularFile(_ url: URL) -> Bool {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return false }
        return (info.st_mode & S_IFMT) == S_IFREG
    }
}
