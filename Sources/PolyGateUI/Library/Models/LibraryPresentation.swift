import Foundation
import PolyGateCore

extension LibrarySourceBuildStage {
    /// 阶段展示标题，例如 `clone` → 「拉取源码」；随界面语言实时取值。
    public var title: String {
        PGI18n.t(titleKey)
    }
}

extension LibrarySourceBuildFailure: LocalizedError {
    /// 面向用户的中文失败说明；包含退出码或缺失产物路径等可操作信息。
    public var message: String {
        switch self {
        case .missingTool(let tool):
            switch tool {
            case "go":
                return PGI18n.pick(
                    "缺少构建工具 go；请先安装 Go 1.26+，并确保 go 在登录 shell PATH 中可用。",
                    "Missing build tool go. Install Go 1.26+ and make sure it is available on the login shell PATH."
                )
            case "make":
                return PGI18n.pick(
                    "缺少构建工具 make；请先安装 Xcode Command Line Tools。",
                    "Missing build tool make. Install Xcode Command Line Tools first."
                )
            case "curl", "tar":
                return PGI18n.pick(
                    "缺少构建工具 \(tool)；请确认 macOS 系统自带工具可用（通常位于 /usr/bin）。",
                    "Missing build tool \(tool). Make sure the macOS system tool is available (usually in /usr/bin)."
                )
            default:
                return PGI18n.pick(
                    "缺少构建工具 \(tool)；请安装它并确保其位于登录 shell PATH 中。",
                    "Missing build tool \(tool). Install it and make sure it is on the login shell PATH."
                )
            }
        case .commandFailed(let stage, let exitCode, _):
            if exitCode < 0 {
                return PGI18n.pick(
                    "\(stage.title)失败：无法启动所需命令",
                    "\(stage.title) failed: could not start the required command"
                )
            }
            return PGI18n.pick(
                "\(stage.title)失败（退出码 \(exitCode)）",
                "\(stage.title) failed (exit \(exitCode))"
            )
        case .missingArtifact(let stage, let path):
            return PGI18n.pick(
                "\(stage.title)未生成预期产物 \(path)",
                "\(stage.title) did not produce expected artifact \(path)"
            )
        }
    }

    public var errorDescription: String? { message }
}

extension LibraryItem {
    /// 联网版本同步所需的最小字段描述（不含任何展示文案与运行时配置）。
    public var libraryOnlineItem: LibraryOnlineItem {
        LibraryOnlineItem(
            id: id,
            installCommand: installCommand,
            agentCommand: agentCommand,
            mcpConfigJSON: mcpConfigJSON,
            note: note
        )
    }

    /// 本机可执行文件探测所需的目录描述。
    public var systemAgentCatalogEntry: SystemAgentCatalogEntry {
        SystemAgentCatalogEntry(
            itemID: id,
            adapterExecutables: systemAdapterExecutables,
            cliExecutables: systemCLIExecutables,
            requiresCLI: sourceBuildSpec != nil && !systemCLIExecutables.isEmpty
        )
    }
}
