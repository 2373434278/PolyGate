import Foundation
import PolyGateCore
import PolyGateDomain

/// 通过 GitHub 正式 Release 与 SHASUMS256.txt 检查托管 Bun 运行时更新。
///
/// 只接受非 draft、非 prerelease、已过发布冷静期的 `bun-vX.Y.Z`；资产 URL 固定为
/// `https://github.com/oven-sh/bun/releases/download/bun-vX.Y.Z/...`，并同时读取
/// 官方摘要文件校验 SHA-256 与字节数。任何字段缺失或格式异常都失败关闭。
public struct GitHubBunRuntimeUpdateClient: BunRuntimeUpdateChecking {
    /// 运行时发布仓库。
    public static let defaultRepository = "oven-sh/bun"
    /// 默认发布冷静期（48 小时），避免立即采用刚发布的异常构建。
    public static let defaultMinimumReleaseAge: TimeInterval = 48 * 3600
    /// 默认响应体上限（2 MiB）。
    public static let defaultMaximumResponseBytes = 2_000_000

    /// 发起网络请求的会话。
    private let session: URLSession
    /// 发布冷静期秒数。
    private let minimumReleaseAge: TimeInterval
    /// 单个响应体字节上限。
    private let maximumResponseBytes: Int
    /// 时间提供者（测试注入）。
    private let now: @Sendable () -> Date

    /// 创建更新检查客户端。
    /// - Parameters:
    ///   - session: URL 会话；测试可注入自定义 `URLProtocol`。
    ///   - minimumReleaseAge: 正式发布后的冷静期秒数。
    ///   - maximumResponseBytes: 响应体上限。
    ///   - now: 时间提供者。
    public init(
        session: URLSession = .shared,
        minimumReleaseAge: TimeInterval = GitHubBunRuntimeUpdateClient.defaultMinimumReleaseAge,
        maximumResponseBytes: Int = GitHubBunRuntimeUpdateClient.defaultMaximumResponseBytes,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.session = session
        self.minimumReleaseAge = minimumReleaseAge
        self.maximumResponseBytes = maximumResponseBytes
        self.now = now
    }

    /// 查询比当前版本更新且已过冷静期的正式 Bun 版本。
    /// - Parameters:
    ///   - currentVersion: 当前使用的 Bun 版本号。
    ///   - architecture: 当前宿主架构。
    /// - Returns: 可用更新；最新正式版不高于当前版本或处于冷静期时返回 `nil`。
    /// - Throws: `RuntimeManagementError(.updateCheckFailed, ...)` 或 `CancellationError`。
    public func latestRuntimeUpdate(
        currentVersion: String,
        architecture: BunRuntimeArchitecture
    ) async throws -> BunRuntimeUpdateDescriptor? {
        guard let current = SemVer(currentVersion) else {
            throw Self.failure("当前运行时版本号非法：\(currentVersion)")
        }
        let releaseURL = Self.makeURL(
            "https://api.github.com/repos/\(Self.defaultRepository)/releases/latest"
        )
        let releaseData = try await fetch(releaseURL, trustedHost: "api.github.com")
        let release: ReleaseMetadata
        do {
            release = try Self.parseRelease(releaseData)
        } catch let error as RuntimeManagementError {
            throw error
        } catch {
            throw Self.failure("解析 Bun 发布信息失败：\(error.localizedDescription)")
        }
        guard !release.isDraft, !release.isPrerelease else {
            return nil
        }
        guard let candidate = SemVer(release.version) else {
            throw Self.failure("Bun 发布版本号非法：\(release.version)")
        }
        guard candidate.prerelease.isEmpty else {
            return nil
        }
        guard candidate > current else {
            return nil
        }
        guard now().timeIntervalSince(release.publishedAt) >= minimumReleaseAge else {
            return nil
        }
        guard let sizeARM64 = release.assetSizes["bun-darwin-aarch64.zip"],
              let sizeX64 = release.assetSizes["bun-darwin-x64.zip"],
              sizeARM64 > 0, sizeX64 > 0 else {
            throw Self.failure("Bun \(candidate) 发布缺少 macOS 资产或字节数")
        }
        let rawVersion = release.version
        let sumsURL = Self.makeURL(
            "https://github.com/\(Self.defaultRepository)/releases/download/bun-v\(rawVersion)/SHASUMS256.txt"
        )
        let sumsData = try await fetch(sumsURL, trustedHost: "github.com")
        guard let sumsText = String(data: sumsData, encoding: .utf8) else {
            throw Self.failure("Bun \(candidate) 的 SHASUMS256.txt 不是 UTF-8 文本")
        }
        let sums = try Self.parseChecksums(sumsText)
        guard let shaARM64 = sums["bun-darwin-aarch64.zip"],
              let shaX64 = sums["bun-darwin-x64.zip"] else {
            throw Self.failure(
                "Bun \(candidate) 的 SHASUMS256.txt 缺少 macOS 资产摘要",
                diagnostic: .integrityMismatch
            )
        }
        let base = "https://github.com/\(Self.defaultRepository)/releases/download/bun-v\(rawVersion)"
        let plan = BunRuntimePlan(
            version: candidate.description,
            arm64: BunRuntimeAsset(
                url: Self.makeURL("\(base)/bun-darwin-aarch64.zip"),
                sha256: shaARM64,
                byteSize: sizeARM64
            ),
            x64: BunRuntimeAsset(
                url: Self.makeURL("\(base)/bun-darwin-x64.zip"),
                sha256: shaX64,
                byteSize: sizeX64
            )
        )
        let asset = plan.asset(for: architecture)
        guard asset.isTrustedSource else {
            throw Self.failure(
                "更新资产地址不受信任：\(asset.url.absoluteString)",
                diagnostic: .untrustedSource
            )
        }
        return BunRuntimeUpdateDescriptor(plan: plan, publishedAt: release.publishedAt)
    }

    /// 发布元数据。
    private struct ReleaseMetadata {
        let version: String
        let publishedAt: Date
        let isDraft: Bool
        let isPrerelease: Bool
        let assetSizes: [String: Int64]
    }

    /// 请求超时（秒）。
    private static let requestTimeoutSeconds: TimeInterval = 15

    /// 构造带结构化诊断的更新检查错误。
    /// - Parameters:
    ///   - message: 可读错误消息。
    ///   - diagnostic: 诊断分类；默认发布元数据或版本校验失败。
    /// - Returns: 运行时管理错误。
    private static func failure(
        _ message: String,
        diagnostic: RuntimeFailureDiagnostic = .updateCheckFailed
    ) -> RuntimeManagementError {
        RuntimeManagementError(
            code: .updateCheckFailed,
            message: message,
            diagnostic: diagnostic
        )
    }

    /// 将传输层错误映射为带诊断的更新检查错误。
    /// - Parameters:
    ///   - message: 错误前缀。
    ///   - underlying: 底层传输错误。
    /// - Returns: 运行时管理错误。
    private static func networkFailure(
        _ message: String,
        underlying: Error
    ) -> RuntimeManagementError {
        let fullMessage = "\(message)：\(underlying.localizedDescription)"
        return RuntimeManagementError(
            code: .updateCheckFailed,
            message: fullMessage,
            diagnostic: RuntimeFailureDiagnostic.classify(message: fullMessage) ?? .networkConnection
        )
    }

    /// 下载受信任主机的有界响应体（流式累计，不缓冲超限响应）。
    private func fetch(_ url: URL, trustedHost: String) async throws -> Data {
        guard GitHubTrustedHosts.isTrustedInitialURL(url, trustedHost: trustedHost) else {
            throw Self.failure(
                "更新元数据地址不受信任：\(url.absoluteString)",
                diagnostic: .untrustedSource
            )
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = Self.requestTimeoutSeconds
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("PolyGate", forHTTPHeaderField: "User-Agent")
        let redirectDelegate = GitHubRedirectPolicyDelegate(originHost: trustedHost)
        let bytes: URLSession.AsyncBytes
        let response: URLResponse
        do {
            (bytes, response) = try await session.bytes(for: request, delegate: redirectDelegate)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            if redirectDelegate.didRejectUntrustedRedirect {
                throw Self.failure(
                    "Bun 发布元数据被重定向到不受信任主机",
                    diagnostic: .untrustedSource
                )
            }
            if Task.isCancelled { throw CancellationError() }
            throw Self.networkFailure("请求 Bun 发布元数据失败", underlying: error)
        }
        if redirectDelegate.didRejectUntrustedRedirect {
            bytes.task.cancel()
            throw Self.failure(
                "Bun 发布元数据被重定向到不受信任主机",
                diagnostic: .untrustedSource
            )
        }
        guard let http = response as? HTTPURLResponse else {
            bytes.task.cancel()
            throw Self.failure("Bun 发布元数据响应无效")
        }
        guard let finalURL = http.url,
              GitHubTrustedHosts.isTrustedRedirectURL(finalURL, originHost: trustedHost) else {
            bytes.task.cancel()
            throw Self.failure(
                "Bun 发布元数据被重定向到不受信任主机",
                diagnostic: .untrustedSource
            )
        }
        guard (200..<300).contains(http.statusCode) else {
            bytes.task.cancel()
            throw Self.failure(
                "请求 Bun 发布元数据失败：HTTP \(http.statusCode)",
                diagnostic: .httpError
            )
        }
        if http.expectedContentLength > Int64(maximumResponseBytes) {
            bytes.task.cancel()
            throw Self.failure(
                "Bun 发布元数据超过大小上限",
                diagnostic: .sizeLimitExceeded
            )
        }
        var data = Data()
        if http.expectedContentLength > 0 {
            data.reserveCapacity(Int(http.expectedContentLength))
        }
        do {
            for try await byte in bytes {
                guard data.count < maximumResponseBytes else {
                    bytes.task.cancel()
                    throw Self.failure(
                        "Bun 发布元数据超过大小上限",
                        diagnostic: .sizeLimitExceeded
                    )
                }
                data.append(byte)
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as RuntimeManagementError {
            bytes.task.cancel()
            throw error
        } catch {
            bytes.task.cancel()
            if Task.isCancelled { throw CancellationError() }
            throw Self.networkFailure("读取 Bun 发布元数据失败", underlying: error)
        }
        return data
    }

    /// 解析 GitHub Release JSON。
    private static func parseRelease(_ data: Data) throws -> ReleaseMetadata {
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw failure("GitHub Release 响应不是 JSON 对象")
        }
        guard let isDraft = root["draft"] as? Bool,
              let isPrerelease = root["prerelease"] as? Bool else {
            throw failure("GitHub Release 缺少 draft 或 prerelease 字段")
        }
        guard let tag = root["tag_name"] as? String else {
            throw failure("GitHub Release 缺少 tag_name")
        }
        let prefix = "bun-v"
        guard tag.hasPrefix(prefix) else {
            throw failure("GitHub Release tag 非法：\(tag)")
        }
        let version = String(tag.dropFirst(prefix.count))
        guard let publishedRaw = root["published_at"] as? String,
              let publishedAt = parseDate(publishedRaw) else {
            throw failure("GitHub Release 缺少合法 published_at")
        }
        var assetSizes: [String: Int64] = [:]
        if let assets = root["assets"] as? [[String: Any]] {
            for asset in assets {
                guard let name = asset["name"] as? String,
                      let size = asset["size"] as? NSNumber else {
                    continue
                }
                let value = size.int64Value
                if value > 0 {
                    assetSizes[name] = value
                }
            }
        }
        return ReleaseMetadata(
            version: version,
            publishedAt: publishedAt,
            isDraft: isDraft,
            isPrerelease: isPrerelease,
            assetSizes: assetSizes
        )
    }

    /// 解析 ISO-8601 时间（兼容带/不带小数秒）。
    private static func parseDate(_ raw: String) -> Date? {
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = fractional.date(from: raw) {
            return date
        }
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        return plain.date(from: raw)
    }

    /// 解析 SHASUMS256.txt：`<64位十六进制> [*]<文件名>`；同一文件出现冲突摘要时失败关闭。
    private static func parseChecksums(_ text: String) throws -> [String: String] {
        var result: [String: String] = [:]
        for line in text.split(whereSeparator: \.isNewline) {
            let parts = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
            guard parts.count >= 2 else { continue }
            let hash = String(parts[0]).lowercased()
            guard hash.count == 64,
                  hash.allSatisfy({ $0.isHexDigit }) else {
                continue
            }
            var name = String(parts[parts.count - 1])
            if name.hasPrefix("*") {
                name.removeFirst()
            }
            guard !name.isEmpty else { continue }
            if let existing = result[name], existing != hash {
                throw Self.failure(
                    "SHASUMS256.txt 包含冲突的重复摘要：\(name)",
                    diagnostic: .integrityMismatch
                )
            }
            result[name] = hash
        }
        return result
    }

    /// 构造固定 URL；非法字面量返回不可信占位 URL，后续锚点校验会失败关闭。
    private static func makeURL(_ string: String) -> URL {
        guard let url = URL(string: string) else {
            return URL(fileURLWithPath: "/invalid-bun-update-url")
        }
        return url
    }
}
