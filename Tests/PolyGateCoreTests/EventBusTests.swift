import XCTest
@testable import PolyGateCore
import PolyGateDomain

final class EventBusTests: XCTestCase {
    private func waitForSubscriptionCount(
        _ bus: EventBus,
        count: Int,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while await bus.activeSubscriptionCount() != count && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        let current = await bus.activeSubscriptionCount()
        XCTAssertEqual(current, count, "订阅数量不符", file: file, line: line)
    }

    func testHistoryRingKeepsMostRecentEventsInOrder() async {
        let bus = EventBus(historyLimit: 5)
        for index in 1...140 {
            await bus.publish(.cleared(invocationIDs: ["inv-\(index)"]))
        }
        let snapshot = await bus.snapshot()
        XCTAssertEqual(snapshot.events.map(\.sequence), Array(136...140))
        XCTAssertEqual(snapshot.nextSequence, 141)
        let payloads = snapshot.events.compactMap { event -> [String]? in
            if case .cleared(let ids) = event.payload { return ids }
            return nil
        }
        XCTAssertEqual(payloads, (136...140).map { ["inv-\($0)"] })
    }

    func testSubscriptionRemainsAliveWhileStreamOrHandleRetained() async throws {
        let bus = EventBus(historyLimit: 5)

        var retainedStream: EventStream? = (await bus.subscribe()).stream
        try await waitForSubscriptionCount(bus, count: 1)
        retainedStream = nil
        try await waitForSubscriptionCount(bus, count: 0)

        var retainedSubscription: EventSubscription? = await bus.subscribe()
        try await waitForSubscriptionCount(bus, count: 1)
        retainedSubscription = nil
        try await waitForSubscriptionCount(bus, count: 0)

        let iterator: EventStream.AsyncIterator?
        do {
            let subscription = await bus.subscribe()
            try await waitForSubscriptionCount(bus, count: 1)
            iterator = subscription.stream.makeAsyncIterator()
        }
        try await waitForSubscriptionCount(bus, count: 1)
        _ = iterator
    }

    func testSlowSubscriberIsDisconnectedAfterBufferLimitExceeded() async throws {
        let bus = EventBus(historyLimit: 10, subscriberBufferLimit: 4)
        let subscription = await bus.subscribe()
        try await waitForSubscriptionCount(bus, count: 1)
        for index in 1...5 {
            await bus.publish(.cleared(invocationIDs: ["inv-\(index)"]))
        }

        var receivedSequences: [Int] = []
        for await event in subscription.stream {
            receivedSequences.append(event.sequence)
        }
        XCTAssertEqual(receivedSequences, [1, 2, 3, 4])
        try await waitForSubscriptionCount(bus, count: 0)
    }
}
