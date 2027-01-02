import Foundation
import PolyGateCore
import PolyGateDomain

/// 更新流程的固定路径约定：全部文件位于注入数据目录的 `updates/` 下，根目录权限固定 `0700`。
public struct UpdateWorkspace: Sendable {
    /// 更新根目录（`<dataDirectory>/updates`）。
    public let rootURL: URL

    /// 使用数据目录创建路径描述；不立即触碰文件系统。
    /// - Parameter dataDirectory: 应用数据目录（例如 `~/.polygate`）。
    public init(dataDirectory: URL) {
        self.rootURL = dataDirectory.appendingPathComponent("updates", isDirectory: true)
    }

    /// 暂存根目录（`updates/staging`）。
    public var stagingRootURL: URL {
        rootURL.appendingPathComponent("staging", isDirectory: true)
    }

    /// 安装结果文件（`updates/install-result.txt`）。
    public var resultURL: URL {
        rootURL.appendingPathComponent("install-result.txt")
    }

    /// 辅助脚本日志（`updates/install.log`）。
    public var logURL: URL {
        rootURL.appendingPathComponent("install.log")
    }

    /// 更新后启动确认标记（`updates/startup-confirmed.txt`）。
    public var confirmationURL: URL {
        rootURL.appendingPathComponent("startup-confirmed.txt")
    }

    /// 指定版本暂存目录（`staging/v<version>`）。
    public func versionDirectoryURL(for version: AppVersion) -> URL {
        stagingRootURL.appendingPathComponent("v\(version)", isDirectory: true)
    }

    /// 下载 zip 路径（`staging/v<version>/download.zip`）。
    public func downloadURL(for version: AppVersion) -> URL {
        versionDirectoryURL(for: version).appendingPathComponent("download.zip")
    }

    /// 解压目录（`staging/v<version>/extracted`）。
    public func extractionDirectoryURL(for version: AppVersion) -> URL {
        versionDirectoryURL(for: version).appendingPathComponent("extracted", isDirectory: true)
    }

    /// 解压后的目标应用（`staging/v<version>/extracted/PolyGate.app`）。
    public func extractedAppURL(for version: AppVersion) -> URL {
        extractionDirectoryURL(for: version).appendingPathComponent("PolyGate.app", isDirectory: true)
    }

    /// 本次启动对应的辅助脚本路径（`updates/install-helper-<UUID>.sh`）。
    public func helperScriptURL(id: UUID) -> URL {
        rootURL.appendingPathComponent("install-helper-\(id.uuidString).sh")
    }

    /// 列出 `updates/` 下全部 `install-helper-*.sh` 脚本。
    public func helperScriptURLs() -> [URL] {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: rootURL.path) else { return [] }
        return names
            .filter { $0.hasPrefix("install-helper-") && $0.hasSuffix(".sh") }
            .map { rootURL.appendingPathComponent($0) }
    }

    /// 确保 `updates/` 根目录存在并强制 `0700` 权限。
    /// - Throws: `AppUpdateError.io`（目录创建或权限设置失败）。
    public func ensureRootDirectory() throws {
        let fm = FileManager.default
        do {
            var isDirectory: ObjCBool = false
            if fm.fileExists(atPath: rootURL.path, isDirectory: &isDirectory) {
                let attributes = try fm.attributesOfItem(atPath: rootURL.path)
                guard (attributes[.type] as? FileAttributeType) != .typeSymbolicLink else {
                    throw AppUpdateError.io("更新目录不能是符号链接: \(rootURL.path)")
                }
                guard isDirectory.boolValue else {
                    throw AppUpdateError.io("更新目录路径不是目录: \(rootURL.path)")
                }
            } else {
                try fm.createDirectory(
                    at: rootURL,
                    withIntermediateDirectories: true,
                    attributes: [.posixPermissions: 0o700]
                )
            }
            try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: rootURL.path)
        } catch let error as AppUpdateError {
            throw error
        } catch {
            throw AppUpdateError.io("无法准备更新目录 \(rootURL.path): \(error.localizedDescription)")
        }
    }

    /// 删除并重建指定版本的暂存目录（权限 `0700`），供 `stage` 从头下载与解压。
    /// - Parameter version: 目标更新版本。
    /// - Throws: `AppUpdateError.io`（目录创建失败）。
    public func resetVersionDirectory(for version: AppVersion) throws {
        try ensureRootDirectory()
        let fm = FileManager.default
        let directory = versionDirectoryURL(for: version)
        do {
            if fm.fileExists(atPath: directory.path) {
                try fm.removeItem(at: directory)
            }
            try fm.createDirectory(
                at: directory,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        } catch {
            throw AppUpdateError.io("无法准备暂存目录 \(directory.path): \(error.localizedDescription)")
        }
    }

    /// 删除指定版本的整个暂存目录；失败忽略。
    /// - Parameter version: 目标更新版本。
    public func removeVersionDirectory(for version: AppVersion) {
        try? FileManager.default.removeItem(at: versionDirectoryURL(for: version))
    }

    /// 删除整个 `staging/` 目录；失败忽略。
    public func removeStagingDirectory() {
        try? FileManager.default.removeItem(at: stagingRootURL)
    }

    /// 删除除 `keeping` 外的旧辅助脚本，避免覆盖仍在收尾的旧脚本；失败忽略。
    /// - Parameter keeping: 需要保留的脚本路径。
    public func removeOtherHelperScripts(keeping: URL) {
        let fm = FileManager.default
        let keptPath = keeping.standardizedFileURL.path
        for url in helperScriptURLs() where url.standardizedFileURL.path != keptPath {
            try? fm.removeItem(at: url)
        }
    }
}
