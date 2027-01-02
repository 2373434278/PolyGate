import CryptoKit
import Foundation
import PolyGateCore

/// `SHA256SUMS.txt` 解析与 zip 流式哈希计算。
public enum UpdateChecksums {
    /// 共享串行哈希队列：避免多路更新校验阻塞并发线程池，并保证同时只执行一次哈希。
    private static let hashQueue = DispatchQueue(label: "dev.polygate.update-checksum", qos: .utility)

    /// 分块读取文件并计算 SHA-256 十六进制摘要（小写），每块 1 MiB，不整文件载入内存。
    /// 哈希在专用串行队列执行，避免阻塞 Swift 并发线程池；每个分块检查任务取消并抛出 `CancellationError`。
    /// - Parameter fileURL: 待计算文件路径。
    /// - Returns: 64 个字符的小写十六进制摘要。
    /// - Throws: `AppUpdateError.io`（打开或读取文件失败）；任务取消时抛出 `CancellationError`。
    public static func sha256Hex(of fileURL: URL) async throws -> String {
        try Task.checkCancellation()
        let flag = CancellationFlag()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<String, Error>) in
                Self.hashQueue.async {
                    do {
                        let hash = try hashFile(at: fileURL) { flag.isCancelled }
                        continuation.resume(returning: hash)
                    } catch {
                        continuation.resume(throwing: error)
                    }
                }
            }
        } onCancel: {
            flag.cancel()
        }
    }

    /// 在专用队列中分块哈希文件；每块读取前检查取消标记，取消时原样抛出 `CancellationError`。
    private static func hashFile(at fileURL: URL, isCancelled: () -> Bool) throws -> String {
        let handle: FileHandle
        do {
            handle = try FileHandle(forReadingFrom: fileURL)
        } catch {
            throw AppUpdateError.io("无法打开文件计算校验值: \(fileURL.path) (\(error.localizedDescription))")
        }
        defer { try? handle.close() }
        var hasher = SHA256()
        let chunkSize = 1024 * 1024
        do {
            while true {
                if isCancelled() {
                    throw CancellationError()
                }
                guard let data = try handle.read(upToCount: chunkSize), !data.isEmpty else { break }
                hasher.update(data: data)
            }
        } catch let error as CancellationError {
            throw error
        } catch {
            throw AppUpdateError.io("读取文件计算校验值失败: \(error.localizedDescription)")
        }
        if isCancelled() {
            throw CancellationError()
        }
        let digest = hasher.finalize()
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    /// 从 `SHA256SUMS.txt` 内容中取出指定资产名的期望 SHA-256（小写）。
    ///
    /// 每行格式为 `<64位十六进制><空格><空格或*><文件名>`；空行忽略，文件名精确匹配。
    ///
    /// - Parameters:
    ///   - assetName: 目标资产文件名，例如 `PolyGate-0.2.0-macos-universal.zip`。
    ///   - checksumData: `SHA256SUMS.txt` 原始内容。
    /// - Returns: 小写期望摘要。
    /// - Throws: `AppUpdateError.invalidRelease`（内容非 UTF-8、缺失匹配条目或有重复匹配条目）。
    public static func expectedHash(forAsset assetName: String, in checksumData: Data) throws -> String {
        guard var text = String(data: checksumData, encoding: .utf8) else {
            throw AppUpdateError.invalidRelease("SHA256SUMS.txt 不是有效 UTF-8")
        }
        if text.first == "\u{FEFF}" {
            text.removeFirst()
        }
        var matches: [String] = []
        for rawLine in text.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty else { continue }
            let parts = line.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2 else { continue }
            let hash = String(parts[0])
            guard hash.count == 64, hash.allSatisfy({ $0.isHexDigit }) else { continue }
            var filenamePart = String(parts[1])
            // `shasum` 默认输出两个空格（文本模式），也接受单个空格 + `*` 二进制标记。
            if filenamePart.hasPrefix(" ") || filenamePart.hasPrefix("*") {
                filenamePart.removeFirst()
            } else {
                continue
            }
            guard filenamePart == assetName else { continue }
            matches.append(hash.lowercased())
        }
        if matches.isEmpty {
            throw AppUpdateError.invalidRelease("SHA256SUMS.txt 缺少 \(assetName) 的校验条目")
        }
        if matches.count > 1 {
            throw AppUpdateError.invalidRelease("SHA256SUMS.txt 包含重复的 \(assetName) 校验条目")
        }
        return matches[0]
    }

    /// 跨线程记录任务取消请求，供专用哈希队列在每个分块间轮询。
    private final class CancellationFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var cancelled = false

        /// 标记任务已取消。
        func cancel() {
            lock.lock()
            cancelled = true
            lock.unlock()
        }

        /// 是否已收到取消请求。
        var isCancelled: Bool {
            lock.lock()
            defer { lock.unlock() }
            return cancelled
        }
    }
}
