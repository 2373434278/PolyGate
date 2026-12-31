import CryptoKit
import Foundation
import PolyGateCore

/// `SHA256SUMS.txt` 解析与 zip 流式哈希计算。
public enum UpdateChecksums {
    /// 分块读取文件并计算 SHA-256 十六进制摘要（小写），每块 1 MiB，不整文件载入内存。
    /// - Parameter fileURL: 待计算文件路径。
    /// - Returns: 64 个字符的小写十六进制摘要。
    /// - Throws: `AppUpdateError.io`（打开或读取文件失败）。
    public static func sha256Hex(of fileURL: URL) throws -> String {
        guard let handle = try? FileHandle(forReadingFrom: fileURL) else {
            throw AppUpdateError.io("无法打开文件计算校验值: \(fileURL.path)")
        }
        defer { try? handle.close() }
        var hasher = SHA256()
        let chunkSize = 1024 * 1024
        do {
            while true {
                guard let data = try handle.read(upToCount: chunkSize), !data.isEmpty else { break }
                hasher.update(data: data)
            }
        } catch {
            throw AppUpdateError.io("读取文件计算校验值失败: \(error.localizedDescription)")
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
        guard let text = String(data: checksumData, encoding: .utf8) else {
            throw AppUpdateError.invalidRelease("SHA256SUMS.txt 不是有效 UTF-8")
        }
        var matches: [String] = []
        for rawLine in text.split(whereSeparator: { $0 == "\n" || $0 == "\r" }) {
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
}
