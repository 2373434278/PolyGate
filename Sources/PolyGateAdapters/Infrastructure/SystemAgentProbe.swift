import Foundation
import PolyGateCore

public enum SystemAgentProbe {
    /// 登录 shell 启动失败、超时或未输出 `PATH` 时使用的固定回退搜索路径。
    public static let fallbackLoginPath = LoginShellPath.fallback

    /// 缓存成功解析的登录 PATH，避免每次探测都同步启动登录 shell。
    private final class LoginPathCache: @unchecked Sendable {
        private let lock = NSLock()
        private var value: String?

        /// 读取缓存值；无锁访问时返回 nil。
        func get() -> String? {
            lock.lock()
            defer { lock.unlock() }
            return value
        }

        /// 写入首次成功解析的结果。
        func set(_ path: String) {
            lock.lock()
            value = path
            lock.unlock()
        }
    }

    /// 进程级登录 PATH 缓存；失败回退结果不缓存，允许后续重试。
    private static let loginPathCache = LoginPathCache()

    // MARK: - 路径

    /// 登录 shell 的 PATH；失败或超时回退到 `fallbackLoginPath`。
    ///
    /// 启动 `/bin/zsh -lc` 打印带唯一标记的 `$PATH`，忽略启动脚本的其他输出并只取标记后的文本；`timeout` 秒内未结束则终止进程并回退。`timeout` 会被限制在有限非负范围（`NaN` 按 0、无穷按 3600 秒上限处理），避免非法计时崩溃。未找到标记或终止符、PATH 为空、启动失败或超时均返回固定回退路径；不校验路径目录是否存在。
    public static func loginShellPath(timeout: TimeInterval = 2.0) -> String {
        let clamped: TimeInterval
        if timeout.isNaN {
            clamped = 0
        } else {
            clamped = min(max(timeout, 0), 3600)
        }
        return LoginShellPath.resolve(timeout: .milliseconds(Int((clamped * 1000).rounded())))
    }

    /// 优先使用成功解析的登录 PATH 缓存；失败回退结果不缓存，允许后续重试。
    private static func cachedLoginShellPath() -> String {
        if let cached = loginPathCache.get() {
            return cached
        }
        let resolved = loginShellPath()
        if resolved != fallbackLoginPath {
            loginPathCache.set(resolved)
        }
        return resolved
    }

    /// 完整的可执行文件搜索目录（去重并标准化）。
    ///
    /// `loginPath` 为 `nil` 时优先使用进程级缓存的成功登录 PATH；仅首次解析成功且非回退值时缓存，失败回退值不缓存并允许重试。先按冒号拆分登录 PATH 并忽略空段，再追加 `~/.local/bin`、`~/.npm-global/bin`、`/opt/homebrew/bin`、`/usr/local/bin`、`/usr/bin`、`/bin` 及托管 Agents 目录（默认为 `~/.polygate/agents`，可由 `agentsDirectory` 覆盖）。目录会展开 `~` 并标准化，按首次出现去重，保持优先级顺序。
    public static func searchPaths(loginPath: String? = nil, agentsDirectory: URL? = nil) -> [String] {
        let resolvedLogin = loginPath ?? cachedLoginShellPath()
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let managedAgents = (agentsDirectory ?? FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".polygate/agents", isDirectory: true)).path
        var raw: [String] = resolvedLogin
            .split(separator: ":", omittingEmptySubsequences: true)
            .map(String.init)
        raw.append(contentsOf: [
            "\(home)/.local/bin",
            "\(home)/.npm-global/bin",
            "/opt/homebrew/bin",
            "/usr/local/bin",
            "/usr/bin",
            "/bin",
            managedAgents
        ])
        var seen = Set<String>()
        var result: [String] = []
        for entry in raw {
            let expanded = (entry as NSString).expandingTildeInPath
            let standardized = URL(fileURLWithPath: expanded).standardizedFileURL.path
            guard !standardized.isEmpty, seen.insert(standardized).inserted else { continue }
            result.append(standardized)
        }
        return result
    }

    // MARK: - 探测

    /// 在给定搜索目录中按顺序查找首个可执行文件。
    ///
    /// 仅接受不含 `/` 的非空文件名，避免把路径或目录当作命令名；`searchPaths` 中的目录按原顺序检查，先命中者优先。候选必须是已存在的普通文件且具有可执行权限；返回值中的路径经过标准化，但不解析符号链接。
    ///
    /// - Parameters:
    ///   - name: 要查找的可执行文件名（不含目录分隔符）。
    ///   - searchPaths: 按优先级排列的搜索目录。
    /// - Returns: 首个命中的可执行文件；未找到或 `name` 非法时返回 `nil`。
    public static func locate(_ name: String, in searchPaths: [String]) -> DetectedExecutable? {
        guard !name.isEmpty, !name.contains("/") else { return nil }
        let fm = FileManager.default
        for directory in searchPaths {
            let candidate = (directory as NSString).appendingPathComponent(name)
            var isDirectory: ObjCBool = false
            guard fm.fileExists(atPath: candidate, isDirectory: &isDirectory),
                  !isDirectory.boolValue,
                  fm.isExecutableFile(atPath: candidate) else { continue }
            let standardized = URL(fileURLWithPath: candidate).standardizedFileURL.path
            return DetectedExecutable(name: name, path: standardized)
        }
        return nil
    }

    /// 同步探测（可注入搜索目录，便于测试）。
    ///
    /// 仅遍历配置了适配器或 CLI 候选名的条目（ACP 过滤由调用方传入的目录保证，本函数不按类型过滤）；按候选顺序在 `searchPaths` 中定位首个可执行文件。`requiresCLI` 原样透传 `entry.requiresCLI`；仅在未找到适配器或 `requiresCLI` 为 true 时才查找 CLI。不修改搜索目录或任何文件，结果以条目 id 为键。
    public static func detect(
        catalog: [SystemAgentCatalogEntry],
        searchPaths: [String]
    ) -> [String: SystemAgentInstallation] {
        var result: [String: SystemAgentInstallation] = [:]
        for entry in catalog {
            let adapterNames = entry.adapterExecutables
            let cliNames = entry.cliExecutables
            guard !adapterNames.isEmpty || !cliNames.isEmpty else { continue }
            var adapter: DetectedExecutable?
            for name in adapterNames {
                if let found = locate(name, in: searchPaths) {
                    adapter = found
                    break
                }
            }
            let requiresCLI = entry.requiresCLI
            var cli: DetectedExecutable?
            if adapter == nil || requiresCLI {
                for name in cliNames {
                    if let found = locate(name, in: searchPaths) {
                        cli = found
                        break
                    }
                }
            }
            result[entry.itemID] = SystemAgentInstallation(
                itemID: entry.itemID,
                adapter: adapter,
                cli: cli,
                adapterNames: adapterNames,
                cliNames: cliNames,
                requiresCLI: requiresCLI
            )
        }
        return result
    }

    /// 在后台线程读取登录 shell PATH 并扫描本机可执行文件。
    ///
    /// 在全局 `userInitiated` 队列执行同步探测，避免阻塞调用线程；`searchPaths(agentsDirectory:)` 内部已处理登录 shell 失败回退。探测规则与返回值同 `detect(catalog:searchPaths:)`。等待期间任务取消会立即返回空字典，后台结果被丢弃；调用方应保留上一次结果，避免把空字典误判为“全部未安装”。
    public static func detectInSystem(catalog: [SystemAgentCatalogEntry], agentsDirectory: URL? = nil) async -> [String: SystemAgentInstallation] {
        if Task.isCancelled { return [:] }
        let gate = SystemDetectionGate()
        return await withTaskCancellationHandler(operation: {
            await withCheckedContinuation { continuation in
                guard gate.attach(continuation) else { return }
                DispatchQueue.global(qos: .userInitiated).async {
                    guard gate.shouldStartWork() else { return }
                    let paths = searchPaths(agentsDirectory: agentsDirectory)
                    guard gate.shouldStartWork() else { return }
                    gate.finish(detect(catalog: catalog, searchPaths: paths))
                }
            }
        }, onCancel: {
            gate.cancel()
        })
    }
}

/// 保证仅唤醒一次探测 continuation 的取消门；取消到达时立即返回空结果并丢弃后台结果。
private final class SystemDetectionGate: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<[String: SystemAgentInstallation], Never>?
    private var cancelled = false
    private var finished = false

    /// 是否仍需要执行后台探测（未取消且未完成）。
    func shouldStartWork() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return !cancelled && !finished
    }

    /// 绑定 continuation；若取消先到则立即以空结果唤醒并返回 false（无需再派发探测）。
    func attach(_ continuation: CheckedContinuation<[String: SystemAgentInstallation], Never>) -> Bool {
        lock.lock()
        if cancelled {
            finished = true
            lock.unlock()
            continuation.resume(returning: [:])
            return false
        }
        self.continuation = continuation
        lock.unlock()
        return true
    }

    /// 取消等待：立即以空字典唤醒，后台探测即使稍后完成也只会被丢弃。
    func cancel() {
        lock.lock()
        cancelled = true
        guard !finished, let continuation else {
            lock.unlock()
            return
        }
        finished = true
        self.continuation = nil
        lock.unlock()
        continuation.resume(returning: [:])
    }

    /// 探测完成时唤醒等待者；若已取消则丢弃结果。
    func finish(_ result: [String: SystemAgentInstallation]) {
        lock.lock()
        guard !finished else {
            lock.unlock()
            return
        }
        finished = true
        let continuation = self.continuation
        self.continuation = nil
        lock.unlock()
        continuation?.resume(returning: result)
    }
}

/// 将静态检测入口适配为依赖端口，供组合根注入。
public struct SystemAgentDetector: SystemAgentDetecting {
    private let agentsDirectory: URL?

    /// 创建探测器。
    /// - Parameter agentsDirectory: 托管 Agents 目录；省略时使用 `~/.polygate/agents`。
    public init(agentsDirectory: URL? = nil) {
        self.agentsDirectory = agentsDirectory
    }

    /// 同步探测给定条目在指定搜索目录中的安装状态。
    public func detect(
        catalog: [SystemAgentCatalogEntry],
        searchPaths: [String]
    ) -> [String: SystemAgentInstallation] {
        SystemAgentProbe.detect(catalog: catalog, searchPaths: searchPaths)
    }

    /// 在后台读取登录 shell PATH 并探测给定条目。
    public func detectInSystem(catalog: [SystemAgentCatalogEntry]) async -> [String: SystemAgentInstallation] {
        await SystemAgentProbe.detectInSystem(catalog: catalog, agentsDirectory: agentsDirectory)
    }
}
