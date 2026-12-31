import Foundation
import PolyGateCore

// MARK: - 搜索

extension LibraryItem {
    /// 与原型 `searchText` 一致的可搜索文本（已小写）。
    public var searchText: String {
        let parts: [String] = [
            id, name, authors.joined(separator: " "), publisher ?? "", summary,
            tags.joined(separator: " "), source, version, licenseLabel, licenseFact,
            distLabel, transportLabel, installLabel, authLabel, repo ?? "",
            website ?? "", url ?? "", kind.searchWords
        ]
        return parts.joined(separator: " ").lowercased()
    }

    /// 全部 token 都命中才算匹配（AND 语义，对应原型 `filterResources`）；token 在此统一转小写后比较。
    public func matches(tokens: [String]) -> Bool {
        let normalized = tokens.map { $0.lowercased() }.filter { !$0.isEmpty }
        guard !normalized.isEmpty else { return true }
        let hay = searchText
        for token in normalized where !hay.contains(token) {
            return false
        }
        return true
    }
}

// MARK: - 本机安装探测

extension LibraryItem {
    /// 该 ACP 资源对应的 ACP 适配器可执行文件名。
    /// 只有这些文件在登录 shell PATH / 应用托管目录中可执行时，才视为「系统已安装」。
    public var systemAdapterExecutables: [String] {
        guard kind == .acp else { return [] }
        switch id {
        case "acp-claude": return ["claude-agent-acp"]
        case "acp-codex": return ["codex-acp"]
        case "acp-cursor": return ["cursor-agent"]
        case "acp-gemini": return ["gemini"]
        case "acp-opencode": return ["opencode"]
        case "acp-goose": return ["goose"]
        case "acp-cline": return ["cline"]
        case "acp-amp": return ["amp-acp"]
        case "acp-qwen": return ["qwen"]
        case "acp-opencodereview": return ["ocr-acp"]
        default: return []
        }
    }

    /// 相关但并非 ACP 适配器的 CLI（例如 Claude Code / Codex CLI），用于区分「仅装了 CLI」。
    public var systemCLIExecutables: [String] {
        guard kind == .acp else { return [] }
        switch id {
        case "acp-claude": return ["claude"]
        case "acp-codex": return ["codex"]
        case "acp-opencodereview": return ["ocr"]
        default: return []
        }
    }

    /// 直接用检测到的适配器可执行文件拉起时需要的参数。
    public var systemLaunchArguments: [String] {
        switch id {
        case "acp-gemini": return ["--acp"]
        case "acp-opencode": return ["acp"]
        case "acp-cline": return ["--acp"]
        case "acp-qwen": return ["--acp"]
        default: return agentArgs
        }
    }

    /// 重启已登记 Agent 时使用的启动参数（需要外部 runtime 的源码构建项会注入绝对路径）。
    public func runtimeLaunchArguments(runtimePath: String) -> [String] {
        if let spec = sourceBuildSpec {
            return spec.runtimeLaunchArguments(runtimePath: runtimePath)
        }
        return systemLaunchArguments
    }

    /// 需要本地源码构建的资源描述；目前仅 OpenCodeReview ACP 适配器使用。
    ///
    /// 非空 `version` 时归档地址固定到对应 GitHub 发布标签（`refs/tags/v<version>`），解压目录为 `open-code-review-<version>`，同时把 `VERSION=v<version>` 传给构建；版本为空时才回退到 `main` 分支。`version` 由目录（及在线同步结果）提供，因此标签选择随条目版本更新。归档校验和验证依赖构建器侧支持，未在此处伪造约束。返回的步骤通过 `make` 构建 runtime 与适配器，实际下载与命令执行由调用方（`LibraryStore` / `SourceBuildInstaller`）负责。
    public var sourceBuildSpec: LibrarySourceBuildSpec? {
        guard id == "acp-opencodereview" else { return nil }
        let trimmedVersion = version.trimmingCharacters(in: .whitespacesAndNewlines)
        var runtimeMakeArguments = ["build"]
        let archiveRef: String
        let sourceDirectoryName: String
        if trimmedVersion.isEmpty {
            archiveRef = "refs/heads/main"
            sourceDirectoryName = "open-code-review-main"
        } else {
            runtimeMakeArguments.append("VERSION=v\(trimmedVersion)")
            archiveRef = "refs/tags/v\(trimmedVersion)"
            sourceDirectoryName = "open-code-review-\(trimmedVersion)"
        }
        runtimeMakeArguments.append("GIT_COMMIT=PolyGate")
        return LibrarySourceBuildSpec(
            itemID: id,
            archiveURL: "https://codeload.github.com/alibaba/open-code-review/tar.gz/\(archiveRef)",
            sourceDirectoryName: sourceDirectoryName,
            repositoryURL: "https://github.com/alibaba/open-code-review/tree/main/acp",
            version: trimmedVersion,
            buildSteps: [
                LibrarySourceBuildStep(
                    stage: .buildingRuntime,
                    makeArguments: runtimeMakeArguments,
                    artifactRelativePath: "dist/opencodereview"
                ),
                LibrarySourceBuildStep(
                    stage: .buildingAdapter,
                    makeArguments: ["-C", "acp", "build"],
                    artifactRelativePath: "dist/ocr-acp"
                )
            ],
            adapterRelativePath: "dist/ocr-acp",
            adapterExecutableName: "ocr-acp",
            runtimeRelativePath: "dist/opencodereview",
            runtimeExecutableName: "ocr",
            runtimeArgumentFlag: "--ocr-binary"
        )
    }
}
