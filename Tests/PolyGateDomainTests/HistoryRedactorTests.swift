import XCTest
import PolyGateDomain

final class HistoryRedactorTests: XCTestCase {
    private func makeRecord(
        prompt: String = "hello",
        output: String = "world",
        error: GatewayError? = nil
    ) throws -> CallHistoryRecord {
        let createdAt = Date(timeIntervalSince1970: 1_000)
        let finishedAt = Date(timeIntervalSince1970: 1_002)
        let snapshot = InvocationSnapshot(
            id: "inv-1",
            rootID: "inv-1",
            targetAgentID: "agent-a",
            path: ["agent-a"],
            cwd: "/tmp",
            prompt: prompt,
            model: "model-x",
            state: error == nil ? .completed : .failed,
            output: output,
            stopReason: error == nil ? "end_turn" : nil,
            error: error,
            createdAt: createdAt,
            updatedAt: finishedAt,
            finishedAt: finishedAt
        )
        return try XCTUnwrap(CallHistoryRecord(
            snapshot: snapshot,
            targetAgentName: "Agent A",
            usage: nil
        ))
    }

    func testRedactsPrefixedKeysJWTPrivateKeyAndAssignments() throws {
        let bearerKey = "sk-proj-BearerKeyForPriorityTest1234"
        let bareKey = "sk-proj-BareKeyValueForTest56789012"
        let jwt = "eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxMjM0NTY3ODkwIn0.signatureValue1234"
        let pem = "-----BEGIN RSA PRIVATE KEY-----\nMIIEowIBAAKCAQEA1234567890\n-----END RSA PRIVATE KEY-----"
        let stderrTail = "db_password=LegacyPassw0rd123\napi_key: \"MY_SECRET_KEY_12345\""
        let record = try makeRecord(
            prompt: "Authorization: Bearer \(bearerKey) and key \(bareKey)",
            output: "token \(jwt)",
            error: GatewayError(
                code: .agentError,
                message: pem,
                stderrTail: stderrTail
            )
        )

        let redacted = HistoryRedactor().redact(record)

        XCTAssertEqual(
            redacted.prompt,
            "Authorization: Bearer [REDACTED:TOKEN:1] and key [REDACTED:API_KEY:1]"
        )
        XCTAssertEqual(redacted.output, "token [REDACTED:TOKEN:2]")
        XCTAssertEqual(redacted.error?.message, "[REDACTED:PRIVATE_KEY:1]")
        XCTAssertEqual(
            redacted.error?.stderrTail,
            "db_password=[REDACTED:PASSWORD:1]\napi_key: \"[REDACTED:API_KEY:2]\""
        )
        XCTAssertEqual(redacted.error?.code, .agentError)
        XCTAssertFalse(redacted.prompt.contains(bearerKey))
        XCTAssertFalse(redacted.prompt.contains(bareKey))
        XCTAssertFalse(redacted.output.contains(jwt))
        XCTAssertFalse(redacted.error?.message.contains(pem) ?? true)
        XCTAssertFalse(redacted.error?.stderrTail?.contains("LegacyPassw0rd123") ?? true)
        XCTAssertFalse(redacted.error?.stderrTail?.contains("MY_SECRET_KEY_12345") ?? true)
        XCTAssertEqual(redacted.id, record.id)
        XCTAssertEqual(redacted.schemaVersion, record.schemaVersion)
    }

    func testSameSecretInPromptAndOutputSharesOnePlaceholder() throws {
        let secret = "SHARED_SECRET_VALUE_12345"
        let record = try makeRecord(
            prompt: "api_key = \(secret)",
            output: "token=\(secret)"
        )

        let redacted = HistoryRedactor().redact(record)

        XCTAssertEqual(redacted.prompt, "api_key = [REDACTED:API_KEY:1]")
        XCTAssertEqual(redacted.output, "token=[REDACTED:API_KEY:1]")
        XCTAssertFalse(redacted.prompt.contains(secret))
        XCTAssertFalse(redacted.output.contains(secret))
    }

    func testRedactionIsIdempotentAndSkipsExistingPlaceholders() throws {
        let record = try makeRecord(
            prompt: "api_key = \"MY_SECRET_KEY_12345\" keep [REDACTED:TOKEN:7]",
            output: "already [REDACTED:PASSWORD:3] and nothing else"
        )
        let redactor = HistoryRedactor()
        let first = redactor.redact(record)
        let second = redactor.redact(first)

        XCTAssertEqual(
            first.prompt,
            "api_key = \"[REDACTED:API_KEY:1]\" keep [REDACTED:TOKEN:7]"
        )
        XCTAssertEqual(first.output, record.output)
        XCTAssertEqual(second, first)
    }

    func testUrlPasswordOnlyIsRedacted() throws {
        let record = try makeRecord(
            prompt: "postgres://alice:dbpassword123@db.example.com/app"
        )

        let redacted = HistoryRedactor().redact(record)

        XCTAssertEqual(
            redacted.prompt,
            "postgres://alice:[REDACTED:PASSWORD:1]@db.example.com/app"
        )
        XCTAssertFalse(redacted.prompt.contains("dbpassword123"))
    }

    func testUnclosedPrivateKeyBlockRedactsToEnd() throws {
        let record = try makeRecord(
            prompt: "before\n-----BEGIN OPENSSH PRIVATE KEY-----\nsecret body\nmore"
        )

        let redacted = HistoryRedactor().redact(record)

        XCTAssertEqual(redacted.prompt, "before\n[REDACTED:PRIVATE_KEY:1]")
        XCTAssertFalse(redacted.prompt.contains("BEGIN OPENSSH"))
        XCTAssertFalse(redacted.prompt.contains("secret body"))
    }

    func testQuotedAssignmentPreservesQuotesAndSkipsShortValues() throws {
        let input = [
            "api_key = \"MY_SECRET_KEY_12345\"",
            "token_count = 5",
            "max_tokens=100000000",
            "let x = \"hello\"",
            "api_key = \"\"",
            "token=short"
        ].joined(separator: "\n")
        let record = try makeRecord(prompt: input)

        let redacted = HistoryRedactor().redact(record)

        let expected = [
            "api_key = \"[REDACTED:API_KEY:1]\"",
            "token_count = 5",
            "max_tokens=100000000",
            "let x = \"hello\"",
            "api_key = \"\"",
            "token=short"
        ].joined(separator: "\n")
        XCTAssertEqual(redacted.prompt, expected)
    }

    func testPrivateKeyInsideQuotedAssignmentFullyRedactsBody() throws {
        let body = "MIIEfakebodyline"
        let pem = """
        -----BEGIN RSA PRIVATE KEY-----
        \(body)
        -----END RSA PRIVATE KEY-----
        """
        let record = try makeRecord(prompt: "private_key: \"\(pem)\"")

        let redacted = HistoryRedactor().redact(record)

        XCTAssertEqual(redacted.prompt, "private_key: \"[REDACTED:PRIVATE_KEY:1]\"")
        XCTAssertFalse(redacted.prompt.contains(body))
        XCTAssertFalse(redacted.prompt.contains("BEGIN RSA PRIVATE KEY"))
    }

    func testOrdinaryCodeAndURLsAreUnchanged() throws {
        let input = [
            "let x = 1",
            "https://example.com/a",
            "https://example.com:8443/a",
            "hello world"
        ].joined(separator: "\n")
        let record = try makeRecord(prompt: input, output: input)

        let redacted = HistoryRedactor().redact(record)

        XCTAssertEqual(redacted, record)
    }
}
