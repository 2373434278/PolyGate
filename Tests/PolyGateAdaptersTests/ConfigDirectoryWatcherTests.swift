import Foundation
import XCTest
@testable import PolyGateAdapters

final class ConfigDirectoryWatcherTests: XCTestCase {
    func testWatcherNotifiesAfterAtomicFileCreate() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("polygate-watcher-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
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
}
