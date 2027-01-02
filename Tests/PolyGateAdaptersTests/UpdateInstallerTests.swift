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
                ("startup-failed", .startupFailed),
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

    /// 安装脚本注入的确认环境变量键必须与适配器常量一致，避免两边漂移。
    func testInstallHelperScriptEmbedsStartupConfirmationEnvironmentKeys() {
        let source = UpdateInstallHelperScript.source
        XCTAssertTrue(source.contains(UpdateStartupConfirmation.fileEnvironmentKey))
        XCTAssertTrue(source.contains(UpdateStartupConfirmation.versionEnvironmentKey))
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

    /// 正常确认：写 success、不重启旧应用、清理事务目录与旧应用备份。
    func testHelperScriptCommitsOnStartupConfirmationAndCleansBackup() throws {
        let fixture = try HelperScriptFixture()
        defer { fixture.cleanup() }

        let status = try fixture.run(mode: "confirm", waitTicks: 100)

        XCTAssertEqual(status, 0, fixture.lastOutput)
        XCTAssertEqual(
            fixture.installer.readInstallResult(),
            UpdateInstallResult(version: fixture.version, outcome: .success)
        )
        XCTAssertEqual(fixture.bundleIdentifier(of: fixture.targetApp), HelperScriptFixture.newIdentifier)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.workspace.confirmationURL.path))
        XCTAssertFalse(fixture.hasTransactionDirectory())
        XCTAssertFalse(fixture.waitForLaunchLogLine("old", timeout: 0.3))
    }

    /// 超时未确认：写 startup-failed、终止新进程、恢复旧应用并重新启动，清理事务目录。
    func testHelperScriptRollsBackOnConfirmationTimeout() async throws {
        let fixture = try HelperScriptFixture()
        defer { fixture.cleanup() }

        let status = try fixture.run(mode: "hang", waitTicks: 15)
        try await Task.sleep(for: .milliseconds(400))

        XCTAssertEqual(status, 0, fixture.lastOutput)
        XCTAssertEqual(
            fixture.installer.readInstallResult(),
            UpdateInstallResult(version: fixture.version, outcome: .failure(.startupFailed))
        )
        XCTAssertEqual(fixture.bundleIdentifier(of: fixture.targetApp), HelperScriptFixture.oldIdentifier)
        XCTAssertTrue(fixture.waitForLaunchLogLine("old"))
        XCTAssertFalse(fixture.hasTransactionDirectory())
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.workspace.confirmationURL.path))
        XCTAssertEqual(try fixture.matchingProcessDescriptions().count, 0, "新应用进程应已被终止")
    }

    /// 前导零参数按十进制归一化，不被 POSIX shell 当作八进制或非法数字。
    func testHelperScriptNormalizesLeadingZeroTickArguments() throws {
        let fixture = try HelperScriptFixture()
        defer { fixture.cleanup() }

        let status = try fixture.run(mode: "hang", waitTicks: 0, waitTicksArgument: "08")

        XCTAssertEqual(status, 0, fixture.lastOutput)
        XCTAssertEqual(
            fixture.installer.readInstallResult(),
            UpdateInstallResult(version: fixture.version, outcome: .failure(.startupFailed))
        )
    }

    /// 新进程启动后退出：立即回滚并写 startup-failed。
    func testHelperScriptRollsBackWhenNewProcessExits() throws {
        let fixture = try HelperScriptFixture()
        defer { fixture.cleanup() }

        let status = try fixture.run(mode: "exit", waitTicks: 100)

        XCTAssertEqual(status, 0, fixture.lastOutput)
        XCTAssertEqual(
            fixture.installer.readInstallResult(),
            UpdateInstallResult(version: fixture.version, outcome: .failure(.startupFailed))
        )
        XCTAssertEqual(fixture.bundleIdentifier(of: fixture.targetApp), HelperScriptFixture.oldIdentifier)
        XCTAssertTrue(fixture.waitForLaunchLogLine("old"))
        XCTAssertFalse(fixture.hasTransactionDirectory())
    }

    /// 启动后观察窗口内从未观察到新进程：记录 launch-failed 并回滚。
    func testHelperScriptReportsLaunchFailedWhenNoProcessAppears() throws {
        let fixture = try HelperScriptFixture()
        defer { fixture.cleanup() }

        let status = try fixture.run(
            mode: "confirm",
            waitTicks: 100,
            launchTicks: 10,
            environment: ["FAKE_LAUNCHER_MODE": "noop"]
        )

        XCTAssertEqual(status, 0, fixture.lastOutput)
        XCTAssertEqual(
            fixture.installer.readInstallResult(),
            UpdateInstallResult(version: fixture.version, outcome: .failure(.launchFailed))
        )
        XCTAssertEqual(fixture.bundleIdentifier(of: fixture.targetApp), HelperScriptFixture.oldIdentifier)
        XCTAssertTrue(fixture.waitForLaunchLogLine("old"))
        XCTAssertFalse(fixture.hasTransactionDirectory())
    }

    /// 陈旧标记在启动前被删除，版本不匹配的标记不被接受，两者都回滚。
    func testHelperScriptRejectsStaleAndMismatchedConfirmation() throws {
        let staleFixture = try HelperScriptFixture()
        defer { staleFixture.cleanup() }
        try "\(staleFixture.version)\n".write(
            to: staleFixture.workspace.confirmationURL,
            atomically: true,
            encoding: .utf8
        )
        let staleStatus = try staleFixture.run(mode: "hang", waitTicks: 15)
        XCTAssertEqual(staleStatus, 0, staleFixture.lastOutput)
        XCTAssertEqual(
            staleFixture.installer.readInstallResult(),
            UpdateInstallResult(version: staleFixture.version, outcome: .failure(.startupFailed))
        )
        XCTAssertFalse(FileManager.default.fileExists(atPath: staleFixture.workspace.confirmationURL.path))

        let mismatchFixture = try HelperScriptFixture()
        defer { mismatchFixture.cleanup() }
        let mismatchStatus = try mismatchFixture.run(mode: "mismatch", waitTicks: 100)
        XCTAssertEqual(mismatchStatus, 0, mismatchFixture.lastOutput)
        XCTAssertEqual(
            mismatchFixture.installer.readInstallResult(),
            UpdateInstallResult(version: mismatchFixture.version, outcome: .failure(.startupFailed))
        )
        if let content = try? String(contentsOf: mismatchFixture.workspace.confirmationURL, encoding: .utf8) {
            XCTAssertNotEqual(content, "\(mismatchFixture.version)\n")
        }
        XCTAssertEqual(mismatchFixture.bundleIdentifier(of: mismatchFixture.targetApp), HelperScriptFixture.oldIdentifier)
    }

    /// 确认标记读取成功后即使写 success 失败也不回滚、不重启旧应用。
    func testHelperScriptDoesNotRollbackWhenSuccessResultWriteFailsAfterConfirmation() throws {
        let fixture = try HelperScriptFixture()
        defer { fixture.cleanup() }

        let status = try fixture.run(
            mode: "confirm",
            waitTicks: 100,
            environment: ["FAKE_BLOCK_RESULT": fixture.workspace.resultURL.path]
        )

        XCTAssertEqual(status, 0, fixture.lastOutput)
        XCTAssertEqual(fixture.bundleIdentifier(of: fixture.targetApp), HelperScriptFixture.newIdentifier)
        XCTAssertFalse(fixture.waitForLaunchLogLine("old", timeout: 0.3))
        XCTAssertFalse(fixture.hasTransactionDirectory())
        let isDirectory = (try? fixture.workspace.resultURL.resourceValues(forKeys: [.isDirectoryKey]))?
            .isDirectory ?? false
        XCTAssertTrue(isDirectory)
    }
}

/// 真实执行固定安装脚本的测试夹具：构造已签名的 fake 旧/新 `.app`、fake 启动器与日志。
private final class HelperScriptFixture {
    static let newIdentifier = "dev.polygate.fake.new"
    static let oldIdentifier = "dev.polygate.fake.old"

    let version: AppVersion
    let workspace: UpdateWorkspace
    let installer: UpdateInstaller
    let stagedApp: URL
    let targetApp: URL
    let launcher: URL
    let launchLog: URL
    var lastOutput = ""

    private let directory: URL

    init() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("pg-helper-script-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        version = try XCTUnwrap(AppVersion("0.2.0"))
        workspace = UpdateWorkspace(dataDirectory: directory)
        try workspace.ensureRootDirectory()
        installer = UpdateInstaller(workspace: workspace)
        stagedApp = workspace.extractedAppURL(for: version)
        targetApp = directory.appendingPathComponent("Installed/PolyGate.app", isDirectory: true)
        launcher = directory.appendingPathComponent("fake-launch.sh")
        launchLog = directory.appendingPathComponent("launch.log")
        try FileManager.default.createDirectory(
            at: targetApp.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Self.makeApp(at: targetApp, identifier: Self.oldIdentifier, script: Self.oldAppScript)
        try Self.makeApp(at: stagedApp, identifier: Self.newIdentifier, script: Self.newAppScript)
        try Self.launcherScript.write(to: launcher, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: launcher.path)
    }

    func cleanup() {
        try? FileManager.default.removeItem(at: directory)
    }

    func run(
        mode: String,
        waitTicks: Int,
        waitTicksArgument: String? = nil,
        launchTicks: Int? = nil,
        environment overrides: [String: String] = [:]
    ) throws -> Int32 {
        let scriptURL = workspace.helperScriptURL(id: UUID())
        try UpdateInstallHelperScript.source.write(to: scriptURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: scriptURL.path)

        let oldProcess = Process()
        oldProcess.executableURL = URL(fileURLWithPath: "/usr/bin/true")
        try oldProcess.run()
        oldProcess.waitUntilExit()

        let outputURL = directory.appendingPathComponent("script-output-\(UUID().uuidString).txt")
        FileManager.default.createFile(atPath: outputURL.path, contents: nil)
        let outputHandle = try FileHandle(forWritingTo: outputURL)
        defer { try? outputHandle.close() }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = [
            scriptURL.path,
            stagedApp.path,
            targetApp.path,
            String(oldProcess.processIdentifier),
            workspace.resultURL.path,
            version.description,
            launcher.path,
            waitTicksArgument ?? String(waitTicks)
        ]
        if let launchTicks {
            process.arguments?.append(String(launchTicks))
        }
        process.currentDirectoryURL = workspace.rootURL
        var environment = ProcessInfo.processInfo.environment
        environment["FAKE_APP_MODE"] = mode
        environment["FAKE_LAUNCH_LOG"] = launchLog.path
        for (key, value) in overrides {
            environment[key] = value
        }
        process.environment = environment
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = outputHandle
        process.standardError = outputHandle
        try process.run()
        process.waitUntilExit()
        lastOutput = (try? String(contentsOf: outputURL, encoding: .utf8)) ?? ""
        return process.terminationStatus
    }

    var launchLogText: String {
        (try? String(contentsOf: launchLog, encoding: .utf8)) ?? ""
    }

    var launchLogLines: [String] {
        launchLogText.split(separator: "\n").map(String.init)
    }

    func waitForLaunchLogLine(_ line: String, timeout: TimeInterval = 2) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if launchLogLines.contains(line) { return true }
            Thread.sleep(forTimeInterval: 0.05)
        }
        return launchLogLines.contains(line)
    }

    func bundleIdentifier(of app: URL) -> String? {
        let plistURL = app.appendingPathComponent("Contents/Info.plist")
        guard
            let data = try? Data(contentsOf: plistURL),
            let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        else { return nil }
        return plist["CFBundleIdentifier"] as? String
    }

    func hasTransactionDirectory() -> Bool {
        let parent = targetApp.deletingLastPathComponent()
        let names = (try? FileManager.default.contentsOfDirectory(atPath: parent.path)) ?? []
        return names.contains { $0.hasPrefix(".PolyGate-update.") }
    }

    func matchingProcessDescriptions() throws -> [String] {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/ps")
        process.arguments = ["-axww", "-o", "pid=", "-o", "command="]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let text = String(decoding: data, as: UTF8.self)
        let marker = "\(targetApp.path)/Contents/MacOS/"
        return text.split(separator: "\n").map(String.init).filter { $0.contains(marker) }
    }

    private static func makeApp(at app: URL, identifier: String, script: String) throws {
        let contents = app.appendingPathComponent("Contents", isDirectory: true)
        let macos = contents.appendingPathComponent("MacOS", isDirectory: true)
        try FileManager.default.createDirectory(at: macos, withIntermediateDirectories: true)
        let executable = macos.appendingPathComponent("Fake")
        try script.write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
        let plist: [String: Any] = [
            "CFBundleExecutable": "Fake",
            "CFBundleIdentifier": identifier,
            "CFBundlePackageType": "APPL",
            "CFBundleShortVersionString": "0.2.0"
        ]
        let plistData = try PropertyListSerialization.data(
            fromPropertyList: plist,
            format: .xml,
            options: 0
        )
        try plistData.write(to: contents.appendingPathComponent("Info.plist"))
        let sign = Process()
        sign.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        sign.arguments = ["--force", "--deep", "--sign", "-", app.path]
        sign.standardInput = FileHandle.nullDevice
        sign.standardOutput = FileHandle.nullDevice
        sign.standardError = FileHandle.nullDevice
        try sign.run()
        sign.waitUntilExit()
        guard sign.terminationStatus == 0 else {
            throw NSError(domain: "HelperScriptFixture", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "fake app 的 ad-hoc 签名失败"
            ])
        }
    }

    private static let oldAppScript = """
    #!/bin/sh
    if [ -n "${FAKE_LAUNCH_LOG:-}" ]; then
      /usr/bin/printf 'old\\n' >> "$FAKE_LAUNCH_LOG"
    fi
    /bin/sleep 0.1
    exit 0
    """

    private static let newAppScript = """
    #!/bin/sh
    mode="${FAKE_APP_MODE:-confirm}"
    case "$mode" in
      confirm)
        info="${POLYGATE_UPDATE_CONFIRMATION_FILE:-}"
        ver="${POLYGATE_UPDATE_CONFIRMATION_VERSION:-}"
        if [ -n "$info" ] && [ -n "$ver" ]; then
          /usr/bin/printf '%s\\n' "$ver" > "$info"
        fi
        /bin/sleep 0.3
        ;;
      mismatch)
        info="${POLYGATE_UPDATE_CONFIRMATION_FILE:-}"
        if [ -n "$info" ]; then
          /usr/bin/printf '0.0.1\\n' > "$info"
        fi
        /bin/sleep 0.35
        ;;
      exit)
        /bin/sleep 0.35
        ;;
      hang)
        while :; do /bin/sleep 1; done
        ;;
    esac
    exit 0
    """

    private static let launcherScript = """
    #!/bin/sh
    target=""
    while [ $# -gt 0 ]; do
      case "$1" in
        -n)
          shift
          ;;
        --env)
          export "$2"
          shift 2
          ;;
        *)
          target="$1"
          shift
          ;;
      esac
    done
    if [ -n "${FAKE_LAUNCH_LOG:-}" ]; then
      /usr/bin/printf '%s\\n' "$target" >> "$FAKE_LAUNCH_LOG"
    fi
    if [ -n "${FAKE_BLOCK_RESULT:-}" ] && [ -n "$target" ] && [ -z "${FAKE_BLOCKED:-}" ]; then
      /bin/mkdir -p "$FAKE_BLOCK_RESULT/inner" 2>/dev/null || true
      /usr/bin/touch "$FAKE_BLOCK_RESULT/inner/keep" 2>/dev/null || true
      export FAKE_BLOCKED=1
    fi
    if [ "${FAKE_LAUNCHER_MODE:-launch}" = "noop" ]; then
      if [ -n "${FAKE_LAUNCH_LOG:-}" ] && [ ! -f "$FAKE_LAUNCH_LOG.noop" ]; then
        : > "$FAKE_LAUNCH_LOG.noop"
        exit 0
      fi
    fi
    exe="$target/Contents/MacOS/Fake"
    [ -x "$exe" ] || exit 1
    "$exe" >/dev/null 2>&1 &
    exit 0
    """
}
