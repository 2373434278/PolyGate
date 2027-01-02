import CryptoKit
import Foundation
import PolyGateDomain

/// 插件清单规范化摘要：对 `JSONEncoder` 以 `.sortedKeys` 编码的字节做 SHA-256。
public enum PluginManifestDigest {
    /// 摘要算法生成的不可逆错误。
    public enum EncodingError: Error, LocalizedError, Sendable {
        /// 清单无法编码为 JSON。
        case encodingFailed(underlying: any Error)

        /// 面向用户的编码失败说明。
        public var errorDescription: String? {
            switch self {
            case .encodingFailed(let underlying):
                return "插件清单无法编码为 JSON：\(underlying.localizedDescription)"
            }
        }
    }

    /// 计算清单的规范 SHA-256 十六进制摘要。
    /// - Parameter manifest: 已校验插件清单。
    /// - Returns: 64 位小写十六进制字符串。
    /// - Throws: `EncodingError.encodingFailed`。
    public static func digest(of manifest: PluginManifest) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data: Data
        do {
            data = try encoder.encode(manifest)
        } catch {
            throw EncodingError.encodingFailed(underlying: error)
        }
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}
