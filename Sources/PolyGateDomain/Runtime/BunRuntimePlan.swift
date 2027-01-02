import Foundation

/// 托管 Bun 运行时支持的 macOS CPU 架构；`x64` 对应 Rosetta 进程与 Intel 机器。
public enum BunRuntimeArchitecture: String, Codable, Sendable, Equatable, Hashable, CaseIterable {
    /// Apple Silicon 原生架构。
    case arm64
    /// Intel/Rosetta x86_64 架构。
    case x64
}

/// 某个架构对应的 Bun 发布资产；URL、SHA-256 与字节数共同构成应用内信任锚。
public struct BunRuntimeAsset: Codable, Sendable, Equatable {
    /// 资产下载地址；必须为 `https://github.com/...`。
    public let url: URL
    /// 资产压缩包的 SHA-256（64 位小写十六进制）。
    public let sha256: String
    /// 资产压缩包字节数，用于下载上限与安装后一致性校验。
    public let byteSize: Int64

    /// 创建资产描述。
    /// - Parameters:
    ///   - url: 资产下载地址。
    ///   - sha256: 期望 SHA-256 小写十六进制摘要。
    ///   - byteSize: 期望压缩包字节数。
    public init(url: URL, sha256: String, byteSize: Int64) {
        self.url = url
        self.sha256 = sha256
        self.byteSize = byteSize
    }

    /// 下载地址是否位于允许的信任域（HTTPS + `github.com` + 官方 releases/download 路径，无用户信息、端口、查询或片段）。
    public var isTrustedSource: Bool {
        url.scheme?.lowercased() == "https"
            && url.host?.lowercased() == "github.com"
            && url.user == nil
            && url.password == nil
            && url.port == nil
            && url.query == nil
            && url.fragment == nil
            && url.path.hasPrefix("/oven-sh/bun/releases/download/")
    }

    /// 持久化解码使用的键；新增字段不进入必需键集合。
    private enum CodingKeys: String, CodingKey {
        case url
        case sha256
        case byteSize
    }

    /// 从持久化记录宽容解码；缺失字段使用不可信占位值，后续必须经信任锚校验拒绝。
    /// - Parameter decoder: 解码器。
    /// - Throws: 字段类型不匹配时抛出解码错误。
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        url = try container.decodeIfPresent(URL.self, forKey: .url)
            ?? URL(fileURLWithPath: "/invalid-persisted-bun-runtime-asset")
        sha256 = try container.decodeIfPresent(String.self, forKey: .sha256) ?? ""
        if let decodedByteSize = try container.decodeIfPresent(Int64.self, forKey: .byteSize),
           decodedByteSize > 0,
           decodedByteSize <= Int64.max / 4 {
            byteSize = decodedByteSize
        } else {
            byteSize = 0
        }
    }
}

/// 托管 Bun 运行时的固定安装计划；随应用发布固定，避免远端索引任意指定二进制下载源。
public struct BunRuntimePlan: Codable, Sendable, Equatable {
    /// 托管 Bun 版本号（语义化版本字符串）。
    public let version: String
    /// Apple Silicon 资产。
    public let arm64: BunRuntimeAsset
    /// Intel/Rosetta 资产。
    public let x64: BunRuntimeAsset

    /// 创建固定安装计划。
    /// - Parameters:
    ///   - version: Bun 版本号。
    ///   - arm64: arm64 资产描述。
    ///   - x64: x64 资产描述。
    public init(version: String, arm64: BunRuntimeAsset, x64: BunRuntimeAsset) {
        self.version = version
        self.arm64 = arm64
        self.x64 = x64
    }

    /// 持久化解码使用的键；新增字段不进入必需键集合。
    private enum CodingKeys: String, CodingKey {
        case version
        case arm64
        case x64
    }

    /// 从持久化记录宽容解码；缺失字段使用不可信占位计划，后续必须经信任锚校验拒绝。
    /// - Parameter decoder: 解码器。
    /// - Throws: 字段类型不匹配时抛出解码错误。
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let placeholder = BunRuntimeAsset(
            url: URL(fileURLWithPath: "/invalid-persisted-bun-runtime-plan"),
            sha256: "",
            byteSize: 0
        )
        version = try container.decodeIfPresent(String.self, forKey: .version) ?? ""
        arm64 = try container.decodeIfPresent(BunRuntimeAsset.self, forKey: .arm64) ?? placeholder
        x64 = try container.decodeIfPresent(BunRuntimeAsset.self, forKey: .x64) ?? placeholder
    }

    /// 按当前架构选择资产；`BunRuntimeArchitecture` 为封闭枚举，任何架构都有对应资产。
    /// - Parameter architecture: 当前进程架构。
    /// - Returns: 对应架构的 trust-anchor 资产。
    public func asset(for architecture: BunRuntimeArchitecture) -> BunRuntimeAsset {
        switch architecture {
        case .arm64: return arm64
        case .x64: return x64
        }
    }

    /// 当前应用内置的固定计划（Bun 1.5.0 官方 macOS 发布资产）。
    public static let current = BunRuntimePlan(
        version: "1.5.0",
        arm64: BunRuntimeAsset(
            url: Self.makeURL(
                "https://github.com/oven-sh/bun/releases/download/bun-v1.5.0/bun-darwin-aarch64.zip"
            ),
            sha256: "f194c2c97c18cf3b1e55b5be86bcc6f31d8fb614e196da266986df44027e6e67",
            byteSize: 67_869_248
        ),
        x64: BunRuntimeAsset(
            url: Self.makeURL(
                "https://github.com/oven-sh/bun/releases/download/bun-v1.5.0/bun-darwin-x64.zip"
            ),
            sha256: "02fc11bf84ae4fc0ff8b63e744f4e25599a277109e144f65b0e2f491bc9e29d5",
            byteSize: 72_715_881
        )
    )

    /// 构造固定资产 URL；字面量在编译期已知合法，失败时返回不可信占位 URL（下载前置校验会失败关闭）。
    private static func makeURL(_ string: String) -> URL {
        guard let url = URL(string: string) else {
            return URL(fileURLWithPath: "/invalid-bun-runtime-plan-url")
        }
        return url
    }
}
