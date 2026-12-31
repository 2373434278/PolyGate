import XCTest
import PolyGateCore
import PolyGateDomain
import PolyGateAdapters

/// `UpdateInstaller` 结果文件解析与清理行为测试。
final class UpdateInstallerTests: XCTestCase {
    /// 在独立临时数据目录中创建安装器并执行测试体，结束后清理目录。
    private func withInstaller(_ body: (UpdateInstaller, UpdateWorkspace) throws -> Void) throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("pg-update-installer-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let workspace = UpdateWorkspace(dataDirectory: directory)
        try workspace.ensureRootDirectory()
        try body(UpdateInstaller(workspace: workspace), workspace)
    }

    /// 成功与全部固定失败代码都能解析；未知失败代码映射为 `.unknown`。
    func testReadInstallResultParsesSuccessAndFailureCodes() throws {
        let version = try XCTUnwrap(AppVersion("0.2.0"))
        try withInstaller { installer, workspace in
            try "success\n0.2.0\n".write(to: workspace.resultURL, atomically: true, encoding: .utf8)
            XCTAssertEqual(
                installer.readInstallResult(),
                UpdateInstallResult(version: version, outcome: .success)
            )

            let cases: [(String, UpdateInstallFailure)] = [
                ("timeout", .timeout),
                ("copy-failed", .copyFailed),
                ("backup-failed", .backupFailed),
                ("replace-failed", .replaceFailed),
                ("launch-failed", .launchFailed),
                ("unexpected-code", .unknown)
            ]
            for (rawCode, expected) in cases {
                try "failure\n0.2.0\n\(rawCode)\n"
                    .write(to: workspace.resultURL, atomically: true, encoding: .utf8)
                XCTAssertEqual(
                    installer.readInstallResult(),
                    UpdateInstallResult(version: version, outcome: .failure(expected)),
                    "失败代码 \(rawCode) 解析不匹配"
                )
            }
        }
    }

    /// 格式损坏或行数/版本不合法的结果文件会删除并返回 nil。
    func testReadInstallResultDeletesMalformedResultFile() throws {
        let malformedContents = [
            "bogus\n0.2.0\n",
            "success\n0.2\n",
            "failure\n0.2.0\n",
            "failure\n0.2.0\n\n"
        ]
        try withInstaller { installer, workspace in
            for content in malformedContents {
                try content.write(to: workspace.resultURL, atomically: true, encoding: .utf8)
                XCTAssertNil(installer.readInstallResult(), "内容应判为损坏: \(content.debugDescription)")
                XCTAssertFalse(
                    FileManager.default.fileExists(atPath: workspace.resultURL.path),
                    "损坏结果文件应被删除"
                )
            }
        }
    }

    /// 辅助脚本常量必须能通过 `/bin/sh -n` 语法检查。
    func testInstallHelperScriptHasValidShellSyntax() throws {
        let scriptURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("pg-install-helper-\(UUID().uuidString).sh")
        defer { try? FileManager.default.removeItem(at: scriptURL) }
        try UpdateInstallHelperScript.source.write(to: scriptURL, atomically: true, encoding: .utf8)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-n", scriptURL.path]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
    }

    /// 清理结果文件与丢弃暂存目录分别移除对应产物。
    func testClearAndDiscardRemoveResultAndStaging() throws {
        let version = try XCTUnwrap(AppVersion("0.2.0"))
        try withInstaller { installer, workspace in
            try "failure\n0.2.0\nreplace-failed\n"
                .write(to: workspace.resultURL, atomically: true, encoding: .utf8)
            let versionDirectory = workspace.versionDirectoryURL(for: version)
            try FileManager.default.createDirectory(at: versionDirectory, withIntermediateDirectories: true)
            try Data("zip".utf8).write(to: workspace.downloadURL(for: version))

            installer.clearInstallResult()
            XCTAssertFalse(FileManager.default.fileExists(atPath: workspace.resultURL.path))

            installer.discardPreparedUpdate()
            XCTAssertFalse(FileManager.default.fileExists(atPath: workspace.stagingRootURL.path))
        }
    }
}
