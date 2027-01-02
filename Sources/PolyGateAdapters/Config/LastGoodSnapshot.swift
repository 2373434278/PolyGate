import Foundation
import os
import PolyGateDomain

/// last-good 快照的共享实现：启动损坏恢复与最佳努力刷新。
///
/// 统一 `config.json` 与 `agents.json` 的错误分类、验证顺序、备份顺序与 I/O 失败策略，
/// 避免两个仓库各自维护时出现行为漂移。
enum LastGoodSnapshot {
    /// 记录快照维护失败（不阻断主流程）。
    private static let logger = Logger(subsystem: "dev.polygate.app", category: "config")

    /// 读取并校验 last-good；有效时先备份损坏主文件，再原子恢复主文件。
    ///
    /// 仅应由内容损坏路径调用；last-good 缺失/无效、备份或恢复失败时记录脱敏日志并交回原错误，
    /// 且不覆盖主文件。
    /// - Parameters:
    ///   - originalError: 主文件最初的内容损坏错误。
    ///   - file: 受保护的数据文件标识。
    ///   - lastGoodURL: last-good 快照路径。
    ///   - mainURL: 主文件路径。
    ///   - decode: 对 last-good 字节执行与主文件相同的解码与内容校验。
    ///   - backupCorruptFile: 把损坏主文件复制为备份并返回备份 URL。
    ///   - restore: 用 last-good 字节原子恢复主文件。
    ///   - Returns: 恢复后的值与可选恢复提示；主文件在备份前消失时只恢复 last-good，提示为 nil。
    /// - Throws: 原损坏错误；last-good 不可读或无效、备份或恢复失败时仍抛 `originalError`。
    static func recover<Value>(
        originalError: ConfigStoreError,
        file: MonitoredDataFile,
        lastGoodURL: URL,
        mainURL: URL,
        decode: (Data) throws -> Value,
        backupCorruptFile: (URL) throws -> URL?,
        restore: (Data, URL) throws -> Void
    ) throws -> (value: Value, notice: FileRecoveryNotice?) {
        let lastGoodData: Data
        do {
            lastGoodData = try Data(contentsOf: lastGoodURL)
        } catch {
            // last-good 不可读视为没有可用快照，交回原损坏错误；记录原因便于诊断。
            Self.logger.error(
                "\(file.rawValue, privacy: .public) last-good 快照不可读：\(SensitiveText.errorDescription(error), privacy: .public)"
            )
            throw originalError
        }
        let recovered: Value
        do {
            recovered = try decode(lastGoodData)
        } catch {
            Self.logger.error(
                "\(file.rawValue, privacy: .public) last-good 快照无法用于恢复：\(SensitiveText.errorDescription(error), privacy: .public)"
            )
            throw originalError
        }
        let backup: URL?
        do {
            backup = try backupCorruptFile(mainURL)
        } catch {
            logFailure(file: file, operation: "损坏文件备份失败", error: error)
            throw originalError
        }
        guard let backup else {
            Self.logger.error(
                "\(file.rawValue, privacy: .public) 损坏主文件在恢复期间消失，改为仅恢复 last-good 快照"
            )
            do {
                try restore(lastGoodData, mainURL)
            } catch {
                logFailure(file: file, operation: "last-good 恢复主文件失败", error: error)
                throw originalError
            }
            return (recovered, nil)
        }
        do {
            try restore(lastGoodData, mainURL)
        } catch {
            logFailure(file: file, operation: "last-good 恢复主文件失败", error: error)
            throw originalError
        }
        return (
            recovered,
            FileRecoveryNotice(file: file, backupFileName: backup.lastPathComponent)
        )
    }

    /// 记录快照维护失败；调用方仅作诊断，不阻断主流程。
    /// - Parameters:
    ///   - file: 受保护的数据文件标识。
    ///   - operation: 失败动作描述。
    ///   - error: 原始错误；写入日志前统一脱敏。
    static func logFailure(file: MonitoredDataFile, operation: String, error: any Error) {
        Self.logger.error(
            "\(file.rawValue, privacy: .public) \(operation)：\(SensitiveText.errorDescription(error), privacy: .public)"
        )
    }

    /// last-good 已与有效数据一致时跳过写入；快照维护失败只记录脱敏日志。
    /// - Parameters:
    ///   - data: 已通过校验的完整文件字节。
    ///   - lastGoodURL: last-good 快照路径。
    ///   - file: 受保护的数据文件标识（用于日志文件名）。
    ///   - write: 原子写入实现。
    static func refreshBestEffort(
        data: Data,
        lastGoodURL: URL,
        file: MonitoredDataFile,
        write: (Data, URL) throws -> Void
    ) {
        do {
            let existing = try? Data(contentsOf: lastGoodURL)
            guard existing != data else { return }
            try write(data, lastGoodURL)
        } catch {
            Self.logger.error(
                "无法更新 \(file.rawValue, privacy: .public) last-good 快照：\(SensitiveText.errorDescription(error), privacy: .public)"
            )
        }
    }
}
