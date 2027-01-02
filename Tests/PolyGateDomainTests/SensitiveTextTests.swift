import Foundation
import XCTest
@testable import PolyGateDomain

final class SensitiveTextTests: XCTestCase {
    private let skToken = "sk-proj-ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789"
    private let githubToken = "ghp_ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghij"
    private let awsToken = "AKIAIOSFODNN7EXAMPLE"
    private let slackToken = "xoxb-1234567890-ABCDEFGHIJ"
    private let googleToken = "AIzaSyA1234567890abcdefghijklmnopqrstuv"
    private let jwtToken = "eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxMjM0NTY3ODkwIn0.abcdefghijklmnop"

    func testRedactsProviderKeysInArbitraryText() {
        let inputs: [(String, String, String)] = [
            ("调用失败 \(skToken) 结束", skToken, "[REDACTED:API_KEY:1]"),
            ("令牌 \(githubToken) 无效", githubToken, "[REDACTED:API_KEY:1]"),
            ("aws \(awsToken) rejected", awsToken, "[REDACTED:API_KEY:1]"),
            ("slack \(slackToken) expired", slackToken, "[REDACTED:API_KEY:1]"),
            ("google \(googleToken) denied", googleToken, "[REDACTED:API_KEY:1]"),
            ("jwt \(jwtToken) invalid", jwtToken, "[REDACTED:TOKEN:1]")
        ]
        for (input, secret, placeholder) in inputs {
            let output = SensitiveText.redacted("错误：" + input)
            XCTAssertFalse(output.contains(secret), output)
            XCTAssertTrue(output.contains(placeholder), output)
        }
    }

    func testRedactsAuthorizationUrlPasswordAndAssignments() {
        let bearer = "Authorization: Bearer abcdefghijklmnopqrstuvwxyz"
        let bearerOutput = SensitiveText.redacted(bearer)
        XCTAssertFalse(bearerOutput.contains("abcdefghijklmnopqrstuvwxyz"), bearerOutput)
        XCTAssertTrue(bearerOutput.contains("[REDACTED:TOKEN:1]"), bearerOutput)

        let url = "postgres://user:s3cretPassw0rd@db.example.com/app"
        let urlOutput = SensitiveText.redacted(url)
        XCTAssertFalse(urlOutput.contains("s3cretPassw0rd"), urlOutput)
        XCTAssertTrue(urlOutput.contains("postgres://user:[REDACTED:PASSWORD:1]@"), urlOutput)

        let assignment = "api_key=\"abcdefghijklmnop\" password=Sup3rSecretValue"
        let assignmentOutput = SensitiveText.redacted(assignment)
        XCTAssertFalse(assignmentOutput.contains("abcdefghijklmnop"), assignmentOutput)
        XCTAssertFalse(assignmentOutput.contains("Sup3rSecretValue"), assignmentOutput)
        XCTAssertTrue(assignmentOutput.contains("api_key=\"[REDACTED:API_KEY:1]\""), assignmentOutput)
        XCTAssertTrue(assignmentOutput.contains("password=[REDACTED:PASSWORD:1]"), assignmentOutput)

        let privateKey = "-----BEGIN RSA PRIVATE KEY-----\nMIIEowIBAAKCAQEA\n-----END RSA PRIVATE KEY-----"
        let keyOutput = SensitiveText.redacted(privateKey)
        XCTAssertFalse(keyOutput.contains("MIIEowIBAAKCAQEA"), keyOutput)
        XCTAssertTrue(keyOutput.contains("[REDACTED:PRIVATE_KEY:1]"), keyOutput)
    }

    func testSameSecretSharesPlaceholderWithinCall() {
        let text = "\(skToken) 与 \(skToken) 再次出现"
        let output = SensitiveText.redacted(text)
        XCTAssertFalse(output.contains(skToken), output)
        XCTAssertEqual(output.components(separatedBy: "[REDACTED:API_KEY:1]").count - 1, 2, output)
        XCTAssertFalse(output.contains("[REDACTED:API_KEY:2]"), output)
    }

    func testControlSequenceCannotSplitSecretBypass() {
        let split = "sk-\u{1B}[31mABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789"
        let output = SensitiveText.redacted(split)
        XCTAssertFalse(output.contains("ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789"), output)
        XCTAssertFalse(output.contains("\u{1B}"), output)
        XCTAssertTrue(output.contains("[REDACTED:API_KEY:1]"), output)

        let osc = "\u{1B}]0;window title\u{07}token=\(skToken)"
        let oscOutput = SensitiveText.redacted(osc)
        XCTAssertFalse(oscOutput.contains("\u{1B}"), oscOutput)
        XCTAssertFalse(oscOutput.contains("\u{07}"), oscOutput)
        XCTAssertFalse(oscOutput.contains(skToken), oscOutput)

        let bidi = "Bearer \u{202E}abcdefghijklmnopqrstuvwxyz\u{2066}"
        let bidiOutput = SensitiveText.redacted(bidi)
        XCTAssertFalse(bidiOutput.contains("\u{202E}"), bidiOutput)
        XCTAssertFalse(bidiOutput.contains("\u{2066}"), bidiOutput)
        XCTAssertFalse(bidiOutput.contains("abcdefghijklmnopqrstuvwxyz"), bidiOutput)
    }

    func testSingleLineRedactedRemovesNewlinesTabsAndControlCharacters() {
        let input = "line1\r\nline2\nline3\t\u{0001}\u{007F}\u{009B}\u{2028}line4\u{2029}line5 tail"
        let output = SensitiveText.singleLineRedacted(input)
        XCTAssertFalse(output.contains("\n"), output)
        XCTAssertFalse(output.contains("\r"), output)
        XCTAssertFalse(output.contains("\t"), output)
        XCTAssertFalse(output.contains("\u{001B}"), output)
        XCTAssertFalse(output.contains("\u{0001}"), output)
        XCTAssertFalse(output.contains("\u{007F}"), output)
        XCTAssertFalse(output.contains("\u{009B}"), output)
        XCTAssertFalse(output.contains("\u{2028}"), output)
        XCTAssertFalse(output.contains("\u{2029}"), output)
        XCTAssertTrue(output.contains("line1 line2 line3"), output)
        XCTAssertTrue(output.contains("line4 line5"), output)
    }

    func testUnterminatedControlSequencePreservesFollowingText() {
        let csi = SensitiveText.redacted("bad escape \u{1B}[\nsecond line \(skToken)")
        XCTAssertTrue(csi.contains("second line"), csi)
        XCTAssertFalse(csi.contains("\u{1B}"), csi)
        XCTAssertTrue(csi.contains("[REDACTED:API_KEY:1]"), csi)

        let osc = SensitiveText.redacted("bad osc \u{1B}]0;title\nthird line")
        XCTAssertTrue(osc.contains("third line"), osc)
        XCTAssertFalse(osc.contains("\u{1B}"), osc)

        let escNewline = SensitiveText.redacted("\u{1B}\nkept")
        XCTAssertTrue(escNewline.contains("kept"), escNewline)
        XCTAssertFalse(escNewline.contains("\u{1B}"), escNewline)
    }

    func testUnterminatedOSCStopsAtNonASCIITextAndPreservesBody() {
        let oscC1 = TermSafeText.stripControls("hello\u{009D}0;title=\u{4E16}\u{754C}world")
        XCTAssertEqual(oscC1, "hello\u{4E16}\u{754C}world")
        let escOSC = TermSafeText.stripControls("hello\u{1B}]0;title=\u{4E16}tail")
        XCTAssertEqual(escOSC, "hello\u{4E16}tail")
    }

    func testGatewayErrorDescriptionIsSanitized() {
        let error = GatewayError(
            code: .protocolError,
            message: "先移除\u{1B}[31m 与 Authorization: Bearer \(skToken)\n第二行"
        )
        guard let description = error.errorDescription else {
            return XCTFail("errorDescription 不应为 nil")
        }
        XCTAssertFalse(description.contains(skToken), description)
        XCTAssertFalse(description.contains("\u{1B}"), description)
        XCTAssertFalse(description.contains("\n"), description)
        XCTAssertTrue(description.hasPrefix("PROTOCOL_ERROR: "), description)
    }

    func testUnknownExistingPlaceholderIsPreservedAndCounterUnaffected() {
        let output = SensitiveText.redacted(
            "keep [REDACTED:NEW_KIND:7] token=\(skToken)"
        )
        XCTAssertTrue(output.contains("[REDACTED:NEW_KIND:7]"), output)
        XCTAssertTrue(output.contains("[REDACTED:API_KEY:1]"), output)
        XCTAssertFalse(output.contains("ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789"), output)
    }

    func testQuotedAndHyphenatedAssignmentKeysRedacted() {
        let input = #"{"password":"supersecretvalue123","api-key":"anothersecretvalue","token":"thirdsecretvalue","private-key":"fourthsecretvalue"}"#
        let output = SensitiveText.redacted(input)
        for secret in ["supersecretvalue123", "anothersecretvalue", "thirdsecretvalue", "fourthsecretvalue"] {
            XCTAssertFalse(output.contains(secret), output)
        }
        XCTAssertTrue(output.contains(#""password":"[REDACTED:PASSWORD:1]""#), output)
        XCTAssertTrue(output.contains(#""api-key":"[REDACTED:API_KEY:1]""#), output)
        XCTAssertTrue(output.contains(#""token":"[REDACTED:TOKEN:1]""#), output)
        XCTAssertTrue(output.contains(#""private-key":"[REDACTED:API_KEY:2]""#), output)

        let header = SensitiveText.redacted("X-Api-Key: headersecretvalue")
        XCTAssertFalse(header.contains("headersecretvalue"), header)
        XCTAssertTrue(header.contains("X-Api-Key: [REDACTED:API_KEY:1]"), header)
    }

    func testAssignmentLengthGateUsesLengthBeforeTrimmingPunctuation() {
        let output = SensitiveText.redacted("app_token=abc1234.")
        XCTAssertEqual(output, "app_token=[REDACTED:TOKEN:1].")
    }

    func testExistingPlaceholderAdvancesCounterForNewSecret() {
        let output = SensitiveText.redacted("keep [REDACTED:TOKEN:1] token=supersecretvalue123")
        XCTAssertTrue(output.contains("[REDACTED:TOKEN:1]"), output)
        XCTAssertFalse(output.contains("supersecretvalue123"), output)
        XCTAssertTrue(output.contains("[REDACTED:TOKEN:2]"), output)
    }

    func testExistingPlaceholderAfterNewSecretDoesNotCollide() {
        let output = SensitiveText.redacted(
            "token=supersecretvalue123 keep [REDACTED:TOKEN:1]"
        )
        XCTAssertTrue(output.contains("keep [REDACTED:TOKEN:1]"), output)
        XCTAssertFalse(output.contains("supersecretvalue123"), output)
        XCTAssertTrue(output.contains("[REDACTED:TOKEN:2]"), output)
    }

    func testRedactedPreservesNewlinesAndMultilingualText() {
        let input = "第一行\n第二行\n第三行"
        let output = SensitiveText.redacted(input)
        XCTAssertEqual(output, input)
        XCTAssertEqual(SensitiveText.redacted("a\r\nb\rc\nd"), "a\nb\nc\nd")
    }

    func testMcpTextRedactsAndSanitizesMessage() {
        let message = "失败\n\(skToken)\u{1B}[31m泄露\u{202E}结束"
        let text = GatewayErrorCode.agentError.mcpText(message: message)
        XCTAssertTrue(text.hasPrefix("AGENT_ERROR: "), text)
        XCTAssertFalse(text.contains(skToken), text)
        XCTAssertFalse(text.contains("\u{1B}"), text)
        XCTAssertFalse(text.contains("\n"), text)
        XCTAssertFalse(text.contains("\u{202E}"), text)
        XCTAssertTrue(text.contains("[REDACTED:API_KEY:1]"), text)
    }

    func testMcpMessageRedactsMessageAndPreservesCodePrefix() {
        let error = GatewayError(
            code: .invalidArgument,
            message: "Bearer abcdefghijklmnopqrstuvwxyz\n第二行"
        )
        let message = error.mcpMessage
        XCTAssertTrue(message.hasPrefix("INVALID_ARGUMENT: "), message)
        XCTAssertFalse(message.contains("abcdefghijklmnopqrstuvwxyz"), message)
        XCTAssertFalse(message.contains("\n"), message)
        XCTAssertTrue(message.contains("[REDACTED:TOKEN:1]"), message)
    }

    func testRedactedGatewayErrorSanitizesMessageAndStderrTailKeepsCode() {
        let error = GatewayError(
            code: .agentError,
            message: "请求失败 \(skToken)",
            stderrTail: "stderr\nAuthorization: Bearer abcdefghijklmnopqrstuvwxyz\n末行"
        )
        let sanitized = SensitiveText.redacted(error)
        XCTAssertEqual(sanitized.code, .agentError)
        XCTAssertFalse(sanitized.message.contains(skToken), sanitized.message)
        XCTAssertTrue(sanitized.message.contains("[REDACTED:API_KEY:1]"), sanitized.message)
        let tail = try? XCTUnwrap(sanitized.stderrTail)
        XCTAssertNotNil(tail)
        XCTAssertFalse(tail?.contains("abcdefghijklmnopqrstuvwxyz") ?? true, tail ?? "")
        XCTAssertFalse(tail?.contains("\n") ?? true, tail ?? "")
        XCTAssertTrue(tail?.contains("[REDACTED:TOKEN:1]") ?? false, tail ?? "")
        XCTAssertEqual(error.message.contains(skToken), true)
    }

    func testErrorDescriptionIsSingleLineRedacted() {
        struct SampleError: LocalizedError {
            var errorDescription: String? {
                "line1\napi_key=abcdefghijklmnop\u{1B}[31m"
            }
        }
        let description = SensitiveText.errorDescription(SampleError())
        XCTAssertFalse(description.contains("abcdefghijklmnop"), description)
        XCTAssertFalse(description.contains("\n"), description)
        XCTAssertFalse(description.contains("\u{1B}"), description)
        XCTAssertTrue(description.contains("[REDACTED:API_KEY:1]"), description)
    }

    func testC0AndInvisibleFormatCharactersCannotSplitSecretBypass() {
        let c0Split = "sk-\u{0008}proj-ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789"
        let c0Output = SensitiveText.redacted(c0Split)
        XCTAssertFalse(c0Output.contains("ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789"), c0Output)
        XCTAssertFalse(c0Output.contains("\u{0008}"), c0Output)
        XCTAssertTrue(c0Output.contains("[REDACTED:API_KEY:1]"), c0Output)

        let softHyphenSplit = "sk-\u{00AD}proj-ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789"
        let softOutput = SensitiveText.redacted(softHyphenSplit)
        XCTAssertFalse(softOutput.contains("ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789"), softOutput)
        XCTAssertFalse(softOutput.contains("\u{00AD}"), softOutput)
        XCTAssertTrue(softOutput.contains("[REDACTED:API_KEY:1]"), softOutput)
    }

    func testC1ControlSequencesSkippedAndCannotSplitSecrets() {
        let csiSplit = "sk-\u{009B}31mproj-ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789"
        let csiOutput = SensitiveText.redacted(csiSplit)
        XCTAssertFalse(csiOutput.contains("31mproj-"), csiOutput)
        XCTAssertFalse(csiOutput.contains("ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789"), csiOutput)
        XCTAssertTrue(csiOutput.contains("[REDACTED:API_KEY:1]"), csiOutput)

        let osc = "hello\u{009D}0;title=pwned\u{009C}world"
        XCTAssertEqual(TermSafeText.stripControls(osc), "helloworld")
    }

    func testBlankFillerAndOtherInvisibleFormatCharactersRemoved() {
        let blank = "sk-\u{3164}proj-ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789"
        let output = SensitiveText.redacted(blank)
        XCTAssertFalse(output.contains("\u{3164}"), output)
        XCTAssertFalse(output.contains("ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789"), output)
        XCTAssertTrue(output.contains("[REDACTED:API_KEY:1]"), output)
        XCTAssertEqual(TermSafeText.stripControls("a\u{034F}\u{2800}\u{FFA0}\u{FFF9}b"), "ab")
    }

    func testJoinersAndEmojiVariationSelectorsArePreserved() {
        let joined = "employee \u{1F469}\u{200D}\u{1F4BB} end"
        XCTAssertEqual(TermSafeText.stripControls(joined), joined)
        let family = "\u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467} 😀\u{FE0F} text"
        let cleaned = TermSafeText.stripControls(family)
        XCTAssertEqual(cleaned, family)
        XCTAssertTrue(cleaned.unicodeScalars.contains("\u{200D}"))
        XCTAssertTrue(cleaned.unicodeScalars.contains("\u{FE0F}"))
    }

    func testAssignmentRedactionPreservesTrailingPunctuation() {
        let call = "get(token=abcdefghijklmnop);"
        let callOutput = SensitiveText.redacted(call)
        XCTAssertTrue(callOutput.contains("token=[REDACTED:TOKEN:1]);"), callOutput)

        let sentence = "api_key=abcdefghijklmnop."
        let sentenceOutput = SensitiveText.redacted(sentence)
        XCTAssertTrue(sentenceOutput.contains("api_key=[REDACTED:API_KEY:1]."), sentenceOutput)
    }

    func testPasswordContainingBracketDelimitersStillRedactsWholeValue() {
        let secret = "ab)cd]ef}gh123456"
        let output = SensitiveText.redacted("DB_PASSWORD=\(secret)")
        XCTAssertFalse(output.contains(secret), output)
        XCTAssertTrue(output.contains("[REDACTED:PASSWORD:1]"), output)
    }

    func testOversizedExistingPlaceholderDoesNotOverflowCounter() {
        let output = SensitiveText.redacted(
            "keep [REDACTED:API_KEY:999999999999999999999999] token=abcdefghijklmnopqrstuvwxyz"
        )
        XCTAssertTrue(output.contains("[REDACTED:API_KEY:999999999999999999999999]"), output)
        XCTAssertFalse(output.contains("abcdefghijklmnopqrstuvwxyz"), output)
        XCTAssertTrue(output.contains("[REDACTED:TOKEN:1]"), output)
    }

    func testHistoryRedactorNormalizesControlSequencesBeforeRedaction() throws {
        let snapshot = InvocationSnapshot(
            id: "inv-control",
            rootID: "inv-control",
            targetAgentID: "agent-a",
            path: ["agent-a"],
            cwd: "/tmp",
            prompt: "prompt",
            model: "model-x",
            state: .failed,
            output: "done",
            stopReason: nil,
            error: GatewayError(
                code: .agentError,
                message: "sk-\u{1B}[31mproj-ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789"
            ),
            createdAt: Date(timeIntervalSince1970: 1_000),
            updatedAt: Date(timeIntervalSince1970: 1_002),
            finishedAt: Date(timeIntervalSince1970: 1_002)
        )
        let record = try XCTUnwrap(CallHistoryRecord(
            snapshot: snapshot,
            targetAgentName: "Agent A",
            usage: nil
        ))
        let redacted = HistoryRedactor().redact(record)
        let errorMessage = try XCTUnwrap(redacted.error?.message)
        XCTAssertFalse(errorMessage.contains("ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789"), errorMessage)
        XCTAssertFalse(errorMessage.contains("\u{1B}"), errorMessage)
        XCTAssertTrue(errorMessage.contains("[REDACTED:API_KEY:1]"), errorMessage)
    }
}
