import Foundation

// MARK: - 在线更新端口

/// 在线更新所需的目录条目快照；不依赖 UI 层的 `LibraryItem`，使抓取实现可留在适配器层。
public struct LibraryOnlineItem: Equatable, Sendable {
    /// 目录条目 id，同时用于映射官方发布源。
    public let id: String
    /// 当前安装命令。
    public let installCommand: String?
    /// 当前 Agent 启动命令；含 `npx` 时更新启动参数。
    public let agentCommand: String?
    /// 当前 MCP 接入配置 JSON。
    public let mcpConfigJSON: String?
    /// 当前补充说明（npm 版本 / Docker 镜像标签）。
    public let note: String?

    /// 创建供在线更新使用的条目快照。
    public init(
        id: String,
        installCommand: String?,
        agentCommand: String?,
        mcpConfigJSON: String?,
        note: String?
    ) {
        self.id = id
        self.installCommand = installCommand
        self.agentCommand = agentCommand
        self.mcpConfigJSON = mcpConfigJSON
        self.note = note
    }
}

/// 某个资源条目从官方注册表 / 包管理源获取到的最新发布信息。
/// 仅包含需要覆盖的字段；`nil` 表示保留当前目录中的值。
public struct LibraryOnlineRelease: Equatable, Sendable {
    /// 已规范化的最新版本号（去除单个 `v`/`V` 前缀）；`nil` 时保留目录当前值，空字符串在合并时被忽略。
    public var version: String?
    /// 重新生成的完整 ACP 安装命令（shell token 已按需引用）；`nil` 时保留当前值，空字符串在合并时被忽略。
    public var installCommand: String?
    /// 当预置 `agentCommand` 含 `npx` 时替换的启动参数；`nil` 时保留当前值，空数组合法并覆盖为空。
    public var agentArgs: [String]?
    /// 更新后的 MCP 接入配置 JSON（替换包版本 token）；`nil` 时保留当前值，空字符串在合并时被忽略。
    public var mcpConfigJSON: String?
    /// 更新后的补充说明（替换 npm 包版本或 Docker 镜像标签）；`nil` 时保留当前值，空字符串合法并覆盖为空。
    public var note: String?

    /// 创建仅包含待覆盖字段的在线发布信息；未指定的字段保持 `nil`，表示不覆盖目录值。
    public init(
        version: String? = nil,
        installCommand: String? = nil,
        agentArgs: [String]? = nil,
        mcpConfigJSON: String? = nil,
        note: String? = nil
    ) {
        self.version = version
        self.installCommand = installCommand
        self.agentArgs = agentArgs
        self.mcpConfigJSON = mcpConfigJSON
        self.note = note
    }
}

/// 一次在线查询的结果：成功获取最新发布的条目，以及失败（网络 / 解析 / 未找到）的条目 id。
public struct LibraryOnlineFetchResult: Equatable, Sendable {
    /// 成功解析的发布信息，键为目录条目 id；未映射源或解析失败的条目不会出现在此字典中。
    public var releases: [String: LibraryOnlineRelease]
    /// 已映射官方源但本次查询失败（网络、非 2xx、解析失败或未找到）的目录条目 id。
    public var failedIDs: [String]

    /// 创建一次在线查询结果；缺省为空结果。
    public init(
        releases: [String: LibraryOnlineRelease] = [:],
        failedIDs: [String] = []
    ) {
        self.releases = releases
        self.failedIDs = failedIDs
    }
}

/// 在线同步后的统计，用于 toast 与测试断言。
public struct LibraryOnlineSyncOutcome: Equatable, Sendable {
    /// 本次检查的目录条目总数（快照长度，包含未映射官方源的条目）。
    public var checkedCount: Int
    /// 成功取得发布信息且未被标记失败的条目数（可能包含字段无变化者）。
    public var succeededCount: Int
    /// 合并后字段实际发生变化的目录条目 id（保持目录顺序）。
    public var updatedIDs: [String]
    /// 官方源查询失败的目录条目 id（保持目录顺序）。
    public var failedIDs: [String]

    /// 创建同步结果统计；缺省计数与列表均为空/零。
    public init(
        checkedCount: Int = 0,
        succeededCount: Int = 0,
        updatedIDs: [String] = [],
        failedIDs: [String] = []
    ) {
        self.checkedCount = checkedCount
        self.succeededCount = succeededCount
        self.updatedIDs = updatedIDs
        self.failedIDs = failedIDs
    }

    /// 实际更新的条目数量（`updatedIDs` 长度）。
    public var updatedCount: Int { updatedIDs.count }
    /// 查询失败的条目数量（`failedIDs` 长度）。
    public var failedCount: Int { failedIDs.count }
}

/// 可注入的在线最新版本来源（测试使用桩实现，正式运行走官方源）。
public protocol LibraryOnlineFetching: Sendable {
    /// 并发查询给定目录条目的最新发布信息。
    ///
    /// 实现不得抛出错误；单条网络、解析或“未找到”失败应记入 `failedIDs`，其余成功项放入 `releases`。
    ///
    /// - Parameter items: 待检查的目录条目快照。
    /// - Returns: 成功发布信息与失败条目 id 的映射。
    func fetchLatestReleases(for items: [LibraryOnlineItem]) async -> LibraryOnlineFetchResult
}

// MARK: - 源码构建端口

/// 源码构建并安装的进度阶段（按执行顺序声明；UI 步骤列表直接遍历 `allCases`）。
public enum LibrarySourceBuildStage: String, CaseIterable, Hashable, Sendable {
    /// 检查源码构建所需的外部工具（`curl`、`tar`、`make` 等）是否在搜索路径中可用。
    case checkingToolchain
    /// 通过 GitHub 归档接口下载源码 tar.gz，含重试与超时限制。
    case downloading
    /// 解压归档并校验预期的源码根目录存在。
    case extracting
    /// 执行 runtime 的构建步骤并校验产物。
    case buildingRuntime
    /// 执行 ACP 适配器的构建步骤并校验产物。
    case buildingAdapter
    /// 将构建出的 adapter 与 runtime 可执行文件安装到托管目录。
    case installing

    /// 当前阶段在完整构建流程中的序号（从 1 开始，用于步骤列表与进度条显示）。
    public var stepNumber: Int {
        (Self.allCases.firstIndex(of: self) ?? 0) + 1
    }

    /// 当前阶段标题的本地化文案 key。
    public var titleKey: String {
        switch self {
        case .checkingToolchain: return "source_build_step_checking"
        case .downloading: return "source_build_step_downloading"
        case .extracting: return "source_build_step_extracting"
        case .buildingRuntime: return "source_build_step_runtime"
        case .buildingAdapter: return "source_build_step_adapter"
        case .installing: return "source_build_step_installing"
        }
    }
}

/// 构建过程中的一次 `make` 调用及其预期产物。
public struct LibrarySourceBuildStep: Equatable, Sendable {
    /// 该构建步骤汇报给 UI 的阶段。
    public let stage: LibrarySourceBuildStage
    /// 传给 `make` 的参数列表。
    public let makeArguments: [String]
    /// 构建后需校验存在的产物（相对源码根目录）；nil 表示该步骤不校验产物。
    public let artifactRelativePath: String?

    /// 创建单个构建步骤；`artifactRelativePath` 省略时不做产物校验。
    public init(
        stage: LibrarySourceBuildStage,
        makeArguments: [String],
        artifactRelativePath: String? = nil
    ) {
        self.stage = stage
        self.makeArguments = makeArguments
        self.artifactRelativePath = artifactRelativePath
    }
}

/// 需要在本机从源码编译并安装的资源描述（例如 OpenCodeReview 的 ACP 适配器）。
public struct LibrarySourceBuildSpec: Equatable, Sendable {
    /// 对应的资源 id（安装完成后回传用于绑定状态）。
    public let itemID: String
    /// 源码归档（tar.gz）的下载地址。
    public let archiveURL: String
    /// 归档解压后的顶层源码目录名。
    public let sourceDirectoryName: String
    /// 源码仓库地址（仅展示 / 溯源用，不参与构建）。
    public let repositoryURL: String
    /// 待构建的版本号。
    public let version: String
    /// 按顺序执行的 `make` 构建步骤。
    public let buildSteps: [LibrarySourceBuildStep]
    /// 适配器产物相对源码根目录的路径。
    public let adapterRelativePath: String
    /// 适配器安装后的文件名（存放于托管 Agents 目录）。
    public let adapterExecutableName: String
    /// runtime 产物相对源码根目录的路径。
    public let runtimeRelativePath: String
    /// runtime 安装后的文件名（存放于托管 Agents 目录）。
    public let runtimeExecutableName: String
    /// 适配器启动参数中指向 runtime 可执行文件的选项旗标。
    public let runtimeArgumentFlag: String

    /// 创建源码构建描述。
    public init(
        itemID: String,
        archiveURL: String,
        sourceDirectoryName: String,
        repositoryURL: String,
        version: String,
        buildSteps: [LibrarySourceBuildStep],
        adapterRelativePath: String,
        adapterExecutableName: String,
        runtimeRelativePath: String,
        runtimeExecutableName: String,
        runtimeArgumentFlag: String,
        requiredTools: [String] = LibrarySourceBuildSpec.defaultRequiredTools
    ) {
        self.itemID = itemID
        self.archiveURL = archiveURL
        self.sourceDirectoryName = sourceDirectoryName
        self.repositoryURL = repositoryURL
        self.version = version
        self.buildSteps = buildSteps
        self.adapterRelativePath = adapterRelativePath
        self.adapterExecutableName = adapterExecutableName
        self.runtimeRelativePath = runtimeRelativePath
        self.runtimeExecutableName = runtimeExecutableName
        self.runtimeArgumentFlag = runtimeArgumentFlag
        self.requiredTools = requiredTools
    }

    /// 默认构建工具链（OpenCodeReview 源码构建需要 curl/tar/make/go）。
    public static let defaultRequiredTools = ["curl", "tar", "make", "go"]

    /// 构建前必须在本机找到的可执行文件；由具体构建描述提供。
    public let requiredTools: [String]

    /// 拉起已安装适配器时传给它的参数（指向已安装的 runtime 二进制）。
    /// - Parameter runtimePath: 已安装 runtime 可执行文件的路径。
    /// - Returns: 由旗标与 runtime 路径组成的参数数组。
    public func runtimeLaunchArguments(runtimePath: String) -> [String] {
        [runtimeArgumentFlag, runtimePath]
    }
}

/// 源码构建失败原因；可本地化展示给用户，并保留失败步骤与日志尾部。
public enum LibrarySourceBuildFailure: Error, Equatable, Sendable {
    /// 工具链检查时缺少指定可执行文件。
    case missingTool(String)
    /// 某阶段的子进程以非零退出码结束（或无法启动，此时 `exitCode` 为 -1），`output` 为合并输出。
    case commandFailed(stage: LibrarySourceBuildStage, exitCode: Int32, output: String)
    /// 某阶段结束后未找到预期产物文件（`path` 为相对路径）。
    case missingArtifact(stage: LibrarySourceBuildStage, path: String)

    /// 失败时保留的命令输出（供详情页日志区展示）。
    public var outputTail: String {
        switch self {
        case .commandFailed(_, _, let output): return String(output.suffix(4_000))
        case .missingTool, .missingArtifact: return ""
        }
    }
}

/// 某个源码构建资源的当前状态。
public enum LibrarySourceBuildPhase: Equatable, Sendable {
    /// 正在执行指定阶段。
    case running(LibrarySourceBuildStage)
    /// 已失败并保留失败详情（可重试）。
    case failed(LibrarySourceBuildFailure)
    /// 已成功安装，附带完成时间。
    case completed(Date)

    /// 是否处于构建中（`.running`）。
    public var isRunning: Bool {
        if case .running = self { return true }
        return false
    }

    /// 仅当处于构建中时返回当前阶段，其余状态为 nil。
    public var runningStage: LibrarySourceBuildStage? {
        if case .running(let stage) = self { return stage }
        return nil
    }

    /// 仅当失败时返回失败详情，其余状态为 nil。
    public var failure: LibrarySourceBuildFailure? {
        if case .failed(let failure) = self { return failure }
        return nil
    }
}

/// 构建并安装完成后，托管目录中的两个可执行文件。
public struct SourceBuildInstalledBinaries: Equatable, Sendable {
    /// 对应的资源 id。
    public let itemID: String
    /// 已安装的 ACP 适配器可执行文件绝对路径。
    public let adapterPath: String
    /// 已安装的 runtime 可执行文件绝对路径。
    public let runtimePath: String
    /// 启动适配器时应传入的参数（指向 runtime）。
    public let launchArguments: [String]

    /// 创建安装结果描述。
    public init(itemID: String, adapterPath: String, runtimePath: String, launchArguments: [String]) {
        self.itemID = itemID
        self.adapterPath = adapterPath
        self.runtimePath = runtimePath
        self.launchArguments = launchArguments
    }
}

/// 后台构建器协议：便于在 UI 测试中注入确定性的假构建结果。
public protocol LibrarySourceBuilding: Sendable {
    /// 执行完整构建安装流程，并在每个阶段开始前通过 `onPhase` 向主线程汇报进度。
    /// - Parameters:
    ///   - spec: 构建描述。
    ///   - onPhase: 主线程回调，按执行顺序收到 `.running(stage)`；失败时由调用方（Store）负责记录 `.failed`。
    /// - Returns: 安装后的两个可执行文件路径与启动参数。
    /// - Throws: `LibrarySourceBuildFailure`，或实现自定义的错误。
    func buildAndInstall(
        spec: LibrarySourceBuildSpec,
        onPhase: @escaping @MainActor @Sendable (LibrarySourceBuildPhase) async -> Void
    ) async throws -> SourceBuildInstalledBinaries
}

/// 单次子进程调用请求。
public struct SourceBuildCommandRequest: Equatable, Sendable {
    /// 可执行文件的绝对路径。
    public let executable: String
    /// 传给可执行文件的参数列表。
    public let arguments: [String]
    /// 子进程的工作目录。
    public let workingDirectory: URL
    /// 追加 / 覆盖到继承环境之上的环境变量（例如 `PATH`）。
    public let environment: [String: String]

    /// 创建子进程调用请求；`environment` 默认为空（仅继承当前进程环境）。
    public init(
        executable: String,
        arguments: [String],
        workingDirectory: URL,
        environment: [String: String] = [:]
    ) {
        self.executable = executable
        self.arguments = arguments
        self.workingDirectory = workingDirectory
        self.environment = environment
    }
}

/// 子进程执行结果，`output` 为合并 stdout/stderr 的尾部文本。
public struct SourceBuildCommandResult: Equatable, Sendable {
    /// 进程终止状态码。
    public let exitCode: Int32
    /// 子进程合并输出的尾部（内置 `ProcessSourceBuildCommandRunner` 截取最后 4000 个字符）。
    public let output: String

    /// 创建命令结果。
    public init(exitCode: Int32, output: String) {
        self.exitCode = exitCode
        self.output = output
    }
}

/// 可注入的命令执行器协议（测试中用确定性替身）。
public protocol SourceBuildCommandRunning: Sendable {
    /// 执行请求并在进程结束后返回退出码与输出尾部。
    /// - Throws: 启动失败等底层错误；非零退出码通过返回值表达，不抛错。
    func run(_ request: SourceBuildCommandRequest) async throws -> SourceBuildCommandResult
}

// MARK: - 本机 Agent 探测端口

/// 在本机文件系统里探测到的可执行文件。
public struct DetectedExecutable: Equatable, Sendable {
    /// 命中的可执行文件名（不含目录，可能带 `.exe` 等后缀）。
    public let name: String
    /// 解析后用于启动进程的绝对路径。
    public let path: String

    /// 创建探测结果，记录命中的文件名与绝对路径。
    public init(name: String, path: String) {
        self.name = name
        self.path = path
    }
}

/// 本机 ACP Agent 的安装判定状态。
public enum SystemAgentStatus: String, Equatable, Sendable {
    /// 找到 ACP 适配器，且其所需的配套 runtime 也已就绪（若需要）。
    case installed
    /// 只找到 Agent 的 CLI（例如 codex），缺少 ACP 适配器。
    case cliOnly
    /// 找到了适配器，但缺少它启动所需的配套 runtime（例如 ocr-acp 缺少 ocr CLI）。
    case incomplete
    /// 既没有适配器，也没有相关 CLI。
    case missing
}

/// ACP 资源的本机安装状态：优先检测能直接讲 ACP 的适配器可执行文件，其次附带相关 CLI。
public struct SystemAgentInstallation: Equatable, Sendable {
    /// 对应的条目 id，用于回查目录条目。
    public let itemID: String
    /// 按 `adapterNames` 顺序找到的首个 ACP 适配器可执行文件；`nil` 表示未找到。
    public let adapter: DetectedExecutable?
    /// 相关 CLI 可执行文件；仅在未找到适配器或 `requiresCLI` 为 `true` 时探测。
    public let cli: DetectedExecutable?
    /// 该资源接受的 ACP 适配器可执行文件名（按优先级顺序）。
    public let adapterNames: [String]
    /// 该资源附带的相关 CLI 可执行文件名（按优先级顺序）。
    public let cliNames: [String]
    /// 适配器启动时必须同时存在的配套 runtime（例如 ocr-acp 需要 --ocr-binary 指向 ocr CLI）。
    public let requiresCLI: Bool

    /// 创建某 ACP 资源的本机安装探测结果。
    public init(
        itemID: String,
        adapter: DetectedExecutable?,
        cli: DetectedExecutable?,
        adapterNames: [String],
        cliNames: [String],
        requiresCLI: Bool = false
    ) {
        self.itemID = itemID
        self.adapter = adapter
        self.cli = cli
        self.adapterNames = adapterNames
        self.cliNames = cliNames
        self.requiresCLI = requiresCLI
    }

    /// 是否具备完整可用安装：存在适配器，且无需配套 runtime 或 runtime 也已找到。
    public var isSystemInstalled: Bool { adapter != nil && (!requiresCLI || cli != nil) }
    /// 根据适配器与配套 CLI 的探测结果给出状态；判定顺序为 `installed` → `incomplete` → `cliOnly` → `missing`。
    public var status: SystemAgentStatus {
        if isSystemInstalled { return .installed }
        if adapter != nil { return .incomplete }
        if cli != nil { return .cliOnly }
        return .missing
    }
}

/// 本机探测所需的 ACP 条目描述（由 UI 层从目录条目映射而来）。
public struct SystemAgentCatalogEntry: Equatable, Sendable {
    /// 目录条目 id。
    public let itemID: String
    /// 候选 ACP 适配器可执行文件名（按优先级顺序）。
    public let adapterExecutables: [String]
    /// 候选相关 CLI 可执行文件名（按优先级顺序）。
    public let cliExecutables: [String]
    /// 是否必须同时存在配套 CLI 才能使用适配器。
    public let requiresCLI: Bool

    /// 创建探测条目描述。
    public init(
        itemID: String,
        adapterExecutables: [String],
        cliExecutables: [String],
        requiresCLI: Bool
    ) {
        self.itemID = itemID
        self.adapterExecutables = adapterExecutables
        self.cliExecutables = cliExecutables
        self.requiresCLI = requiresCLI
    }
}

/// 本机 Agent 安装探测端口。
public protocol SystemAgentDetecting: Sendable {
    /// 同步探测给定条目在指定搜索目录中的安装状态。
    func detect(catalog: [SystemAgentCatalogEntry], searchPaths: [String]) -> [String: SystemAgentInstallation]
    /// 在后台读取登录 shell PATH 并探测给定条目。
    func detectInSystem(catalog: [SystemAgentCatalogEntry]) async -> [String: SystemAgentInstallation]
}
