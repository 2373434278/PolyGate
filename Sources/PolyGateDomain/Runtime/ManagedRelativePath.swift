import Foundation

/// 托管运行时与插件元数据中使用的相对路径校验（纯函数）。
///
/// 规则：必须是非空相对路径，禁止 NUL/反斜杠/绝对路径、空组件、`.` 与 `..` 组件，
/// 长度不超过 `maxLength`。调用方仍应对解析后的真实路径做根目录包含校验。
public enum ManagedRelativePath {
    /// 相对路径最大长度（UTF-8 字节数）。
    public static let maxLength = 1024

    /// 判断给定路径是否是可安全拼接到受管根目录下的相对路径。
    /// - Parameter path: 待校验的相对路径字符串。
    /// - Returns: 安全返回 `true`；绝对路径、穿越路径或包含非法字符返回 `false`。
    public static func isSafe(_ path: String) -> Bool {
        guard !path.isEmpty, path.utf8.count <= maxLength else { return false }
        guard !path.hasPrefix("/"), !path.contains("\\"), !path.contains("\0") else { return false }
        let components = path.split(separator: "/", omittingEmptySubsequences: false)
        guard !components.isEmpty else { return false }
        for component in components {
            if component.isEmpty || component == "." || component == ".." {
                return false
            }
        }
        return true
    }
}
