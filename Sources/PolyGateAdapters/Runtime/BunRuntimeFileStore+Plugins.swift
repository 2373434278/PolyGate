import Darwin
import Foundation
import PolyGateCore
import PolyGateDomain

/// 插件持久化状态文件结构。
private struct PersistedPluginState: Codable {
    var schemaVersion: Int
    var installed: [PluginInstallation]
}

/// 插件版本目录内标记文件结构：同时保存安装记录与清单，便于启动前完整性校验。
private struct PersistedPluginMarker: Codable {
    var installation: PluginInstallation
    var manifest: PluginManifest

    private enum CodingKeys: String, CodingKey {
        case installation, manifest
    }

    init(installation: PluginInstallation, manifest: PluginManifest) {
        self.installation = installation
        self.manifest = manifest
    }

    /// 解码时以受信任的安装记录恢复清单来源；`PluginManifest` 以防伪造来源为默认一律解码为 `.marketplace`。
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let installation = try container.decode(PluginInstallation.self, forKey: .installation)
        var manifest = try container.decode(PluginManifest.self, forKey: .manifest)
        manifest.source = installation.source
        self.installation = installation
        self.manifest = manifest
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(installation, forKey: .installation)
        try container.encode(manifest, forKey: .manifest)
    }
}

extension BunRuntimeFileStore {
    // MARK: - 状态读取与写入

    /// 读取已安装插件记录；state 缺失返回空数组，损坏抛 `PLUGIN_CORRUPT_STATE`。
    public func loadPluginInstallations() throws -> [PluginInstallation] {
        let stateURL = paths.pluginStateURL
        guard FileManager.default.fileExists(atPath: stateURL.path) else {
            return []
        }
        let data: Data
        do {
            data = try Data(contentsOf: stateURL)
        } catch {
            throw PluginManagementError(
                code: .pluginCorruptState,
                message: "无法读取插件状态文件：\(error.localizedDescription)"
            )
        }
        let state: PersistedPluginState
        do {
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            state = try decoder.decode(PersistedPluginState.self, from: data)
        } catch {
            throw PluginManagementError(
                code: .pluginCorruptState,
                message: "插件状态文件损坏：\(error.localizedDescription)"
            )
        }
        guard state.schemaVersion == 1 else {
            throw PluginManagementError(
                code: .pluginCorruptState,
                message: "不支持的插件状态 schemaVersion：\(state.schemaVersion)"
            )
        }
        var seenIDs = Set<String>()
        for item in state.installed {
            guard ManagedRuntimePathSafety.isSafeComponent(item.pluginID),
                  ManagedRuntimePathSafety.isSafeComponent(item.version),
                  ManagedRelativePath.isSafe(item.entryRelativePath),
                  seenIDs.insert(item.pluginID).inserted else {
                throw PluginManagementError(
                    code: .pluginCorruptState,
                    message: "插件状态包含非法或重复记录：\(item.pluginID)"
                )
            }
        }
        return state.installed
    }

    /// 原子写入插件状态文件（0600）。
    /// - Parameter installations: 当前全部已安装插件。
    private func savePluginState(_ installations: [PluginInstallation]) throws {
        do {
            try ensurePrivatePluginDirectory(paths.pluginsRootURL)
            let state = PersistedPluginState(
                schemaVersion: 1,
                installed: installations.sorted { $0.pluginID < $1.pluginID }
            )
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            encoder.dateEncodingStrategy = .iso8601
            let data = try encoder.encode(state)
            try AtomicFileStore.atomicWrite(data, to: paths.pluginStateURL)
        } catch let error as PluginManagementError {
            throw error
        } catch {
            throw PluginManagementError(
                code: .pluginInstallFailed,
                message: "无法写入插件状态文件：\(error.localizedDescription)"
            )
        }
    }

    // MARK: - 暂存与缓存

    /// 创建新的 0700 插件暂存目录。
    public func makePluginStagingDirectory() throws -> URL {
        do {
            try ensurePrivatePluginDirectory(paths.pluginsRootURL)
            try ensurePrivatePluginDirectory(paths.pluginStagingRootURL)
            let directory = paths.pluginStagingRootURL.appendingPathComponent(
                UUID().uuidString.lowercased(),
                isDirectory: true
            )
            try FileManager.default.createDirectory(
                at: directory,
                withIntermediateDirectories: false,
                attributes: [.posixPermissions: 0o700]
            )
            return directory
        } catch let error as PluginManagementError {
            throw error
        } catch {
            throw PluginManagementError(
                code: .pluginInstallFailed,
                message: "无法创建插件暂存目录：\(error.localizedDescription)"
            )
        }
    }

    /// 清理指定插件暂存目录；仅接受暂存根目录内路径，失败忽略。
    public func discardPluginStagingDirectory(_ directory: URL) {
        let target = directory.standardizedFileURL
        guard ManagedRuntimePathSafety.isContained(target, in: paths.pluginStagingRootURL) else {
            return
        }
        try? FileManager.default.removeItem(at: target)
    }

    /// 清理插件 `.staging` 与 `.trash` 残留。
    public func cleanupPluginTemporaryDirectories() {
        cleanupPluginChildren(of: paths.pluginStagingRootURL)
        cleanupPluginChildren(of: paths.pluginTrashRootURL)
    }

    /// 确保并返回受管依赖缓存目录（`BUN_INSTALL_CACHE_DIR`）。
    public func pluginCacheDirectory() throws -> URL {
        do {
            try ensurePrivatePluginDirectory(paths.runtimeCacheRootURL)
            return paths.runtimeCacheRootURL
        } catch let error as PluginManagementError {
            throw error
        } catch {
            throw PluginManagementError(
                code: .pluginInstallFailed,
                message: "无法创建插件缓存目录：\(error.localizedDescription)"
            )
        }
    }

    /// 依赖缓存保留时长（30 天）；过期项由 `prunePluginCache(now:)` 清除以回收磁盘。
    private static let dependencyCacheRetentionSeconds: TimeInterval = 30 * 24 * 60 * 60
    /// 运行时续传下载保留时长（7 天）；过期未完成文件清除，下一次安装重新下载。
    private static let partialDownloadRetentionSeconds: TimeInterval = 7 * 24 * 60 * 60

    /// 按保留策略清理过期依赖缓存与 `downloads/` 下的续传残留；符号链接无条件删除。
    /// - Parameter now: 当前时间（测试注入）。
    public func prunePluginCache(now: Date) {
        let root = paths.runtimeCacheRootURL
        var rootInfo = stat()
        guard lstat(root.path, &rootInfo) == 0,
              (rootInfo.st_mode & S_IFMT) == S_IFDIR else {
            return
        }
        let fm = FileManager.default
        guard let children = try? fm.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: nil,
            options: []
        ) else {
            return
        }
        let downloadsPath = paths.resumeDownloadCacheURL.standardizedFileURL.path
        for child in children {
            var childInfo = stat()
            guard lstat(child.path, &childInfo) == 0 else { continue }
            if (childInfo.st_mode & S_IFMT) == S_IFDIR {
                if child.standardizedFileURL.path == downloadsPath {
                    pruneCacheEntries(
                        in: child,
                        olderThan: Self.partialDownloadRetentionSeconds,
                        now: now
                    )
                    continue
                }
                let retention = Self.dependencyCacheRetentionSeconds
                let cutoff = now.addingTimeInterval(-retention)
                let isFresh = hasModification(atOrAfter: cutoff, in: child, info: childInfo)
                if !isFresh {
                    try? fm.removeItem(at: child)
                } else if child.lastPathComponent.hasPrefix("@") {
                    // 作用域容器目录（如 `@scope`）只按完整条目粒度清理其过期子项；fresh 依赖条目不做半删。
                    pruneContainerEntries(in: child, olderThan: retention, now: now)
                }
            } else {
                removeCacheEntryIfExpired(
                    child,
                    olderThan: Self.dependencyCacheRetentionSeconds,
                    now: now
                )
            }
        }
    }

    /// 递归清理目录内过期条目与符号链接（包含隐藏文件）。
    private func pruneCacheEntries(in directory: URL, olderThan retention: TimeInterval, now: Date) {
        var info = stat()
        guard lstat(directory.path, &info) == 0 else {
            // stat 失败可能是瞬时 I/O 错误或并发竞争，无法确认类型时保守跳过而不是删除。
            return
        }
        let type = info.st_mode & S_IFMT
        if type == S_IFLNK {
            try? FileManager.default.removeItem(at: directory)
            return
        }
        guard type == S_IFDIR else { return }
        let fm = FileManager.default
        guard let children = try? fm.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: nil,
            options: []
        ) else {
            return
        }
        for child in children {
            removeCacheEntryIfExpired(child, olderThan: retention, now: now)
        }
    }

    /// 清理作用域容器目录中的过期条目：目录按整条目最新修改时间判断，符号链接无条件删除。
    private func pruneContainerEntries(in directory: URL, olderThan retention: TimeInterval, now: Date) {
        let fm = FileManager.default
        guard let children = try? fm.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: nil,
            options: []
        ) else {
            return
        }
        for child in children {
            removeContainerEntryIfExpired(child, olderThan: retention, now: now)
        }
    }

    /// 删除过期容器条目或符号链接；目录按整条目（含后代）最新修改时间判断。
    private func removeContainerEntryIfExpired(_ url: URL, olderThan retention: TimeInterval, now: Date) {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return }
        let type = info.st_mode & S_IFMT
        if type == S_IFLNK {
            try? FileManager.default.removeItem(at: url)
            return
        }
        if type == S_IFDIR {
            let cutoff = now.addingTimeInterval(-retention)
            guard !hasModification(atOrAfter: cutoff, in: url, info: info) else { return }
            try? FileManager.default.removeItem(at: url)
            return
        }
        removeCacheEntryIfExpired(url, olderThan: retention, now: now)
    }

    /// 判断条目自身或任一无符号链接后代是否在截止时间之后被修改；命中即提前返回。
    private func hasModification(
        atOrAfter cutoff: Date,
        in url: URL,
        info: stat
    ) -> Bool {
        if Self.modificationDate(info) >= cutoff { return true }
        guard (info.st_mode & S_IFMT) == S_IFDIR else { return false }
        guard let children = try? FileManager.default.contentsOfDirectory(
            at: url,
            includingPropertiesForKeys: nil,
            options: []
        ) else {
            // 无法枚举时保守视为新鲜，避免瞬时 I/O 错误导致误删仍有效的缓存条目。
            return true
        }
        for child in children {
            var childInfo = stat()
            guard lstat(child.path, &childInfo) == 0 else { continue }
            if (childInfo.st_mode & S_IFMT) == S_IFLNK { continue }
            if Self.modificationDate(childInfo) >= cutoff { return true }
            if hasModification(atOrAfter: cutoff, in: child, info: childInfo) {
                return true
            }
        }
        return false
    }

    /// 将 stat 修改时间转换为 `Date`。
    private static func modificationDate(_ info: stat) -> Date {
        Date(
            timeIntervalSince1970: TimeInterval(info.st_mtimespec.tv_sec)
                + TimeInterval(info.st_mtimespec.tv_nsec) / 1_000_000_000
        )
    }

    /// 删除过期或为符号链接的缓存条目。
    private func removeCacheEntryIfExpired(_ url: URL, olderThan retention: TimeInterval, now: Date) {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return }
        let type = info.st_mode & S_IFMT
        if type == S_IFLNK {
            try? FileManager.default.removeItem(at: url)
            return
        }
        guard type == S_IFREG || type == S_IFDIR else { return }
        let modifiedAt = Self.modificationDate(info)
        guard now.timeIntervalSince(modifiedAt) >= retention else { return }
        try? FileManager.default.removeItem(at: url)
    }

    // MARK: - 原子提交与移除

    /// 原子提交插件版本：写安装标记与清单、移动版本目录并更新状态文件；失败回滚。
    public func commitPluginInstallation(
        _ installation: PluginInstallation,
        manifest: PluginManifest,
        stagingDirectory: URL
    ) throws {
        guard ManagedRuntimePathSafety.isSafeComponent(installation.pluginID),
              ManagedRuntimePathSafety.isSafeComponent(installation.version),
              ManagedRelativePath.isSafe(installation.entryRelativePath),
              installation.pluginID == manifest.id,
              installation.version == manifest.version,
              installation.entryRelativePath == manifest.entry,
              installation.requiredRuntimeRange == manifest.runtimeRequirement,
              installation.source == manifest.source else {
            throw PluginManagementError(
                code: .pluginInstallFailed,
                message: "插件提交记录与清单不一致：\(installation.pluginID)"
            )
        }
        do {
            try PluginManifestValidator.validate(manifest)
            let digest = try PluginManifestDigest.digest(of: manifest)
            guard digest == installation.manifestDigest else {
                throw PluginManagementError(
                    code: .pluginIntegrityFailed,
                    message: "插件清单摘要与提交记录不一致"
                )
            }
        } catch let error as PluginManagementError {
            throw error
        } catch {
            throw PluginManagementError(
                code: .pluginIntegrityFailed,
                message: "插件清单校验失败：\(error.localizedDescription)"
            )
        }
        // 先读取现有插件状态；状态文件损坏时直接失败，避免用空数组覆盖已有安装记录。
        let existingInstallations = try loadPluginInstallations()
        let fm = FileManager.default
        let staging = stagingDirectory.standardizedFileURL
        guard ManagedRuntimePathSafety.isContained(staging, in: paths.pluginStagingRootURL),
              ManagedRuntimePathSafety.isDirectoryNotSymlink(staging) else {
            throw PluginManagementError(
                code: .pluginInstallFailed,
                message: "插件暂存目录非法：\(staging.path)"
            )
        }
        let finalVersionDirectory = paths.pluginVersionDirectoryURL(
            pluginID: installation.pluginID,
            version: installation.version
        )
        let trashRoot = paths.pluginTrashRootURL
        do {
            try ensurePrivatePluginDirectory(paths.pluginsRootURL)
            try ensurePrivatePluginDirectory(paths.pluginRootURL(pluginID: installation.pluginID))
            try ensurePrivatePluginDirectory(trashRoot)
        } catch let error as PluginManagementError {
            throw error
        } catch {
            throw PluginManagementError(
                code: .pluginInstallFailed,
                message: "无法准备插件目录：\(error.localizedDescription)"
            )
        }
        if fm.fileExists(atPath: finalVersionDirectory.path) {
            throw PluginManagementError(
                code: .pluginInstallFailed,
                message: "插件版本目录已存在：\(installation.pluginID)@\(installation.version)"
            )
        }
        let markerURL = staging.appendingPathComponent(".polygate-plugin.json", isDirectory: false)
        do {
            let marker = PersistedPluginMarker(installation: installation, manifest: manifest)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            encoder.dateEncodingStrategy = .iso8601
            let data = try encoder.encode(marker)
            try AtomicFileStore.atomicWrite(data, to: markerURL)
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: markerURL.path)
            try fm.moveItem(at: staging, to: finalVersionDirectory)
        } catch let error as PluginManagementError {
            throw error
        } catch {
            throw PluginManagementError(
                code: .pluginInstallFailed,
                message: "无法写入插件标记或提交目录：\(error.localizedDescription)"
            )
        }
        var current = existingInstallations
        current.removeAll { $0.pluginID == installation.pluginID }
        current.append(installation)
        do {
            try savePluginState(current)
        } catch {
            // 状态写入失败时把版本目录移回暂存，由调用方清理，避免留下未登记版本。
            do {
                try fm.moveItem(at: finalVersionDirectory, to: staging)
            } catch let rollbackError {
                try? fm.removeItem(at: finalVersionDirectory)
                throw PluginManagementError(
                    code: .pluginInstallFailed,
                    message: "插件提交回滚失败（已尽力清理未登记版本目录）：\(rollbackError.localizedDescription)；原始错误：\(error.localizedDescription)"
                )
            }
            throw error
        }
        removeOtherPluginVersions(
            pluginID: installation.pluginID,
            keeping: installation.version,
            trashRoot: trashRoot
        )
    }

    /// 移除插件的状态记录与全部版本目录；失败回滚目录。
    public func removePluginInstallation(pluginID: String) throws {
        guard ManagedRuntimePathSafety.isSafeComponent(pluginID) else {
            throw PluginManagementError(
                code: .pluginCorruptState,
                message: "非法插件 id：\(pluginID)"
            )
        }
        let installations = try loadPluginInstallations()
        let remaining = installations.filter { $0.pluginID != pluginID }
        let fm = FileManager.default
        let pluginRoot = paths.pluginRootURL(pluginID: pluginID)
        var movedTrashURL: URL?
        if fm.fileExists(atPath: pluginRoot.path) {
            do {
                try ensurePrivatePluginDirectory(paths.pluginTrashRootURL)
                let trashURL = paths.pluginTrashRootURL.appendingPathComponent(
                    "\(pluginID)-\(UUID().uuidString.lowercased())",
                    isDirectory: true
                )
                try fm.moveItem(at: pluginRoot, to: trashURL)
                movedTrashURL = trashURL
            } catch let error as PluginManagementError {
                throw error
            } catch {
                throw PluginManagementError(
                    code: .pluginInstallFailed,
                    message: "无法移除插件目录：\(error.localizedDescription)"
                )
            }
        }
        do {
            try savePluginState(remaining)
        } catch {
            if let movedTrashURL {
                do {
                    try fm.moveItem(at: movedTrashURL, to: pluginRoot)
                } catch let rollbackError {
                    throw PluginManagementError(
                        code: .pluginInstallFailed,
                        message: "插件目录回滚失败（目录留在 \(movedTrashURL.path)，原状态文件未被修改）：\(rollbackError.localizedDescription)；原始错误：\(error.localizedDescription)"
                    )
                }
            }
            throw error
        }
        if let movedTrashURL {
            try? fm.removeItem(at: movedTrashURL)
        }
    }

    /// 删除非当前版本的旧版本目录（尽力而为）。
    private func removeOtherPluginVersions(pluginID: String, keeping version: String, trashRoot: URL) {
        let fm = FileManager.default
        let pluginRoot = paths.pluginRootURL(pluginID: pluginID)
        guard let children = try? fm.contentsOfDirectory(
            at: pluginRoot,
            includingPropertiesForKeys: nil,
            options: []
        ) else {
            return
        }
        for child in children where child.lastPathComponent != version {
            guard ManagedRuntimePathSafety.isSafeComponent(child.lastPathComponent) else { continue }
            let trashURL = trashRoot.appendingPathComponent(
                "\(pluginID)-\(child.lastPathComponent)-\(UUID().uuidString.lowercased())",
                isDirectory: true
            )
            if (try? fm.moveItem(at: child, to: trashURL)) != nil {
                try? fm.removeItem(at: trashURL)
            }
        }
    }

    // MARK: - 校验与解析

    /// 校验插件目录、标记、入口文件与真实路径包含关系；返回 `nil` 表示一致。
    public func validatePluginInstallation(_ installation: PluginInstallation) -> String? {
        guard ManagedRuntimePathSafety.isSafeComponent(installation.pluginID),
              ManagedRuntimePathSafety.isSafeComponent(installation.version) else {
            return "插件 id 或版本非法"
        }
        guard installation.hasSafeEntryPath else {
            return "插件入口路径不安全"
        }
        let fm = FileManager.default
        guard ManagedRuntimePathSafety.isDirectoryNotSymlink(paths.pluginRootURL(pluginID: installation.pluginID)),
              ManagedRuntimePathSafety.isDirectoryNotSymlink(
                  paths.pluginVersionDirectoryURL(pluginID: installation.pluginID, version: installation.version)
              ) else {
            return "插件版本目录缺失或为符号链接"
        }
        let markerURL = paths.pluginMarkerURL(
            pluginID: installation.pluginID,
            version: installation.version
        )
        guard ManagedRuntimePathSafety.isRegularNonSymlinkFile(markerURL) else {
            return "插件标记文件缺失或不是普通文件"
        }
        let marker: PersistedPluginMarker
        do {
            let data = try Data(contentsOf: markerURL)
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            marker = try decoder.decode(PersistedPluginMarker.self, from: data)
        } catch {
            return "插件标记文件损坏：\(error.localizedDescription)"
        }
        guard marker.installation == installation else {
            return "插件标记与安装记录不一致"
        }
        do {
            try PluginManifestValidator.validate(marker.manifest)
            let digest = try PluginManifestDigest.digest(of: marker.manifest)
            guard digest == installation.manifestDigest else {
                return "插件清单摘要不匹配"
            }
            guard marker.manifest.id == installation.pluginID,
                  marker.manifest.version == installation.version,
                  marker.manifest.entry == installation.entryRelativePath,
                  marker.manifest.runtimeRequirement == installation.requiredRuntimeRange,
                  marker.manifest.source == installation.source else {
                return "插件清单与安装记录不一致"
            }
        } catch {
            return "插件清单校验失败：\(error.localizedDescription)"
        }
        let entryURL: URL
        do {
            entryURL = try pluginEntryURL(for: installation)
        } catch {
            return "插件入口路径非法"
        }
        guard ManagedRuntimePathSafety.isRegularNonSymlinkFile(entryURL) else {
            return "插件入口文件缺失或不是普通文件"
        }
        guard fm.fileExists(atPath: entryURL.path) else {
            return "插件入口文件不存在"
        }
        return nil
    }

    /// 读取并校验插件清单标记；清单缺失、损坏或摘要不匹配时抛错。
    public func loadPluginManifest(for installation: PluginInstallation) throws -> PluginManifest {
        guard ManagedRuntimePathSafety.isSafeComponent(installation.pluginID),
              ManagedRuntimePathSafety.isSafeComponent(installation.version) else {
            throw PluginManagementError(
                code: .pluginIntegrityFailed,
                message: "插件 id 或版本非法"
            )
        }
        let markerURL = paths.pluginMarkerURL(
            pluginID: installation.pluginID,
            version: installation.version
        )
        guard ManagedRuntimePathSafety.isRegularNonSymlinkFile(markerURL) else {
            throw PluginManagementError(
                code: .pluginIntegrityFailed,
                message: "插件标记文件缺失或不是普通文件"
            )
        }
        let marker: PersistedPluginMarker
        do {
            let data = try Data(contentsOf: markerURL)
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            marker = try decoder.decode(PersistedPluginMarker.self, from: data)
        } catch {
            throw PluginManagementError(
                code: .pluginIntegrityFailed,
                message: "插件标记文件损坏：\(error.localizedDescription)"
            )
        }
        guard marker.installation == installation else {
            throw PluginManagementError(
                code: .pluginIntegrityFailed,
                message: "插件标记与安装记录不一致"
            )
        }
        do {
            try PluginManifestValidator.validate(marker.manifest)
            let digest = try PluginManifestDigest.digest(of: marker.manifest)
            guard digest == installation.manifestDigest else {
                throw PluginManagementError(
                    code: .pluginIntegrityFailed,
                    message: "插件清单摘要不匹配"
                )
            }
        } catch let error as PluginManagementError {
            throw error
        } catch {
            throw PluginManagementError(
                code: .pluginIntegrityFailed,
                message: "插件清单校验失败：\(error.localizedDescription)"
            )
        }
        guard marker.manifest.id == installation.pluginID,
              marker.manifest.version == installation.version,
              marker.manifest.entry == installation.entryRelativePath,
              marker.manifest.runtimeRequirement == installation.requiredRuntimeRange,
              marker.manifest.source == installation.source else {
            throw PluginManagementError(
                code: .pluginIntegrityFailed,
                message: "插件清单与安装记录不一致"
            )
        }
        return marker.manifest
    }

    /// 解析插件入口脚本绝对路径；路径不安全或越出插件根目录时抛错。
    public func pluginEntryURL(for installation: PluginInstallation) throws -> URL {
        guard ManagedRuntimePathSafety.isSafeComponent(installation.pluginID),
              ManagedRuntimePathSafety.isSafeComponent(installation.version) else {
            throw PluginManagementError(
                code: .pluginIntegrityFailed,
                message: "插件 id 或版本非法"
            )
        }
        guard ManagedRelativePath.isSafe(installation.entryRelativePath) else {
            throw PluginManagementError(
                code: .pluginIntegrityFailed,
                message: "插件入口路径不安全"
            )
        }
        guard ManagedRuntimePathSafety.isDirectoryNotSymlink(paths.pluginRootURL(pluginID: installation.pluginID)),
              ManagedRuntimePathSafety.isDirectoryNotSymlink(
                  paths.pluginVersionDirectoryURL(pluginID: installation.pluginID, version: installation.version)
              ) else {
            throw PluginManagementError(
                code: .pluginIntegrityFailed,
                message: "插件版本目录缺失或为符号链接"
            )
        }
        let versionDirectory = paths.pluginVersionDirectoryURL(
            pluginID: installation.pluginID,
            version: installation.version
        )
        var entryURL = versionDirectory
        for component in installation.entryRelativePath.split(separator: "/") {
            entryURL.appendPathComponent(String(component), isDirectory: false)
        }
        let realRoot = versionDirectory.resolvingSymlinksInPath().standardizedFileURL.path
        let realEntry = entryURL.resolvingSymlinksInPath().standardizedFileURL.path
        guard realEntry.hasPrefix(realRoot + "/") else {
            throw PluginManagementError(
                code: .pluginIntegrityFailed,
                message: "插件入口真实路径越出插件目录"
            )
        }
        return entryURL
    }

    // MARK: - 文件系统辅助

    /// 确保插件目录存在、不是符号链接且权限为 0700。
    private func ensurePrivatePluginDirectory(_ directory: URL) throws {
        let fm = FileManager.default
        var info = stat()
        if lstat(directory.path, &info) == 0 {
            let kind = info.st_mode & S_IFMT
            guard kind == S_IFDIR else {
                throw PluginManagementError(
                    code: .pluginInstallFailed,
                    message: "路径已存在但不是非符号链接目录：\(directory.path)"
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
            throw PluginManagementError(
                code: .pluginInstallFailed,
                message: "无法创建插件目录 \(directory.path)：\(error.localizedDescription)"
            )
        }
    }

    /// 清理目录下所有子项，忽略错误。
    private func cleanupPluginChildren(of directory: URL) {
        let fm = FileManager.default
        guard ManagedRuntimePathSafety.isDirectoryNotSymlink(directory),
              ManagedRuntimePathSafety.isContained(directory, in: paths.pluginsRootURL),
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
}
