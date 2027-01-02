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
    private var activeStagingVersions: Set<String> = []
    private var stagingWaiters: [String: [StagingWaiter]] = [:]

    /// 等待同版本暂存槽位的调用者；`id` 用于取消时精确移除并恢复一次。
    private struct StagingWaiter {
        let id: UUID
        let continuation: CheckedContinuation<Void, Never>
    }

    /// 创建更新服务。
    /// - Parameters:
    ///   - dataDirectory: 应用数据目录；更新文件固定落在其 `updates/` 子目录。
    ///   - bundle: 当前应用包（默认 `.main`）；仅用于读取位置、标识与版本。
    ///   - session: 注入的 URLSession（测试可用 URLProtocol 桩）；省略时使用默认 ephemeral 配置。
    public init(dataDirectory: URL, bundle: Bundle = .main, session: URLSession? = nil) {
        let workspace = UpdateWorkspace(dataDirectory: dataDirectory)
        let resolvedBundleURL = bundle.bundleURL.resolvingSymlinksInPath()
        self.workspace = workspace
        self.targetAppURL = resolvedBundleURL
        let fm = FileManager.default
        let version = (bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String)
            .flatMap(AppVersion.init)
        let executableURL = bundle.executableURL
        let metadataValid = resolvedBundleURL.pathExtension.lowercased() == "app"
            && bundle.bundleIdentifier == PolyGateAppIdentity.bundleIdentifier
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
        let versionKey = release.version.description
        try await acquireStagingSlot(for: versionKey)
        defer { releaseStagingSlot(for: versionKey) }
        try Task.checkCancellation()
        do {
            try workspace.resetVersionDirectory(for: release.version)
            let checksumData = try await client.fetchChecksumData(for: release)
            let assetName = GitHubReleaseClient.assetName(for: release.version)
            let expectedHash = try UpdateChecksums.expectedHash(forAsset: assetName, in: checksumData)
            let zipURL = workspace.downloadURL(for: release.version)
            try await client.downloadAsset(for: release, to: zipURL)
            try Task.checkCancellation()
            let appURL = try await verifier.verify(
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

    /// 等待同版本的进行中暂存调用结束，避免并发下载/解压与清理互相删除同一目录；等待期间响应任务取消。
    private func acquireStagingSlot(for versionKey: String) async throws {
        if Task.isCancelled { throw CancellationError() }
        while activeStagingVersions.contains(versionKey) {
            let waiterID = UUID()
            await withTaskCancellationHandler {
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    if Task.isCancelled {
                        continuation.resume()
                    } else {
                        stagingWaiters[versionKey, default: []].append(
                            StagingWaiter(id: waiterID, continuation: continuation)
                        )
                    }
                }
            } onCancel: {
                Task { [weak self] in
                    await self?.cancelStagingWaiter(for: versionKey, id: waiterID)
                }
            }
            if Task.isCancelled { throw CancellationError() }
        }
        if Task.isCancelled { throw CancellationError() }
        activeStagingVersions.insert(versionKey)
    }

    /// 取消指定等待者：仅当仍在队列中时移除并恢复一次 continuation。
    private func cancelStagingWaiter(for versionKey: String, id: UUID) {
        guard var list = stagingWaiters[versionKey],
              let index = list.firstIndex(where: { $0.id == id }) else {
            return
        }
        let waiter = list.remove(at: index)
        if list.isEmpty {
            stagingWaiters.removeValue(forKey: versionKey)
        } else {
            stagingWaiters[versionKey] = list
        }
        waiter.continuation.resume()
    }

    /// 释放版本暂存槽位并唤醒等待者，由等待循环重新竞争。
    private func releaseStagingSlot(for versionKey: String) {
        activeStagingVersions.remove(versionKey)
        let waiters = stagingWaiters.removeValue(forKey: versionKey) ?? []
        for waiter in waiters { waiter.continuation.resume() }
    }

    /// 启动辅助安装脚本；仅 `.supported` 位置允许。
    public func install(_ update: StagedUpdate, currentProcessID: Int32) async throws {
        guard installSupport == .supported else {
            throw AppUpdateError.unsupported
        }
        guard let current = currentVersion else {
            throw AppUpdateError.unsupported
        }
        guard update.version > current else {
            throw AppUpdateError.invalidPackage("更新包版本不高于当前版本")
        }
        guard update.applicationURL.standardizedFileURL == workspace.extractedAppURL(for: update.version).standardizedFileURL else {
            throw AppUpdateError.invalidPackage("暂存更新路径与版本不匹配")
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
