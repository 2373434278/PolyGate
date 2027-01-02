import Foundation
import PolyGateCore
import PolyGateDomain

/// GitHub Releases 客户端：查询最新正式版、下载校验文件与更新包。
///
/// 仓库固定为 `2373434278/PolyGate`；只访问公开 API（无认证、无重试），
/// 请求超时 15 秒，缓存策略忽略本地缓存。
public struct GitHubReleaseClient: Sendable {
    /// 项目 GitHub 仓库（`owner/repo`）。
    public static let repository = "2373434278/PolyGate"
    /// 最新正式发布 API 地址。
    private static let latestReleaseURLString = "https://api.github.com/repos/\(repository)/releases/latest"
    /// `SHA256SUMS.txt` 最大允许字节数。
    private static let maxChecksumBytes = 64 * 1024
    /// GitHub Release 响应 JSON 最大允许字节数。
    private static let maxReleaseJSONBytes = 512 * 1024
    /// 检查更新请求超时（秒）。
    private static let checkTimeoutSeconds: TimeInterval = 15
    /// 更新包下载请求超时（秒）；大文件下载允许更长的空闲/连接等待。
    private static let assetDownloadTimeoutSeconds: TimeInterval = 600
    /// 校验和文件名。
    private static let checksumAssetName = "SHA256SUMS.txt"

    private let session: URLSession
    private let currentVersion: AppVersion?

    /// 创建客户端。
    /// - Parameters:
    ///   - session: 注入的 URLSession（测试可用 URLProtocol 桩）；省略时使用 ephemeral 配置。
    ///   - currentVersion: 当前应用版本，用于构造 `User-Agent`。
    public init(session: URLSession? = nil, currentVersion: AppVersion? = nil) {
        if let session {
            self.session = session
        } else {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.timeoutIntervalForRequest = Self.checkTimeoutSeconds
            configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
            configuration.urlCache = nil
            self.session = URLSession(configuration: configuration)
        }
        self.currentVersion = currentVersion
    }

    /// 目标版本对应的 zip 资产文件名。
    /// - Parameter version: 目标版本。
    /// - Returns: `PolyGate-<version>-macos-universal.zip`。
    public static func assetName(for version: AppVersion) -> String {
        "PolyGate-\(version)-macos-universal.zip"
    }

    /// 查询仓库最新正式发布并解析出更新所需的两个资产。
    ///
    /// 预发布、草稿、无法解析的标签、缺失/零大小资产或非 `https://github.com` 资产地址都会抛错。
    /// - Returns: 可供下载校验的发布描述。
    /// - Throws: `AppUpdateError.network`、`.invalidRelease`、`.missingAsset`，或任务取消时的 `CancellationError`。
    public func fetchLatestRelease() async throws -> UpdateRelease {
        guard let url = URL(string: Self.latestReleaseURLString) else {
            throw AppUpdateError.invalidRelease("无法构造 GitHub API 地址")
        }
        let data = try await fetchJSONData(from: url)
        let payload: ReleasePayload
        do {
            payload = try JSONDecoder().decode(ReleasePayload.self, from: data)
        } catch {
            throw AppUpdateError.invalidRelease("GitHub 响应 JSON 解码失败: \(error.localizedDescription)")
        }
        if payload.prerelease == true || payload.draft == true {
            throw AppUpdateError.invalidRelease("最新发布为预发布或草稿")
        }
        guard let version = AppVersion(payload.tagName) else {
            throw AppUpdateError.invalidRelease("无法解析发布标签: \(payload.tagName)")
        }
        let expectedZipName = Self.assetName(for: version)
        guard let zipAsset = payload.assets.first(where: { $0.name == expectedZipName }),
              zipAsset.size > 0 else {
            throw AppUpdateError.missingAsset(expectedZipName)
        }
        guard let checksumAsset = payload.assets.first(where: { $0.name == Self.checksumAssetName }),
              checksumAsset.size > 0 else {
            throw AppUpdateError.missingAsset(Self.checksumAssetName)
        }
        guard let zipURL = Self.validatedAssetURL(zipAsset.browserDownloadURL),
              let checksumURL = Self.validatedAssetURL(checksumAsset.browserDownloadURL) else {
            throw AppUpdateError.invalidRelease("更新资产地址不是 https://github.com")
        }
        return UpdateRelease(
            version: version,
            assetURL: zipURL,
            checksumURL: checksumURL,
            assetSize: zipAsset.size
        )
    }

    /// 下载同源 `SHA256SUMS.txt`；超过 64 KiB 直接拒绝。
    /// - Parameter release: 更新发布描述。
    /// - Returns: 校验文件原始字节。
    /// - Throws: `AppUpdateError.network`、`.invalidRelease`，或任务取消时的 `CancellationError`。
    public func fetchChecksumData(for release: UpdateRelease) async throws -> Data {
        try await fetchBoundedData(
            from: release.checksumURL,
            maxBytes: Self.maxChecksumBytes,
            oversizedDescription: "SHA256SUMS.txt 超过 64 KiB"
        )
    }

    /// 下载 zip 更新包到指定路径，并校验字节数与发布元数据一致。
    /// - Parameters:
    ///   - release: 更新发布描述。
    ///   - destination: 目标文件路径（父目录须已存在）。
    /// - Throws: `AppUpdateError.network`、`.invalidRelease`、`.io`，或任务取消时的 `CancellationError`。
    public func downloadAsset(for release: UpdateRelease, to destination: URL) async throws {
        let fm = FileManager.default
        let request = makeRequest(url: release.assetURL, timeoutSeconds: Self.assetDownloadTimeoutSeconds)
        let temporaryURL: URL
        let response: URLResponse
        do {
            (temporaryURL, response) = try await session.download(for: request)
        } catch {
            if Task.isCancelled || Self.isCancellation(error) {
                throw CancellationError()
            }
            throw AppUpdateError.network(error.localizedDescription)
        }
        defer { try? fm.removeItem(at: temporaryURL) }
        if Task.isCancelled { throw CancellationError() }
        guard let http = response as? HTTPURLResponse else {
            throw AppUpdateError.network("非 HTTP 响应")
        }
        guard http.statusCode == 200 else {
            throw AppUpdateError.network("HTTP \(http.statusCode)")
        }
        if http.expectedContentLength > 0 && http.expectedContentLength != release.assetSize {
            throw AppUpdateError.invalidRelease("下载包 Content-Length 与发布元数据不一致")
        }
        do {
            if fm.fileExists(atPath: destination.path) {
                try fm.removeItem(at: destination)
            }
            try fm.moveItem(at: temporaryURL, to: destination)
        } catch {
            throw AppUpdateError.io("保存下载包失败: \(error.localizedDescription)")
        }
        let attributes: [FileAttributeKey: Any]
        do {
            attributes = try fm.attributesOfItem(atPath: destination.path)
        } catch {
            try? fm.removeItem(at: destination)
            throw AppUpdateError.io("读取下载包属性失败: \(error.localizedDescription)")
        }
        guard let size = attributes[.size] as? NSNumber,
              size.int64Value == release.assetSize else {
            try? fm.removeItem(at: destination)
            throw AppUpdateError.invalidRelease("下载包字节数与发布元数据不一致")
        }
    }

    // MARK: - 内部请求与解析

    /// 流式下载最多 `maxBytes` 字节；一旦超过立即中止，避免把超大响应整体读入内存。
    private func fetchBoundedData(
        from url: URL,
        maxBytes: Int,
        oversizedDescription: String
    ) async throws -> Data {
        let request = makeRequest(url: url)
        let bytes: URLSession.AsyncBytes
        let response: URLResponse
        do {
            (bytes, response) = try await session.bytes(for: request)
        } catch {
            if Task.isCancelled || Self.isCancellation(error) {
                throw CancellationError()
            }
            throw AppUpdateError.network(error.localizedDescription)
        }
        if Task.isCancelled { throw CancellationError() }
        guard let http = response as? HTTPURLResponse else {
            throw AppUpdateError.network("非 HTTP 响应")
        }
        guard http.statusCode == 200 else {
            throw AppUpdateError.network("HTTP \(http.statusCode)")
        }
        if http.expectedContentLength > Int64(maxBytes) {
            throw AppUpdateError.invalidRelease(oversizedDescription)
        }
        var data = Data()
        if http.expectedContentLength > 0 {
            data.reserveCapacity(Int(http.expectedContentLength))
        }
        do {
            for try await byte in bytes {
                if data.count >= maxBytes {
                    throw AppUpdateError.invalidRelease(oversizedDescription)
                }
                data.append(byte)
            }
        } catch let error as AppUpdateError {
            throw error
        } catch {
            if Task.isCancelled || Self.isCancellation(error) {
                throw CancellationError()
            }
            throw AppUpdateError.network(error.localizedDescription)
        }
        return data
    }

    private func makeRequest(url: URL, timeoutSeconds: TimeInterval = GitHubReleaseClient.checkTimeoutSeconds) -> URLRequest {
        var request = URLRequest(url: url)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.timeoutInterval = timeoutSeconds
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("PolyGate/\(currentVersion?.description ?? "0")", forHTTPHeaderField: "User-Agent")
        return request
    }

    /// 请求 GitHub API JSON；使用流式上限读取，仅 HTTP 200 视为成功。
    private func fetchJSONData(from url: URL) async throws -> Data {
        try await fetchBoundedData(
            from: url,
            maxBytes: Self.maxReleaseJSONBytes,
            oversizedDescription: "GitHub Release 响应超过 512 KiB"
        )
    }

    /// 资产 URL 必须是 HTTPS 且 host 为 `github.com`。
    private static func validatedAssetURL(_ raw: String) -> URL? {
        guard let url = URL(string: raw),
              url.scheme?.lowercased() == "https",
              url.host?.lowercased() == "github.com" else {
            return nil
        }
        return url
    }

    /// 判断错误是否由任务取消造成。
    private static func isCancellation(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        if let urlError = error as? URLError, urlError.code == .cancelled { return true }
        return false
    }

    /// GitHub Release 响应中只解码需要的字段。
    private struct ReleasePayload: Decodable {
        let tagName: String
        let prerelease: Bool?
        let draft: Bool?
        let assets: [Asset]

        struct Asset: Decodable {
            let name: String
            let size: Int64
            let browserDownloadURL: String

            enum CodingKeys: String, CodingKey {
                case name
                case size
                case browserDownloadURL = "browser_download_url"
            }
        }

        enum CodingKeys: String, CodingKey {
            case tagName = "tag_name"
            case prerelease
            case draft
            case assets
        }
    }
}
