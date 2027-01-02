import XCTest
import PolyGateDomain
@testable import PolyGateAdapters

final class CallHistoryStoreTests: XCTestCase {
    private var tempDirectory: URL!

    override func setUp() {
        super.setUp()
        tempDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("call-history-tests-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDown() {
        if let tempDirectory {
            // 临时目录清理失败不影响断言结果。
            try? FileManager.default.removeItem(at: tempDirectory)
        }
        tempDirectory = nil
        super.tearDown()
    }

    private func makeRecord(
        id: String,
        target: String = "agent-a",
        state: InvocationState = .completed,
        prompt: String = "hello",
        output: String = "world",
        createdAt: Date = Date(timeIntervalSince1970: 1_000),
        finishedAt: Date = Date(timeIntervalSince1970: 1_002)
    ) throws -> CallHistoryRecord {
        let snapshot = InvocationSnapshot(
            id: id,
            rootID: id,
            targetAgentID: target,
            path: [target],
            cwd: "/tmp",
            prompt: prompt,
            model: "model-x",
            state: state,
            output: output,
            stopReason: "end_turn",
            createdAt: createdAt,
            updatedAt: finishedAt,
            finishedAt: finishedAt
        )
        return try XCTUnwrap(CallHistoryRecord(
            snapshot: snapshot,
            targetAgentName: "Agent A",
            usage: ContextUsageSnapshot(
                used: 1200,
                size: 200_000,
                model: "model-x",
                costAmount: 0.01,
                currency: "USD",
                updatedAt: Date(timeIntervalSince1970: 1_001)
            )
        ))
    }

    private var historyURL: URL {
        tempDirectory.appendingPathComponent(JSONLCallHistoryStore.fileName)
    }

    func testAppendCreatesPrivateFileAndReloadsEquivalentRecordInNewInstance() async throws {
        let record = try makeRecord(id: "inv-1")
        let store = JSONLCallHistoryStore(dataDirectory: tempDirectory, maximumRecords: 10)
        try await store.append(record)
        XCTAssertEqual(historyURL.lastPathComponent, "history.jsonl")

        let directoryAttributes = try FileManager.default.attributesOfItem(atPath: tempDirectory.path)
        XCTAssertEqual((directoryAttributes[.posixPermissions] as? NSNumber)?.intValue, 0o700)
        let fileAttributes = try FileManager.default.attributesOfItem(atPath: historyURL.path)
        XCTAssertEqual((fileAttributes[.posixPermissions] as? NSNumber)?.intValue, 0o600)

        let reloaded = try await JSONLCallHistoryStore(dataDirectory: tempDirectory, maximumRecords: 10).load()
        XCTAssertEqual(reloaded, [record])
    }

    func testCorruptAndTruncatedLinesAreSkipped() async throws {
        let first = try makeRecord(id: "inv-1", output: "first")
        let second = try makeRecord(id: "inv-2", output: "second")
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970
        encoder.outputFormatting = [.sortedKeys]
        var data = Data()
        data.append(try encoder.encode(first))
        data.append(Data("\nnot-json-at-all\n{\"schemaVersion\":1,\"id\":\"broken\"\n".utf8))
        data.append(try encoder.encode(second))
        data.append(Data("\n".utf8))
        try FileManager.default.createDirectory(at: tempDirectory, withIntermediateDirectories: true)
        try data.write(to: historyURL)

        let records = try await JSONLCallHistoryStore(dataDirectory: tempDirectory).load()
        XCTAssertEqual(records, [first, second])
    }

    /// 仅含未知 schemaVersion 的记录不得在加载时被改写为空文件，保留原文件供回退版本读取。
    func testUnknownSchemaVersionPreservesHistoryFileWhenNoReadableRecords() async throws {
        let record = try makeRecord(id: "inv-future")
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(record)) as? [String: Any])
        var future = object
        future["schemaVersion"] = CallHistoryRecord.currentSchemaVersion + 1
        let futureData = try JSONSerialization.data(withJSONObject: future, options: [.sortedKeys])
        var payload = futureData
        payload.append(0x0A)
        try FileManager.default.createDirectory(at: tempDirectory, withIntermediateDirectories: true)
        try payload.write(to: historyURL)

        let loaded = try await JSONLCallHistoryStore(dataDirectory: tempDirectory).load()

        XCTAssertTrue(loaded.isEmpty)
        XCTAssertEqual(try Data(contentsOf: historyURL), payload)
    }

    func testLoadRewritesInvalidAndUnterminatedLinesBeforeSubsequentAppend() async throws {
        let first = try makeRecord(id: "inv-1", output: "first")
        let second = try makeRecord(id: "inv-2", output: "second")
        let third = try makeRecord(id: "inv-3", output: "third")
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970
        encoder.outputFormatting = [.sortedKeys]
        var data = Data()
        data.append(try encoder.encode(first))
        data.append(Data("\n{broken\n".utf8))
        data.append(try encoder.encode(second))
        try FileManager.default.createDirectory(at: tempDirectory, withIntermediateDirectories: true)
        try data.write(to: historyURL)

        let store = JSONLCallHistoryStore(dataDirectory: tempDirectory)
        let records = try await store.load()
        XCTAssertEqual(records, [first, second])
        let rewritten = try Data(contentsOf: historyURL)
        XCTAssertFalse(rewritten.contains(Data("{broken".utf8)))
        XCTAssertEqual(rewritten.last, 0x0A)

        try await store.append(third)
        let reloaded = try await JSONLCallHistoryStore(dataDirectory: tempDirectory).load()
        XCTAssertEqual(reloaded, [first, second, third])
    }

    func testDuplicateIDKeepsLaterRecord() async throws {
        let store = JSONLCallHistoryStore(dataDirectory: tempDirectory)
        let first = try makeRecord(id: "same", output: "old")
        let second = try makeRecord(id: "same", output: "new")
        try await store.append(first)
        try await store.append(second)
        let records = try await store.load()
        XCTAssertEqual(records.count, 1)
        XCTAssertEqual(records.first?.output, "new")
    }

    func testExceedingMaximumRecordsTrimsOldestAndRewritesAtomically() async throws {
        let store = JSONLCallHistoryStore(dataDirectory: tempDirectory, maximumRecords: 3)
        let records = try (1...4).map { try makeRecord(id: "inv-\($0)", output: "out-\($0)") }
        for record in records {
            try await store.append(record)
        }
        let expected = Array(records.suffix(3))
        let loaded = try await store.load()
        XCTAssertEqual(loaded.map(\.id), expected.map(\.id))
        let reloaded = try await JSONLCallHistoryStore(dataDirectory: tempDirectory, maximumRecords: 3).load()
        XCTAssertEqual(reloaded.map(\.id), expected.map(\.id))
    }

    func testEmptyDirectoryLoadsEmptyWithoutCreatingFileThenAppendCreatesIt() async throws {
        let store = JSONLCallHistoryStore(dataDirectory: tempDirectory)
        let empty = try await store.load()
        XCTAssertTrue(empty.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: historyURL.path))

        let record = try makeRecord(id: "inv-1")
        try await store.append(record)
        XCTAssertTrue(FileManager.default.fileExists(atPath: historyURL.path))
        let loaded = try await JSONLCallHistoryStore(dataDirectory: tempDirectory).load()
        XCTAssertEqual(loaded, [record])
    }

    func testMalformedLineSkippedWhileValidLinesSurviveNewInstance() async throws {
        let store = JSONLCallHistoryStore(dataDirectory: tempDirectory)
        let record = try makeRecord(id: "inv-ok")
        try await store.append(record)
        try AtomicFileStore.appendLine(Data("garbage\n".utf8), to: historyURL)
        let loaded = try await JSONLCallHistoryStore(dataDirectory: tempDirectory).load()
        XCTAssertEqual(loaded, [record])
    }

    func testAppendRedactsSecretsBeforePersistingAndOnReload() async throws {
        let promptSecret = "MY_SECRET_KEY_12345"
        let bearerToken = "BearerTokenValue1234567890"
        let record = try makeRecord(
            id: "inv-secret",
            prompt: "api_key=\(promptSecret)",
            output: "Authorization: Bearer \(bearerToken)"
        )
        let store = JSONLCallHistoryStore(dataDirectory: tempDirectory, maximumRecords: 10)
        try await store.append(record)

        let rawFile = try String(contentsOf: historyURL, encoding: .utf8)
        XCTAssertFalse(rawFile.contains(promptSecret))
        XCTAssertFalse(rawFile.contains(bearerToken))
        XCTAssertTrue(rawFile.contains("[REDACTED:API_KEY:1]"))
        XCTAssertTrue(rawFile.contains("[REDACTED:TOKEN:1]"))

        let reloaded = try await JSONLCallHistoryStore(dataDirectory: tempDirectory, maximumRecords: 10)
            .load()
        XCTAssertEqual(reloaded.count, 1)
        XCTAssertEqual(reloaded.first?.prompt, "api_key=[REDACTED:API_KEY:1]")
        XCTAssertEqual(reloaded.first?.output, "Authorization: Bearer [REDACTED:TOKEN:1]")
        XCTAssertFalse(reloaded.first?.prompt.contains(promptSecret) ?? true)
        XCTAssertFalse(reloaded.first?.output.contains(bearerToken) ?? true)
    }

    func testLegacyUnredactedHistoryIsRewrittenOnLoad() async throws {
        let promptSecret = "LEGACY_SECRET_12345"
        let bearerToken = "LegacyBearerToken1234567890"
        let record = try makeRecord(
            id: "inv-legacy",
            prompt: "api_key = \"\(promptSecret)\"",
            output: "Authorization: Bearer \(bearerToken)"
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970
        encoder.outputFormatting = [.sortedKeys]
        var legacyData = try encoder.encode(record)
        legacyData.append(0x0A)
        try FileManager.default.createDirectory(at: tempDirectory, withIntermediateDirectories: true)
        try legacyData.write(to: historyURL)

        let store = JSONLCallHistoryStore(dataDirectory: tempDirectory, maximumRecords: 10)
        let loaded = try await store.load()
        XCTAssertEqual(loaded.count, 1)
        XCTAssertEqual(loaded.first?.prompt, "api_key = \"[REDACTED:API_KEY:1]\"")
        XCTAssertEqual(loaded.first?.output, "Authorization: Bearer [REDACTED:TOKEN:1]")
        XCTAssertFalse(loaded.first?.prompt.contains(promptSecret) ?? true)
        XCTAssertFalse(loaded.first?.output.contains(bearerToken) ?? true)

        let rewritten = try String(contentsOf: historyURL, encoding: .utf8)
        XCTAssertFalse(rewritten.contains(promptSecret))
        XCTAssertFalse(rewritten.contains(bearerToken))
        XCTAssertTrue(rewritten.contains("[REDACTED:API_KEY:1]"))
        XCTAssertTrue(rewritten.contains("[REDACTED:TOKEN:1]"))

        let secondLoaded = try await JSONLCallHistoryStore(dataDirectory: tempDirectory, maximumRecords: 10)
            .load()
        XCTAssertEqual(secondLoaded, loaded)
    }
}
