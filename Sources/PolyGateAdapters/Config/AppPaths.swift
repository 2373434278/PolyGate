import Foundation
import os
import PolyGateDomain

/// 数据目录：默认 `~/.polygate/`，环境变量 `POLYGATE_DATA_DIR` 整体覆盖。
public enum AppPaths {
    private static let logger = Logger(subsystem: "dev.polygate.app", category: "app-paths")

    /// 覆盖数据目录位置的环境变量名；非空时优先于默认目录。
    public static let dataDirectoryEnvironmentKey = "POLYGATE_DATA_DIR"

    /// 解析数据目录：`POLYGATE_DATA_DIR` 去空白后非空时使用其路径（展开 `~`，相对路径以家目录为基准），
    /// 否则返回 `~/.polygate/`。
    /// - Parameters:
    ///   - environment: 用于查找环境变量的环境字典，默认读取进程环境。
    ///   - home: 家目录 URL，默认当前用户家目录。
    /// - Returns: 数据目录 URL（不保证已存在）。
    public static func dataDirectory(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        home: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> URL {
        guard let rawOverride = environment[dataDirectoryEnvironmentKey]?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawOverride.isEmpty else {
            return home.appendingPathComponent(".polygate", isDirectory: true)
        }
        if rawOverride == "~" {
            return home
        }
        if rawOverride.hasPrefix("~/") {
            let subpath = String(rawOverride.dropFirst(2))
            return subpath.isEmpty ? home : home.appendingPathComponent(subpath, isDirectory: true)
        }
        if rawOverride.hasPrefix("/") {
            return URL(fileURLWithPath: rawOverride, isDirectory: true)
        }
        // 相对路径以家目录为基准，避免 GUI 启动时受进程当前工作目录影响。
        return home.appendingPathComponent(rawOverride, isDirectory: true)
    }

    /// 解析并准备数据目录：未设置 `POLYGATE_DATA_DIR` 且新目录 `~/.polygate/` 不存在时，
    /// 若旧目录 `~/Library/Application Support/PolyGate/` 存在则整体迁移到新目录；
    /// 迁移失败时记录日志并回退使用旧目录，避免丢失数据。
    /// - Parameters:
    ///   - environment: 用于查找环境变量的环境字典，默认读取进程环境。
    ///   - home: 家目录 URL，默认当前用户家目录。
    ///   - fileManager: 执行目录检查与迁移的文件管理器。
    /// - Returns: 实际使用的数据目录 URL。
    public static func prepareDataDirectory(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        home: URL = FileManager.default.homeDirectoryForCurrentUser,
        fileManager: FileManager = .default
    ) -> URL {
        if let rawOverride = environment[dataDirectoryEnvironmentKey]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawOverride.isEmpty {
            return dataDirectory(environment: environment, home: home)
        }
        let resolved = home.appendingPathComponent(".polygate", isDirectory: true)
        let legacy = home.appendingPathComponent("Library/Application Support/PolyGate", isDirectory: true)
        if !fileManager.fileExists(atPath: resolved.path),
           fileManager.fileExists(atPath: legacy.path) {
            do {
                try fileManager.moveItem(at: legacy, to: resolved)
            } catch {
                Self.logger.error(
                    "迁移旧数据目录失败（\(legacy.path, privacy: .private) → \(resolved.path, privacy: .private)）：\(SensitiveText.errorDescription(error), privacy: .public)"
                )
                return legacy
            }
            do {
                try fileManager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: resolved.path)
            } catch {
                Self.logger.error(
                    "收紧迁移后数据目录权限失败（\(resolved.path, privacy: .private)）：\(SensitiveText.errorDescription(error), privacy: .public)"
                )
            }
            return resolved
        }
        return dataDirectory(environment: environment, home: home)
    }
}
