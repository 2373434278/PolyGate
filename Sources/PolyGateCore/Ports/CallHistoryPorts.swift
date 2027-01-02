import Foundation
import PolyGateDomain

/// 追加单条调用历史的写入端口。
public protocol CallHistoryRecording: Sendable {
    /// 持久化一条终态调用记录。
    ///
    /// 实现必须串行写入，并在失败时抛出错误；调用方不得吞错后假定成功。
    ///
    /// - Parameter record: 待写入的终态调用记录。
    func append(_ record: CallHistoryRecord) async throws
}

/// 读取全部已持久化调用记录的端口。
public protocol CallHistoryReading: Sendable {
    /// 读取全部持久化记录。
    ///
    /// - Returns: 按写入顺序返回的记录；损坏或版本不符的行由实现跳过。
    func load() async throws -> [CallHistoryRecord]
}
