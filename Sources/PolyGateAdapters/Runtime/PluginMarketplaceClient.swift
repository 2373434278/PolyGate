import CryptoKit
import Foundation
import os
import PolyGateCore
import PolyGateDomain

/// 远端插件市场索引客户端：HTTPS 流式限长下载、Ed25519 验签、清单校验与已验证缓存。
///
/// 直接使用缓存的索引在读取时会重新验签与校验清单；任何未通过信任校验的数据都不展示、不覆盖缓存。
public struct PluginMarketplaceClient: PluginIndexFetching {
    /// `Support/Info.plist` 中配置远端索引地址的键。
    public static let endpointInfoPlistKey = "PolyGateMarketplaceIndexURL"
    /// 索引响应最大字节数（2 MiB）。
    public static let defaultMaxIndexBytes = 2 * 1024 * 1024
    /// `Support/Info.plist` 中配置 `keyID -> base64(32 字节 Ed25519 公钥)` 的键。
    public static let trustedKeysInfoPlistKey = "PolyGateMarketplaceTrustedKeys"
    /// 请求与资源超时（秒）。
    public static let defaultTimeoutSeconds: TimeInterval = 15

    private let session: URLSession
    private let endpoint: URL?
    private let trustedKeys: [String: Data]
    private let cacheURL: URL?
    private let timeout: TimeInterval
    private let maxBytes: Int
    private let now: @Sendable () -> Date

    /// 插件市场日志：记录被忽略的受信公钥配置条目（不输出密钥字节）。
    private static let logger = Logger(subsystem: "dev.polygate.app", category: "runtime")

    /// 创建客户端。
    /// - Parameters:
    ///   - session: 注入的 URLSession（测试可用 URLProtocol 桩）；省略时使用 ephemeral 配置。
    ///   - endpoint: 远端索引 HTTPS 地址；省略时 `fetchIndex` 返回 `MARKETPLACE_UNAVAILABLE`，仅能读取缓存。
    ///   - trustedKeys: `keyID -> 32 字节 Ed25519 公钥原始字节`；默认空表（失败关闭，未知密钥一律拒绝）。
    ///   - cacheURL: 已验证缓存记录文件路径；nil 时不读写缓存。
    ///   - timeout: 单次请求超时与资源超时。
    ///   - maxBytes: 响应大小上限。
    ///   - now: 当前时间提供者（测试可注入固定值）。
    public init(
        session: URLSession? = nil,
        endpoint: URL? = nil,
        trustedKeys: [String: Data] = [:],
        cacheURL: URL? = nil,
        timeout: TimeInterval = PluginMarketplaceClient.defaultTimeoutSeconds,
        maxBytes: Int = PluginMarketplaceClient.defaultMaxIndexBytes,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        if let session {
            self.session = session
        } else {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.timeoutIntervalForRequest = timeout
            configuration.timeoutIntervalForResource = timeout * 2
            configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
            configuration.urlCache = nil
            self.session = URLSession(configuration: configuration)
        }
        self.endpoint = endpoint
        self.trustedKeys = trustedKeys
        self.cacheURL = cacheURL
        self.timeout = timeout
        self.maxBytes = maxBytes
        self.now = now
    }

    /// 从 Info.plist 读取远端索引地址；缺失、非法或非 HTTPS 时返回 `nil`（不启用远端）。
    /// - Parameter bundle: 应用 bundle；默认 `.main`。
    /// - Returns: 合法的 HTTPS 索引地址或 `nil`。
    public static func configuredEndpoint(bundle: Bundle = .main) -> URL? {
        guard let raw = bundle.object(forInfoDictionaryKey: endpointInfoPlistKey) as? String,
              let url = URL(string: raw),
              url.scheme?.lowercased() == "https",
              let host = url.host,
              !host.isEmpty else {
            return nil
        }
        return url
    }

    /// 从 Info.plist 读取受信公钥表；格式为 `keyID -> base64(32 字节 Ed25519 公钥)`。
    /// 非法、缺失或长度不为 32 字节的条目会被跳过，未配置时返回空表（远端验签失败关闭）。
    /// - Parameter bundle: 应用 bundle；默认 `.main`。
    /// - Returns: `keyID -> 公钥原始字节`。
    public static func configuredTrustedKeys(bundle: Bundle = .main) -> [String: Data] {
        guard let value = bundle.object(forInfoDictionaryKey: trustedKeysInfoPlistKey) else {
            return [:]
        }
        guard let raw = value as? [String: Any] else {
            Self.logger.warning(
                "忽略插件市场受信公钥配置：\(trustedKeysInfoPlistKey, privacy: .public) 必须为字典类型"
            )
            return [:]
        }
        return parseTrustedKeys(raw)
    }

    /// 解析公钥表字典并过滤非法条目（供 `configuredTrustedKeys` 与测试共用）。
    static func parseTrustedKeys(_ raw: [String: Any]) -> [String: Data] {
        var keys: [String: Data] = [:]
        for (keyID, value) in raw {
            guard !keyID.isEmpty else {
                Self.logger.warning("忽略插件市场受信公钥条目：keyID 为空")
                continue
            }
            guard let base64 = value as? String,
                  let data = Data(base64Encoded: base64),
                  data.count == 32 else {
                Self.logger.warning(
                    "忽略非法的插件市场受信公钥条目：keyID=\(keyID, privacy: .public)"
                )
                continue
            }
            keys[keyID] = data
        }
        return keys
    }

    /// 拉取并验证远端索引；成功后写入已验证缓存；失败保留旧缓存。
    /// - Returns: 新鲜的已验签快照。
    /// - Throws: `PluginManagementError` 或 `CancellationError`。
    public func fetchIndex() async throws -> PluginMarketplaceSnapshot {
        let url = try validatedEndpoint()
        let data = try await fetchBoundedData(from: url)
        let envelope: SignedPluginIndex
        do {
            envelope = try JSONDecoder().decode(SignedPluginIndex.self, from: data)
        } catch {
            throw PluginManagementError(
                code: .marketplaceUntrusted,
                message: "签名信封 JSON 解码失败：\(error.localizedDescription)"
            )
        }
        let index = try verifyAndNormalize(envelope: envelope)
        if let cached = await loadCachedIndex(),
           let cachedDate = PluginCatalogValidator.parseTimestamp(cached.index.generatedAt),
           let incomingDate = PluginCatalogValidator.parseTimestamp(index.generatedAt),
           incomingDate < cachedDate {
            throw PluginManagementError(
                code: .marketplaceInvalidIndex,
                message: "远端索引生成时间早于已验证缓存，拒绝回滚覆盖"
            )
        }
        let verifiedAt = now()
        writeCache(envelope: envelope, verifiedAt: verifiedAt)
        return PluginMarketplaceSnapshot(index: index, verifiedAt: verifiedAt, isStale: false)
    }

    /// 读取本地缓存并重新验签；损坏、未知密钥或签名不匹配时返回 `nil`。
    /// - Returns: 过期的已验签快照或 `nil`。
    public func loadCachedIndex() async -> PluginMarketplaceSnapshot? {
        await Task.detached(priority: .utility) { [self] in
            guard let cacheURL,
                  let data = Self.readBoundedCacheData(at: cacheURL, maxBytes: maxBytes),
                  let record = try? Self.makeCacheDecoder().decode(CachedSignedPluginIndex.self, from: data),
                  record.schemaVersion == 1,
                  let index = try? verifyAndNormalize(envelope: record.envelope) else {
                return nil
            }
            return PluginMarketplaceSnapshot(
                index: index,
                verifiedAt: min(record.verifiedAt, now()),
                isStale: true
            )
        }.value
    }

    /// 以 `maxBytes * 2 + 1` 为界一次性读取缓存文件，避免属性采样与读取之间的竞态。
    private static func readBoundedCacheData(at url: URL, maxBytes: Int) -> Data? {
        let limit = maxBytes * 2
        guard limit > 0, let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer {
            // 读取结果已确定，关闭句柄失败无需向上传播。
            try? handle.close()
        }
        do {
            let data = try handle.read(upToCount: limit + 1) ?? Data()
            guard !data.isEmpty, data.count <= limit else { return nil }
            let trailing = try handle.read(upToCount: 1) ?? Data()
            guard trailing.isEmpty else { return nil }
            return data
        } catch {
            return nil
        }
    }

    // MARK: - 校验

    /// 校验端点必须是 HTTPS 且有主机名。
    private func validatedEndpoint() throws -> URL {
        guard let endpoint else {
            throw PluginManagementError(
                code: .marketplaceUnavailable,
                message: "未配置插件市场索引地址"
            )
        }
        guard endpoint.scheme?.lowercased() == "https",
              let host = endpoint.host,
              !host.isEmpty else {
            throw PluginManagementError(
                code: .marketplaceUntrusted,
                message: "插件市场索引地址必须为 HTTPS"
            )
        }
        return endpoint
    }

    /// 按 `keyID` 选择内置公钥验证 Ed25519 签名，解码 payload 并校验索引，来源统一标记为市场。
    private func verifyAndNormalize(envelope: SignedPluginIndex) throws -> PluginCatalogIndex {
        guard !envelope.keyID.isEmpty,
              let keyData = trustedKeys[envelope.keyID],
              !keyData.isEmpty,
              let payloadData = Data(base64Encoded: envelope.payloadBase64),
              let signatureData = Data(base64Encoded: envelope.signatureBase64),
              !signatureData.isEmpty else {
            throw PluginManagementError(
                code: .marketplaceUntrusted,
                message: "市场索引签名信封不完整或密钥未知"
            )
        }
        let isValid: Bool
        do {
            let publicKey = try Curve25519.Signing.PublicKey(rawRepresentation: keyData)
            isValid = publicKey.isValidSignature(signatureData, for: payloadData)
        } catch {
            isValid = false
        }
        guard isValid else {
            throw PluginManagementError(
                code: .marketplaceUntrusted,
                message: "市场索引签名校验失败"
            )
        }
        let decoded: PluginCatalogIndex
        do {
            decoded = try JSONDecoder().decode(PluginCatalogIndex.self, from: payloadData)
        } catch {
            throw PluginManagementError(
                code: .marketplaceInvalidIndex,
                message: "已验签索引 JSON 解码失败：\(error.localizedDescription)"
            )
        }
        do {
            try PluginCatalogValidator.validate(decoded)
        } catch let error as PluginManagementError {
            throw PluginManagementError(
                code: .marketplaceInvalidIndex,
                message: "已验签索引校验失败：\(error.description)"
            )
        } catch {
            throw PluginManagementError(
                code: .marketplaceInvalidIndex,
                message: "已验签索引校验失败：\(error.localizedDescription)"
            )
        }
        let plugins = decoded.plugins.map { manifest -> PluginManifest in
            var normalized = manifest
            normalized.source = .marketplace
            return normalized
        }
        return PluginCatalogIndex(
            schemaVersion: decoded.schemaVersion,
            generatedAt: decoded.generatedAt,
            plugins: plugins
        )
    }

    // MARK: - 下载与缓存

    /// 流式下载索引响应，超过上限立即中止。
    private func fetchBoundedData(from url: URL) async throws -> Data {
        let request = makeRequest(url: url)
        let bytes: URLSession.AsyncBytes
        let response: URLResponse
        do {
            (bytes, response) = try await session.bytes(for: request)
        } catch {
            if Task.isCancelled || Self.isCancellation(error) {
                throw CancellationError()
            }
            throw PluginManagementError(
                code: .marketplaceUnavailable,
                message: "市场索引请求失败：\(error.localizedDescription)"
            )
        }
        if Task.isCancelled { throw CancellationError() }
        guard let http = response as? HTTPURLResponse else {
            throw PluginManagementError(
                code: .marketplaceUnavailable,
                message: "市场索引返回非 HTTP 响应"
            )
        }
        guard http.statusCode == 200 else {
            throw PluginManagementError(
                code: .marketplaceUnavailable,
                message: "市场索引 HTTP \(http.statusCode)"
            )
        }
        if http.expectedContentLength > Int64(maxBytes) {
            throw PluginManagementError(
                code: .marketplaceUnavailable,
                message: "市场索引响应超过大小上限"
            )
        }
        var data = Data()
        if http.expectedContentLength > 0 {
            data.reserveCapacity(Int(http.expectedContentLength))
        }
        do {
            for try await byte in bytes {
                if data.count >= maxBytes {
                    throw PluginManagementError(
                        code: .marketplaceUnavailable,
                        message: "市场索引响应超过大小上限"
                    )
                }
                data.append(byte)
            }
        } catch let error as PluginManagementError {
            throw error
        } catch {
            if Task.isCancelled || Self.isCancellation(error) {
                throw CancellationError()
            }
            throw PluginManagementError(
                code: .marketplaceUnavailable,
                message: "读取市场索引响应失败：\(error.localizedDescription)"
            )
        }
        return data
    }

    /// 构造绕过本地缓存、带超时与 JSON 头的 GET 请求。
    private func makeRequest(url: URL) -> URLRequest {
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.timeoutInterval = timeout
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("PolyGate", forHTTPHeaderField: "User-Agent")
        return request
    }

    /// 写入已验证缓存记录；写入失败不影响本次已验签索引返回，旧缓存保持不变。
    private func writeCache(envelope: SignedPluginIndex, verifiedAt: Date) {
        guard let cacheURL else { return }
        let record = CachedSignedPluginIndex(
            schemaVersion: 1,
            envelope: envelope,
            verifiedAt: verifiedAt
        )
        do {
            try AtomicFileStore.ensureDirectory(cacheURL.deletingLastPathComponent())
            let data = try Self.makeCacheEncoder().encode(record)
            try AtomicFileStore.atomicWrite(data, to: cacheURL)
        } catch {
            // 缓存不可写时仍向调用方返回本次已验签索引；旧缓存不被覆盖。
            Self.logger.error("插件市场缓存写入失败：\(error.localizedDescription, privacy: .public)")
        }
    }

    /// 判断底层网络错误是否由任务取消引起。
    private static func isCancellation(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        if let urlError = error as? URLError, urlError.code == .cancelled { return true }
        return false
    }

    /// 缓存记录：原始签名信封与验签时间（读取时重新验签）。
    private struct CachedSignedPluginIndex: Codable {
        let schemaVersion: Int
        let envelope: SignedPluginIndex
        let verifiedAt: Date
    }

    /// 创建缓存编码器（ISO-8601 日期、键排序）；每次调用独立实例以避免并发共享。
    private static func makeCacheEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    /// 创建缓存解码器（ISO-8601 日期）；每次调用独立实例以避免并发共享。
    private static func makeCacheDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}
