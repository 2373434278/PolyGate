import Foundation
import XCTest
@testable import PolyGateAdapters

final class ConfigDirectoryWatcherTests: XCTestCase {
    private final class EventCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0

        func increment() {
            lock.lock()
            count += 1
            lock.unlock()
        }

        var value: Int {
            lock.lock()
            defer { lock.unlock() }
            return count
        }
    }

    private func makeRootDirectory() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("polygate-watcher-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    private func waitForEventCount(_ counter: EventCounter, above baseline: Int) async {
        let deadline = Date().addingTimeInterval(2.0)
        while counter.value <= baseline && Date() < deadline {
            try? await Task.sleep(for: .milliseconds(20))
        }
    }

    func testWatcherNotifiesAfterAtomicFileCreate() async throws {
        let directory = try makeRootDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let expectation = XCTestExpectation(description: "directory change notification")
        expectation.assertForOverFulfill = false
        let watcher = try ConfigDirectoryWatcher(directory: directory) {
            expectation.fulfill()
        }
        defer { watcher.stop() }

        try Data("{\"port\":7432}".utf8).write(
            to: directory.appendingPathComponent("config.json"),
            options: .atomic
        )
        await fulfillment(of: [expectation], timeout: 2.0)
    }

    func testWatcherNotifiesOnInPlaceWrite() async throws {
        let directory = try makeRootDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let configURL = directory.appendingPathComponent("config.json")
        try Data("{\"port\":7432}".utf8).write(to: configURL)

        let expectation = XCTestExpectation(description: "in-place write notification")
        expectation.assertForOverFulfill = false
        let watcher = try ConfigDirectoryWatcher(directory: directory) {
            expectation.fulfill()
        }
        defer { watcher.stop() }

        try Data("{\"port\":7433}".utf8).write(to: configURL)
        await fulfillment(of: [expectation], timeout: 2.0)
    }

    func testWatcherRecoversAfterDirectoryDeletedAndRecreated() async throws {
        let root = try makeRootDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let watched = root.appendingPathComponent("data", isDirectory: true)
        try FileManager.default.createDirectory(at: watched, withIntermediateDirectories: true)

        let counter = EventCounter()
        let watcher = try ConfigDirectoryWatcher(directory: watched) {
            counter.increment()
        }
        defer { watcher.stop() }

        try FileManager.default.removeItem(at: watched)
        try FileManager.default.createDirectory(at: watched, withIntermediateDirectories: true)
        try await Task.sleep(for: .milliseconds(200))

        let configURL = watched.appendingPathComponent("config.json")
        let createBaseline = counter.value
        try Data("{\"port\":7432}".utf8).write(to: configURL, options: .atomic)
        await waitForEventCount(counter, above: createBaseline)
        XCTAssertGreaterThan(counter.value, createBaseline, "目录重建后应恢复目录监听")

        let writeBaseline = counter.value
        try Data("{\"port\":7433}".utf8).write(to: configURL)
        await waitForEventCount(counter, above: writeBaseline)
        XCTAssertGreaterThan(counter.value, writeBaseline, "原子替换后应继续监听文件原地写入")
    }
}
