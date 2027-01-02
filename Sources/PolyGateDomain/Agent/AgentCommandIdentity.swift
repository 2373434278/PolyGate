import Foundation

/// 从 Agent 可执行命令与参数中提取的身份信息，用于把无 `libraryId` 的自定义配置匹配到已知策略。
public struct AgentCommandIdentity: Sendable {
    /// 可执行文件基名（小写）。
    public let commandBase: String
    /// 原始参数列表。
    public let arguments: [String]

    /// 创建命令身份；命令基名取最后一个路径组件并转小写。
    public init(command: String, arguments: [String]) {
        let components = command.split(separator: "/")
        self.commandBase = (components.last.map(String.init) ?? command).lowercased()
        self.arguments = arguments
    }

    /// 判断命令是否匹配任一别名：直接命令名匹配，或从包运行器/`pnpm dlx` 的包名位置匹配。
    public func matches(aliases: [String]) -> Bool {
        aliases.contains { matches(alias: $0) }
    }

    private static let packageRunnerCommands: Set<String> = ["npx", "bunx", "pnpx"]

    /// 会消费下一个参数值的旗标；解析位置参数（子命令/包名）时必须跳过其值。
    private static let valueTakingFlags: Set<String> = [
        "--package", "-p", "--node-options", "--registry", "--cache", "--prefix",
        "--userconfig", "-c", "--call", "--shell", "--node-arg", "--cwd",
        "--dir", "-C", "--filter", "-F", "--config", "--reporter", "--loglevel",
        "--store-dir", "--global-dir", "--virtual-store-dir"
    ]

    /// 匹配单个别名：直接命令名精确匹配；包运行器匹配时，带作用域的别名仅接受完整包名。
    private func matches(alias: String) -> Bool {
        let aliasName = alias.lowercased()
        if commandBase == aliasName {
            return true
        }
        guard let packageSpec = packageSpecArgument() else {
            return false
        }
        let packageName = normalizePackageName(packageSpec)
        if aliasName.contains("/") {
            return packageName == aliasName
        }
        let packageBase = packageName.split(separator: "/").last.map(String.init) ?? packageName
        return packageName == aliasName || packageBase == aliasName
    }

    /// 仅从包运行器命令中提取包名位置，不扫描任意参数值或标志。
    private func packageSpecArgument() -> String? {
        let args = arguments.map { $0.lowercased() }
        let runnerArgs: [String]
        if Self.packageRunnerCommands.contains(commandBase) {
            runnerArgs = args
        } else if commandBase == "pnpm" {
            // 只接受位于子命令位置的 `dlx`；`pnpm run dlx ...`、`pnpm add dlx ...` 不是包执行。
            guard let dlxIndex = Self.firstPositionalIndex(in: args),
                  args[dlxIndex] == "dlx" else { return nil }
            runnerArgs = Array(args[args.index(after: dlxIndex)...])
        } else {
            return nil
        }
        // 只扫描首个位置参数之前的旗标前缀：位置参数之后属于被包裹命令自身的 `-p`/`--package`
        // （例如 `npx @google/gemini-cli -p <prompt>`）不得被误判为运行器旗标。
        let prefixEnd = Self.firstPositionalIndex(in: runnerArgs) ?? runnerArgs.count
        var scanIndex = 0
        while scanIndex < prefixEnd {
            let argument = runnerArgs[scanIndex]
            if argument.hasPrefix("--package=") {
                let value = String(argument.dropFirst("--package=".count))
                if !value.isEmpty { return value }
                scanIndex += 1
                continue
            }
            if argument == "-p" || argument == "--package" {
                let valueIndex = scanIndex + 1
                if valueIndex < prefixEnd {
                    return runnerArgs[valueIndex]
                }
                scanIndex += 1
                continue
            }
            scanIndex += 1
        }
        return Self.firstPositional(in: runnerArgs)
    }

    /// 返回第一个位置参数（子命令/包名）下标，跳过旗标与已知取值旗标的参数值。
    private static func firstPositionalIndex(in args: [String]) -> Int? {
        var index = 0
        while index < args.count {
            let argument = args[index]
            if argument == "--" {
                let next = index + 1
                return next < args.count ? next : nil
            }
            if argument.hasPrefix("-") {
                index += valueTakingFlags.contains(argument) ? 2 : 1
                continue
            }
            return index
        }
        return nil
    }

    private static func firstPositional(in args: [String]) -> String? {
        guard let index = firstPositionalIndex(in: args) else { return nil }
        return args[index]
    }

    private func normalizePackageName(_ spec: String) -> String {
        let name = spec.lowercased()
        let searchStart = name.hasPrefix("@") ? name.index(after: name.startIndex) : name.startIndex
        guard let versionSeparator = name[searchStart...].firstIndex(of: "@") else {
            return name
        }
        return String(name[..<versionSeparator])
    }
}
