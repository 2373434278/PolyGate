import Foundation

/// 插件市场索引（schema v1）；可来自内置清单或远端已验签 payload。
public struct PluginCatalogIndex: Codable, Sendable, Equatable {
    /// 索引 schema 版本；当前仅支持 1。
    public let schemaVersion: Int
    /// 生成时间（ISO-8601 UTC 字符串，例如 `2027-01-01T00:00:00Z`）。
    public let generatedAt: String
    /// 插件清单列表。
    public let plugins: [PluginManifest]

    /// 创建市场索引。
    public init(schemaVersion: Int = 1, generatedAt: String, plugins: [PluginManifest]) {
        self.schemaVersion = schemaVersion
        self.generatedAt = generatedAt
        self.plugins = plugins
    }
}

/// 远端索引签名信封：`keyID` 选择内置公钥，`payloadBase64` 为索引 JSON 的 UTF-8 字节，
/// `signatureBase64` 为对 payload 原始字节的 Ed25519 签名。
public struct SignedPluginIndex: Codable, Sendable, Equatable {
    /// 签名密钥标识，对应应用内置公钥表。
    public let keyID: String
    /// 索引 payload 字节的 Base64 编码。
    public let payloadBase64: String
    /// payload 原始字节的 Ed25519 签名 Base64 编码。
    public let signatureBase64: String

    /// 创建签名信封。
    public init(keyID: String, payloadBase64: String, signatureBase64: String) {
        self.keyID = keyID
        self.payloadBase64 = payloadBase64
        self.signatureBase64 = signatureBase64
    }
}
