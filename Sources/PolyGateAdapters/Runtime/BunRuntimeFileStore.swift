import Darwin
import Foundation
import PolyGateCore
import PolyGateDomain

/// 托管 Bun 运行时的文件系统持久化：目录 0700、文件 0600、原子状态写入与版本目录原子切换。
public struct BunRuntimeFileStore: ManagedRuntimeStoring, PluginInstallationStoring {
    /// 数据目录路径布局。
    public let paths: ManagedRuntimePaths

    /// 以数据根目录创建存储。
    /// - Parameter dataDirectory: 数据根目录（`~/.polygate` 或 `POLYGATE_DATA_DIR`）。
    public init(dataDirectory: URL) {
        self.paths = ManagedRuntimePaths(dataDirectory: dataDirectory)
    }

    /// 以显式路径布局创建存储（测试注入）。
    /// - Parameter paths: 路径布局。
    public init(paths: ManagedRuntimePaths) {
        self.paths = paths
    }

    // MARK: - 状态读取与写入

    /// 运行时状态文件结构；schemaVersion 2 增加上一版本记录以支持回退。
    private struct PersistedRuntimeState: Codable {
        var schemaVersion: Int
        var runtime: BunRuntimeInstallation?
        var previous: BunRuntimeInstallation?
    }

    /// 读取状态文件；文件不存在返回 `nil`；兼容 schemaVersion 1（无 previous）。
    private func loadState() throws -> PersistedRuntimeState? {
        let stateURL = paths.runtimeStateURL
        guard FileManager.default.fileExists(atPath: stateURL.path) else {
            return nil
        }
        let data: Data
        do {
            data = try Data(contentsOf: stateURL)
        } catch {
            throw RuntimeManagementError(
                code: .installFailed,
                message: "无法读取运行时状态文件：\(error.localizedDescription)"
            )
        }
        let state: PersistedRuntimeState
        do {
            state = try JSONDecoder().decode(PersistedRuntimeState.self, from: data)
        } catch {
            throw RuntimeManagementError(
                code: .corruptState,
                message: "运行时状态文件损坏：\(error.localizedDescription)"
            )
        }
        guard state.schemaVersion == 1 || state.schemaVersion == 2 else {
            throw RuntimeManagementError(
                code: .installFailed,
                message: "不支持的运行时状态 schemaVersion：\(state.schemaVersion)"
            )
        }
        return state
    }

    /// 读取活动运行时记录。
    public func loadRuntimeInstallation() throws -> BunRuntimeInstallation? {
        try loadState()?.runtime
    }

    /// 读取保留用于回退的上一版本运行时记录。
    public func loadPreviousRuntimeInstallation() throws -> BunRuntimeInstallation? {
        try loadState()?.previous
    }

    /// 原子切换到上一版本运行时，并把当前版本保留为可回退版本。
    public func activatePreviousRuntimeInstallation() throws -> BunRuntimeInstallation {
        guard let state = try loadState() else {
            throw RuntimeManagementError(
                code: .rollbackUnavailable,
                message: "没有可回退的运行时状态记录"
            )
        }
        guard let current = state.runtime, let previous = state.previous else {
            throw RuntimeManagementError(
                code: .rollbackUnavailable,
                message: "没有可回退的上一版本托管 Bun 运行时"
            )
        }
        if let reason = validateRuntimeInstallation(previous) {
            throw RuntimeManagementError(
                code: .corruptState,
                message: "上一版本托管 Bun 运行时不可用：\(reason)"
            )
        }
        let keepCurrent = current.version != previous.version
            && validateRuntimeInstallation(current) == nil
        let retainedPrevious = keepCurrent ? current : nil
        try saveRuntimeState(previous, previous: retainedPrevious)
        var keptVersions: Set<String> = [previous.version]
        if let retainedPrevious {
            keptVersions.insert(retainedPrevious.version)
        } else if current.version != previous.version {
            // 当前版本损坏但从未请求删除：保留其目录，允许后续诊断与修复。
            keptVersions.insert(current.version)
        }
        pruneRuntimeVersionDirectories(keeping: keptVersions)
        return previous
    }

    /// 原子写入运行时状态文件（0600）。
    /// - Parameters:
    ///   - installation: 活动运行时；`nil` 表示未安装。
    ///   - previous: 可回退的上一版本运行时。
    private func saveRuntimeState(
        _ installation: BunRuntimeInstallation?,
        previous: BunRuntimeInstallation? = nil
    ) throws {
        do {
            try ensurePrivateDirectory(paths.runtimesRootURL)
            let state = PersistedRuntimeState(
                schemaVersion: 2,
                runtime: installation,
                previous: previous
            )
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            let data = try encoder.encode(state)
            try AtomicFileStore.atomicWrite(data, to: paths.runtimeStateURL)
        } catch let error as RuntimeManagementError {
            throw error
        } catch let error as ConfigStoreError {
            throw RuntimeManagementError(
                code: .installFailed,
                message: "无法写入运行时状态文件：\(error.localizedDescription)"
            )
        } catch {
            throw RuntimeManagementError(
                code: .installFailed,
                message: "无法编码运行时状态：\(error.localizedDescription)"
            )
        }
    }

    /// 将不在保留集合中的版本目录移入 trash（提交/回退成功后清理旧版本，可恢复）。
    private func pruneRuntimeVersionDirectories(keeping versions: Set<String>) {
        let fm = FileManager.default
        guard isDirectoryNotSymlink(paths.runtimeVersionsRootURL),
              !versions.isEmpty,
              let children = try? fm.contentsOfDirectory(
                  at: paths.runtimeVersionsRootURL,
                  includingPropertiesForKeys: nil,
                  options: []
              ) else {
            return
        }
        do {
            try ensurePrivateDirectory(paths.runtimeTrashRootURL)
        } catch {
            // 无法确认回收目录可用时不裁剪，避免移入符号链接目标或永久删除仍被引用的版本。
            return
        }
        for child in children where !versions.contains(child.lastPathComponent) {
            let trashURL = paths.runtimeTrashRootURL.appendingPathComponent(
                "pruned-\(UUID().uuidString.lowercased())",
                isDirectory: true
            )
            do {
                try fm.moveItem(at: child, to: trashURL)
            } catch {
                // 移动失败时保留原目录，不做不可恢复的永久删除。
                continue
            }
        }
    }

    // MARK: - 暂存目录

    /// 创建新的 0700 暂存目录。
    public func makeRuntimeStagingDirectory() throws -> URL {
        do {
            try ensurePrivateDirectory(paths.runtimesRootURL)
            try ensurePrivateDirectory(paths.runtimeStagingRootURL)
            let directory = paths.runtimeStagingRootURL.appendingPathComponent(
                UUID().uuidString.lowercased(),
                isDirectory: true
            )
            try FileManager.default.createDirectory(
                at: directory,
                withIntermediateDirectories: false,
                attributes: [.posixPermissions: 0o700]
            )
            try FileManager.default.setAttributes(
                [.posixPermissions: 0o700],
                ofItemAtPath: directory.path
            )
            return directory
        } catch let error as RuntimeManagementError {
            throw error
        } catch {
            throw RuntimeManagementError(
                code: .installFailed,
                message: "无法创建运行时暂存目录：\(error.localizedDescription)"
            )
        }
    }

    /// 清理指定暂存目录；仅接受暂存根目录内路径，失败忽略。
    public func discardRuntimeStagingDirectory(_ directory: URL) {
        let target = directory.standardizedFileURL
        guard isDirectoryNotSymlink(paths.runtimeStagingRootURL),
              ManagedRuntimePathSafety.isContained(target, in: paths.runtimeStagingRootURL) else {
            return
        }
        try? FileManager.default.removeItem(at: target)
    }

    /// 清理 `.staging` 与 `.trash` 残留。
    public func cleanupRuntimeTemporaryDirectories() {
        cleanupChildren(of: paths.runtimeStagingRootURL)
        cleanupChildren(of: paths.runtimeTrashRootURL)
    }

    /// 清理运行时安装缓存目录。
    public func cleanupRuntimeCache() {
        try? FileManager.default.removeItem(at: paths.runtimeCacheRootURL)
    }

    // MARK: - 原子提交

    /// 原子提交运行时安装：写标记 → 旧版本移入 trash → 新版本改名到版本目录 → 原子写状态；失败回滚。
    public func commitRuntimeInstallation(
        _ installation: BunRuntimeInstallation,
        stagingDirectory: URL
    ) throws {
        guard installation.hasSafeBinaryPath else {
            throw RuntimeManagementError(code: .installFailed, message: "运行时二进制相对路径非法")
        }
        guard ManagedRuntimePathSafety.isSafeComponent(installation.version) else {
            throw RuntimeManagementError(
                code: .installFailed,
                message: "运行时版本目录名非法：\(installation.version)"
            )
        }
        let fm = FileManager.default
        let staging = stagingDirectory.standardizedFileURL
        guard ManagedRuntimePathSafety.isContained(staging, in: paths.runtimeStagingRootURL),
              isDirectoryNotSymlink(staging) else {
            throw RuntimeManagementError(code: .installFailed, message: "暂存目录无效或不在暂存根目录内")
        }
        let stagedBinary = resolveRelativePath(installation.binaryRelativePath, under: staging)
        guard isRegularNonSymlinkFile(stagedBinary),
              isExecutable(stagedBinary) else {
            throw RuntimeManagementError(
                code: .installFailed,
                message: "暂存目录缺少可执行的 bun 二进制：\(stagedBinary.path)"
            )
        }

        do {
            try ensurePrivateDirectory(paths.runtimesRootURL)
            try ensurePrivateDirectory(paths.runtimeVersionsRootURL)
            try ensurePrivateDirectory(paths.runtimeTrashRootURL)
        } catch let error as RuntimeManagementError {
            throw error
        } catch {
            throw RuntimeManagementError(
                code: .installFailed,
                message: "无法准备运行时目录：\(error.localizedDescription)"
            )
        }

        let markerURL = staging.appendingPathComponent(".polygate-runtime.json", isDirectory: false)
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            let markerData = try encoder.encode(installation)
            try AtomicFileStore.atomicWrite(markerData, to: markerURL)
        } catch {
            throw RuntimeManagementError(
                code: .installFailed,
                message: "无法写入运行时标记文件：\(error.localizedDescription)"
            )
        }

        let priorState: PersistedRuntimeState?
        var priorStateWasCorrupt = false
        do {
            priorState = try loadState()
        } catch let error as RuntimeManagementError where error.code == .corruptState {
            // 仅损坏的 JSON 状态按无先前状态继续并由新安装覆盖；I/O 失败与
            // 不支持的 schema 必须抛出，避免在状态未知时裁剪掉可回退版本。
            priorState = nil
            priorStateWasCorrupt = true
        }
        let oldCurrent = priorState?.runtime
        let priorPrevious = priorState?.previous
        let oldCurrentValid = oldCurrent.flatMap { validateRuntimeInstallation($0) == nil ? $0 : nil }
        let retainedPrevious: BunRuntimeInstallation?
        if let oldCurrentValid, oldCurrentValid.version != installation.version {
            retainedPrevious = oldCurrentValid
        } else if let priorPrevious,
                  priorPrevious.version != installation.version,
                  validateRuntimeInstallation(priorPrevious) == nil {
            retainedPrevious = priorPrevious
        } else {
            retainedPrevious = nil
        }

        let finalURL = paths.runtimeVersionDirectoryURL(version: installation.version)
        let trashBaseName = UUID().uuidString.lowercased()
        let oldTrashURL = paths.runtimeTrashRootURL.appendingPathComponent(
            "old-\(trashBaseName)",
            isDirectory: true
        )
        var movedOld = false
        if fm.fileExists(atPath: finalURL.path) {
            do {
                try fm.moveItem(at: finalURL, to: oldTrashURL)
                movedOld = true
            } catch {
                throw RuntimeManagementError(
                    code: .installFailed,
                    message: "无法替换旧版运行时目录：\(error.localizedDescription)"
                )
            }
        }

        var installedNew = false
        do {
            try fm.moveItem(at: staging, to: finalURL)
            installedNew = true
            if let reason = validateRuntimeInstallation(installation) {
                throw RuntimeManagementError(
                    code: .installFailed,
                    message: "运行时安装校验失败：\(reason)"
                )
            }
            try saveRuntimeState(installation, previous: retainedPrevious)
        } catch {
            let mapped = error as? RuntimeManagementError
                ?? RuntimeManagementError(
                    code: .installFailed,
                    message: "提交运行时安装失败：\(error.localizedDescription)"
                )
            if installedNew {
                let failedURL = paths.runtimeTrashRootURL.appendingPathComponent(
                    "failed-\(trashBaseName)",
                    isDirectory: true
                )
                try? fm.moveItem(at: finalURL, to: failedURL)
            }
            if movedOld {
                do {
                    try fm.moveItem(at: oldTrashURL, to: finalURL)
                } catch {
                    // 旧版本无法恢复到原位置时必须让调用方知道磁盘状态与状态文件已不一致。
                    throw RuntimeManagementError(
                        code: .installFailed,
                        message: "提交失败且无法恢复旧版本运行时目录（旧版本留在 \(oldTrashURL.path)，新版本可能仍在 \(finalURL.path)）：\(mapped.message)"
                    )
                }
            }
            throw mapped
        }
        if movedOld {
            try? fm.removeItem(at: oldTrashURL)
        }
        if !priorStateWasCorrupt {
            let keepVersions = Set([installation.version, retainedPrevious?.version].compactMap { $0 })
            pruneRuntimeVersionDirectories(keeping: keepVersions)
        }
    }

    // MARK: - 校验与路径解析

    /// 校验安装目录、标记与二进制可执行性。
    public func validateRuntimeInstallation(_ installation: BunRuntimeInstallation) -> String? {
        guard installation.hasSafeBinaryPath else {
            return "运行时二进制相对路径非法"
        }
        guard ManagedRuntimePathSafety.isSafeComponent(installation.version) else {
            return "运行时版本目录名非法：\(installation.version)"
        }
        let versionDirectory = paths.runtimeVersionDirectoryURL(version: installation.version)
        guard isDirectoryNotSymlink(versionDirectory) else {
            return "运行时版本目录缺失或不可用：\(versionDirectory.path)"
        }
        let markerURL = paths.runtimeMarkerURL(version: installation.version)
        guard let markerData = try? Data(contentsOf: markerURL),
              let marker = try? JSONDecoder().decode(BunRuntimeInstallation.self, from: markerData) else {
            return "运行时标记文件缺失或损坏：\(markerURL.path)"
        }
        guard marker == installation else {
            return "运行时标记与状态记录不一致"
        }
        guard installation.hasConsistentPlan else {
            return "运行时计划与安装记录不一致"
        }
        let binaryURL: URL
        do {
            binaryURL = try runtimeBinaryURL(for: installation)
        } catch {
            return "无法解析运行时二进制路径"
        }
        var info = stat()
        guard lstat(binaryURL.path, &info) == 0 else {
            return "运行时二进制缺失：\(binaryURL.path)"
        }
        guard (info.st_mode & S_IFMT) == S_IFREG else {
            return "运行时二进制不是普通文件：\(binaryURL.path)"
        }
        guard info.st_size > 0 else {
            return "运行时二进制为空：\(binaryURL.path)"
        }
        guard access(binaryURL.path, X_OK) == 0 else {
            return "运行时二进制不可执行：\(binaryURL.path)"
        }
        let resolvedBinary = binaryURL.standardizedFileURL.resolvingSymlinksInPath().path
        let resolvedDirectory = versionDirectory.standardizedFileURL.resolvingSymlinksInPath().path
        guard resolvedBinary.hasPrefix(resolvedDirectory + "/") else {
            return "运行时二进制真实路径越出安装目录"
        }
        return nil
    }

    /// 解析安装对应的二进制绝对路径。
    public func runtimeBinaryURL(for installation: BunRuntimeInstallation) throws -> URL {
        guard installation.hasSafeBinaryPath else {
            throw RuntimeManagementError(
                code: .corruptState,
                message: "运行时二进制相对路径非法：\(installation.binaryRelativePath)"
            )
        }
        guard ManagedRuntimePathSafety.isSafeComponent(installation.version) else {
            throw RuntimeManagementError(
                code: .corruptState,
                message: "运行时版本目录名非法：\(installation.version)"
            )
        }
        let directory = paths.runtimeVersionDirectoryURL(version: installation.version)
        return resolveRelativePath(installation.binaryRelativePath, under: directory)
    }

    // MARK: - 卸载

    /// 移除活动运行时目录与状态记录；失败回滚目录。
    public func removeRuntime() throws {
        let fm = FileManager.default
        do {
            try ensurePrivateDirectory(paths.runtimesRootURL)
            try ensurePrivateDirectory(paths.runtimeTrashRootURL)
        } catch let error as RuntimeManagementError {
            throw error
        } catch {
            throw RuntimeManagementError(
                code: .installFailed,
                message: "无法准备运行时目录：\(error.localizedDescription)"
            )
        }

        var movedTrashURL: URL?
        if fm.fileExists(atPath: paths.runtimeVersionsRootURL.path)
            || isSymbolicLink(paths.runtimeVersionsRootURL) {
            let trashURL = paths.runtimeTrashRootURL.appendingPathComponent(
                "remove-\(UUID().uuidString.lowercased())",
                isDirectory: true
            )
            do {
                try fm.moveItem(at: paths.runtimeVersionsRootURL, to: trashURL)
                movedTrashURL = trashURL
            } catch {
                throw RuntimeManagementError(
                    code: .installFailed,
                    message: "无法移除运行时目录：\(error.localizedDescription)"
                )
            }
        }
        do {
            if fm.fileExists(atPath: paths.runtimeStateURL.path) {
                try saveRuntimeState(nil)
            }
        } catch {
            if let movedTrashURL {
                do {
                    try fm.moveItem(at: movedTrashURL, to: paths.runtimeVersionsRootURL)
                } catch let rollbackError {
                    throw RuntimeManagementError(
                        code: .installFailed,
                        message: "卸载失败且无法恢复运行时目录（留在 \(movedTrashURL.path)）：\(rollbackError.localizedDescription)；原始错误：\(error.localizedDescription)"
                    )
                }
            }
            throw error
        }
        if let movedTrashURL {
            try? fm.removeItem(at: movedTrashURL)
        }
    }

    // MARK: - 文件系统辅助

    /// 确保目录存在、不是符号链接且权限为 0700。
    private func ensurePrivateDirectory(_ directory: URL) throws {
        let fm = FileManager.default
        if isSymbolicLink(directory) {
            throw RuntimeManagementError(
                code: .installFailed,
                message: "托管目录不能是符号链接：\(directory.path)"
            )
        }
        var isDirectory: ObjCBool = false
        if fm.fileExists(atPath: directory.path, isDirectory: &isDirectory) {
            guard isDirectory.boolValue else {
                throw RuntimeManagementError(
                    code: .installFailed,
                    message: "路径已存在但不是目录：\(directory.path)"
                )
            }
            try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
            return
        }
        do {
            try fm.createDirectory(
                at: directory,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        } catch {
            throw RuntimeManagementError(
                code: .installFailed,
                message: "无法创建目录 \(directory.path)：\(error.localizedDescription)"
            )
        }
    }

    /// 清理目录下所有子项，忽略错误。
    private func cleanupChildren(of directory: URL) {
        let fm = FileManager.default
        guard isDirectoryNotSymlink(directory),
              ManagedRuntimePathSafety.isContained(directory, in: paths.runtimesRootURL),
              let children = try? fm.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: nil,
            options: []
        ) else {
            return
        }
        for child in children {
            try? fm.removeItem(at: child)
        }
    }

    /// 路径组件是否指向符号链接（不跟随）。
    private func isSymbolicLink(_ url: URL) -> Bool {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return false }
        return (info.st_mode & S_IFMT) == S_IFLNK
    }

    /// 是否为非符号链接目录。
    private func isDirectoryNotSymlink(_ url: URL) -> Bool {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return false }
        return (info.st_mode & S_IFMT) == S_IFDIR
    }

    /// 是否为非符号链接普通文件。
    private func isRegularNonSymlinkFile(_ url: URL) -> Bool {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return false }
        return (info.st_mode & S_IFMT) == S_IFREG
    }

    /// 文件是否可执行。
    private func isExecutable(_ url: URL) -> Bool {
        access(url.path, X_OK) == 0
    }

    /// 把安全相对路径解析到指定根目录下。
    /// - Parameters:
    ///   - relativePath: 相对路径（已通过安全校验）。
    ///   - root: 根目录。
    /// - Returns: 解析后的 URL。
    private func resolveRelativePath(_ relativePath: String, under root: URL) -> URL {
        var url = root
        for component in relativePath.split(separator: "/") {
            url = url.appendingPathComponent(String(component), isDirectory: false)
        }
        return url
    }
}
