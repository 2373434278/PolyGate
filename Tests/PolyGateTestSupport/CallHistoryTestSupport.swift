import Foundation
import PolyGateCore
import PolyGateDomain

/// 测试用调用历史存储：内存记录与可控写入失败。
public actor FakeCallHistoryStore: CallHistoryRecording, CallHistoryReading {
    private var records: [CallHistoryRecord]
    private let loadError: (any Error)?
    private let appendError: (any Error)?
    private var appendAttempts = 0

    /// 创建存储；传入 `appendError` 时每次写入都会抛出该错误且不入库，`loadError` 时读取失败。
    public init(
        records: [CallHistoryRecord] = [],
        loadError: (any Error)? = nil,
        appendError: (any Error)? = nil
    ) {
        self.records = records
        self.loadError = loadError
        self.appendError = appendError
    }

    /// 读取全部内存记录；构造时传入 `loadError` 时抛出该错误。
    public func load() async throws -> [CallHistoryRecord] {
        if let loadError { throw loadError }
        return records
    }

    /// 追加一条记录并累计尝试次数；构造时传入 `appendError` 时抛出且不入库。
    public func append(_ record: CallHistoryRecord) async throws {
        appendAttempts += 1
        if let appendError { throw appendError }
        records.append(record)
    }

    /// 当前内存中的记录。
    public func snapshot() -> [CallHistoryRecord] {
        records
    }

    /// 已尝试写入的次数。
    public func attemptCount() -> Int {
        appendAttempts
    }
}

/// 测试用调用历史写入错误。
public struct FakeCallHistoryError: Error, LocalizedError, Sendable {
    /// 错误描述文本。
    public let message: String

    /// 创建带自定义描述的测试错误。
    public init(message: String) {
        self.message = message
    }

    /// 本地化描述直接返回 `message`。
    public var errorDescription: String? { message }
}
