import Foundation

// MARK: - 展示辅助

extension LibraryItem {
    /// 详情页署名（`作者 · 作者 · 来源`，对应原型 byline）。
    public var author: String {
        var parts = authors
        if let publisher, !publisher.isEmpty, !parts.contains(publisher) {
            parts.append(publisher)
        }
        if !source.isEmpty { parts.append(source) }
        return parts.joined(separator: " · ")
    }

    /// 卡片副标题：文档显示发布方；多位作者显示「首位 等 N 家」。
    public var cardAuthor: String {
        if kind == .doc {
            let resolvedPublisher = publisher.flatMap { $0.isEmpty ? nil : $0 }
            return resolvedPublisher ?? authors.first ?? PGI18n.t("官方文档")
        }
        guard let first = authors.first else { return "" }
        if authors.count > 1 {
            return PGI18n.pick("\(first) 等 \(authors.count) 家", "\(first) +\(authors.count - 1)")
        }
        return first
    }

    /// 条目主链接（用于复制 / 打开）。
    public var link: String? {
        if let url, !url.isEmpty { return url }
        if let repo, !repo.isEmpty { return repo }
        if let website, !website.isEmpty { return website }
        switch kind {
        case .acp: return "https://agentclientprotocol.com/get-started/registry"
        case .mcp: return "https://registry.modelcontextprotocol.io/"
        case .doc: return nil
        }
    }

    /// 详情页代码井文本（ACP：安装提示注释 + 安装命令；MCP：接入配置 JSON；文档无代码井）。
    /// ACP 缺少安装命令或 MCP 缺少配置时返回空字符串，调用方据此隐藏代码井。
    public var codeText: String {
        switch kind {
        case .doc:
            return ""
        case .acp:
            guard let command = installCommand, !command.isEmpty else { return "" }
            if installHint.isEmpty { return command }
            return "# \(PGI18n.t(installHint))\n\(command)"
        case .mcp:
            return mcpConfigJSON ?? ""
        }
    }

    /// 详情页代码井标题；无代码内容时返回空字符串。
    public var codeTitle: String {
        guard !codeText.isEmpty else { return "" }
        switch kind {
        case .acp: return PGI18n.t("安装命令")
        case .mcp: return PGI18n.t("MCP 接入配置")
        case .doc: return ""
        }
    }

    /// 详情页事实（对应原型 `factsFor`）。
    public var facts: [LibraryFact] {
        switch kind {
        case .doc:
            return [
                LibraryFact(label: PGI18n.t("类型"), value: PGI18n.t("官方文档")),
                LibraryFact(
                    label: PGI18n.t("发布方"),
                    value: publisher.flatMap { $0.isEmpty ? nil : $0 } ?? authors.first ?? PGI18n.t("官方文档")
                ),
                LibraryFact(
                    label: PGI18n.t("话题"),
                    value: tags.map { PGI18n.t($0) }.joined(separator: " · ")
                )
            ]
        case .acp:
            return [
                LibraryFact(label: PGI18n.t("版本"), value: "v\(version)"),
                LibraryFact(label: PGI18n.t("许可"), value: licenseFact),
                LibraryFact(label: PGI18n.t("分发"), value: distLabel),
                LibraryFact(
                    label: PGI18n.t("维护方"),
                    value: authors.joined(separator: PGI18n.pick("、", ", "))
                )
            ]
        case .mcp:
            return [
                LibraryFact(label: PGI18n.t("版本"), value: "v\(version)"),
                LibraryFact(label: PGI18n.t("传输"), value: transportLabel),
                LibraryFact(label: PGI18n.t("接入方式"), value: installLabel),
                LibraryFact(label: PGI18n.t("认证"), value: authLabel)
            ]
        }
    }

    /// 详情页「来源与链接」（文档类为空，对应原型 `renderLinks`）；按 URL 去重并保持展示顺序。
    public var links: [LibraryLink] {
        guard kind != .doc else { return [] }
        var result: [LibraryLink] = []
        var seenURLs: Set<String> = []
        func append(_ link: LibraryLink) {
            guard seenURLs.insert(link.url).inserted else { return }
            result.append(link)
        }
        if kind == .acp {
            if sourceBuildSpec == nil {
                append(LibraryLink(
                    label: "ACP Registry",
                    subtitle: "agentclientprotocol.com/get-started/registry",
                    url: "https://agentclientprotocol.com/get-started/registry"
                ))
            }
            if let repo, !repo.isEmpty {
                append(LibraryLink(label: PGI18n.t("上游仓库"), subtitle: LibraryCatalog.stripProto(repo), url: repo))
            }
            if let website, !website.isEmpty {
                append(LibraryLink(
                    label: websiteLabel ?? PGI18n.t("官方网站"),
                    subtitle: LibraryCatalog.stripProto(website),
                    url: website
                ))
            }
        } else {
            append(LibraryLink(
                label: "MCP Registry",
                subtitle: "registry.modelcontextprotocol.io",
                url: "https://registry.modelcontextprotocol.io/"
            ))
            if let repo, !repo.isEmpty {
                append(LibraryLink(label: PGI18n.t("上游仓库"), subtitle: LibraryCatalog.stripProto(repo), url: repo))
            }
        }
        return result
    }
}
