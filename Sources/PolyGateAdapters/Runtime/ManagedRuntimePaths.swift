import Darwin
import Foundation

/// 托管运行时与插件在数据目录下的统一路径布局。
public struct ManagedRuntimePaths: Sendable {
    /// 数据根目录（`~/.polygate` 或 `POLYGATE_DATA_DIR`）。
    public let dataDirectory: URL

    /// 创建路径布局；仅计算 URL，不访问磁盘。
    /// - Parameter dataDirectory: 数据根目录。
    public init(dataDirectory: URL) {
        self.dataDirectory = dataDirectory
    }

    /// `runtimes/` 根目录。
    public var runtimesRootURL: URL {
        dataDirectory.appendingPathComponent("runtimes", isDirectory: true)
    }

    /// `runtimes/state.json`。
    public var runtimeStateURL: URL {
        runtimesRootURL.appendingPathComponent("state.json", isDirectory: false)
    }

    /// `runtimes/bun/` 版本根目录。
    public var runtimeVersionsRootURL: URL {
        runtimesRootURL.appendingPathComponent("bun", isDirectory: true)
    }

    /// `runtimes/.staging/`。
    public var runtimeStagingRootURL: URL {
        runtimesRootURL.appendingPathComponent(".staging", isDirectory: true)
    }

    /// `runtimes/.trash/`。
    public var runtimeTrashRootURL: URL {
        runtimesRootURL.appendingPathComponent(".trash", isDirectory: true)
    }

    /// `runtime-cache/bun/`。
    public var runtimeCacheRootURL: URL {
        dataDirectory
            .appendingPathComponent("runtime-cache", isDirectory: true)
            .appendingPathComponent("bun", isDirectory: true)
    }

    /// `runtime-cache/bun/downloads/` 续传下载缓存目录。
    public var resumeDownloadCacheURL: URL {
        runtimeCacheRootURL.appendingPathComponent("downloads", isDirectory: true)
    }

    /// 指定版本的运行时目录 `runtimes/bun/<version>/`。
    /// - Parameter version: 版本字符串（调用方需保证是安全单一路径组件）。
    /// - Returns: 版本目录 URL。
    public func runtimeVersionDirectoryURL(version: String) -> URL {
        runtimeVersionsRootURL.appendingPathComponent(version, isDirectory: true)
    }

    /// 指定版本目录内的标记文件路径。
    /// - Parameter version: 版本字符串。
    /// - Returns: `.polygate-runtime.json` 路径。
    public func runtimeMarkerURL(version: String) -> URL {
        runtimeVersionDirectoryURL(version: version)
            .appendingPathComponent(".polygate-runtime.json", isDirectory: false)
    }

    /// `plugins/` 根目录。
    public var pluginsRootURL: URL {
        dataDirectory.appendingPathComponent("plugins", isDirectory: true)
    }

    /// `plugins/state.json`。
    public var pluginStateURL: URL {
        pluginsRootURL.appendingPathComponent("state.json", isDirectory: false)
    }

    /// `plugins/.staging/`。
    public var pluginStagingRootURL: URL {
        pluginsRootURL.appendingPathComponent(".staging", isDirectory: true)
    }

    /// `plugins/.trash/`。
    public var pluginTrashRootURL: URL {
        pluginsRootURL.appendingPathComponent(".trash", isDirectory: true)
    }

    /// 插件根目录 `plugins/<pluginID>/`。
    /// - Parameter pluginID: 插件 id（调用方需保证安全组件）。
    /// - Returns: 插件目录 URL。
    public func pluginRootURL(pluginID: String) -> URL {
        pluginsRootURL.appendingPathComponent(pluginID, isDirectory: true)
    }

    /// 插件版本目录 `plugins/<pluginID>/<version>/`。
    /// - Parameters:
    ///   - pluginID: 插件 id。
    ///   - version: 版本字符串。
    /// - Returns: 版本目录 URL。
    public func pluginVersionDirectoryURL(pluginID: String, version: String) -> URL {
        pluginRootURL(pluginID: pluginID).appendingPathComponent(version, isDirectory: true)
    }

    /// 插件版本目录内标记文件 `.polygate-plugin.json`。
    /// - Parameters:
    ///   - pluginID: 插件 id。
    ///   - version: 版本字符串。
    /// - Returns: 标记文件 URL。
    public func pluginMarkerURL(pluginID: String, version: String) -> URL {
        pluginVersionDirectoryURL(pluginID: pluginID, version: version)
            .appendingPathComponent(".polygate-plugin.json", isDirectory: false)
    }

    /// `marketplace/index.json` 已验签缓存。
    public var marketplaceCacheURL: URL {
        dataDirectory
            .appendingPathComponent("marketplace", isDirectory: true)
            .appendingPathComponent("index.json", isDirectory: false)
    }
}

/// 托管运行时路径安全辅助。
enum ManagedRuntimePathSafety {
    /// 版本/目录名是否为安全单一路径组件。
    /// - Parameter component: 待检查组件。
    /// - Returns: 是否为非空且不含路径分隔符、`.`、`..`、NUL 的组件。
    static func isSafeComponent(_ component: String) -> Bool {
        !component.isEmpty
            && component != "."
            && component != ".."
            && component.lowercased() != "state.json"
            && !component.hasPrefix(".")
            && !component.contains("/")
            && !component.contains("\\")
            && !component.contains("\0")
    }

    /// 路径是否位于指定根目录之内（按标准化路径前缀判断）。
    /// - Parameters:
    ///   - url: 待检查路径。
    ///   - root: 根目录。
    /// - Returns: 是否严格位于根目录内。
    static func isContained(_ url: URL, in root: URL) -> Bool {
        // 必须先解析符号链接再做词法标准化，否则 `link/..` 会先被折叠成父目录而绕过包含性判断。
        let rootPath = root.resolvingSymlinksInPath().standardizedFileURL.path
        let targetPath = url.resolvingSymlinksInPath().standardizedFileURL.path
        let prefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
        return targetPath.hasPrefix(prefix)
    }

    /// 路径是否为非符号链接目录。
    static func isDirectoryNotSymlink(_ url: URL) -> Bool {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return false }
        return (info.st_mode & S_IFMT) == S_IFDIR
    }

    /// 路径是否为非符号链接普通文件。
    static func isRegularNonSymlinkFile(_ url: URL) -> Bool {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return false }
        return (info.st_mode & S_IFMT) == S_IFREG
    }
}
