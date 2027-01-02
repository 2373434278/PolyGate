import XCTest
@testable import PolyGateCore
import PolyGateDomain

final class PermissionBrokerTests: XCTestCase {
    private func makeRequest(id: String = "perm-1", invocationID: String = "inv-1") -> PermissionRequest {
        PermissionRequest(
            id: id,
            invocationID: invocationID,
            toolCallTitle: "读取 ~/Projects/demo/config.json",
            options: [
                PermissionOption(optionId: "allow-once", name: "Allow once"),
                PermissionOption(optionId: "reject-once", name: "Reject once")
            ]
        )
    }

    private func waitForPending(
        _ broker: PermissionBroker,
        count: Int,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while await broker.pendingCount() != count && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        let current = await broker.pendingCount()
        XCTAssertEqual(current, count, "pending 数量不符", file: file, line: line)
    }

    func testSelectedOptionWakesRequest() async throws {
        let broker = PermissionBroker(timeout: .seconds(60))
        let request = makeRequest()
        let task = Task { await broker.request(request) }
        try await waitForPending(broker, count: 1)

        await broker.resolve(permissionID: "perm-1", resolution: .selected("allow-once"))
        let resolution = await task.value
        XCTAssertEqual(resolution, .selected("allow-once"))
        let pending = await broker.pendingCount()
        XCTAssertEqual(pending, 0)
        let hasPending = await broker.hasPending(permissionID: "perm-1")
        XCTAssertFalse(hasPending)
    }

    func testSelectedOptionIdIsExact() async throws {
        let broker = PermissionBroker(timeout: .seconds(60))
        let request = makeRequest()
        let task = Task { await broker.request(request) }
        try await waitForPending(broker, count: 1)

        await broker.resolve(permissionID: "perm-1", resolution: .selected("reject-once"))
        let resolution = await task.value
        XCTAssertEqual(resolution, .selected("reject-once"))
    }

    func testCancelInvocationWakesOnlyItsRequests() async throws {
        let broker = PermissionBroker(timeout: .seconds(60))
        let requestA = makeRequest(id: "perm-a", invocationID: "inv-a")
        let requestB = makeRequest(id: "perm-b", invocationID: "inv-b")
        let first = Task { await broker.request(requestA) }
        let second = Task { await broker.request(requestB) }
        try await waitForPending(broker, count: 2)

        await broker.cancel(invocationID: "inv-a")
        let firstResolution = await first.value
        XCTAssertEqual(firstResolution, .cancelled)

        let secondPending = await broker.hasPending(permissionID: "perm-b")
        XCTAssertTrue(secondPending, "其他调用的权限等待不应被取消")

        await broker.resolve(permissionID: "perm-b", resolution: .selected("allow-once"))
        let secondResolution = await second.value
        XCTAssertEqual(secondResolution, .selected("allow-once"))
    }

    func testCancelInvocationResolvesAllItsRequests() async throws {
        let broker = PermissionBroker(timeout: .seconds(60))
        let requestA1 = makeRequest(id: "perm-a1", invocationID: "inv-a")
        let requestA2 = makeRequest(id: "perm-a2", invocationID: "inv-a")
        let first = Task { await broker.request(requestA1) }
        let second = Task { await broker.request(requestA2) }
        try await waitForPending(broker, count: 2)

        await broker.cancel(invocationID: "inv-a")
        let firstResolution = await first.value
        let secondResolution = await second.value
        XCTAssertEqual(firstResolution, .cancelled)
        XCTAssertEqual(secondResolution, .cancelled)
        let pending = await broker.pendingCount()
        XCTAssertEqual(pending, 0)
    }

    func testTimeoutWakesRequestAsCancelled() async throws {
        let broker = PermissionBroker(timeout: .milliseconds(80))
        let start = ContinuousClock.now
        let resolution = await broker.request(makeRequest())
        let elapsed = ContinuousClock.now - start

        XCTAssertEqual(resolution, .cancelled, "权限等待超时必须按取消处理，不采纳默认 allow")
        XCTAssertGreaterThanOrEqual(elapsed, .milliseconds(70))
        XCTAssertLessThan(elapsed, .seconds(3))
        let pending = await broker.pendingCount()
        XCTAssertEqual(pending, 0)
    }

    func testResolveAfterTimeoutIsNoop() async throws {
        let broker = PermissionBroker(timeout: .milliseconds(60))
        let resolution = await broker.request(makeRequest())
        XCTAssertEqual(resolution, .cancelled)
        await broker.resolve(permissionID: "perm-1", resolution: .selected("allow-once"))
        let pending = await broker.pendingCount()
        XCTAssertEqual(pending, 0)
    }

    func testEarlyResolutionBeforeRequestRegistersIsHonored() async {
        let broker = PermissionBroker(timeout: .seconds(60))
        await broker.resolve(permissionID: "perm-early", resolution: .selected("allow-once"))
        let resolution = await broker.request(makeRequest(id: "perm-early"))
        XCTAssertEqual(resolution, .selected("allow-once"))
    }

    func testTaskCancellationWakesRequest() async throws {
        let broker = PermissionBroker(timeout: .seconds(60))
        let request = makeRequest()
        let task = Task { await broker.request(request) }
        try await waitForPending(broker, count: 1)
        task.cancel()
        let resolution = await task.value
        XCTAssertEqual(resolution, .cancelled)
        let pending = await broker.pendingCount()
        XCTAssertEqual(pending, 0)
    }

    func testOverwritingPermissionIDCleansOldInvocationIndex() async throws {
        let broker = PermissionBroker(timeout: .seconds(60))
        let firstRequest = makeRequest(id: "perm-dup", invocationID: "inv-a")
        let secondRequest = makeRequest(id: "perm-dup", invocationID: "inv-b")
        let firstTask = Task { await broker.request(firstRequest) }
        try await waitForPending(broker, count: 1)
        let secondTask = Task { await broker.request(secondRequest) }
        let firstResolution = await firstTask.value
        XCTAssertEqual(firstResolution, .cancelled, "被同名 id 覆盖的旧等待应以 cancelled 唤醒")
        try await waitForPending(broker, count: 1)

        await broker.cancel(invocationID: "inv-a")
        let pendingAfterOldCancel = await broker.pendingCount()
        XCTAssertEqual(pendingAfterOldCancel, 1, "旧 invocation 的 idsByInvocation 应已清理，不能误取消新等待")

        await broker.resolve(permissionID: "perm-dup", resolution: .selected("allow-once"))
        let secondResolution = await secondTask.value
        XCTAssertEqual(secondResolution, .selected("allow-once"))
    }

    func testCancelInvocationWithoutPendingRequestsDoesNotAffectOthers() async throws {
        let broker = PermissionBroker(timeout: .seconds(60))
        let requestA = makeRequest(id: "perm-a", invocationID: "inv-a")
        let task = Task { await broker.request(requestA) }
        try await waitForPending(broker, count: 1)

        await broker.cancel(invocationID: "inv-missing")

        let stillPending = await broker.hasPending(permissionID: "perm-a")
        XCTAssertTrue(stillPending, "取消不存在 pending 的调用不得清理其 token 索引或误取消其他调用")
        await broker.resolve(permissionID: "perm-a", resolution: .selected("allow-once"))
        let resolution = await task.value
        XCTAssertEqual(resolution, .selected("allow-once"))
    }
}
