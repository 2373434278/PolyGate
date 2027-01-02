import Foundation

/// 校验 `bun.lock` 中根工作空间的精确依赖声明。
///
/// Bun 的文本锁文件使用 JSONC 语法（允许注释与尾逗号）；这里先在字符串之外剔除注释与
/// 尾逗号，再解析 JSON，只接受根工作空间 `workspaces[""].dependencies[package] == version`，
/// 避免把 `packages` 下的传递依赖误判为根依赖。
enum BunLockfileValidator {
    /// 判断锁文件是否把指定包精确固定到根工作空间。
    /// - Parameters:
    ///   - lockfileText: `bun.lock` 全文。
    ///   - package: npm 包名。
    ///   - version: 期望的精确版本。
    /// - Returns: 根工作空间存在该包且版本字符串完全相等时为 `true`。
    /// - Throws: 锁文件不是可解析的 JSON 对象时抛出解码错误。
    static func containsExactRootDependency(
        lockfileText: String,
        package: String,
        version: String
    ) throws -> Bool {
        let sanitized = try sanitizeJSONC(lockfileText)
        let object = try JSONSerialization.jsonObject(with: Data(sanitized.utf8))
        guard let root = object as? [String: Any],
              let workspaces = root["workspaces"] as? [String: Any],
              let rootWorkspace = workspaces[""] as? [String: Any],
              let dependencies = rootWorkspace["dependencies"] as? [String: Any],
              let lockedVersion = dependencies[package] as? String else {
            return false
        }
        return lockedVersion == version
    }

    /// 单次 UTF-8 字节扫描剔除字符串之外的注释与尾逗号。
    ///
    /// 避免为 16 MiB 锁文件构造 `Character` 数组（每个元素远大于 1 字节），
    /// 且只在字符串外处理 ASCII 语法字符，不破坏 UTF-8 多字节序列。
    /// - Parameter text: 锁文件全文。
    /// - Returns: 可交给 `JSONSerialization` 的 JSON 文本。
    private static func sanitizeJSONC(_ text: String) throws -> String {
        let bytes = Array(text.utf8)
        var output = [UInt8]()
        output.reserveCapacity(bytes.count)
        var index = 0
        var inString = false
        var escaped = false
        while index < bytes.count {
            let byte = bytes[index]
            if inString {
                output.append(byte)
                if escaped {
                    escaped = false
                } else if byte == 0x5C {
                    escaped = true
                } else if byte == 0x22 {
                    inString = false
                }
                index += 1
                continue
            }
            if byte == 0x22 {
                inString = true
                output.append(byte)
                index += 1
                continue
            }
            if byte == 0x2F, index + 1 < bytes.count {
                let next = bytes[index + 1]
                if next == 0x2F {
                    index += 2
                    while index < bytes.count, bytes[index] != 0x0A, bytes[index] != 0x0D {
                        index += 1
                    }
                    continue
                }
                if next == 0x2A {
                    guard let afterComment = skipBlockComment(in: bytes, from: index) else {
                        throw DecodingError.dataCorrupted(DecodingError.Context(
                            codingPath: [],
                            debugDescription: "bun.lock 中存在未闭合的块注释"
                        ))
                    }
                    index = afterComment
                    continue
                }
            }
            if byte == 0x2C {
                if let next = nextSignificantByte(in: bytes, from: index + 1),
                   next == 0x7D || next == 0x5D {
                    index += 1
                    continue
                }
            }
            output.append(byte)
            index += 1
        }
        return String(decoding: output, as: UTF8.self)
    }

    /// 从 `/*` 起始位置跳到块注释之后；未闭合时返回 `nil`。
    private static func skipBlockComment(in bytes: [UInt8], from start: Int) -> Int? {
        var index = start + 2
        while index + 1 < bytes.count {
            if bytes[index] == 0x2A && bytes[index + 1] == 0x2F {
                return index + 2
            }
            index += 1
        }
        return nil
    }

    /// 查找后续首个非空白、非注释字节，用于判断尾逗号是否紧邻闭合括号。
    private static func nextSignificantByte(in bytes: [UInt8], from start: Int) -> UInt8? {
        var index = start
        while index < bytes.count {
            let byte = bytes[index]
            if isJSONWhitespace(byte) {
                index += 1
                continue
            }
            if byte == 0x2F, index + 1 < bytes.count {
                let next = bytes[index + 1]
                if next == 0x2F {
                    index += 2
                    while index < bytes.count, bytes[index] != 0x0A, bytes[index] != 0x0D {
                        index += 1
                    }
                    continue
                }
                if next == 0x2A {
                    guard let afterComment = skipBlockComment(in: bytes, from: index) else {
                        return nil
                    }
                    index = afterComment
                    continue
                }
            }
            return byte
        }
        return nil
    }

    /// JSON 允许的空白字节。
    private static func isJSONWhitespace(_ byte: UInt8) -> Bool {
        byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D
    }
}
