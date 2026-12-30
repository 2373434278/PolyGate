import Foundation

/// 数据目录：默认 `~/Library/Application Support/PolyGate/`，环境变量 `POLYGATE_DATA_DIR` 整体覆盖。
public enum AppPaths {
    /// 覆盖数据目录位置的环境变量名；非空时优先于默认目录。
    public static let dataDirectoryEnvironmentKey = "POLYGATE_DATA_DIR"

    /// 解析数据目录：`POLYGATE_DATA_DIR` 去空白后非空时使用其路径（展开 `~`，相对路径以家目录为基准），
    /// 否则返回 `~/Library/Application Support/PolyGate/`。
    /// - Parameter environment: 用于查找环境变量的环境字典，默认读取进程环境。
    /// - Returns: 数据目录 URL（不保证已存在）。
    public static func dataDirectory(environment: [String: String] = ProcessInfo.processInfo.environment) -> URL {
        let home = FileManager.default.homeDirectoryForCurrentUser
        guard let rawOverride = environment[dataDirectoryEnvironmentKey]?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawOverride.isEmpty else {
            return home.appendingPathComponent("Library/Application Support/PolyGate", isDirectory: true)
        }
        if rawOverride == "~" {
            return home
        }
        if rawOverride.hasPrefix("~/") {
            return URL(fileURLWithPath: String(rawOverride.dropFirst(2)), isDirectory: true, relativeTo: home)
        }
        if rawOverride.hasPrefix("/") {
            return URL(fileURLWithPath: rawOverride, isDirectory: true)
        }
        // 相对路径以家目录为基准，避免 GUI 启动时受进程当前工作目录影响。
        return URL(fileURLWithPath: rawOverride, isDirectory: true, relativeTo: home)
    }
}
