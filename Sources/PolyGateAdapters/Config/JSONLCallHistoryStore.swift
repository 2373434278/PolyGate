import Foundation
import os
import PolyGateCore
import PolyGateDomain

/// 以 JSON Lines 文件持久化调用历史的存储实现。
///
/// 所有读写都在 actor 内串行执行：未达到上限时追加单行并 `fsync`；达到上限时裁剪
/// 最旧记录并以原子替换重写整个文件。文件位于数据目录下的
/// `history.jsonl`，目录 0700、文件 0600。损坏或版本不符的行在读取时跳过。
/// 写入与首次加载都会经 `HistoryRedactor` 脱敏密钥，旧文件在首次加载时原地重写。
public actor JSONLCallHistoryStore: CallHistoryRecording, CallHistoryReading {
    /// 历史文件名。
    public static let fileName = "history.jsonl"
    /// 默认最多保留的记录条数。
    public static let defaultMaximumRecords = 5000

    /// 数据目录（`history.jsonl` 所在目录）。
    private let dataDirectory: URL
    /// 历史文件 URL。
    private let fileURL: URL
    /// 最多保留的记录条数；始终大于 0。
    private let maximumRecords: Int
    /// 落盘前与旧数据迁移使用的密钥脱敏策略。
    private let redactor: HistoryRedactor
    /// 已加载记录缓存；`nil` 表示尚未从磁盘加载。
    private var records: [CallHistoryRecord]?
    /// actor 内串行复用的记录编码器。
    private let encoder: JSONEncoder
    /// actor 内串行复用的记录解码器。
    private let decoder: JSONDecoder
    /// 调用历史日志器。
    private let logger = Logger(subsystem: "dev.polygate.app", category: "call-history")

    /// 创建存储实例。
    ///
    /// - Parameters:
    ///   - dataDirectory: 存放 `history.jsonl` 的数据目录。
    ///   - maximumRecords: 最多保留的记录条数；小于 1 时按 1 处理。
    ///   - redactor: 落盘前与旧数据迁移使用的密钥脱敏策略。
    public init(
        dataDirectory: URL,
        maximumRecords: Int = defaultMaximumRecords,
        redactor: HistoryRedactor = HistoryRedactor()
    ) {
        self.dataDirectory = dataDirectory
        self.fileURL = dataDirectory.appendingPathComponent(Self.fileName)
        self.maximumRecords = max(1, maximumRecords)
        self.redactor = redactor
        self.encoder = Self.makeEncoder()
        self.decoder = Self.makeDecoder()
    }

    /// 读取全部持久化记录（按写入顺序）。
    ///
    /// 首次调用会从磁盘懒加载并跳过损坏行、版本不符行与重复 id 的旧记录；
    /// 目录不存在时会创建（0700）。旧记录中含未脱敏密钥时会在首次加载时原子
    /// 重写脱敏后的文件，重写失败抛出 `ConfigStoreError.io` 且不标记为已加载，
    /// 后续调用可重试。
    public func load() async throws -> [CallHistoryRecord] {
        try ensureLoaded()
        return records ?? []
    }

    /// 追加一条记录。
    ///
    /// 未达到上限且 id 不重复时追加单行；达到上限或替换重复 id 时裁剪最旧记录并
    /// 原子重写文件，保证磁盘与缓存内容一致。记录在落盘前先经 `HistoryRedactor`
    /// 脱敏。写入失败时抛出错误且缓存与磁盘内容保持原状。
    public func append(_ record: CallHistoryRecord) async throws {
        try ensureLoaded()
        let redacted = redactor.redact(record)
        let cached = records ?? []
        var base = cached
        let hasDuplicate = base.contains { $0.id == redacted.id }
        if hasDuplicate {
            base.removeAll { $0.id == redacted.id }
        }
        if !hasDuplicate, base.count < maximumRecords {
            var line = try encoder.encode(redacted)
            line.append(0x0A)
            try AtomicFileStore.appendLine(line, to: fileURL)
            records = base + [redacted]
        } else {
            let trimmed = Array((base + [redacted]).suffix(maximumRecords))
            var payload = Data()
            for item in trimmed {
                payload.append(try encoder.encode(item))
                payload.append(0x0A)
            }
            try AtomicFileStore.atomicWrite(payload, to: fileURL)
            records = trimmed
        }
    }

    /// 首次访问时创建目录、读取文件并建立缓存；成功后标记已加载。
    private func ensureLoaded() throws {
        guard records == nil else { return }
        try AtomicFileStore.ensureDirectory(dataDirectory)
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            records = []
            return
        }
        let data: Data
        do {
            data = try Data(contentsOf: fileURL, options: .mappedIfSafe)
        } catch {
            throw ConfigStoreError.io(
                file: Self.fileName,
                reason: error.localizedDescription
            )
        }
        let decoder = self.decoder
        var decoded: [CallHistoryRecord] = []
        var invalidLineCount = 0
        var unsupportedVersionCount = 0
        for rawLine in data.split(separator: 0x0A, omittingEmptySubsequences: false) {
            var line = rawLine
            if line.last == 0x0D { line = line.dropLast() }
            guard !line.isEmpty,
                  !line.allSatisfy({ $0 == 0x20 || $0 == 0x09 }) else { continue }
            do {
                let record = try decoder.decode(CallHistoryRecord.self, from: Data(line))
                guard record.schemaVersion == CallHistoryRecord.currentSchemaVersion else {
                    unsupportedVersionCount += 1
                    continue
                }
                decoded.append(record)
            } catch {
                invalidLineCount += 1
            }
        }
        if invalidLineCount > 0 || unsupportedVersionCount > 0 {
            logger.warning(
                "调用历史读取跳过 \(invalidLineCount, privacy: .public) 行损坏记录与 \(unsupportedVersionCount, privacy: .public) 行版本不符记录"
            )
        }
        // 重复 id 保留最后出现的记录，并维持其较后的原始位置；单次反向扫描避免 O(n²)。
        var seenIDs = Set<String>()
        var deduplicatedReversed: [CallHistoryRecord] = []
        for record in decoded.reversed() where seenIDs.insert(record.id).inserted {
            deduplicatedReversed.append(record)
        }
        var loaded = Array(deduplicatedReversed.reversed())
        if loaded.count > maximumRecords {
            loaded = Array(loaded.suffix(maximumRecords))
        }
        let migrated = loaded.map { redactor.redact($0) }
        // 损坏/重复/裁剪/脱敏或缺少结尾换行时重写规范化文件，避免后续追加粘到残缺行上；
        // 仅版本不符且仍有可读记录时重写，全部记录均版本不符时保留原文件，避免回退后清空历史。
        let hasUnterminatedLastLine = !data.isEmpty && data.last != 0x0A
        let needsRewrite = invalidLineCount > 0
            || hasUnterminatedLastLine
            || decoded.count != loaded.count
            || migrated != loaded
            || (unsupportedVersionCount > 0 && !loaded.isEmpty)
        if needsRewrite {
            do {
                var payload = Data()
                for record in migrated {
                    payload.append(try encoder.encode(record))
                    payload.append(0x0A)
                }
                try AtomicFileStore.atomicWrite(payload, to: fileURL)
            } catch let error as ConfigStoreError {
                throw error
            } catch {
                throw ConfigStoreError.io(
                    file: Self.fileName,
                    reason: error.localizedDescription
                )
            }
        }
        records = migrated
    }

    /// 构造记录编码器：毫秒时间戳、键排序、不 pretty-print。
    private static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }

    /// 构造记录解码器：毫秒时间戳，与编码器对称。
    private static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        return decoder
    }
}
