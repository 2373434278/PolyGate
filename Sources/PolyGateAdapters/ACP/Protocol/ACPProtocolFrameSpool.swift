import Foundation
import PolyGateDomain

/// 协议帧构造器：统一处理空帧、解析摘要、发送方向脱敏与超长截断。
enum ACPProtocolFrameBuilder {
    /// 单帧载荷上限（字节）；超出时截断并追加说明。
    static let maxPayloadBytes = ProtocolFramePayload.maxBytes

    /// 从原始 JSON-RPC 载荷构造协议帧；空内容返回 nil。
    static func make(invocationID: String, direction: ProtocolDirection, payload: Data) -> ProtocolFrame? {
        let rawText = String(decoding: payload, as: UTF8.self)
            .trimmingCharacters(in: .newlines)
        guard !rawText.isEmpty else { return nil }
        var summary = ""
        var displayText = rawText
        if let data = rawText.data(using: .utf8),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            summary = ACPProtocolFrameFormatter.frameSummary(obj)
            if direction == .send {
                if let redacted = try? JSONSerialization.data(
                    withJSONObject: ACPProtocolFrameFormatter.redactSensitiveProtocolValues(obj),
                    options: [.sortedKeys]
                ),
                let redactedText = String(data: redacted, encoding: .utf8) {
                    displayText = redactedText
                } else {
                    // 脱敏失败时回退为占位文本，绝不把原文（可能含凭据）写入帧载荷。
                    displayText = "[redacted protocol frame]"
                }
            }
        } else if direction == .send {
            // 无法解析为单个 JSON 对象时同样失败即关闭，避免未脱敏原文泄漏。
            displayText = "[redacted protocol frame]"
        }
        let text = ProtocolFramePayload.capped(displayText, limit: maxPayloadBytes)
        return ProtocolFrame(
            invocationID: invocationID,
            channel: .acp,
            direction: direction,
            payload: text,
            summary: summary
        )
    }
}

/// 有界协议帧 FIFO 队列：保留最近 1024 帧，消费时批量压缩已消费前缀。
struct ACPProtocolFrameSpool {
    /// 队列可保留的待转发帧上限。
    static let maxQueuedFrames = 1024

    private var frames: [ProtocolFrame] = []
    private var cursor = 0

    /// 入队一帧；先压缩已消费前缀，超出上限时丢弃最旧未消费帧。
    mutating func enqueue(_ frame: ProtocolFrame) {
        if cursor > 0 {
            frames.removeFirst(cursor)
            cursor = 0
        }
        frames.append(frame)
        if frames.count > Self.maxQueuedFrames {
            frames.removeFirst(frames.count - Self.maxQueuedFrames)
        }
    }

    /// 取出下一帧；队列为空返回 nil 并清空存储。
    mutating func dequeue() -> ProtocolFrame? {
        guard cursor < frames.count else {
            frames.removeAll(keepingCapacity: true)
            cursor = 0
            return nil
        }
        let frame = frames[cursor]
        cursor += 1
        if cursor == frames.count {
            frames.removeAll(keepingCapacity: true)
            cursor = 0
        } else if cursor > 256 {
            frames.removeFirst(cursor)
            cursor = 0
        }
        return frame
    }
}
