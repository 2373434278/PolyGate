import Foundation

/// 配置与 Agent 仓库读写失败的分类错误。
public enum ConfigStoreError: Error, Equatable, Sendable, LocalizedError {
    /// 文件存在但 JSON 无法解析或字段校验失败；文件不会被自动覆盖，需调用恢复流程。
    case corrupt(file: String, reason: String)
    /// 文件或目录的读取、写入、备份或权限设置失败。
    case io(file: String, reason: String)
    /// 待保存的配置未通过校验。
    case invalidConfig(reason: String)

    /// 面向用户的中文错误描述，包含相关文件名与底层原因。
    public var errorDescription: String? {
        switch self {
        case .corrupt(let file, let reason):
            return "\(file) 无法解析：\(reason)"
        case .io(let file, let reason):
            return "\(file) 读写失败：\(reason)"
        case .invalidConfig(let reason):
            return "配置无效：\(reason)"
        }
    }

    /// 是否为文件内容损坏（可触发备份重建流程）。
    public var isCorrupt: Bool {
        if case .corrupt = self { return true }
        return false
    }

    /// 出错涉及的配置文件名或路径标签；`invalidConfig` 无关联文件，返回 nil。
    public var fileName: String? {
        switch self {
        case .corrupt(let file, _), .io(let file, _):
            return file
        case .invalidConfig:
            return nil
        }
    }
}
