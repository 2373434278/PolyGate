import Foundation

/// 应用发布版本号（`major.minor.patch`），用于判断 GitHub 最新正式版是否比当前版本更新。
///
/// 只接受恰好三段十进制数字，可选单个 `v`/`V` 前缀；拒绝预发布后缀、缺段与非数字。
/// 比较按三段整数依次进行，`description` 固定输出不带前缀的 `major.minor.patch`。
public struct AppVersion: Sendable, Hashable, Comparable, CustomStringConvertible {
    /// 应用与 MCP/ACP 协议对外声明的版本字符串。
    ///
    /// 打包后的 `PolyGate.app` 优先读取主 bundle 的 `CFBundleShortVersionString`，
    /// 使打包脚本 `--version` 覆盖的版本同时作用于 MCP Server、MCP 探测客户端与 ACP `clientInfo`；
    /// 非应用 bundle 环境（源码运行、单元测试）回退到编译期默认版本，发布时由测试保证与
    /// `Support/Info.plist` 的 `CFBundleShortVersionString` 同步。
    public static var currentVersionString: String {
        let bundle = Bundle.main
        let plistVersion = bundle.bundleURL.pathExtension.lowercased() == "app"
            ? bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
            : nil
        return resolvedVersionString(plistVersion: plistVersion)
    }

    /// 由 Info.plist 版本原文解析对外声明的版本字符串，并规范化输出。
    ///
    /// 缺少版本原文或仅空白时回退到编译期默认版本；原文存在但语义解析失败时保留去除首尾空白的原文，
    /// 使损坏的 plist 可诊断而不是静默伪装成编译期默认版本。
    /// - Parameter plistVersion: `CFBundleShortVersionString` 原文；非应用 bundle 场景传 `nil`。
    /// - Returns: 规范化后的 `major.minor.patch` 版本字符串，或无法解析时的原始文本。
    static func resolvedVersionString(plistVersion: String?) -> String {
        guard let plistVersion else { return fallbackVersionString }
        let trimmed = plistVersion.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return fallbackVersionString }
        if let parsed = AppVersion(trimmed) {
            return parsed.description
        }
        return trimmed
    }

    /// 非应用 bundle 环境使用的编译期默认版本字符串。
    private static let fallbackVersionString = "0.1.3"

    /// 主版本号。
    public let major: Int
    /// 次版本号。
    public let minor: Int
    /// 修订号。
    public let patch: Int

    /// 解析版本字符串。
    ///
    /// 去掉首尾空白后允许可选 `v`/`V` 前缀；必须为恰好三段非负十进制数字，
    /// 除单个 `0` 外不允许前导零。
    ///
    /// - Parameter raw: 原始版本文本（例如 `v0.1.3`）。
    /// - Returns: 合法时返回版本值，否则返回 `nil`。
    public init?(_ raw: String) {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("v") || text.hasPrefix("V") {
            text.removeFirst()
        }
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3 else { return nil }
        var numbers: [Int] = []
        numbers.reserveCapacity(3)
        for part in parts {
            guard !part.isEmpty,
                  part.allSatisfy({ $0.isASCII && $0.isNumber }),
                  !(part.count > 1 && part.first == "0"),
                  let value = Int(part) else {
                return nil
            }
            numbers.append(value)
        }
        self.major = numbers[0]
        self.minor = numbers[1]
        self.patch = numbers[2]
    }

    /// 固定输出 `major.minor.patch`。
    public var description: String {
        "\(major).\(minor).\(patch)"
    }

    /// 按主、次、修订号依次比较；任一段不同即决定顺序。
    public static func < (lhs: AppVersion, rhs: AppVersion) -> Bool {
        if lhs.major != rhs.major { return lhs.major < rhs.major }
        if lhs.minor != rhs.minor { return lhs.minor < rhs.minor }
        return lhs.patch < rhs.patch
    }
}
