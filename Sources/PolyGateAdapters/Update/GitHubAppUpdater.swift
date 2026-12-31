import Foundation
import PolyGateCore
import PolyGateDomain

/// 基于 GitHub Releases 的自动更新服务实现。
///
/// 构造时同步判定应用位置：只有 `PolyGate.app`、bundle id `dev.polygate.app`、可执行文件存在、
/// 版本可解析且父目录可写时才支持自动更新；开发构建或只读位置分别报告不可用原因。
public actor GitHubAppUpdater: AppUpdateServicing {
    /// 当前运行应用版本；开发构建为 `nil`。
    public nonisolated let currentVersion: AppVersion?
    /// 当前应用位置支持的更新能力。
    public nonisolated let installSupport: UpdateInstallSupport

    private let workspace: UpdateWorkspace
    private let targetAppURL: URL
    private let client: GitHubReleaseClient
    private let verifier: UpdatePackageVerifier
    private let installer: UpdateInstaller

    /// 创建更新服务。
    /// - Parameters:
    ///   - dataDirectory: 应用数据目录；更新文件固定落在其 `updates/` 子目录。
    ///   - bundle: 当前应用包（默认 `.main`）；仅用于读取位置、标识与版本。
    ///   - session: 注入的 URLSession（测试可用 URLProtocol 桩）；省略时使用默认 ephemeral 配置。
    public init(dataDirectory: URL, bundle: Bundle = .main, session: URLSession? = nil) {
        let workspace = UpdateWorkspace(dataDirectory: dataDirectory)
        self.workspace = workspace
        self.targetAppURL = bundle.bundleURL
        let resolvedBundleURL = bundle.bundleURL.resolvingSymlinksInPath()
        let fm = FileManager.default
        let version = (bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String)
            .flatMap(AppVersion.init)
        let executableURL = bundle.executableURL
        let metadataValid = resolvedBundleURL.pathExtension.lowercased() == "app"
            && bundle.bundleIdentifier == "dev.polygate.app"
            && executableURL.map { fm.isExecutableFile(atPath: $0.path) } == true
            && version != nil
        if metadataValid, let version {
            self.currentVersion = version
            let parentURL = resolvedBundleURL.deletingLastPathComponent()
            self.installSupport = fm.isWritableFile(atPath: parentURL.path) ? .supported : .readOnlyLocation
        } else {
            self.currentVersion = nil
            self.installSupport = .developmentBuild
        }
        self.client = GitHubReleaseClient(session: session, currentVersion: version)
        self.verifier = UpdatePackageVerifier()
        self.installer = UpdateInstaller(workspace: workspace)
    }

    /// 查询 GitHub 最新正式发布。
    public func latestRelease() async throws -> UpdateRelease {
        try await client.fetchLatestRelease()
    }

    /// 清理并重建版本暂存目录，依次下载校验文件、下载 zip、运行本地校验。
    ///
    /// 任一步失败都会删除该版本暂存目录后重新抛出错误。
    public func stage(_ release: UpdateRelease) async throws -> StagedUpdate {
        do {
            try workspace.resetVersionDirectory(for: release.version)
            let checksumData = try await client.fetchChecksumData(for: release)
            let assetName = GitHubReleaseClient.assetName(for: release.version)
            let expectedHash = try UpdateChecksums.expectedHash(forAsset: assetName, in: checksumData)
            let zipURL = workspace.downloadURL(for: release.version)
            try await client.downloadAsset(for: release, to: zipURL)
            try Task.checkCancellation()
            let appURL = try await Self.verifyOffActor(
                verifier: verifier,
                zipURL: zipURL,
                expectedHash: expectedHash,
                extractionDirectory: workspace.extractionDirectoryURL(for: release.version),
                targetVersion: release.version
            )
            try Task.checkCancellation()
            return StagedUpdate(version: release.version, applicationURL: appURL)
        } catch {
            workspace.removeVersionDirectory(for: release.version)
            throw error
        }
    }

    /// 在脱离 actor 协作线程池的后台任务中执行同步校验，并把调用方取消传播到该任务。
    private static func verifyOffActor(
        verifier: UpdatePackageVerifier,
        zipURL: URL,
        expectedHash: String,
        extractionDirectory: URL,
        targetVersion: AppVersion
    ) async throws -> URL {
        let task = Task.detached(priority: .utility) {
            try verifier.verify(
                zipURL: zipURL,
                expectedHash: expectedHash,
                extractionDirectory: extractionDirectory,
                targetVersion: targetVersion
            )
        }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    /// 启动辅助安装脚本；仅 `.supported` 位置允许。
    public func install(_ update: StagedUpdate, currentProcessID: Int32) async throws {
        guard installSupport == .supported else {
            throw AppUpdateError.unsupported
        }
        try installer.install(update, targetAppURL: targetAppURL, currentProcessID: currentProcessID)
    }

    /// 读取并解析上次安装结果。
    public func readInstallResult() async -> UpdateInstallResult? {
        installer.readInstallResult()
    }

    /// 删除安装结果文件。
    public func clearInstallResult() async {
        installer.clearInstallResult()
    }

    /// 丢弃暂存更新。
    public func discardPreparedUpdate() async {
        installer.discardPreparedUpdate()
    }
}
