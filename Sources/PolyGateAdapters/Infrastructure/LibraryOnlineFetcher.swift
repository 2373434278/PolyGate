import Foundation
import os
import PolyGateCore

// MARK: - 官方源实现

/// 联网查询最新版本并生成替换后的安装命令 / MCP 配置。
///
/// 数据源：
/// - ACP 智能体：官方 ACP Registry 索引 `registry/v1/latest/registry.json`
/// - MCP 远程服务（Notion / Figma / Linear）：官方 MCP Registry `v0/servers?search=...`
/// - MCP 本地 npx 服务（Playwright / Filesystem / Sentry / Supabase）：npm registry `/latest`
/// - GitHub MCP Server：GitHub Releases latest（同步 Docker 镜像标签）
public struct LibraryOnlineFetcher: LibraryOnlineFetching {
    /// 记录未映射目录条目等诊断信息。
    private static let logger = Logger(subsystem: "dev.polygate.app", category: "library-online")

    /// 不允许作为注册表二进制协议命令的常见 shell/解释器名及包/脚本运行器，避免合成命令诱导执行任意脚本。
    private static let disallowedBinaryCommands: Set<String> = [
        "sh", "bash", "zsh", "dash", "ksh", "csh", "tcsh", "fish",
        "env", "open", "osascript", "sudo", "python", "python3", "perl", "ruby", "node",
        "npx", "npm", "pnpm", "yarn", "bun", "deno", "uv", "uvx", "php", "lua", "tclsh", "curl"
    ]

    /// 目录条目对应的官方发布源；决定查询端点与解析/替换策略。
    private enum Source: Sendable {
        case acpRegistry(registryID: String)
        case mcpRegistry(serverName: String, search: String)
        case npmPackage(String)
        case githubRelease(repo: String)
    }

    /// 目录条目 id → 官方源的映射；新增资源时在此追加。
    private static let sources: [String: Source] = [
        "acp-claude": .acpRegistry(registryID: "claude-acp"),
        "acp-codex": .acpRegistry(registryID: "codex-acp"),
        "acp-cursor": .acpRegistry(registryID: "cursor"),
        "acp-gemini": .acpRegistry(registryID: "gemini"),
        "acp-opencode": .acpRegistry(registryID: "opencode"),
        "acp-goose": .acpRegistry(registryID: "goose"),
        "acp-cline": .acpRegistry(registryID: "cline"),
        "acp-amp": .acpRegistry(registryID: "amp-acp"),
        "acp-qwen": .acpRegistry(registryID: "qwen-code"),
        "acp-opencodereview": .githubRelease(repo: "alibaba/open-code-review"),
        "acp-kimi": .npmPackage("@moonshot-ai/kimi-code"),
        "acp-kilo": .acpRegistry(registryID: "kilo"),
        "acp-mistral-vibe": .githubRelease(repo: "mistralai/mistral-vibe"),
        "acp-pi": .npmPackage("pi-acp"),
        "acp-deepagents": .acpRegistry(registryID: "deepagents"),
        "acp-crush": .githubRelease(repo: "charmbracelet/crush"),
        "acp-codewhale": .npmPackage("codewhale"),
        "acp-hermes": .githubRelease(repo: "NousResearch/hermes-agent"),

        "mcp-github": .githubRelease(repo: "github/github-mcp-server"),
        "mcp-notion": .mcpRegistry(serverName: "com.notion/mcp", search: "notion"),
        "mcp-figma": .mcpRegistry(serverName: "com.figma.mcp/mcp", search: "figma"),
        "mcp-playwright": .npmPackage("@playwright/mcp"),
        "mcp-filesystem": .npmPackage("@modelcontextprotocol/server-filesystem"),
        "mcp-sentry": .npmPackage("@sentry/mcp-server"),
        "mcp-linear": .mcpRegistry(serverName: "app.linear/linear", search: "linear"),
        "mcp-supabase": .npmPackage("@supabase/mcp-server-supabase")
    ]

    /// ACP Registry 官方索引的固定 HTTPS 地址；一次抓取后在同一响应中匹配多个 ACP 条目。
    private static let acpRegistryURLString = "https://cdn.agentclientprotocol.com/registry/v1/latest/registry.json"
    /// npm 公共注册表基址，按 `<package>/latest` 查询最新正式发布版本。
    private static let npmRegistryBase = "https://registry.npmjs.org"
    /// MCP Registry 官方搜索端点，使用 `search` 查询并精确匹配目标 `serverName`。
    private static let mcpRegistryEndpoint = "https://registry.modelcontextprotocol.io/v0/servers"
    /// GitHub REST API 基址，用于读取 `releases/latest`；请求不附带认证凭据。
    private static let githubAPIBase = "https://api.github.com"

    /// 创建抓取器；无实例状态，所有请求使用固定官方 HTTPS 端点与系统共享的 `URLSession`。
    public init() {}

    /// 并发查询目录条目对应官方源的最新发布信息。
    ///
    /// 仅处理在 `sources` 中登记过的条目 id；未登记的条目会被忽略且不会出现在 `failedIDs`。ACP 条目共享一次 ACP Registry 请求，其余条目各发起独立请求并发执行。单条请求失败不会抛出错误，最终通过“成功字典缺少该 id”体现到 `failedIDs`；无自动重试，每次请求超时为 10 秒。若任务已取消，返回空结果（不含 `failedIDs`），调用方需自行检查取消状态。该方法只生成可合并的发布数据，不会执行安装命令或校验包签名。
    ///
    /// - Parameter items: 待检查的目录条目快照。
    /// - Returns: 成功解析的发布信息，以及已映射但未成功的条目 id。
    public func fetchLatestReleases(for items: [LibraryOnlineItem]) async -> LibraryOnlineFetchResult {
        let acpItems = items.filter { item in
            if case .acpRegistry? = Self.sources[item.id] { return true }
            return false
        }
        let otherItems = items.filter { item in
            guard let source = Self.sources[item.id] else { return false }
            if case .acpRegistry = source { return false }
            return true
        }

        var releases: [String: LibraryOnlineRelease] = [:]
        await withTaskGroup(of: [String: LibraryOnlineRelease].self) { group in
            if !acpItems.isEmpty {
                group.addTask {
                    guard let url = URL(string: Self.acpRegistryURLString),
                          let data = await Self.fetchData(from: url) else { return [:] }
                    var result: [String: LibraryOnlineRelease] = [:]
                    for item in acpItems {
                        if let release = Self.acpRelease(for: item, registryData: data) {
                            result[item.id] = release
                        }
                    }
                    return result
                }
            }
            for item in otherItems {
                guard let source = Self.sources[item.id] else { continue }
                group.addTask {
                    guard let release = await Self.fetchRelease(for: item, source: source) else { return [:] }
                    return [item.id: release]
                }
            }
            for await partial in group {
                releases.merge(partial) { _, new in new }
            }
        }
        if Task.isCancelled { return LibraryOnlineFetchResult() }

        let sourceIDs = items.filter { Self.sources[$0.id] != nil }.map(\.id)
        let failedIDs = sourceIDs.filter { releases[$0] == nil }
        let unmappedIDs = items.map(\.id).filter { Self.sources[$0] == nil }
        if !unmappedIDs.isEmpty {
            Self.logger.debug("目录条目缺少官方发布源映射：\(unmappedIDs.joined(separator: ", "), privacy: .public)")
        }
        return LibraryOnlineFetchResult(releases: releases, failedIDs: failedIDs)
    }

    // MARK: 网络请求

    /// 后台并发拉取单个源的 JSON 数据并解析为发布信息；失败时返回 nil，由调用方记入 failedIDs。
    ///
    /// 仅用于非 ACP 源：`.acpRegistry` 分支在正常流程中不会被调用（ACP 条目由批量任务统一抓取），若到达则返回 `nil`。各分支内部复用 `fetchData`，无重试、单次超时 10 秒，并对解析结果做字段级校验。
    private static func fetchRelease(for item: LibraryOnlineItem, source: Source) async -> LibraryOnlineRelease? {
        switch source {
        case .acpRegistry:
            return nil
        case .mcpRegistry(let serverName, let search):
            var components = URLComponents(string: mcpRegistryEndpoint)
            components?.queryItems = [URLQueryItem(name: "search", value: search)]
            guard let url = components?.url, let data = await fetchData(from: url) else { return nil }
            return mcpRegistryRelease(serverName: serverName, registryData: data)
        case .npmPackage(let package):
            guard let url = URL(string: "\(npmRegistryBase)/\(package)/latest"),
                  let data = await fetchData(from: url) else { return nil }
            return npmRelease(for: item, package: package, packageData: data)
        case .githubRelease(let repo):
            guard let url = URL(string: "\(githubAPIBase)/repos/\(repo)/releases/latest"),
                  let data = await fetchData(from: url, headers: ["Accept": "application/vnd.github+json"]) else { return nil }
            return githubRelease(for: item, repo: repo, releaseData: data)
        }
    }

    /// 发起单次只读 GET 请求并返回原始 JSON 数据；失败统一返回 `nil`，不抛出。
    ///
    /// 请求强制忽略本地缓存、超时 10 秒，默认声明 `Accept: application/json` 与 `User-Agent: PolyGate/1.0`，`headers` 可覆盖默认请求头。仅 HTTP 2xx 响应视为成功；非 2xx、网络错误、非 HTTP 响应以及取消均返回 `nil`。不重试、不校验响应内容，原始数据交由后续解析器按外部不可信输入处理。
    private static func fetchData(from url: URL, headers: [String: String] = [:]) async -> Data? {
        if Task.isCancelled { return nil }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 10)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("PolyGate/1.0", forHTTPHeaderField: "User-Agent")
        for (key, value) in headers {
            request.setValue(value, forHTTPHeaderField: key)
        }
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              !Task.isCancelled,
              let http = response as? HTTPURLResponse,
              (200..<300).contains(http.statusCode) else {
            return nil
        }
        return data
    }

    // MARK: 响应解码

    /// ACP Registry `registry.json` 顶层文档；仅解码 `agents`，忽略其余字段。
    private struct ACPRegistryDTO: Decodable, Sendable {
        /// ACP agent 条目列表；按 `id` 精确匹配目标条目。
        let agents: [ACPAgentDTO]
    }

    /// ACP Registry 中的单个 agent 条目。
    private struct ACPAgentDTO: Decodable, Sendable {
        /// 注册表内的稳定 agent id（与目录条目 id 不同，对应 `sources` 中的 `registryID`）。
        let id: String
        /// 发布版本号；空字符串视为无效。
        let version: String
        /// 可选分发信息；缺失时仍可返回仅版本更新。
        let distribution: ACPDistributionDTO?
    }

    /// ACP agent 的分发方式；npx 与平台二进制可同时提供。
    private struct ACPDistributionDTO: Decodable, Sendable {
        /// npm/npx 分发包信息。
        let npx: ACPNpxDTO?
        /// 平台键（如 `darwin-aarch64`、`darwin-x86_64`、`darwin-universal`）到可执行文件的映射。
        let binary: [String: ACPBinaryDTO]?
    }

    /// ACP Registry 的 npx 分发描述。
    private struct ACPNpxDTO: Decodable, Sendable {
        /// npm 包名；空字符串会被视为不可用。
        let package: String
        /// 追加在包名后的启动参数；`nil` 按空数组处理。
        let args: [String]?
    }

    /// ACP Registry 的平台二进制分发描述。
    private struct ACPBinaryDTO: Decodable, Sendable {
        /// 命令或相对可执行路径；空字符串会被视为不可用。
        let cmd: String
        /// 追加在命令后的参数；`nil` 按空数组处理。
        let args: [String]?
    }

    /// MCP Registry 搜索响应的顶层结构。
    private struct MCPRegistryDTO: Decodable, Sendable {
        /// 搜索结果条目；可能为其他 server 或同名多版本。
        let servers: [MCPRegistryEntry]
    }

    /// MCP Registry 搜索响应中的单条结果包装。
    private struct MCPRegistryEntry: Decodable, Sendable {
        /// 服务器元数据。
        let server: MCPRegistryServer
    }

    /// MCP Registry 中的服务器元数据；仅保留名称与可选版本。
    private struct MCPRegistryServer: Decodable, Sendable {
        /// 服务器唯一名称（如 `com.notion/mcp`）；解析时要求精确匹配。
        let name: String
        /// 版本字符串；缺失或空字符串的条目会被跳过。
        let version: String?
    }

    /// GitHub `releases/latest` 响应的最小字段集。
    private struct GitHubReleaseDTO: Decodable, Sendable {
        /// Git tag 名称（对应 JSON 的 `tag_name`）；空字符串视为无效。
        let tagName: String

        /// GitHub API 字段名映射。
        enum CodingKeys: String, CodingKey {
            case tagName = "tag_name"
        }
    }

    /// npm `/<package>/latest` 响应的最小字段集。
    private struct NpmLatestDTO: Decodable, Sendable {
        /// 最新版本号；空字符串视为无效。
        let version: String
    }

    // MARK: 纯解析 / 替换（供单测直接驱动，不触网）

    /// 解析 ACP Registry 文档，返回该条目对应的版本、安装命令与 npx 参数替换。
    ///
    /// 仅处理 `sources` 中映射到 `.acpRegistry` 的条目，并要求响应可解码、存在 `id == registryID` 的 agent 条目且规范化后的 `version` 非空（仅含空白的版本视为无效）。安装命令生成规则：当前 `installCommand` 以 `npm install -g ` 开头且注册表提供非空有效 npx 包名时，保留全局安装方式，生成 `npm install -g <包名>@<规范化版本>`（不生成 `agentArgs`）；否则当前 `installCommand` 以 `npx` 开头或没有匹配当前架构的 binary 条目时优先使用有效 npx 分发；否则优先使用匹配架构且 `cmd` 非空的 binary；首选不可用时回退另一可用形式；两者都不可用时仅返回版本更新。仅在非全局安装的首选 npx 分支且 `agentCommand` 含 `npx` 时生成 `agentArgs`。生成命令会逐 token 做 shell 引用，但不会执行命令，也不校验包名、二进制路径、签名或来源真实性；注册表数据按不可信外部输入处理。
    ///
    /// - Parameters:
    ///   - item: 待更新的目录条目。
    ///   - registryData: ACP Registry 原始 JSON 数据。
    /// - Returns: 成功解码且找到条目、规范化版本非空时返回发布信息（无可用分发时仅返回规范化版本）；映射缺失、解码失败、条目缺失或原始/空白版本时返回 `nil`。
    static func acpRelease(for item: LibraryOnlineItem, registryData: Data) -> LibraryOnlineRelease? {
        guard case .acpRegistry(let registryID)? = sources[item.id],
              let document = try? JSONDecoder().decode(ACPRegistryDTO.self, from: registryData),
              let agent = document.agents.first(where: { $0.id == registryID }) else { return nil }
        let version = normalizedVersion(agent.version)
        guard !version.isEmpty else { return nil }
        let npx = agent.distribution?.npx
        let binary = selectMacOSBinary(agent.distribution?.binary).flatMap { candidate in
            isSafeBinaryCommand(candidate.cmd) ? candidate : nil
        }
        let currentCommand = item.installCommand?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let prefersNpx = currentCommand.hasPrefix("npx") || binary == nil

        let globalPackageName = npx.flatMap { packageNameWithoutVersion($0.package) }

        var command: String?
        var agentArgs: [String]?
        if currentCommand.hasPrefix("npm install -g "), let globalPackageName {
            command = "npm install -g " + shellToken("\(globalPackageName)@\(version)")
        } else if prefersNpx, let npx, !npx.package.isEmpty {
            let npxArgs = npx.args ?? []
            command = (["npx", "-y", npx.package] + npxArgs).map(shellToken).joined(separator: " ")
            if let agentCommand = item.agentCommand, agentCommand.contains("npx") {
                agentArgs = ["-y", npx.package] + npxArgs
            }
        } else if let binary, !binary.cmd.isEmpty {
            command = ([binary.cmd] + (binary.args ?? [])).map(shellToken).joined(separator: " ")
        }
        return LibraryOnlineRelease(version: version, installCommand: command, agentArgs: agentArgs)
    }

    /// 按当前编译架构选择 macOS 二进制分发条目：arm64 优先 `darwin-aarch64`，否则优先 `darwin-x86_64`，两者均回退 `darwin-universal`。
    ///
    /// 只按平台键查找并返回原值，不校验 `cmd` 非空、可执行权限或签名；调用方需自行检查并可能回退到 npx。
    private static func selectMacOSBinary(_ binaries: [String: ACPBinaryDTO]?) -> ACPBinaryDTO? {
        guard let binaries else { return nil }
        #if arch(arm64)
        let candidates = ["darwin-aarch64", "darwin-universal"]
        #else
        let candidates = ["darwin-x86_64", "darwin-universal"]
        #endif
        for key in candidates {
            if let match = binaries[key] { return match }
        }
        return nil
    }

    /// 去除 npm 包说明中的版本后缀：裁剪首尾空白，空串返回 `nil`；最后一个 `@` 不在首字符时截取之前的包名，否则原样返回。
    private static func packageNameWithoutVersion(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let at = trimmed.lastIndex(of: "@"), at != trimmed.startIndex {
            return String(trimmed[..<at])
        }
        return trimmed
    }

    /// 校验注册表提供的二进制命令形态：单一路径/文件名、无上级目录分量，且不是 shell/解释器。
    private static func isSafeBinaryCommand(_ raw: String) -> Bool {
        let command = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !command.isEmpty, command == raw, !command.hasPrefix("-") else { return false }
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-/~+")
        guard command.unicodeScalars.allSatisfy({ allowed.contains($0) }) else { return false }
        let components = command.split(separator: "/", omittingEmptySubsequences: false)
        guard !components.contains("..") else { return false }
        let name = (command as NSString).lastPathComponent.lowercased()
        return !name.isEmpty && !disallowedBinaryCommands.contains(name)
    }

    /// 对 shell 命令中的单个 token 做最小安全引用；普通包名/参数保持可读，含元字符时用单引号隔离。
    private static func shellToken(_ token: String) -> String {
        let safe = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_@%+=:,./-")
        if !token.isEmpty, token.unicodeScalars.allSatisfy({ safe.contains($0) }) { return token }
        return "'" + token.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// 解析官方 MCP Registry 搜索结果，取名称精确匹配的最高版本（按数值比较，核心版本相等时稳定版优先于预发布版）。
    ///
    /// 要求顶层 JSON 可解码、`server.name` 与目标名称精确相等、`version` 非 `nil` 且经 `normalizedVersion` 规范化后非空（仅含空白视为缺失）；规范化版本参与比较。不校验版本是否为合法 SemVer，也不校验服务器来源或可执行性；返回对象仅包含版本字段。
    ///
    /// - Parameters:
    ///   - serverName: 目标服务器唯一名称，必须与响应中的 `server.name` 完全一致。
    ///   - registryData: MCP Registry 搜索响应原始 JSON。
    /// - Returns: 匹配到候选时的最高版本信息；解码失败、无匹配或版本缺失时返回 `nil`。
    static func mcpRegistryRelease(serverName: String, registryData: Data) -> LibraryOnlineRelease? {
        guard let document = try? JSONDecoder().decode(MCPRegistryDTO.self, from: registryData) else { return nil }
        let versions = document.servers.compactMap { entry -> String? in
            guard entry.server.name == serverName, let version = entry.server.version else { return nil }
            let normalized = normalizedVersion(version)
            return normalized.isEmpty ? nil : normalized
        }
        guard let latest = versions.max(by: { compareVersions($0, $1) < 0 }) else { return nil }
        return LibraryOnlineRelease(version: latest)
    }

    /// 解析 npm `/latest` 响应，并替换 MCP 配置 JSON / 说明文字中的包版本（如 `@playwright/mcp@0.0.86`）。
    ///
    /// 要求响应可解码且规范化后的 `version` 非空（仅含空白的版本视为无效）；规范化后的版本用于替换 `package@` 前缀后的版本 token，仅在原文本存在匹配时改写 `mcpConfigJSON` 与 `note`。不校验包内容、完整性、发布者或签名，也不执行 npm 命令。
    ///
    /// - Parameters:
    ///   - item: 待更新的目录条目，提供 `mcpConfigJSON` 与 `note` 的原文本。
    ///   - package: npm 包名（来自静态源映射），用于构造版本 token 前缀。
    ///   - packageData: npm `/latest` 响应原始 JSON。
    /// - Returns: 成功时返回版本及实际替换后的字段；失败返回 `nil`。
    static func npmRelease(for item: LibraryOnlineItem, package: String, packageData: Data) -> LibraryOnlineRelease? {
        guard let dto = try? JSONDecoder().decode(NpmLatestDTO.self, from: packageData) else { return nil }
        let version = normalizedVersion(dto.version)
        guard !version.isEmpty else { return nil }
        let prefix = "\(package)@"
        let config = item.mcpConfigJSON.map { replacingVersionToken(in: $0, prefix: prefix, version: version) }
        let note = item.note.map { replacingVersionToken(in: $0, prefix: prefix, version: version) }
        return LibraryOnlineRelease(version: version, mcpConfigJSON: config, note: note)
    }

    /// 解析 GitHub Releases latest，并替换说明文字中的 Docker 镜像标签。
    ///
    /// 要求响应可解码且 `tag_name` 规范化后非空（仅含空白的标签视为无效）；规范化版本用于替换 `ghcr.io/<小写 repo>:` 后的标签，仅更新 `note` 与 `version`。不验证 release 资产、提交来源或镜像签名。
    ///
    /// - Parameters:
    ///   - item: 待更新的目录条目。
    ///   - repo: GitHub 仓库 slug（来自静态源映射），用于构造镜像前缀。
    ///   - releaseData: GitHub `releases/latest` 原始 JSON。
    /// - Returns: 成功时返回版本及更新后的说明；失败返回 `nil`。
    static func githubRelease(for item: LibraryOnlineItem, repo: String, releaseData: Data) -> LibraryOnlineRelease? {
        guard let dto = try? JSONDecoder().decode(GitHubReleaseDTO.self, from: releaseData) else { return nil }
        let version = normalizedVersion(dto.tagName)
        guard !version.isEmpty else { return nil }
        let imagePrefix = "ghcr.io/\(repo.lowercased()):"
        let note = item.note.map { replacingVersionToken(in: $0, prefix: imagePrefix, version: version) }
        return LibraryOnlineRelease(version: version, note: note)
    }

    /// 把文本中 `prefix` 后面的版本号（字母数字 / `.` / `_` / `-`）替换为 `version`。
    static func replacingVersionToken(in text: String, prefix: String, version: String) -> String {
        let pattern = NSRegularExpression.escapedPattern(for: prefix) + "[0-9A-Za-z](?:[0-9A-Za-z._-]*[0-9A-Za-z])?"
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return text }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.stringByReplacingMatches(
            in: text,
            options: [],
            range: range,
            withTemplate: NSRegularExpression.escapedTemplate(for: prefix + version)
        )
    }

    /// 规范化外部版本字符串：裁剪首尾空白；仅当首字符为单个 `v`/`V` 且后一位是数字时去除该前缀，避免误伤 `vNext`。
    ///
    /// 不验证版本格式，也不去除构建元数据或预发布后缀；其余内容原样返回。
    static func normalizedVersion(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > 1, trimmed.first == "v" || trimmed.first == "V" else { return trimmed }
        let rest = trimmed.dropFirst()
        guard let first = rest.first, first.isNumber else { return trimmed }
        return String(rest)
    }

    /// 数值型版本比较（`1.10.0` > `1.9.0`）；核心版本相等时稳定版优先于预发布版。
    static func compareVersions(_ lhs: String, _ rhs: String) -> Int {
        let left = versionParts(lhs)
        let right = versionParts(rhs)
        let coreCount = max(left.core.count, right.core.count)
        for index in 0..<coreCount {
            let a = index < left.core.count ? left.core[index] : 0
            let b = index < right.core.count ? right.core[index] : 0
            if a != b { return a < b ? -1 : 1 }
        }
        switch (left.prerelease, right.prerelease) {
        case (nil, nil): return 0
        case (nil, _): return 1
        case (_, nil): return -1
        case let (a?, b?):
            return comparePrereleaseIdentifiers(a, b)
        }
    }

    /// 按 SemVer 预发布标识符规则比较：数字标识符按数值比较，数字低于字母数字，缺少标识符者优先级更低。
    private static func comparePrereleaseIdentifiers(_ lhs: String, _ rhs: String) -> Int {
        let left = lhs.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        let right = rhs.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        for index in 0..<max(left.count, right.count) {
            guard index < left.count else { return -1 }
            guard index < right.count else { return 1 }
            let a = left[index]
            let b = right[index]
            if a == b { continue }
            let aNumeric = !a.isEmpty && a.allSatisfy(\.isNumber)
            let bNumeric = !b.isEmpty && b.allSatisfy(\.isNumber)
            if aNumeric, bNumeric {
                let aNormalized = a.drop(while: { $0 == "0" })
                let bNormalized = b.drop(while: { $0 == "0" })
                if aNormalized.count != bNormalized.count {
                    return aNormalized.count < bNormalized.count ? -1 : 1
                }
                if aNormalized != bNormalized {
                    return aNormalized < bNormalized ? -1 : 1
                }
                continue
            }
            if aNumeric != bNumeric { return aNumeric ? -1 : 1 }
            return a < b ? -1 : 1
        }
        return 0
    }

    /// 拆分版本字符串供数值比较：按首个 `-` 分为核心版本与预发布标记，核心按 `.` 分段并只取每段开头的数字，缺失或非数字段按 0 处理。
    ///
    /// 该解析是宽松的而非完整 SemVer：忽略 `+` 构建元数据语义，预发布标记保留原始文本；比较逻辑委托给 `compareVersions`。
    private static func versionParts(_ version: String) -> (core: [Int], prerelease: String?) {
        let components = version.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: true)
        let core = components.first ?? ""
        let prerelease = components.count > 1 ? String(components[1]) : nil
        let numbers = core.split(separator: ".").map { part in
            let digits = part.prefix(while: { $0.isNumber })
            return Int(digits) ?? 0
        }
        return (numbers, prerelease)
    }
}
