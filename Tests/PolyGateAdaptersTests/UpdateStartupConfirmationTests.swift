import XCTest
import PolyGateCore
import PolyGateDomain
@testable import PolyGateAdapters

/// 更新后启动确认适配器测试：环境变量、版本、路径校验与原子写入。
final class UpdateStartupConfirmationTests: XCTestCase {
    private func makeDataDirectory() -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("pg-update-confirm-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: directory)
        }
        return directory
    }

    private func environment(for workspace: UpdateWorkspace, version: String) -> [String: String] {
        [
            UpdateStartupConfirmation.fileEnvironmentKey: workspace.confirmationURL.path,
            UpdateStartupConfirmation.versionEnvironmentKey: version
        ]
    }

    func testNoEnvironmentReturnsNilAndWritesNothing() throws {
        let directory = makeDataDirectory()
        let workspace = UpdateWorkspace(dataDirectory: directory)
        let confirmation = UpdateStartupConfirmation(
            environment: [:],
            currentVersion: AppVersion("1.2.3"),
            dataDirectory: directory
        )

        XCTAssertNil(try confirmation.confirmIfRequested())
        XCTAssertFalse(FileManager.default.fileExists(atPath: workspace.confirmationURL.path))
    }

    func testPartialEnvironmentAndInvalidPathThrowWithoutWriting() throws {
        let directory = makeDataDirectory()
        let workspace = UpdateWorkspace(dataDirectory: directory)
        let version = try XCTUnwrap(AppVersion("1.2.3"))

        let onlyFile = UpdateStartupConfirmation(
            environment: [UpdateStartupConfirmation.fileEnvironmentKey: workspace.confirmationURL.path],
            currentVersion: version,
            dataDirectory: directory
        )
        XCTAssertThrowsError(try onlyFile.confirmIfRequested()) { error in
            XCTAssertEqual(error as? UpdateStartupConfirmationError, .missingRequestedVersion(current: "1.2.3"))
        }

        let blankVersion = UpdateStartupConfirmation(
            environment: [
                UpdateStartupConfirmation.fileEnvironmentKey: workspace.confirmationURL.path,
                UpdateStartupConfirmation.versionEnvironmentKey: "   ",
            ],
            currentVersion: version,
            dataDirectory: directory
        )
        XCTAssertThrowsError(try blankVersion.confirmIfRequested()) { error in
            XCTAssertEqual(error as? UpdateStartupConfirmationError, .missingRequestedVersion(current: "1.2.3"))
        }

        let onlyVersion = UpdateStartupConfirmation(
            environment: [UpdateStartupConfirmation.versionEnvironmentKey: "1.2.3"],
            currentVersion: version,
            dataDirectory: directory
        )
        XCTAssertThrowsError(try onlyVersion.confirmIfRequested()) { error in
            XCTAssertEqual(error as? UpdateStartupConfirmationError, .invalidPath)
        }

        let elsewhere = directory.appendingPathComponent("elsewhere.txt")
        let outside = UpdateStartupConfirmation(
            environment: [
                UpdateStartupConfirmation.fileEnvironmentKey: elsewhere.path,
                UpdateStartupConfirmation.versionEnvironmentKey: "1.2.3"
            ],
            currentVersion: version,
            dataDirectory: directory
        )
        XCTAssertThrowsError(try outside.confirmIfRequested()) { error in
            XCTAssertEqual(error as? UpdateStartupConfirmationError, .invalidPath)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: workspace.confirmationURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: elsewhere.path))
    }

    func testVersionMismatchAndMissingCurrentVersionThrowWithoutWriting() throws {
        let directory = makeDataDirectory()
        let workspace = UpdateWorkspace(dataDirectory: directory)
        let version = try XCTUnwrap(AppVersion("1.2.3"))
        let env = environment(for: workspace, version: "1.3.0")

        let mismatch = UpdateStartupConfirmation(
            environment: env,
            currentVersion: version,
            dataDirectory: directory
        )
        XCTAssertThrowsError(try mismatch.confirmIfRequested()) { error in
            XCTAssertEqual(
                error as? UpdateStartupConfirmationError,
                .versionMismatch(requested: "1.3.0", current: "1.2.3")
            )
        }

        let unparseable = UpdateStartupConfirmation(
            environment: environment(for: workspace, version: "not-a-version"),
            currentVersion: version,
            dataDirectory: directory
        )
        XCTAssertThrowsError(try unparseable.confirmIfRequested()) { error in
            XCTAssertEqual(
                error as? UpdateStartupConfirmationError,
                .versionMismatch(requested: "not-a-version", current: "1.2.3")
            )
        }

        let developmentBuild = UpdateStartupConfirmation(
            environment: environment(for: workspace, version: "1.2.3"),
            currentVersion: nil,
            dataDirectory: directory
        )
        XCTAssertThrowsError(try developmentBuild.confirmIfRequested()) { error in
            XCTAssertEqual(
                error as? UpdateStartupConfirmationError,
                .versionMismatch(requested: "1.2.3", current: nil)
            )
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: workspace.confirmationURL.path))
    }

    func testValidEnvironmentWritesAtomicMarkerWithRestrictedPermissionsAndIsIdempotent() throws {
        let directory = makeDataDirectory()
        let workspace = UpdateWorkspace(dataDirectory: directory)
        let version = try XCTUnwrap(AppVersion("1.2.3"))
        let confirmation = UpdateStartupConfirmation(
            environment: environment(for: workspace, version: "1.2.3"),
            currentVersion: version,
            dataDirectory: directory
        )

        XCTAssertEqual(try confirmation.confirmIfRequested(), version)
        let marker = workspace.confirmationURL
        XCTAssertEqual(try Data(contentsOf: marker), Data("1.2.3\n".utf8))
        let attributes = try FileManager.default.attributesOfItem(atPath: marker.path)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o600)

        XCTAssertEqual(try confirmation.confirmIfRequested(), version)
        XCTAssertEqual(try Data(contentsOf: marker), Data("1.2.3\n".utf8))
        let names = try FileManager.default.contentsOfDirectory(atPath: workspace.rootURL.path)
        XCTAssertFalse(names.contains { $0.hasSuffix(".tmp") }, "原子写入后不应残留临时文件")
    }
}
