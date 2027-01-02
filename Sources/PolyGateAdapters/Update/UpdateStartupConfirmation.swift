import Foundation
import PolyGateCore
import PolyGateDomain

/// 更新后启动确认适配器：读取安装脚本注入的环境变量，校验固定路径与版本后原子写入确认标记。
public struct UpdateStartupConfirmation: UpdateStartupConfirmationWriting {
    /// 安装脚本注入的确认标记路径环境变量名。
    public static let fileEnvironmentKey = "POLYGATE_UPDATE_CONFIRMATION_FILE"
    /// 安装脚本注入的确认版本环境变量名。
    public static let versionEnvironmentKey = "POLYGATE_UPDATE_CONFIRMATION_VERSION"

    private let environment: [String: String]
    private let currentVersion: AppVersion?
    private let workspace: UpdateWorkspace

    /// 创建启动确认适配器。
    /// - Parameters:
    ///   - environment: 进程环境（测试可注入）；缺少相关变量时为无操作。
    ///   - currentVersion: 当前运行应用版本；开发构建为 `nil`。
    ///   - dataDirectory: 应用数据目录，确认标记固定位于其 `updates/startup-confirmed.txt`。
    public init(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        currentVersion: AppVersion?,
        dataDirectory: URL
    ) {
        self.environment = environment
        self.currentVersion = currentVersion
        self.workspace = UpdateWorkspace(dataDirectory: dataDirectory)
    }

    /// 写入确认标记并返回被确认的版本；非更新启动返回 `nil`；路径非法、版本缺失或不匹配抛出错误。
    /// - Throws: `UpdateStartupConfirmationError.invalidPath`、`.missingRequestedVersion`、`.versionMismatch` 或写入错误。
    public func confirmIfRequested() throws -> AppVersion? {
        let fileValue = environment[Self.fileEnvironmentKey]
        let versionValue = environment[Self.versionEnvironmentKey]
        if fileValue == nil, versionValue == nil {
            return nil
        }
        guard let fileValue, !fileValue.isEmpty else {
            throw UpdateStartupConfirmationError.invalidPath
        }
        guard let versionValue,
              !versionValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw UpdateStartupConfirmationError.missingRequestedVersion(
                current: currentVersion?.description
            )
        }

        let expectedURL = workspace.confirmationURL
            .resolvingSymlinksInPath()
            .standardizedFileURL
        let requestedURL = URL(fileURLWithPath: fileValue)
            .resolvingSymlinksInPath()
            .standardizedFileURL
        guard requestedURL.path == expectedURL.path else {
            throw UpdateStartupConfirmationError.invalidPath
        }

        guard let requestedVersion = AppVersion(versionValue),
              let currentVersion,
              requestedVersion == currentVersion else {
            throw UpdateStartupConfirmationError.versionMismatch(
                requested: versionValue,
                current: currentVersion?.description
            )
        }

        try workspace.ensureRootDirectory()
        // 与安装脚本逐字节比对原始 VERSION 环境变量，避免规范化后的版本与脚本期望不一致。
        let content = Data("\(versionValue)\n".utf8)
        try AtomicFileStore.atomicWrite(content, to: workspace.confirmationURL)
        return requestedVersion
    }
}
