import Foundation

/// 插件清单纯校验：只做语法与安全规则检查，不触碰文件系统或网络。
public enum PluginManifestValidator {
    /// 当前支持的清单 schema 版本。
    public static let supportedSchemaVersion = 1
    /// 插件 id 最大长度。
    public static let maxIDLength = 64
    /// npm 包名最大长度。
    public static let maxPackageNameLength = 214
    /// 插件名称/摘要最大长度。
    public static let maxTextLength = 500
    /// 单个作者项最大长度。
    public static let maxAuthorLength = 100
    /// 作者列表最大项数。
    public static let maxAuthorCount = 16
    /// 单个插件标签最大长度。
    public static let maxTagLength = 40
    /// 标签列表最大项数。
    public static let maxTagCount = 32
    /// 插件许可证标识最大长度。
    public static let maxLicenseLength = 100
    /// 插件入口参数最大项数。
    public static let maxArgumentCount = 64

    /// 校验单个插件清单；任何规则不满足都以 `PLUGIN_INVALID_MANIFEST` 抛出。
    /// - Parameter manifest: 待校验清单。
    /// - Throws: `PluginManagementError(.pluginInvalidManifest, ...)`。
    public static func validate(_ manifest: PluginManifest) throws {
        guard manifest.schemaVersion == supportedSchemaVersion else {
            throw invalid("不支持的清单 schemaVersion：\(manifest.schemaVersion)")
        }
        guard isValidID(manifest.id) else {
            throw invalid("非法插件 id：\(manifest.id)")
        }
        guard isValidText(manifest.name, maxLength: maxTextLength) else {
            throw invalid("插件名称必须非空、不超过 \(maxTextLength) 字符且不含控制字符")
        }
        guard isValidText(manifest.summary, maxLength: maxTextLength) else {
            throw invalid("插件摘要必须非空、不超过 \(maxTextLength) 字符且不含控制字符")
        }
        guard !manifest.authors.isEmpty,
              manifest.authors.count <= maxAuthorCount,
              manifest.authors.allSatisfy({ isValidText($0, maxLength: maxAuthorLength) }) else {
            throw invalid("插件作者列表必须非空、不超过 \(maxAuthorCount) 项且每项非空、不超过 \(maxAuthorLength) 字符且不含控制字符")
        }
        guard manifest.tags.count <= maxTagCount,
              manifest.tags.allSatisfy({ isValidText($0, maxLength: maxTagLength) }) else {
            throw invalid("插件标签必须不超过 \(maxTagCount) 个且每个标签非空、不超过 \(maxTagLength) 字符且不含控制字符")
        }
        guard isValidText(manifest.license, maxLength: maxLicenseLength) else {
            throw invalid("插件许可证必须非空、不超过 \(maxLicenseLength) 字符且不含控制字符")
        }
        if let icon = manifest.icon {
            guard !icon.isEmpty, icon.count <= 100, !icon.contains("\0"), !icon.contains("/") else {
                throw invalid("插件图标 id 非法")
            }
        }
        try validateOptionalURL(manifest.homepage, field: "homepage")
        try validateOptionalURL(manifest.repo, field: "repo")
        guard manifest.distribution.kind == .npm else {
            throw invalid("仅支持 npm 分发")
        }
        guard isValidNPMPackageName(manifest.distribution.package) else {
            throw invalid("非法 npm 包名：\(manifest.distribution.package)")
        }
        // 必须可往返：丢弃构建元数据的版本会在安装后与 npm 归一化版本不一致，导致完整性校验必然失败。
        guard let version = SemVer(manifest.distribution.version),
              version.description == manifest.distribution.version else {
            throw invalid("插件版本必须是可精确还原的语义化版本：\(manifest.distribution.version)")
        }
        guard ManagedRelativePath.isSafe(manifest.entry) else {
            throw invalid("插件入口路径必须为安全的相对路径：\(manifest.entry)")
        }
        guard manifest.args.count <= maxArgumentCount,
              manifest.args.allSatisfy({ $0.count <= maxTextLength && !$0.contains("\0") }) else {
            throw invalid("插件参数不能超过 \(maxArgumentCount) 项、每项不超过 \(maxTextLength) 字符且不能包含 NUL 字符")
        }
        do {
            _ = try VersionConstraint(manifest.runtimeRequirement)
        } catch {
            throw invalid("非法运行时版本约束：\(manifest.runtimeRequirement)")
        }
    }

    /// 判断插件 id 是否合法：小写字母/数字/点/连字符，禁止连续分隔符、首尾分隔符与路径分隔符。
    /// - Parameter id: 待检查 id。
    public static func isValidID(_ id: String) -> Bool {
        guard !id.isEmpty, id.count <= maxIDLength else { return false }
        let scalars = Array(id.unicodeScalars)
        var previousWasSeparator = true
        for scalar in scalars {
            let isLower = scalar.value >= 97 && scalar.value <= 122
            let isDigit = scalar.value >= 48 && scalar.value <= 57
            let isSeparator = scalar.value == 45 || scalar.value == 46
            if isSeparator {
                if previousWasSeparator { return false }
                previousWasSeparator = true
                continue
            }
            guard isLower || isDigit else { return false }
            previousWasSeparator = false
        }
        return !previousWasSeparator
    }

    /// 判断 npm 包名是否合法（小写非 scoped 或 `@scope/name`，禁止 URL、路径与空白）。
    /// - Parameter package: 待检查包名。
    public static func isValidNPMPackageName(_ package: String) -> Bool {
        guard !package.isEmpty, package.utf8.count <= maxPackageNameLength else { return false }
        if package.hasPrefix("@") {
            let parts = package.split(separator: "/", omittingEmptySubsequences: false)
            guard parts.count == 2 else { return false }
            let scope = String(parts[0].dropFirst())
            let name = String(parts[1])
            return isValidNPMPackageSegment(scope) && isValidNPMPackageSegment(name)
        }
        return isValidNPMPackageSegment(package)
    }

    /// 校验 npm 包名的一段：小写字母/数字开头，仅包含小写字母、数字、`-`、`_`、`.`，且不含 `..`。
    private static func isValidNPMPackageSegment(_ segment: String) -> Bool {
        guard !segment.isEmpty, segment.count <= maxPackageNameLength else { return false }
        // 必须以小写字母或数字开头：拒绝 `.`/`_`/`-` 开头，避免包名被当作 `bun add` 旗标。
        guard let first = segment.unicodeScalars.first else { return false }
        let startsAlphanumeric = (first.value >= 97 && first.value <= 122) || (first.value >= 48 && first.value <= 57)
        guard startsAlphanumeric, !segment.contains("..") else { return false }
        for scalar in segment.unicodeScalars {
            let isLower = scalar.value >= 97 && scalar.value <= 122
            let isDigit = scalar.value >= 48 && scalar.value <= 57
            let isPunct = scalar.value == 45 || scalar.value == 95 || scalar.value == 46
            guard isLower || isDigit || isPunct else { return false }
        }
        return true
    }

    /// 校验可选 URL 必须为不带嵌入凭据的 HTTPS 且带主机名。
    private static func validateOptionalURL(_ url: URL?, field: String) throws {
        guard let url else { return }
        guard url.scheme?.lowercased() == "https",
              let host = url.host, !host.isEmpty,
              url.user == nil, url.password == nil else {
            throw invalid("插件 \(field) 必须为不带凭据的 HTTPS URL")
        }
    }

    /// 判断文本字段是否合法：去除首尾空白后非空、不超过上限，且不含 C0/C1/DEL 控制字符。
    private static func isValidText(_ text: String, maxLength: Int) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= maxLength else { return false }
        return !text.unicodeScalars.contains { scalar in
            scalar.value < 0x20 || scalar.value == 0x7F || (0x80...0x9F).contains(scalar.value)
        }
    }

    /// 构造统一的管理错误。
    private static func invalid(_ message: String) -> PluginManagementError {
        PluginManagementError(code: .pluginInvalidManifest, message: message)
    }
}
