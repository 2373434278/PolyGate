import Foundation
import XCTest
@testable import PolyGateAdapters

/// ACP 协议纯工具测试：行分帧上限/EOF 残余行与协议帧敏感字段脱敏。
final class ACPProtocolUtilitiesTests: XCTestCase {
    // MARK: - ACPFramingBuffer

    func testFramingBufferAcceptsExactLimitAndRejectsOversizedLine() {
        var buffer = ACPFramingBuffer(maxLineBytes: 4)
        let exact = buffer.append(Data("abcd\n".utf8))
        XCTAssertEqual(exact.lines, [Data("abcd".utf8)])
        XCTAssertNil(exact.overflow)

        let overflowing = buffer.append(Data("abcde\n".utf8))
        XCTAssertTrue(overflowing.lines.isEmpty)
        XCTAssertEqual(overflowing.overflow, .line(limitBytes: 4))
    }

    func testFramingBufferReturnsCompleteLinesBeforeOversizedLine() {
        var buffer = ACPFramingBuffer(maxLineBytes: 4)
        let result = buffer.append(Data("ok\nabcdef\n".utf8))
        XCTAssertEqual(result.lines, [Data("ok".utf8)])
        XCTAssertEqual(result.overflow, .line(limitBytes: 4))
        // 超限后缓冲已重置，后续可继续分帧。
        XCTAssertEqual(buffer.append(Data("new\n".utf8)).lines, [Data("new".utf8)])
    }

    func testFramingBufferSplitsAcrossChunksAndRejectsUnterminatedOverflow() {
        var buffer = ACPFramingBuffer(maxLineBytes: 5)
        XCTAssertEqual(buffer.append(Data("ab".utf8)).lines, [])
        XCTAssertEqual(buffer.append(Data("cde\n".utf8)).lines, [Data("abcde".utf8)])
        XCTAssertEqual(buffer.append(Data()).lines, [])

        let unterminated = buffer.append(Data("123456".utf8))
        XCTAssertTrue(unterminated.lines.isEmpty)
        XCTAssertEqual(unterminated.overflow, .unterminated(limitBytes: 5))
    }

    func testFramingBufferFinishReturnsResidualLineAndClearsBuffer() {
        var buffer = ACPFramingBuffer(maxLineBytes: 8)
        XCTAssertEqual(buffer.append(Data("tail".utf8)).lines, [])
        let finished = buffer.finish()
        XCTAssertEqual(finished.line, Data("tail".utf8))
        XCTAssertNil(finished.overflow)
        let second = buffer.finish()
        XCTAssertNil(second.line)
        XCTAssertNil(second.overflow)
    }

    // MARK: - ACPProtocolFrameFormatter

    func testFrameSummaryIsSingleLineAndLengthCapped() {
        let summary = ACPProtocolFrameFormatter.frameSummary([
            "method": "tools/call\nInjected: Bearer secret-token",
            "id": 7
        ])
        XCTAssertFalse(summary.contains("\n"))
        XCTAssertLessThanOrEqual(summary.count, 256)

        let long = ACPProtocolFrameFormatter.frameSummary(["method": String(repeating: "a", count: 400)])
        XCTAssertEqual(long.count, 256)
    }

    func testSensitiveNameUsesTokenAwareMatching() {
        for name in ["Authorization", "X-Api-Key", "password", "private_key", "apiKey", "access_token", "token"] {
            XCTAssertTrue(ACPProtocolFrameFormatter.isSensitiveName(name), "应脱敏：\(name)")
        }
        for name in ["inputTokens", "maxTokens", "tokenCount", "Content-Type"] {
            XCTAssertFalse(ACPProtocolFrameFormatter.isSensitiveName(name), "不应脱敏：\(name)")
        }
    }

    func testRedactSensitiveProtocolValuesPreservesBenignFieldsAndNull() {
        let input: [String: Any] = [
            "X-Api-Key": "secret-key",
            "token": "secret-token",
            "inputTokens": 12,
            "private_key": NSNull(),
            "nested": [
                "Authorization": "Bearer abc",
                "maxTokens": 100
            ],
            "headers": [
                ["name": "Authorization", "value": "Bearer xyz"],
                ["name": "Content-Type", "value": "application/json"]
            ]
        ]
        let redacted = ACPProtocolFrameFormatter.redactSensitiveProtocolValues(input) as? [String: Any]
        XCTAssertEqual(redacted?["X-Api-Key"] as? String, "***")
        XCTAssertEqual(redacted?["token"] as? String, "***")
        XCTAssertEqual(redacted?["inputTokens"] as? Int, 12)
        XCTAssertTrue(redacted?["private_key"] is NSNull, "null 敏感值应保留为 null")

        let nested = redacted?["nested"] as? [String: Any]
        XCTAssertEqual(nested?["Authorization"] as? String, "***")
        XCTAssertEqual(nested?["maxTokens"] as? Int, 100)

        let headers = redacted?["headers"] as? [[String: Any]]
        XCTAssertEqual(headers?.first?["value"] as? String, "***")
        XCTAssertEqual(headers?.last?["value"] as? String, "application/json")
    }

    // MARK: - 边界与映射

    func testStderrTailBufferHandlesMaxIntLimitWithoutOverflow() {
        var buffer = ACPStderrTailBuffer(maxBytes: Int.max)
        buffer.append(Data("diagnostic".utf8))
        XCTAssertEqual(buffer.tail(characterLimit: 64), "diagnostic")
    }

    func testNoticeDetailIsTruncatedToFieldLimit() throws {
        let oversized = String(repeating: "x", count: 140_000)
        let notice = ACPPayloadMapper.mapNotice([
            "severity": .string("warning"),
            "title": .string("t"),
            "description": .string(oversized)
        ])
        let detail = try XCTUnwrap(notice.detail)
        XCTAssertLessThanOrEqual(detail.count, 128 * 1024)
        XCTAssertLessThan(detail.count, oversized.count)
        XCTAssertTrue(detail.hasPrefix(String(repeating: "x", count: 100)), "保留超大文本前缀")
    }

    func testNoticeMissingTitleIsLeftForUILayerFallback() {
        let notice = ACPPayloadMapper.mapNotice([
            "severity": .string("info"),
            "description": .string("detail")
        ])
        XCTAssertEqual(notice.title, "", "缺省标题应由 UI 按当前语言回退，适配层不硬编码中文")
    }
}
