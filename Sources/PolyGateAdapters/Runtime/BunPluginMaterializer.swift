import CryptoKit
import Darwin
import Foundation
import PolyGateCore
import PolyGateDomain

/// 用托管 Bun 在 staging 目录物化 npm 插件：精确依赖、禁用生命周期脚本、入口真实路径校验。
public struct BunPluginMaterializer: PluginMaterializing {
    /// 默认物化超时（秒）；避免网络停滞无限等待。
    public static let defaultInstallTimeout: Duration = .seconds(120)
    /// 依赖安装缓存环境变量名。
    private static let installCacheEnvironmentKey = "BUN_INSTALL_CACHE_DIR"
    /// 禁用 Bun 缺依赖自动安装的配置文件内容（Bun 1.5 的 `install.auto` 键）。
    private static let bunfigContents = "[install]\nauto = \"disable\"\n"
    /// 已安装包 `package.json` 的读取上限（4 MiB）。
    private static let maximumPackageMetadataBytes = 4 * 1024 * 1024
    /// 锁文件 `bun.lock` 的读取上限（16 MiB）。
    private static let maximumLockfileBytes = 16 * 1024 * 1024

    private let commandRunner: any RuntimeCommandRunning
    private let installTimeout: Duration
    private let cacheMutex: CancellableAsyncMutex

    /// 创建物化器。
    /// - Parameters:
    ///   - commandRunner: 受控子进程执行器（测试可注入 fake）。
    ///   - installTimeout: `bun add` 超时。
    ///   - cacheMutex: 共享依赖缓存互斥量；所有使用同一缓存目录的物化器必须注入同一实例。
    public init(
        commandRunner: any RuntimeCommandRunning = ProcessRuntimeCommandRunner(),
        installTimeout: Duration = BunPluginMaterializer.defaultInstallTimeout,
        cacheMutex: CancellableAsyncMutex = CancellableAsyncMutex()
    ) {
        self.commandRunner = commandRunner
        self.installTimeout = installTimeout
        self.cacheMutex = cacheMutex
    }

    /// 物化插件并校验入口。
    /// - Parameters:
    ///   - manifest: 已通过清单校验的插件。
    ///   - runtimeBinaryURL: 托管 Bun 可执行文件路径。
    ///   - stagingDirectory: 已创建的 0700 暂存目录。
    ///   - cacheDirectory: 受管依赖缓存目录（`BUN_INSTALL_CACHE_DIR`）。
    ///   - onStage: 阶段推进回调。
    /// - Returns: 清单摘要与入口相对路径。
    /// - Throws: `PluginManagementError` 或 `CancellationError`。
    public func materialize(
        manifest: PluginManifest,
        runtimeBinaryURL: URL,
        stagingDirectory: URL,
        cacheDirectory: URL,
        onStage: @escaping @Sendable (PluginInstallStage) async -> Void
    ) async throws -> VerifiedPluginMaterialization {
        try Task.checkCancellation()
        try PluginManifestValidator.validate(manifest)
        try Self.verifyDeclaredEntry(manifest.entry)
        try Self.requireRealDirectory(stagingDirectory)
        try Self.ensurePrivateDirectory(cacheDirectory)

        let digest = try Self.manifestDigest(of: manifest)
        try Self.writeStagingMetadata(manifest: manifest, to: stagingDirectory)
        let cacheLease = try await cacheMutex.acquire()
        defer { cacheMutex.release(cacheLease) }
        try Task.checkCancellation()
        await onStage(.downloadingDependencies)

        let request = RuntimeCommandRequest(
            executableURL: runtimeBinaryURL,
            arguments: [
                "add",
                "--exact",
                "--ignore-scripts",
                "\(manifest.distribution.package)@\(manifest.distribution.version)"
            ],
            environment: [
                Self.installCacheEnvironmentKey: cacheDirectory.path,
                "PATH": Self.prependPath(runtimeDirectory: runtimeBinaryURL.deletingLastPathComponent())
            ],
            workingDirectoryURL: stagingDirectory
        )
        let result = try await runAdd(request)
        guard result.status == 0 else {
            throw PluginManagementError(
                code: .pluginInstallFailed,
                message: "bun add 失败（退出码 \(result.status)）",
                outputTail: result.output.isEmpty ? nil : result.output,
                diagnostic: RuntimeFailureDiagnostic.classify(
                    message: "bun add 失败",
                    outputTail: result.output
                )
            )
        }

        try Task.checkCancellation()
        await onStage(.verifyingEntry)
        do {
            try Self.verifyEntry(manifest: manifest, stagingDirectory: stagingDirectory)
            try Self.verifyInstalledPackage(manifest: manifest, stagingDirectory: stagingDirectory)
        } catch let failure as IntegrityCheckError {
            let originalError = failure.error
            // 确定性校验失败（入口声明非法、包名/版本不符）重装也无法修复，不触发完整重试。
            guard failure.retryable else {
                throw originalError
            }
            try Task.checkCancellation()
            do {
                try Self.clearInstalledArtifacts(in: stagingDirectory)
                try Self.clearPackageCacheEntries(
                    manifest: manifest,
                    cacheDirectory: cacheDirectory
                )
            } catch let cleanupError as PluginManagementError {
                throw PluginManagementError(
                    code: .pluginInstallFailed,
                    message: "\(originalError.message)；\(cleanupError.message)",
                    outputTail: originalError.outputTail,
                    diagnostic: originalError.diagnostic
                )
            }
            await onStage(.downloadingDependencies)
            let retryResult = try await runAdd(request)
            guard retryResult.status == 0 else {
                throw PluginManagementError(
                    code: .pluginInstallFailed,
                    message: "bun add 重试失败（退出码 \(retryResult.status)）",
                    outputTail: retryResult.output.isEmpty ? nil : retryResult.output,
                    diagnostic: RuntimeFailureDiagnostic.classify(
                        message: "bun add 重试失败",
                        outputTail: retryResult.output
                    )
                )
            }
            try Task.checkCancellation()
            await onStage(.verifyingEntry)
            do {
                try Self.verifyEntry(manifest: manifest, stagingDirectory: stagingDirectory)
                try Self.verifyInstalledPackage(manifest: manifest, stagingDirectory: stagingDirectory)
            } catch let retryFailure as IntegrityCheckError {
                let retryError = retryFailure.error
                throw PluginManagementError(
                    code: .pluginIntegrityFailed,
                    message: "\(originalError.message)；重试后仍失败：\(retryError.message)",
                    outputTail: retryError.outputTail ?? originalError.outputTail,
                    // 校验错误固定带 integrityMismatch；保留首次诊断，仅当首次未分类时采用重试诊断。
                    diagnostic: originalError.diagnostic ?? retryError.diagnostic
                )
            }
        }
        return VerifiedPluginMaterialization(
            manifestDigest: digest,
            entryRelativePath: manifest.entry
        )
    }

    // MARK: - 子进程

    /// 运行 `bun add`；取消原样抛出，超时/启动失败/非零退出映射为安装错误。
    private func runAdd(_ request: RuntimeCommandRequest) async throws -> RuntimeCommandResult {
        do {
            let result = try await commandRunner.run(request, timeout: installTimeout)
            try Task.checkCancellation()
            return result
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as PluginManagementError {
            throw error
        } catch let error as RuntimeCommandError {
            switch error {
            case .timedOut(let output):
                throw PluginManagementError(
                    code: .pluginInstallFailed,
                    message: "bun add 超时",
                    outputTail: output.isEmpty ? nil : output,
                    diagnostic: .networkTimeout
                )
            case .launchFailed(let reason):
                throw PluginManagementError(
                    code: .pluginInstallFailed,
                    message: "无法启动托管 Bun：\(reason)",
                    diagnostic: .runtimeUnavailable
                )
            }
        } catch {
            throw PluginManagementError(
                code: .pluginInstallFailed,
                message: "bun add 执行失败：\(error.localizedDescription)",
                diagnostic: RuntimeFailureDiagnostic.classify(message: error.localizedDescription)
            )
        }
    }

    // MARK: - staging 元数据

    /// 写入精确固定依赖的 `package.json` 与禁用自动安装的 `bunfig.toml`。
    private static func writeStagingMetadata(manifest: PluginManifest, to stagingDirectory: URL) throws {
        let package = StagingPackageJSON(
            name: "polygate-plugin-\(manifest.id)",
            version: "0.0.0",
            isPrivate: true,
            dependencies: [manifest.distribution.package: manifest.distribution.version]
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let packageData: Data
        do {
            packageData = try encoder.encode(package)
        } catch {
            throw PluginManagementError(
                code: .pluginInstallFailed,
                message: "无法生成 package.json：\(error.localizedDescription)"
            )
        }
        do {
            try AtomicFileStore.atomicWrite(
                packageData,
                to: stagingDirectory.appendingPathComponent("package.json", isDirectory: false)
            )
            try AtomicFileStore.atomicWrite(
                Data(bunfigContents.utf8),
                to: stagingDirectory.appendingPathComponent("bunfig.toml", isDirectory: false)
            )
        } catch {
            throw PluginManagementError(
                code: .pluginInstallFailed,
                message: "写入插件配置失败：\(error.localizedDescription)"
            )
        }
    }

    /// 重试 `bun add` 前清理已安装产物，避免 bun 把旧结果视为最新而跳过下载。
    /// - Parameter stagingDirectory: 插件暂存目录。
    /// - Throws: `PluginManagementError` 当清理失败。
    private static func clearInstalledArtifacts(in stagingDirectory: URL) throws {
        let fm = FileManager.default
        for name in ["node_modules", "bun.lock"] {
            let target = stagingDirectory.appendingPathComponent(name, isDirectory: false)
            var info = stat()
            guard lstat(target.path, &info) == 0 else { continue }
            do {
                try fm.removeItem(at: target)
            } catch {
                throw PluginManagementError(
                    code: .pluginInstallFailed,
                    message: "重试前无法清理已安装产物 \(name)：\(error.localizedDescription)"
                )
            }
        }
    }

    /// 清理共享依赖缓存中当前插件的缓存条目，避免损坏缓存导致重试必然失败。
    /// - Parameters:
    ///   - manifest: 插件清单。
    ///   - cacheDirectory: `BUN_INSTALL_CACHE_DIR` 指向的缓存目录。
    /// - Throws: `PluginManagementError` 当缓存清理失败。
    private static func clearPackageCacheEntries(
        manifest: PluginManifest,
        cacheDirectory: URL
    ) throws {
        let fm = FileManager.default
        var rootInfo = stat()
        if lstat(cacheDirectory.path, &rootInfo) != 0 {
            if errno == ENOENT { return }
            throw Self.cacheCleanupError(cacheDirectory, reason: "无法检查依赖缓存目录")
        }
        guard (rootInfo.st_mode & S_IFMT) == S_IFDIR else {
            throw Self.cacheCleanupError(cacheDirectory, reason: "依赖缓存路径不是非符号链接目录")
        }

        let components = manifest.distribution.package.split(separator: "/")
        guard let leaf = components.last, !leaf.isEmpty else { return }
        let parentDirectory: URL
        if components.count == 2 {
            let scope = String(components[0])
            let scopeDirectory = cacheDirectory.appendingPathComponent(scope, isDirectory: true)
            var scopeInfo = stat()
            if lstat(scopeDirectory.path, &scopeInfo) != 0 {
                if errno == ENOENT { return }
                throw Self.cacheCleanupError(scopeDirectory, reason: "无法检查依赖缓存作用域目录")
            }
            guard (scopeInfo.st_mode & S_IFMT) == S_IFDIR,
                  ManagedRuntimePathSafety.isContained(scopeDirectory, in: cacheDirectory) else {
                throw Self.cacheCleanupError(scopeDirectory, reason: "依赖缓存作用域目录非法或越出缓存根目录")
            }
            parentDirectory = scopeDirectory
        } else {
            parentDirectory = cacheDirectory
        }

        let children: [URL]
        do {
            children = try fm.contentsOfDirectory(
                at: parentDirectory,
                includingPropertiesForKeys: nil,
                options: []
            )
        } catch {
            throw PluginManagementError(
                code: .pluginInstallFailed,
                message: "重试前无法枚举依赖缓存 \(parentDirectory.lastPathComponent)：\(error.localizedDescription)",
                diagnostic: RuntimeFailureDiagnostic.classify(message: error.localizedDescription)
            )
        }
        // 只清理当前失败版本对应的缓存条目（`pkg@version` 及其 `@@` 衍生条目），不影响其他版本。
        let versionPrefix = "\(leaf)@\(manifest.distribution.version)"
        for child in children {
            let name = child.lastPathComponent
            let isCachedPackage = name == versionPrefix
                || name.hasPrefix(versionPrefix + "@")
                || name.hasPrefix(versionPrefix + "@@")
                || (components.count == 2 && name == leaf)
            guard isCachedPackage,
                  ManagedRuntimePathSafety.isContained(child, in: cacheDirectory) else {
                continue
            }
            var info = stat()
            guard lstat(child.path, &info) == 0 else { continue }
            do {
                try fm.removeItem(at: child)
            } catch {
                throw PluginManagementError(
                    code: .pluginInstallFailed,
                    message: "重试前无法清理依赖缓存 \(name)：\(error.localizedDescription)",
                    diagnostic: RuntimeFailureDiagnostic.classify(message: error.localizedDescription)
                )
            }
        }
    }

    /// staging 与缓存目录的 `package.json` 结构。
    private struct StagingPackageJSON: Encodable {
        let name: String
        let version: String
        let isPrivate: Bool
        let dependencies: [String: String]

        enum CodingKeys: String, CodingKey {
            case name, version, dependencies
            case isPrivate = "private"
        }
    }

    // MARK: - 入口校验与摘要

    /// 构造清理缓存目录失败时的插件管理错误。
    /// - Parameters:
    ///   - url: 清理失败的缓存目录。
    ///   - reason: 失败原因。
    /// - Returns: 带诊断分类的插件管理错误。
    private static func cacheCleanupError(_ url: URL, reason: String) -> PluginManagementError {
        PluginManagementError(
            code: .pluginInstallFailed,
            message: "\(reason)：\(url.path)",
            diagnostic: RuntimeFailureDiagnostic.classify(message: reason)
        )
    }

    /// 写入 staging 元数据前的清单摘要。
    /// - Parameter manifest: 插件清单。
    /// - Returns: 64 位小写十六进制摘要。
    /// - Throws: 编码失败时抛出 `PluginManagementError`。
    private static func manifestDigest(of manifest: PluginManifest) throws -> String {
        do {
            return try PluginManifestDigest.digest(of: manifest)
        } catch {
            throw PluginManagementError(
                code: .pluginInstallFailed,
                message: "无法编码插件清单：\(error.localizedDescription)"
            )
        }
    }

    /// 校验已安装依赖的 `package.json` 名称/版本与 `bun.lock` 的精确依赖声明。
    /// - Parameters:
    ///   - manifest: 插件清单。
    ///   - stagingDirectory: 暂存目录。
    /// - Throws: `IntegrityCheckError`。
    private static func verifyInstalledPackage(
        manifest: PluginManifest,
        stagingDirectory: URL
    ) throws {
        let packageRoot = stagingDirectory
            .appendingPathComponent("node_modules", isDirectory: true)
            .appendingPathComponent(manifest.distribution.package, isDirectory: true)
        var directoryInfo = stat()
        guard lstat(packageRoot.path, &directoryInfo) == 0,
              (directoryInfo.st_mode & S_IFMT) == S_IFDIR,
              ManagedRuntimePathSafety.isContained(packageRoot, in: stagingDirectory) else {
            throw Self.integrityError("已安装依赖目录缺失或不是普通目录：\(manifest.distribution.package)")
        }
        let metadataURL = packageRoot.appendingPathComponent("package.json", isDirectory: false)
        try requireContainedRegularFile(
            metadataURL,
            in: stagingDirectory,
            maximumBytes: Self.maximumPackageMetadataBytes,
            message: "已安装依赖缺少 package.json：\(manifest.distribution.package)"
        )
        let metadata: InstalledPackageJSON
        do {
            metadata = try JSONDecoder().decode(
                InstalledPackageJSON.self,
                from: Data(contentsOf: metadataURL)
            )
        } catch {
            throw Self.integrityError("已安装依赖 package.json 无法解析：\(error.localizedDescription)")
        }
        guard metadata.name == manifest.distribution.package,
              metadata.version == manifest.distribution.version else {
            throw Self.integrityError(
                "已安装依赖版本不符：期望 \(manifest.distribution.package)@\(manifest.distribution.version)，实际 \(metadata.name)@\(metadata.version)",
                retryable: false
            )
        }

        let lockfileURL = stagingDirectory.appendingPathComponent("bun.lock", isDirectory: false)
        try requireContainedRegularFile(
            lockfileURL,
            in: stagingDirectory,
            maximumBytes: Self.maximumLockfileBytes,
            message: "缺少精确依赖锁文件 bun.lock"
        )
        let lockfileText: String
        do {
            lockfileText = try String(contentsOf: lockfileURL, encoding: .utf8)
        } catch {
            throw Self.integrityError("无法读取 bun.lock：\(error.localizedDescription)")
        }
        let hasExactRootDependency: Bool
        do {
            hasExactRootDependency = try BunLockfileValidator.containsExactRootDependency(
                lockfileText: lockfileText,
                package: manifest.distribution.package,
                version: manifest.distribution.version
            )
        } catch {
            throw Self.integrityError("bun.lock 无法解析：\(error.localizedDescription)")
        }
        guard hasExactRootDependency else {
            throw Self.integrityError(
                "bun.lock 根依赖缺少精确声明：\(manifest.distribution.package)@\(manifest.distribution.version)"
            )
        }
    }

    /// 校验指定路径为 staging 内普通非符号链接文件，并限制读取字节数。
    private static func requireContainedRegularFile(
        _ url: URL,
        in root: URL,
        maximumBytes: Int,
        message: String
    ) throws -> Void {
        var info = stat()
        guard lstat(url.path, &info) == 0,
              (info.st_mode & S_IFMT) == S_IFREG,
              ManagedRuntimePathSafety.isContained(url, in: root) else {
            throw Self.integrityError(message)
        }
        guard info.st_size >= 0, info.st_size <= Int64(maximumBytes) else {
            throw Self.integrityError("\(message)（文件超过大小上限）")
        }
    }

    /// 构造带完整性诊断的插件完整性错误。
    /// - Parameter message: 错误描述。
    /// - Returns: 插件完整性错误。
    private static func makeIntegrityError(_ message: String) -> PluginManagementError {
        PluginManagementError(
            code: .pluginIntegrityFailed,
            message: message,
            diagnostic: .integrityMismatch
        )
    }

    /// 构造可判定是否可重试的完整性校验错误。
    /// - Parameters:
    ///   - message: 错误描述。
    ///   - retryable: 重新安装是否可能修复该失败。
    /// - Returns: 校验错误包装。
    private static func integrityError(_ message: String, retryable: Bool = true) -> IntegrityCheckError {
        IntegrityCheckError(error: makeIntegrityError(message), retryable: retryable)
    }

    /// 完整性校验失败与是否值得重新下载安装的标记。
    private struct IntegrityCheckError: Error {
        /// 对调用方暴露的插件完整性错误。
        let error: PluginManagementError
        /// 重新执行 `bun add` 是否可能修复该失败。
        let retryable: Bool
    }

    /// 已安装依赖的 `package.json` 最小结构。
    private struct InstalledPackageJSON: Decodable {
        let name: String
        let version: String
    }

    /// 校验入口为普通非符号链接文件且解析后的真实路径位于 staging 根目录内。
    private static func verifyDeclaredEntry(_ entry: String) throws {
        guard entry.split(separator: "/").first == "node_modules" else {
            throw Self.makeIntegrityError("插件入口必须位于 node_modules 内：\(entry)")
        }
    }

    /// 校验入口文件存在且真实路径位于 staging 目录内。
    /// - Parameters:
    ///   - manifest: 插件清单。
    ///   - stagingDirectory: 暂存目录。
    /// - Throws: `IntegrityCheckError`。
    private static func verifyEntry(manifest: PluginManifest, stagingDirectory: URL) throws {
        let entryURL = stagingDirectory.appendingPathComponent(manifest.entry, isDirectory: false)
        var info = stat()
        guard lstat(entryURL.path, &info) == 0,
              (info.st_mode & S_IFMT) == S_IFREG else {
            throw Self.integrityError("插件入口缺失或不是普通文件：\(manifest.entry)", retryable: false)
        }
        guard ManagedRuntimePathSafety.isContained(entryURL, in: stagingDirectory) else {
            throw Self.integrityError("插件入口真实路径越出插件目录", retryable: false)
        }
    }

    // MARK: - 目录与 PATH 辅助

    /// 要求目录已存在且为真实目录（非符号链接）。
    private static func requireRealDirectory(_ url: URL) throws {
        var info = stat()
        guard lstat(url.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR else {
            throw PluginManagementError(
                code: .pluginInstallFailed,
                message: "插件暂存目录非法或不存在"
            )
        }
    }

    /// 确保缓存目录存在、不是符号链接并收紧为 0700。
    private static func ensurePrivateDirectory(_ url: URL) throws {
        let fileManager = FileManager.default
        var info = stat()
        if lstat(url.path, &info) == 0 {
            guard (info.st_mode & S_IFMT) == S_IFDIR else {
                throw PluginManagementError(
                    code: .pluginInstallFailed,
                    message: "依赖缓存路径不是非符号链接目录"
                )
            }
            do {
                try fileManager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
            } catch {
                throw PluginManagementError(
                    code: .pluginInstallFailed,
                    message: "无法收紧依赖缓存目录权限：\(error.localizedDescription)"
                )
            }
            return
        }
        do {
            try fileManager.createDirectory(
                at: url,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            try fileManager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
        } catch {
            throw PluginManagementError(
                code: .pluginInstallFailed,
                message: "无法创建依赖缓存目录：\(error.localizedDescription)"
            )
        }
    }

    /// 将运行时目录前置到现有 PATH 之前，确保 `bun` 子进程与脚本调用只命中托管运行时。
    private static func prependPath(runtimeDirectory: URL) -> String {
        let basePath = ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin"
        return runtimeDirectory.standardizedFileURL.path + ":" + basePath
    }
}
