import CoreFoundation
import Foundation

/// JSON-RPC id（仅整数或字符串）。
enum JSONRPCID: Hashable, Sendable {
    /// 整数型 JSON-RPC id；PolyGate 发出的请求始终使用整数 id。
    case int(Int)
    /// 字符串型 JSON-RPC id，用于解析对端可能使用的非整数 id。
    case string(String)

    /// 转换为可直接放入 `JSONSerialization` 字典的原始值。
    var rawValue: Any {
        switch self {
        case .int(let value): return value
        case .string(let value): return value
        }
    }

    /// 稳定且不冲突的字符串表示，用于本地权限请求 id 拼接；整数与同形字符串编码不同。
    var stringValue: String {
        switch self {
        case .int(let value): return "i:\(value)"
        case .string(let value): return "s:\(value)"
        }
    }

    /// 从 `JSONSerialization` 解析出的值还原 id；拒绝布尔值（`NSNumber` 子类）与其他类型。
    /// - Parameter value: JSON 中的 `id` 字段原始值。
    /// - Returns: 合法整数或字符串 id；缺失、`NSNull` 或类型不合法时返回 `nil`。
    static func parse(_ value: Any?) -> JSONRPCID? {
        if let string = value as? String {
            return .string(string)
        }
        if let number = value as? NSNumber {
            if CFGetTypeID(number) == CFBooleanGetTypeID() { return nil }
            // 拒绝浮点（含 1.0、1e30 与超出 Int 范围的数字），避免静默截断为不同 id。
            let encoding = String(cString: number.objCType)
            if encoding == "f" || encoding == "d" || encoding == "D" { return nil }
            guard let intValue = Int(number.stringValue) else { return nil }
            return .int(intValue)
        }
        return nil
    }
}
