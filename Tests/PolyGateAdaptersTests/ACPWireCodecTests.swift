import ACPModel
import Foundation
import XCTest
@testable import PolyGateAdapters
import PolyGateCore
import PolyGateDomain
import PolyGateTestSupport

private func parseJSON(_ json: String) -> JsonValue {
    do {
        return try JSONDecoder().decode(JsonValue.self, from: Data(json.utf8))
    } catch {
        fatalError("测试 JSON 非法：\(error) \(json)")
    }
}

private func obj(_ json: String) -> [String: JsonValue] {
    guard let object = parseJSON(json).objectValue else {
        fatalError("测试 JSON 不是对象：\(json)")
    }
    return object
}

private func assertCodecError(
    _ json: String,
    _ expectedMessage: String,
    isValidJSON: Bool = true,
    responseID: RequestId? = nil,
    file: StaticString = #filePath,
    line: UInt = #line
) {
    do {
        _ = try ACPWireCodec.decodeInbound(Data(json.utf8))
        XCTFail("应抛出协议错误", file: file, line: line)
    } catch let error as ACPCodecError {
        XCTAssertEqual(error.message, expectedMessage, file: file, line: line)
        XCTAssertEqual(error.isValidJSON, isValidJSON, file: file, line: line)
        if let responseID {
            XCTAssertEqual(error.responseID, responseID, file: file, line: line)
        }
    } catch {
        XCTFail("错误类型不对：\(error)", file: file, line: line)
    }
}

private func assertMapperError(
    _ expectedMessage: String,
    file: StaticString = #filePath,
    line: UInt = #line,
    _ body: () throws -> Void
) {
    do {
        try body()
        XCTFail("应抛出映射错误", file: file, line: line)
    } catch let error as ACPCodecError {
        XCTAssertEqual(error.message, expectedMessage, file: file, line: line)
    } catch {
        XCTFail("错误类型不对：\(error)", file: file, line: line)
    }
}

private func withTimeout<T: Sendable>(
    seconds: Double,
    _ operation: @escaping @Sendable () async throws -> T
) async throws -> T {
    try await withThrowingTaskGroup(of: T.self) { group in
        group.addTask { try await operation() }
        group.addTask {
            try await Task.sleep(for: .milliseconds(Int(seconds * 1000)))
            throw GatewayError(code: .timeout, message: "测试操作超时（\(seconds)s）")
        }
        guard let value = try await group.next() else {
            throw GatewayError(code: .timeout, message: "测试操作未返回值")
        }
        group.cancelAll()
        return value
    }
}

private func waitUntil(
    timeout: Duration = .seconds(5),
    _ condition: @escaping @Sendable () async -> Bool
) async throws {
    let deadline = ContinuousClock.now.advanced(by: timeout)
    while ContinuousClock.now < deadline {
        if await condition() { return }
        try await Task.sleep(for: .milliseconds(15))
    }
    XCTFail("等待条件超时")
}

private func makeFixtureSession(mode: String, markerURL: URL? = nil, invocationID: String = UUID().uuidString) async throws -> ACPAgentSession {
    let fixturePath = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .appendingPathComponent("Fixtures/acp_subagent_fixture.py").path
    var args = [fixturePath, mode]
    if let markerURL {
        args.append(markerURL.path)
    }
    let config = AgentConfig(
        name: "ACP Fixture",
        command: "/usr/bin/python3",
        arguments: args,
        environment: [:],
        enabled: true
    )
    let factory = ACPAgentSessionFactory(
        limits: GatewayLimits(invocationTimeout: .seconds(60)),
        loginPath: LoginShellPath.resolve()
    )
    let session = try await factory.makeSession(config: config, cwd: NSTemporaryDirectory(), invocationID: invocationID)
    return try XCTUnwrap(session as? ACPAgentSession)
}

private func withFixtureSession<T: Sendable>(
    mode: String,
    markerURL: URL? = nil,
    _ body: @escaping @Sendable (ACPAgentSession) async throws -> T
) async throws -> T {
    let session = try await makeFixtureSession(mode: mode, markerURL: markerURL)
    do {
        let value = try await body(session)
        await session.shutdown()
        return value
    } catch {
        await session.shutdown()
        throw error
    }
}

final class ACPWireCodecTests: XCTestCase {
    // MARK: - 出站编码

    func testInitializeOutboundParamsMatchV1SubagentsContractExactly() throws {
        let data = try ACPWireCodec.encodeRequest(id: .int(7), method: "initialize", params: ACPAgentSession.initializeParams)
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("\n"), "出站帧应为单行 JSON")
        let frame = try JSONDecoder().decode(JsonValue.self, from: data)
        let object = try XCTUnwrap(frame.objectValue)
        XCTAssertEqual(object["jsonrpc"]?.stringValue, "2.0")
        XCTAssertEqual(object["id"], .int(7))
        XCTAssertEqual(object["method"]?.stringValue, "initialize")
        let expected: JsonValue = .object([
            "protocolVersion": .int(1),
            "clientCapabilities": .object(["subagents": .object([:])]),
            "clientInfo": .object(["name": .string("PolyGate"), "version": .string("0.1.3")]),
        ])
        XCTAssertEqual(object["params"], expected)
        let capabilities = try XCTUnwrap(object["params"]?.objectValue?["clientCapabilities"]?.objectValue)
        XCTAssertEqual(capabilities.keys.sorted(), ["subagents"])
        XCTAssertNil(capabilities["terminal"])
        XCTAssertNil(capabilities["fs"])
    }

    func testOutboundNotificationResponseAndErrorEncoding() throws {
        let notificationData = try ACPWireCodec.encodeNotification(
            method: "session/cancel",
            params: .object(["sessionId": .string("child-1")])
        )
        XCTAssertFalse(String(decoding: notificationData, as: UTF8.self).contains("\n"))
        let notification = try JSONDecoder().decode(JsonValue.self, from: notificationData)
        XCTAssertEqual(notification.objectValue?["jsonrpc"]?.stringValue, "2.0")
        XCTAssertNil(notification.objectValue?["id"])
        XCTAssertEqual(notification.objectValue?["method"]?.stringValue, "session/cancel")
        XCTAssertEqual(notification.objectValue?["params"]?.objectValue?["sessionId"]?.stringValue, "child-1")

        let responseData = try ACPWireCodec.encodeResponse(id: .int(3), result: .object(["stopReason": .string("end_turn")]))
        let response = try JSONDecoder().decode(JsonValue.self, from: responseData)
        XCTAssertEqual(response.objectValue?["id"], .int(3))
        XCTAssertEqual(response.objectValue?["result"]?.objectValue?["stopReason"]?.stringValue, "end_turn")
        XCTAssertNil(response.objectValue?["error"])

        let errorData = try ACPWireCodec.encodeErrorResponse(
            id: .string("req-1"),
            code: -32602,
            message: "Invalid params: options",
            data: .object(["field": .string("options")])
        )
        let errorFrame = try JSONDecoder().decode(JsonValue.self, from: errorData)
        XCTAssertEqual(errorFrame.objectValue?["id"], .string("req-1"))
        XCTAssertNil(errorFrame.objectValue?["result"])
        let errorObject = try XCTUnwrap(errorFrame.objectValue?["error"]?.objectValue)
        XCTAssertEqual(errorObject["code"]?.intValue, -32602)
        XCTAssertEqual(errorObject["message"]?.stringValue, "Invalid params: options")
        XCTAssertEqual(errorObject["data"]?.objectValue?["field"]?.stringValue, "options")

        let nullIDData = try ACPWireCodec.encodeErrorResponse(id: nil, code: -32700, message: "Parse error")
        let nullIDFrame = try JSONDecoder().decode(JsonValue.self, from: nullIDData)
        XCTAssertEqual(nullIDFrame.objectValue?["id"], .null, "错误响应必须显式携带 id: null")
        XCTAssertNotNil(nullIDFrame.objectValue?.keys.first(where: { $0 == "id" }))
    }

    // MARK: - 严格入站校验

    func testStrictDecodeErrorsKeepExactMessages() {
        assertCodecError("{not json", "stdout 帧不是合法 JSON", isValidJSON: false)
        assertCodecError("not json at all", "stdout 帧不是合法 JSON", isValidJSON: false)
        assertCodecError("[1,2,3]", "stdout 帧不是 JSON 对象")
        assertCodecError(#"{"id":1,"method":"x"}"#, #"JSON-RPC 帧缺少 jsonrpc: "2.0""#)
        assertCodecError(#"{"jsonrpc":"1.0","id":1,"method":"x"}"#, #"JSON-RPC 帧缺少 jsonrpc: "2.0""#)

        // 请求 id 非法：bool/浮点/对象/数组
        assertCodecError(#"{"jsonrpc":"2.0","id":true,"method":"x"}"#, "JSON-RPC 请求 id 非法")
        assertCodecError(#"{"jsonrpc":"2.0","id":1.5,"method":"x"}"#, "JSON-RPC 请求 id 非法")
        assertCodecError(#"{"jsonrpc":"2.0","id":{"a":1},"method":"x"}"#, "JSON-RPC 请求 id 非法")
        assertCodecError(#"{"jsonrpc":"2.0","id":[1],"method":"x"}"#, "JSON-RPC 请求 id 非法")

        // 响应 id 非法
        assertCodecError(#"{"jsonrpc":"2.0","id":true}"#, "JSON-RPC 响应 id 非法")
        assertCodecError(#"{"jsonrpc":"2.0","id":2.5,"result":{}}"#, "JSON-RPC 响应 id 非法")

        // 缺少 method 与 id
        assertCodecError(#"{"jsonrpc":"2.0"}"#, "JSON-RPC 帧缺少 method 与 id")
        assertCodecError(#"{"jsonrpc":"2.0","id":null}"#, "JSON-RPC 帧缺少 method 与 id")
        assertCodecError(#"{"jsonrpc":"2.0","params":{}}"#, "JSON-RPC 帧缺少 method 与 id")

        // 缺少 result
        assertCodecError(#"{"jsonrpc":"2.0","id":7}"#, "JSON-RPC 响应缺少 result", responseID: .int(7))
        assertCodecError(#"{"jsonrpc":"2.0","id":"r1"}"#, "JSON-RPC 响应缺少 result", responseID: .string("r1"))
    }

    func testDecodeValidMessagesAndDefaults() throws {
        let request = try ACPWireCodec.decodeInbound(Data(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":1}}"#.utf8))
        XCTAssertEqual(request, .request(id: .int(1), method: "initialize", params: .object(["protocolVersion": .int(1)])))

        let stringIDRequest = try ACPWireCodec.decodeInbound(Data(#"{"jsonrpc":"2.0","id":"abc","method":"x"}"#.utf8))
        XCTAssertEqual(stringIDRequest, .request(id: .string("abc"), method: "x", params: nil))

        let notification = try ACPWireCodec.decodeInbound(Data(#"{"jsonrpc":"2.0","method":"session/update","params":{"a":1}}"#.utf8))
        XCTAssertEqual(notification, .notification(method: "session/update", params: .object(["a": .int(1)])))

        let nullIDNotification = try ACPWireCodec.decodeInbound(Data(#"{"jsonrpc":"2.0","id":null,"method":"session/cancel"}"#.utf8))
        XCTAssertEqual(nullIDNotification, .notification(method: "session/cancel", params: nil))

        let response = try ACPWireCodec.decodeInbound(Data(#"{"jsonrpc":"2.0","id":2,"result":{"stopReason":"end_turn"}}"#.utf8))
        XCTAssertEqual(response, .response(id: .int(2), result: .object(["stopReason": .string("end_turn")])))

        let nullResult = try ACPWireCodec.decodeInbound(Data(#"{"jsonrpc":"2.0","id":2,"result":null}"#.utf8))
        XCTAssertEqual(nullResult, .response(id: .int(2), result: .null))

        let error = try ACPWireCodec.decodeInbound(Data(#"{"jsonrpc":"2.0","id":3,"error":{"code":-32600,"message":"Invalid Request","data":{"x":1}}}"#.utf8))
        XCTAssertEqual(error, .error(id: .int(3), error: ACPErrorPayload(code: -32600, message: "Invalid Request", data: .object(["x": .int(1)]))))

        let defaultError = try ACPWireCodec.decodeInbound(Data(#"{"jsonrpc":"2.0","id":3,"error":{}}"#.utf8))
        XCTAssertEqual(defaultError, .error(id: .int(3), error: ACPErrorPayload(code: -32000, message: "未知 JSON-RPC 错误", data: nil)))

        let errorWinsOverResult = try ACPWireCodec.decodeInbound(
            Data(#"{"jsonrpc":"2.0","id":4,"error":{"code":-1,"message":"boom"},"result":{}}"#.utf8)
        )
        XCTAssertEqual(errorWinsOverResult, .error(id: .int(4), error: ACPErrorPayload(code: -1, message: "boom", data: nil)))
    }

    // MARK: - subagent_update / state_update 映射

    func testSubagentUpdatePatchOmittedClearAndReplace() throws {
        let omitted = try ACPPayloadMapper.mapSubagentUpdatePatch([:])
        XCTAssertEqual(omitted.title, .unchanged)
        XCTAssertEqual(omitted.description, .unchanged)
        XCTAssertEqual(omitted.capabilities, .unchanged)
        XCTAssertEqual(omitted.state, .unchanged)
        XCTAssertEqual(omitted.cwd, .unchanged)
        XCTAssertEqual(omitted.additionalDirectories, .unchanged)

        let cleared = try ACPPayloadMapper.mapSubagentUpdatePatch(obj(
            #"{"title":null,"description":null,"capabilities":null,"state":null,"cwd":null,"additionalDirectories":null}"#
        ))
        XCTAssertEqual(cleared.title, .clear)
        XCTAssertEqual(cleared.description, .clear)
        XCTAssertEqual(cleared.capabilities, .clear)
        XCTAssertEqual(cleared.state, .clear)
        XCTAssertEqual(cleared.cwd, .clear)
        XCTAssertEqual(cleared.additionalDirectories, .clear)

        let replaced = try ACPPayloadMapper.mapSubagentUpdatePatch(obj(
            #"{"title":"T","description":"D","capabilities":{"cancel":{}},"state":{"state":"running"},"cwd":"/tmp","additionalDirectories":["a","b"]}"#
        ))
        XCTAssertEqual(replaced.title, .set("T"))
        XCTAssertEqual(replaced.description, .set("D"))
        XCTAssertEqual(replaced.capabilities, .set(SubagentCapabilities(canCancel: true)))
        XCTAssertEqual(replaced.state, .set(.running))
        XCTAssertEqual(replaced.cwd, .set("/tmp"))
        XCTAssertEqual(replaced.additionalDirectories, .set(["a", "b"]))

        let unknownKeysIgnored = try ACPPayloadMapper.mapSubagentUpdatePatch(obj(
            #"{"title":"T","_meta":{"x":1},"extra":true}"#
        ))
        XCTAssertEqual(unknownKeysIgnored.title, .set("T"))
    }

    func testCapabilitiesCancelObjectSemantics() throws {
        let empty = try ACPPayloadMapper.mapSubagentUpdatePatch(obj(#"{"capabilities":{}}"#))
        XCTAssertEqual(empty.capabilities, .set(SubagentCapabilities(canCancel: false)))

        let cancelObject = try ACPPayloadMapper.mapSubagentUpdatePatch(obj(#"{"capabilities":{"cancel":{}}}"#))
        XCTAssertEqual(cancelObject.capabilities, .set(SubagentCapabilities(canCancel: true)))

        let cancelNull = try ACPPayloadMapper.mapSubagentUpdatePatch(obj(#"{"capabilities":{"cancel":null}}"#))
        XCTAssertEqual(cancelNull.capabilities, .set(SubagentCapabilities(canCancel: false)))

        let cleared = try ACPPayloadMapper.mapSubagentUpdatePatch(obj(#"{"capabilities":null}"#))
        XCTAssertEqual(cleared.capabilities, .clear)

        assertMapperError("subagent_update 字段非法") {
            _ = try ACPPayloadMapper.mapSubagentUpdatePatch(obj(#"{"title":1}"#))
        }
        assertMapperError("subagent_update 字段非法") {
            _ = try ACPPayloadMapper.mapSubagentUpdatePatch(obj(#"{"description":true}"#))
        }
        assertMapperError("subagent_update 字段非法") {
            _ = try ACPPayloadMapper.mapSubagentUpdatePatch(obj(#"{"cwd":[]}"#))
        }
        assertMapperError("subagent_update 字段非法") {
            _ = try ACPPayloadMapper.mapSubagentUpdatePatch(obj(#"{"additionalDirectories":["a",1]}"#))
        }
        assertMapperError("subagent_update 字段非法") {
            _ = try ACPPayloadMapper.mapSubagentUpdatePatch(obj(#"{"capabilities":"x"}"#))
        }
        assertMapperError("subagent_update 字段非法") {
            _ = try ACPPayloadMapper.mapSubagentUpdatePatch(obj(#"{"capabilities":{"cancel":"x"}}"#))
        }
    }

    func testStateMappingRunningIdleUnknownAndOther() {
        XCTAssertEqual(ACPPayloadMapper.mapState(parseJSON(#"{"state":"running"}"#)), .running)
        XCTAssertEqual(ACPPayloadMapper.mapState(parseJSON(#"{"state":"requires_action"}"#)), .requiresAction)
        XCTAssertEqual(ACPPayloadMapper.mapState(parseJSON(#"{"state":"unknown"}"#)), .unobservable)
        XCTAssertEqual(
            ACPPayloadMapper.mapState(parseJSON(#"{"state":"idle","stopReason":"end_turn"}"#)),
            .idle(stopReason: "end_turn", error: nil)
        )
        XCTAssertEqual(
            ACPPayloadMapper.mapState(parseJSON(#"{"state":"idle","stopReason":"cancelled"}"#)),
            .idle(stopReason: "cancelled", error: nil)
        )
        XCTAssertEqual(
            ACPPayloadMapper.mapState(parseJSON(#"{"state":"idle","stopReason":"max_tokens"}"#)),
            .idle(stopReason: "max_tokens", error: nil)
        )
        XCTAssertEqual(
            ACPPayloadMapper.mapState(parseJSON(#"{"state":"idle"}"#)),
            .idle(stopReason: nil, error: nil)
        )
        XCTAssertEqual(
            ACPPayloadMapper.mapState(parseJSON(
                #"{"state":"idle","stopReason":"cancelled","error":{"code":-32001,"message":"boom"}}"#
            )),
            .idle(stopReason: "cancelled", error: SubagentError(code: -32001, message: "boom"))
        )
        XCTAssertEqual(
            ACPPayloadMapper.mapState(parseJSON(
                #"{"state":"idle","error":{"code":"bad","message":1}}"#
            )),
            .idle(stopReason: nil, error: nil)
        )
        XCTAssertEqual(
            ACPPayloadMapper.mapState(parseJSON(#"{"state":"paused","x":1}"#)),
            .other(state: "paused", raw: #"{"state":"paused","x":1}"#)
        )
        XCTAssertEqual(
            ACPPayloadMapper.mapState(parseJSON(#"{"x":1}"#)),
            .other(state: "unknown", raw: #"{"x":1}"#)
        )
        XCTAssertEqual(
            ACPPayloadMapper.mapState(parseJSON(#""running""#)),
            .other(state: "unknown", raw: "running")
        )
    }

    func testStateUpdateMapping() throws {
        XCTAssertEqual(try ACPPayloadMapper.mapStateUpdate(obj(#"{"state":null}"#)), .clear)
        XCTAssertEqual(try ACPPayloadMapper.mapStateUpdate(obj(#"{"state":{"state":"running"}}"#)), .set(.running))
        XCTAssertEqual(try ACPPayloadMapper.mapStateUpdate(obj(#"{"state":"running"}"#)), .set(.running))
        XCTAssertEqual(
            try ACPPayloadMapper.mapStateUpdate(obj(#"{"state":"idle","stopReason":"end_turn"}"#)),
            .set(.idle(stopReason: "end_turn", error: nil))
        )
        XCTAssertEqual(
            try ACPPayloadMapper.mapStateUpdate(obj(#"{"state":"idle","stopReason":"custom_reason"}"#)),
            .set(.idle(stopReason: "custom_reason", error: nil))
        )
        assertMapperError("state_update 缺少 state") {
            _ = try ACPPayloadMapper.mapStateUpdate(obj(#"{"other":1}"#))
        }
    }

    func testRequestIDWireStringIsInjective() {
        let candidates: [RequestId] = [
            .int(1),
            .int(12),
            .string("1"),
            .string("12"),
            .string("i1"),
            .string(""),
            .string("a-b"),
            .string("child-a"),
        ]
        let encodings = candidates.map(\.wireString)
        XCTAssertEqual(Set(encodings).count, candidates.count, "整数与任意字符串的本地权限 id 片段必须互不碰撞")
        XCTAssertEqual(RequestId.int(7).wireString, "i7")
        XCTAssertEqual(RequestId.string("abc").wireString, "s3:abc")
    }

    // MARK: - 所有权校验

    func testSubagentOwnershipValidationAndErrors() {
        var ownership = ACPSubagentOwnership()
        XCTAssertNil(ownership.owner(forOuterSessionID: "ghost"), "根尚未建立时非空未知 sessionId 应拒绝")
        XCTAssertEqual(ownership.declareSubagent(childID: "child-1", parentOwner: .root), "subagent_update 在 session/new 之前到达")

        ownership.setRootSessionID("root")
        XCTAssertEqual(ownership.owner(forOuterSessionID: nil), .root)
        XCTAssertEqual(ownership.owner(forOuterSessionID: ""), .root)
        XCTAssertEqual(ownership.owner(forOuterSessionID: "root"), .root)
        XCTAssertNil(ownership.owner(forOuterSessionID: "child-1"))

        XCTAssertNil(ownership.declareSubagent(childID: "child-1", parentOwner: .root))
        XCTAssertEqual(ownership.owner(forOuterSessionID: "child-1"), .child("child-1"))
        XCTAssertEqual(ownership.parentID(for: .root), "root")
        XCTAssertEqual(ownership.parentID(for: .child("child-1")), "child-1")

        // 幂等重声明
        XCTAssertNil(ownership.declareSubagent(childID: "child-1", parentOwner: .root))
        // 自指
        XCTAssertEqual(
            ownership.declareSubagent(childID: "child-1", parentOwner: .child("child-1")),
            "subagent_update 不能声明自指子会话"
        )
        // 根作为子会话
        XCTAssertEqual(
            ownership.declareSubagent(childID: "root", parentOwner: .child("child-1")),
            "subagent_update 不能将根会话声明为子会话"
        )
        // 缺少 sessionId
        XCTAssertEqual(
            ownership.declareSubagent(childID: "", parentOwner: .root),
            "subagent_update 缺少 sessionId"
        )
        // 未声明 parent
        XCTAssertEqual(
            ownership.declareSubagent(childID: "child-x", parentOwner: .child("ghost")),
            "session/update 引用了未声明的子会话：ghost"
        )

        // 移动已有子会话
        XCTAssertNil(ownership.declareSubagent(childID: "child-2", parentOwner: .root))
        XCTAssertEqual(
            ownership.declareSubagent(childID: "child-1", parentOwner: .child("child-2")),
            "subagent_update 不能移动已有子会话"
        )

        // 环：root -> c1 -> c2，再声明 c1 的 parent 为 c2
        var cyclic = ACPSubagentOwnership()
        cyclic.setRootSessionID("root")
        XCTAssertNil(cyclic.declareSubagent(childID: "c1", parentOwner: .root))
        XCTAssertNil(cyclic.declareSubagent(childID: "c2", parentOwner: .child("c1")))
        XCTAssertEqual(
            cyclic.declareSubagent(childID: "c1", parentOwner: .child("c2")),
            "subagent_update 不能形成子会话环"
        )

        // 根变化时清空旧根的子会话声明，避免旧子会话继续归属或阻止新根重声明。
        ownership.setRootSessionID("root-2")
        XCTAssertNil(ownership.owner(forOuterSessionID: "child-1"))
        XCTAssertNil(ownership.declareSubagent(childID: "child-1", parentOwner: .root))
        XCTAssertEqual(ownership.owner(forOuterSessionID: "child-1"), .child("child-1"))
    }

    // MARK: - session_message / session_message_chunk 映射

    func testSessionMessageMappingOmittedNullReplaced() throws {
        let omitted = try ACPPayloadMapper.mapSessionMessage(obj(#"{"messageId":"m1"}"#))
        XCTAssertEqual(omitted.messageID, "m1")
        XCTAssertEqual(omitted.content, .unchanged)
        XCTAssertEqual(omitted.senderSessionID, .unchanged)
        XCTAssertEqual(omitted.recipientSessionID, .unchanged)
        XCTAssertEqual(omitted.senderMessageID, .unchanged)
        XCTAssertEqual(omitted.recipientMessageID, .unchanged)

        let cleared = try ACPPayloadMapper.mapSessionMessage(obj(
            #"{"messageId":"m1","content":null,"senderSessionId":null,"recipientSessionId":null,"senderMessageId":null,"recipientMessageId":null}"#
        ))
        XCTAssertEqual(cleared.content, .replace([]))
        XCTAssertEqual(cleared.senderSessionID, .clear)
        XCTAssertEqual(cleared.recipientSessionID, .clear)
        XCTAssertEqual(cleared.senderMessageID, .clear)
        XCTAssertEqual(cleared.recipientMessageID, .clear)

        let emptyArray = try ACPPayloadMapper.mapSessionMessage(obj(#"{"messageId":"m1","content":[]}"#))
        XCTAssertEqual(emptyArray.content, .replace([]))

        let replaced = try ACPPayloadMapper.mapSessionMessage(obj(
            #"{"messageId":"m1","content":[{"type":"text","text":"hello"},{"type":"image"}],"senderSessionId":"root","recipientSessionId":"child-1","senderMessageId":"sm","recipientMessageId":"rm","unknown":1}"#
        ))
        XCTAssertEqual(replaced.content, .replace([
            SessionMessageBlock(type: "text", text: "hello"),
            SessionMessageBlock(type: "image", text: "[image]"),
        ]))
        XCTAssertEqual(replaced.senderSessionID, .set("root"))
        XCTAssertEqual(replaced.recipientSessionID, .set("child-1"))
        XCTAssertEqual(replaced.senderMessageID, .set("sm"))
        XCTAssertEqual(replaced.recipientMessageID, .set("rm"))

        assertMapperError("session_message 缺少 messageId") {
            _ = try ACPPayloadMapper.mapSessionMessage(obj(#"{"content":[]}"#))
        }
        assertMapperError("session_message 缺少 messageId") {
            _ = try ACPPayloadMapper.mapSessionMessage(obj(#"{"messageId":""}"#))
        }
        assertMapperError("session_message 缺少 messageId") {
            _ = try ACPPayloadMapper.mapSessionMessage(obj(#"{"messageId":1}"#))
        }
        assertMapperError("session_message content 非法") {
            _ = try ACPPayloadMapper.mapSessionMessage(obj(#"{"messageId":"m1","content":"text"}"#))
        }
        assertMapperError("session_message 字段非法") {
            _ = try ACPPayloadMapper.mapSessionMessage(obj(#"{"messageId":"m1","senderSessionId":1}"#))
        }
    }

    func testSessionMessageChunkMappingAndBlockFallbacks() throws {
        let chunk = try ACPPayloadMapper.mapSessionMessageChunk(obj(
            #"{"messageId":"m1","content":{"type":"text","text":"Please investigate"}}"#
        ))
        XCTAssertEqual(chunk, SessionMessageUpdate(
            messageID: "m1",
            senderSessionID: .unchanged,
            recipientSessionID: .unchanged,
            senderMessageID: .unchanged,
            recipientMessageID: .unchanged,
            content: .append([SessionMessageBlock(type: "text", text: "Please investigate")])
        ))

        assertMapperError("session_message_chunk 缺少 messageId") {
            _ = try ACPPayloadMapper.mapSessionMessageChunk(obj(#"{"content":{"type":"text","text":"x"}}"#))
        }
        assertMapperError("session_message_chunk 缺少 messageId") {
            _ = try ACPPayloadMapper.mapSessionMessageChunk(obj(#"{"messageId":""}"#))
        }
        assertMapperError("session_message_chunk 缺少 content") {
            _ = try ACPPayloadMapper.mapSessionMessageChunk(obj(#"{"messageId":"m1"}"#))
        }
        assertMapperError("session_message_chunk 缺少 content") {
            _ = try ACPPayloadMapper.mapSessionMessageChunk(obj(#"{"messageId":"m1","content":null}"#))
        }

        XCTAssertEqual(
            ACPPayloadMapper.mapBlock(parseJSON(#"{"type":"audio"}"#)),
            SessionMessageBlock(type: "audio", text: "[audio]")
        )
        XCTAssertEqual(
            ACPPayloadMapper.mapBlock(parseJSON(#"{"type":"resource_link","uri":"file:///tmp"}"#)),
            SessionMessageBlock(type: "resource_link", text: "[resource_link]")
        )
        XCTAssertEqual(
            ACPPayloadMapper.mapBlock(parseJSON(#"{"type":"resource"}"#)),
            SessionMessageBlock(type: "resource", text: "[resource]")
        )
        XCTAssertEqual(
            ACPPayloadMapper.mapBlock(parseJSON(#"{"type":"weird","x":1}"#)),
            SessionMessageBlock(type: "weird", text: #"[未知内容：{"type":"weird","x":1}]"#)
        )
        XCTAssertEqual(
            ACPPayloadMapper.mapBlock(parseJSON(#"{"noType":true}"#)),
            SessionMessageBlock(type: "unknown", text: #"[未知内容：{"noType":true}]"#)
        )
        XCTAssertEqual(
            ACPPayloadMapper.mapBlock(parseJSON(#"{"type":"text"}"#)),
            SessionMessageBlock(type: "text", text: #"[未知内容：{"type":"text"}]"#)
        )
        XCTAssertEqual(
            ACPPayloadMapper.mapBlock(parseJSON(#""raw""#)),
            SessionMessageBlock(type: "unknown", text: "[未知内容：raw]")
        )
        XCTAssertEqual(
            ACPPayloadMapper.mapBlocks([parseJSON(#"{"type":"text","text":"a"}"#), parseJSON(#"{"type":"image"}"#)]),
            [SessionMessageBlock(type: "text", text: "a"), SessionMessageBlock(type: "image", text: "[image]")]
        )
    }

    // MARK: - 工具调用映射

    func testToolCallContentRawFieldsAndLocations() throws {
        let update = obj(
            #"""
            {
              "title":"Run echo",
              "name":"Bash",
              "kind":"execute",
              "status":"in_progress",
              "rawInput":{"z":1,"a":2},
              "rawOutput":"out",
              "content":[
                {"type":"content","content":{"type":"text","text":"line1"}},
                {"type":"diff","path":"a.swift","oldText":"old","newText":"new"},
                {"type":"diff","path":"b.swift","newText":"ignored new"},
                {"type":"terminal","terminalId":"term-1"},
                {"type":"session","sessionId":"child-9"},
                {"type":"unknown","x":1},
                {"type":"content","content":{"type":"image"}}
              ],
              "locations":[
                {"path":"/a.swift","line":3},
                {"path":"/a.swift","line":3},
                {"path":"/b.swift"},
                {"path":""},
                {"path":"/c.swift","line":"bad"}
              ]
            }
            """#
        )

        let content = ACPPayloadMapper.parseToolContent(update["content"])
        XCTAssertEqual(content.text, "line1\n[terminal term-1]\n[session child-9]")
        XCTAssertEqual(content.diff, ACPPayloadMapper.ParsedDiff(path: "a.swift", oldText: "old", newText: "new"))

        let mapped = ACPPayloadMapper.mapToolCallUpdate(update)
        XCTAssertEqual(mapped.title, "Run echo")
        XCTAssertEqual(mapped.name, "Bash")
        XCTAssertEqual(mapped.kind, "execute")
        XCTAssertEqual(mapped.status, "in_progress")
        XCTAssertEqual(mapped.rawInput, #"{"a":2,"z":1}"#)
        XCTAssertEqual(mapped.rawOutput, "out")
        XCTAssertEqual(mapped.contentText, "line1\n[terminal term-1]\n[session child-9]")
        XCTAssertEqual(mapped.diffPath, "a.swift")
        XCTAssertEqual(mapped.diffOld, "old")
        XCTAssertEqual(mapped.diffNew, "new")
        XCTAssertEqual(mapped.locations, [
            ToolLocation(path: "/a.swift", line: 3),
            ToolLocation(path: "/b.swift", line: nil),
            ToolLocation(path: "/c.swift", line: nil),
        ])

        let empty = ACPPayloadMapper.mapToolCallUpdate([:])
        XCTAssertNil(empty.title)
        XCTAssertNil(empty.contentText)
        XCTAssertNil(empty.locations)
        XCTAssertNil(empty.rawInput)
        XCTAssertNil(empty.diffPath)
        XCTAssertEqual(ACPPayloadMapper.parseToolContent(update["content"]).text?.isEmpty, false)
        XCTAssertTrue(ACPPayloadMapper.parseLocations(parseJSON("[]")) == nil)
    }

    // MARK: - 端到端 JSON-RPC 错误映射与并发请求

    func testPromptJSONRPCErrorMapsToAgentError() async throws {
        try await withFixtureSession(mode: "errors") { session in
            do {
                _ = try await session.requestResult(method: "session/prompt", params: .object([:]))
                XCTFail("应抛出 agentError")
            } catch let error as GatewayError {
                XCTAssertEqual(error.code, .agentError)
                XCTAssertEqual(error.message, "JSON-RPC error -32000: prompt failed")
            }
        }
    }

    func testNonPromptJSONRPCErrorUsesRequestedCodeAndDefaultsToProtocolError() async throws {
        try await withFixtureSession(mode: "errors") { session in
            do {
                _ = try await session.requestResult(method: "err_with_code", params: .object([:]), rpcErrorCode: .modelUnavailable)
                XCTFail("应抛出 modelUnavailable")
            } catch let error as GatewayError {
                XCTAssertEqual(error.code, .modelUnavailable)
                XCTAssertEqual(error.message, "JSON-RPC error -32600: Invalid Request")
            }

            do {
                _ = try await session.requestResult(method: "err_protocol", params: .object([:]))
                XCTFail("应抛出 protocolError")
            } catch let error as GatewayError {
                XCTAssertEqual(error.code, .protocolError)
                XCTAssertEqual(error.message, "JSON-RPC error -32600: Invalid Request")
            }

            // 未知 id 的响应静默忽略，不影响真正的响应
            let result = try await session.requestResult(method: "unknown_then_ok", params: .object([:]))
            XCTAssertEqual(result.objectValue?["ok"]?.boolValue, true)
        }
    }

    func testMissingResultResponseIsProtocolViolationAndFailsPending() async throws {
        try await withFixtureSession(mode: "errors") { session in
            do {
                _ = try await session.requestResult(method: "missing_result", params: .object([:]))
                XCTFail("应抛出 protocolError")
            } catch let error as GatewayError {
                XCTAssertEqual(error.code, .protocolError)
                XCTAssertEqual(error.message, "JSON-RPC 响应缺少 result")
            }
            let failure = await session.protocolFailure
            XCTAssertEqual(failure?.code, .protocolError)
            XCTAssertEqual(failure?.message, "JSON-RPC 响应缺少 result")
        }
    }

    func testPromptAndConfigRequestsCanBePendingConcurrently() async throws {
        let markerURL = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("polygate-acp-concurrency-\(UUID().uuidString).marker")
        defer { try? FileManager.default.removeItem(at: markerURL) }

        try await withFixtureSession(mode: "concurrency", markerURL: markerURL) { session in
            let promptTask = Task {
                try await session.requestResult(
                    method: "session/prompt",
                    params: .object(["sessionId": .string("root")])
                )
            }
            try await waitUntil {
                FileManager.default.fileExists(atPath: markerURL.path)
            }
            let configResult = try await withTimeout(seconds: 5) {
                try await session.requestResult(
                    method: "session/set_config_option",
                    params: .object(["sessionId": .string("root")])
                )
            }
            XCTAssertEqual(configResult.objectValue?["ok"]?.boolValue, true)

            let promptResult = try await withTimeout(seconds: 5) {
                try await promptTask.value
            }
            XCTAssertEqual(promptResult.objectValue?["stopReason"]?.stringValue, "end_turn")
        }
    }
}
