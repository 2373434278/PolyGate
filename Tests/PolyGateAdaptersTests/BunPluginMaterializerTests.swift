import CryptoKit
import XCTest
import PolyGateAdapters
import PolyGateCore
import PolyGateDomain

private struct MaterializerRunnerBehavior: Sendable {
    var status: Int32 = 0
    var output: String = ""
    var error: MaterializerRunnerError?
    var entryRelativePath: String?
    var writeEntryAsSymlink = false
    var symlinkTarget: URL?
    var installedPackageName: String = "@example/polygate-plugin-foo"
    var installedPackageVersion: String = "1.2.3"
    var lockfileContents: String? = "{\n  \"workspaces\": {\n    \"\": {\n      \"dependencies\": {\n        \"@example/polygate-plugin-foo\": \"1.2.3\"\n      }\n    }\n  }\n}\n"
    var omitInstalledPackageJSON = false
    var omitLockfile = false
    var packageMetadataPaddingBytes = 0
}

private enum MaterializerRunnerError: Error, Sendable {
    case timedOut(String)
    case launchFailed(String)
    case cancelled
}

private actor MaterializerFakeCommandRunner: RuntimeCommandRunning {
    private let behaviors: [MaterializerRunnerBehavior]
    private(set) var requests: [RuntimeCommandRequest] = []
    private(set) var timeouts: [Duration] = []
    private(set) var artifactsBeforeRun: [(hasNodeModules: Bool, hasLockfile: Bool)] = []

    init(behavior: MaterializerRunnerBehavior = MaterializerRunnerBehavior()) {
        behaviors = [behavior]
    }

    init(behaviors: [MaterializerRunnerBehavior]) {
        self.behaviors = behaviors.isEmpty ? [MaterializerRunnerBehavior()] : behaviors
    }

    func run(_ request: RuntimeCommandRequest, timeout: Duration) async throws -> RuntimeCommandResult {
        requests.append(request)
        timeouts.append(timeout)
        let behavior = behaviors[min(requests.count - 1, behaviors.count - 1)]
        if let error = behavior.error {
            switch error {
            case .timedOut(let output):
                throw RuntimeCommandError.timedOut(output: output)
            case .launchFailed(let reason):
                throw RuntimeCommandError.launchFailed(reason)
            case .cancelled:
                throw CancellationError()
            }
        }
        if let workingDirectory = request.workingDirectoryURL {
            let fm = FileManager.default
            artifactsBeforeRun.append((
                hasNodeModules: fm.fileExists(
                    atPath: workingDirectory.appendingPathComponent("node_modules").path
                ),
                hasLockfile: fm.fileExists(
                    atPath: workingDirectory.appendingPathComponent("bun.lock").path
                )
            ))
            if let entryRelativePath = behavior.entryRelativePath {
                let entryURL = workingDirectory.appendingPathComponent(entryRelativePath, isDirectory: false)
                try fm.createDirectory(
                    at: entryURL.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )
                if behavior.writeEntryAsSymlink, let target = behavior.symlinkTarget {
                    try fm.createSymbolicLink(at: entryURL, withDestinationURL: target)
                } else {
                    try Data("console.log('ok');\n".utf8).write(to: entryURL)
                }
            }
            if !behavior.writeEntryAsSymlink {
                let packageRoot = workingDirectory
                    .appendingPathComponent("node_modules/@example/polygate-plugin-foo", isDirectory: true)
                if !behavior.omitInstalledPackageJSON {
                    try fm.createDirectory(
                        at: packageRoot,
                        withIntermediateDirectories: true
                    )
                    let metadata: [String: String] = [
                        "name": behavior.installedPackageName,
                        "version": behavior.installedPackageVersion
                    ]
                    var metadataData = try JSONSerialization.data(withJSONObject: metadata)
                    if behavior.packageMetadataPaddingBytes > 0 {
                        metadataData.append(Data(repeating: 0x20, count: behavior.packageMetadataPaddingBytes))
                    }
                    try metadataData.write(to: packageRoot.appendingPathComponent("package.json"))
                }
                if !behavior.omitLockfile, let lockfileContents = behavior.lockfileContents {
                    try Data(lockfileContents.utf8)
                        .write(to: workingDirectory.appendingPathComponent("bun.lock"))
                }
            }
        }
        return RuntimeCommandResult(status: behavior.status, output: behavior.output)
    }
}

final class BunPluginMaterializerTests: XCTestCase {
    private var root: URL!
    private var staging: URL!
    private var cache: URL!
    private var runtimeBinary: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("polygate-plugin-materializer-\(UUID().uuidString)", isDirectory: true)
        staging = root.appendingPathComponent("plugin-staging", isDirectory: true)
        cache = root.appendingPathComponent("runtime-cache/bun", isDirectory: true)
        let runtimeDirectory = root.appendingPathComponent("runtimes/bun/1.5.0", isDirectory: true)
        try FileManager.default.createDirectory(
            at: staging,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        try FileManager.default.createDirectory(at: runtimeDirectory, withIntermediateDirectories: true)
        runtimeBinary = runtimeDirectory.appendingPathComponent("bun", isDirectory: false)
        try Data("fake-bun".utf8).write(to: runtimeBinary)
    }

    override func tearDownWithError() throws {
        if let root {
            try? FileManager.default.removeItem(at: root)
        }
        root = nil
        staging = nil
        cache = nil
        runtimeBinary = nil
    }

    private func makeManifest(
        entry: String = "node_modules/@example/polygate-plugin-foo/dist/index.js",
        args: [String] = ["--acp"]
    ) -> PluginManifest {
        PluginManifest(
            id: "example-foo",
            name: "Example Foo",
            summary: "测试插件",
            authors: ["PolyGate"],
            tags: ["acp"],
            license: "MIT",
            distribution: PluginDistribution(
                kind: .npm,
                package: "@example/polygate-plugin-foo",
                version: "1.2.3"
            ),
            entry: entry,
            args: args,
            runtimeRequirement: ">=1.5.0 <2.0.0",
            source: .builtin
        )
    }

    private func materialize(
        _ materializer: BunPluginMaterializer,
        manifest: PluginManifest,
        stages: @escaping @Sendable (PluginInstallStage) async -> Void = { _ in }
    ) async throws -> VerifiedPluginMaterialization {
        try await materializer.materialize(
            manifest: manifest,
            runtimeBinaryURL: runtimeBinary,
            stagingDirectory: staging,
            cacheDirectory: cache,
            onStage: stages
        )
    }

    private func assertThrowsCode(
        _ expected: PluginManagementErrorCode,
        file: StaticString = #filePath,
        line: UInt = #line,
        _ body: () async throws -> VerifiedPluginMaterialization
    ) async {
        do {
            _ = try await body()
            XCTFail("预期抛出 PluginManagementError", file: file, line: line)
        } catch let error as PluginManagementError {
            XCTAssertEqual(error.code, expected, "错误码不符: \(error)", file: file, line: line)
        } catch {
            XCTFail("抛出非 PluginManagementError: \(error)", file: file, line: line)
        }
    }

    func testMaterializeRejectsOversizedPackageMetadata() async throws {
        let manifest = makeManifest()
        let runner = MaterializerFakeCommandRunner(
            behavior: MaterializerRunnerBehavior(
                entryRelativePath: manifest.entry,
                packageMetadataPaddingBytes: 4 * 1024 * 1024
            )
        )
        let materializer = BunPluginMaterializer(commandRunner: runner)

        await assertThrowsCode(.pluginIntegrityFailed) {
            try await self.materialize(materializer, manifest: manifest)
        }
        let requests = await runner.requests
        // 校验失败会清理产物并重试一次；伪造产物仍超限时第二次失败并返回完整性错误。
        XCTAssertEqual(requests.count, 2)
    }

    func testMaterializeRunsExactBunAddWithStageProgressAndWritesMetadata() async throws {
        let manifest = makeManifest()
        let runner = MaterializerFakeCommandRunner(
            behavior: MaterializerRunnerBehavior(entryRelativePath: manifest.entry)
        )
        let materializer = BunPluginMaterializer(commandRunner: runner)
        let recorder = StageRecorder()
        let result = try await materialize(materializer, manifest: manifest) { stage in
            await recorder.record(stage)
        }

        let stages = await recorder.stages
        XCTAssertEqual(stages, [.downloadingDependencies, .verifyingEntry])
        XCTAssertEqual(result.entryRelativePath, manifest.entry)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let canonical = try encoder.encode(manifest)
        let expectedDigest = SHA256.hash(data: canonical)
            .map { String(format: "%02x", $0) }
            .joined()
        XCTAssertEqual(result.manifestDigest, expectedDigest)

        let requests = await runner.requests
        XCTAssertEqual(requests.count, 1)
        let request = try XCTUnwrap(requests.first)
        XCTAssertEqual(request.executableURL.standardizedFileURL, runtimeBinary.standardizedFileURL)
        XCTAssertEqual(
            request.arguments,
            ["add", "--exact", "--ignore-scripts", "@example/polygate-plugin-foo@1.2.3"]
        )
        XCTAssertEqual(request.workingDirectoryURL?.standardizedFileURL, staging.standardizedFileURL)
        XCTAssertEqual(request.environment?["BUN_INSTALL_CACHE_DIR"], cache.path)
        let pathPrefix = runtimeBinary.deletingLastPathComponent().standardizedFileURL.path + ":"
        XCTAssertTrue(try XCTUnwrap(request.environment?["PATH"]).hasPrefix(pathPrefix))
        let timeouts = await runner.timeouts
        XCTAssertEqual(timeouts, [.seconds(120)])

        let packageData = try Data(contentsOf: staging.appendingPathComponent("package.json"))
        let packageJSON = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: packageData) as? [String: Any]
        )
        let dependencies = try XCTUnwrap(packageJSON["dependencies"] as? [String: String])
        XCTAssertEqual(dependencies["@example/polygate-plugin-foo"], "1.2.3")
        XCTAssertEqual(packageJSON["private"] as? Bool, true)

        let bunfig = try String(contentsOf: staging.appendingPathComponent("bunfig.toml"), encoding: .utf8)
        XCTAssertTrue(bunfig.contains("[install]"))
        XCTAssertTrue(bunfig.contains("auto = \"disable\""))

        let cacheAttributes = try FileManager.default.attributesOfItem(atPath: cache.path)
        let cachePermissions = try XCTUnwrap(cacheAttributes[.posixPermissions] as? NSNumber).intValue
        XCTAssertEqual(cachePermissions & 0o777, 0o700)
    }

    func testMaterializeNonZeroExitMapsToInstallFailedWithOutputTail() async throws {
        let runner = MaterializerFakeCommandRunner(
            behavior: MaterializerRunnerBehavior(status: 7, output: "ERR_PACKAGE_NOT_FOUND\n")
        )
        let materializer = BunPluginMaterializer(commandRunner: runner)
        await assertThrowsCode(.pluginInstallFailed) {
            try await self.materialize(materializer, manifest: self.makeManifest())
        }
        do {
            _ = try await materialize(materializer, manifest: makeManifest())
            XCTFail("预期失败")
        } catch let error as PluginManagementError {
            XCTAssertEqual(error.code, .pluginInstallFailed)
            XCTAssertEqual(error.outputTail, "ERR_PACKAGE_NOT_FOUND\n")
        }
    }

    func testMaterializeTimeoutMapsToInstallFailedWithOutputTail() async throws {
        let runner = MaterializerFakeCommandRunner(
            behavior: MaterializerRunnerBehavior(error: .timedOut("partial output"))
        )
        let materializer = BunPluginMaterializer(commandRunner: runner)
        do {
            _ = try await materialize(materializer, manifest: makeManifest())
            XCTFail("预期超时失败")
        } catch let error as PluginManagementError {
            XCTAssertEqual(error.code, .pluginInstallFailed)
            XCTAssertEqual(error.outputTail, "partial output")
        }
    }

    func testMaterializeLaunchFailureMapsToInstallFailed() async throws {
        let runner = MaterializerFakeCommandRunner(
            behavior: MaterializerRunnerBehavior(error: .launchFailed("not executable"))
        )
        let materializer = BunPluginMaterializer(commandRunner: runner)
        await assertThrowsCode(.pluginInstallFailed) {
            try await self.materialize(materializer, manifest: self.makeManifest())
        }
    }

    func testMaterializeCancellationPropagatesCancellationError() async throws {
        let runner = MaterializerFakeCommandRunner(
            behavior: MaterializerRunnerBehavior(error: .cancelled)
        )
        let materializer = BunPluginMaterializer(commandRunner: runner)
        do {
            _ = try await materialize(materializer, manifest: makeManifest())
            XCTFail("预期取消")
        } catch is CancellationError {
            // 预期取消原样传播，由协调器清理 staging。
        } catch {
            XCTFail("预期 CancellationError，实际为 \(error)")
        }
    }

    func testMaterializeMissingEntryThrowsIntegrityFailure() async throws {
        let runner = MaterializerFakeCommandRunner()
        let materializer = BunPluginMaterializer(commandRunner: runner)
        await assertThrowsCode(.pluginIntegrityFailed) {
            try await self.materialize(materializer, manifest: self.makeManifest())
        }
        let requestCount = await runner.requests.count
        XCTAssertEqual(requestCount, 1)
    }

    func testMaterializeSymlinkEntryThrowsIntegrityFailure() async throws {
        let manifest = makeManifest()
        let outside = root.appendingPathComponent("outside-entry.js", isDirectory: false)
        try Data("outside".utf8).write(to: outside)
        let runner = MaterializerFakeCommandRunner(
            behavior: MaterializerRunnerBehavior(
                entryRelativePath: manifest.entry,
                writeEntryAsSymlink: true,
                symlinkTarget: outside
            )
        )
        let materializer = BunPluginMaterializer(commandRunner: runner)
        await assertThrowsCode(.pluginIntegrityFailed) {
            try await self.materialize(materializer, manifest: manifest)
        }
    }

    func testMaterializeInvalidManifestIsRejectedBeforeCommand() async throws {
        let runner = MaterializerFakeCommandRunner(
            behavior: MaterializerRunnerBehavior(entryRelativePath: "../outside.js")
        )
        let materializer = BunPluginMaterializer(commandRunner: runner)
        await assertThrowsCode(.pluginInvalidManifest) {
            try await self.materialize(materializer, manifest: self.makeManifest(entry: "../outside.js"))
        }
        let requestCount = await runner.requests.count
        XCTAssertEqual(requestCount, 0)
    }

    /// 清单声明的入口不在 node_modules 内属于确定性失败，执行 bun add 前即拒绝且不重试。
    func testMaterializeEntryOutsideNodeModulesIsRejectedBeforeCommand() async throws {
        let runner = MaterializerFakeCommandRunner(
            behavior: MaterializerRunnerBehavior(entryRelativePath: "outside.js")
        )
        let materializer = BunPluginMaterializer(commandRunner: runner)
        await assertThrowsCode(.pluginIntegrityFailed) {
            try await self.materialize(materializer, manifest: self.makeManifest(entry: "outside.js"))
        }
        let requestCount = await runner.requests.count
        XCTAssertEqual(requestCount, 0)
    }

    func testMaterializeManifestArgWithNULIsRejectedBeforeCommand() async throws {
        let runner = MaterializerFakeCommandRunner()
        let materializer = BunPluginMaterializer(commandRunner: runner)
        await assertThrowsCode(.pluginInvalidManifest) {
            try await self.materialize(materializer, manifest: self.makeManifest(args: ["--acp", "bad\u{0}arg"]))
        }
        let requestCount = await runner.requests.count
        XCTAssertEqual(requestCount, 0)
    }

    func testMaterializeRejectsSymlinkStagingDirectory() async throws {
        let realStaging = root.appendingPathComponent("real-staging", isDirectory: true)
        try FileManager.default.createDirectory(at: realStaging, withIntermediateDirectories: true)
        try FileManager.default.removeItem(at: staging)
        try FileManager.default.createSymbolicLink(at: staging, withDestinationURL: realStaging)
        let runner = MaterializerFakeCommandRunner()
        let materializer = BunPluginMaterializer(commandRunner: runner)
        await assertThrowsCode(.pluginInstallFailed) {
            try await self.materialize(materializer, manifest: self.makeManifest())
        }
        let requestCount = await runner.requests.count
        XCTAssertEqual(requestCount, 0)
    }

    func testMaterializeDoesNotRetryWhenInstalledPackageVersionMismatches() async throws {
        let manifest = makeManifest()
        let runner = MaterializerFakeCommandRunner(behaviors: [
            MaterializerRunnerBehavior(
                entryRelativePath: manifest.entry,
                installedPackageVersion: "9.9.9"
            ),
            MaterializerRunnerBehavior(entryRelativePath: manifest.entry),
        ])
        let materializer = BunPluginMaterializer(commandRunner: runner)
        do {
            _ = try await materialize(materializer, manifest: manifest)
            XCTFail("版本不符属于确定性失败，不应重试")
        } catch let error as PluginManagementError {
            XCTAssertEqual(error.code, .pluginIntegrityFailed)
            XCTAssertTrue(error.message.contains("已安装依赖版本不符"), error.message)
        }
        let requestCount = await runner.requests.count
        XCTAssertEqual(requestCount, 1)
    }

    func testMaterializeReverifiesEntryAfterRetry() async throws {
        let manifest = makeManifest()
        let missingDependencyLock = "{\"workspaces\": {\"\": {\"dependencies\": {}}}}\n"
        let runner = MaterializerFakeCommandRunner(behaviors: [
            MaterializerRunnerBehavior(
                entryRelativePath: manifest.entry,
                lockfileContents: missingDependencyLock
            ),
            MaterializerRunnerBehavior(),
        ])
        let materializer = BunPluginMaterializer(commandRunner: runner)
        await assertThrowsCode(.pluginIntegrityFailed) {
            try await self.materialize(materializer, manifest: manifest)
        }
        let requestCount = await runner.requests.count
        XCTAssertEqual(requestCount, 2)
    }

    func testMaterializeRetriesOnceWhenLockfileMissesExactDependency() async throws {
        let manifest = makeManifest()
        let runner = MaterializerFakeCommandRunner(behaviors: [
            MaterializerRunnerBehavior(
                entryRelativePath: manifest.entry,
                lockfileContents: "{\"workspaces\": {\"\": {\"dependencies\": {}}}}\n"
            ),
            MaterializerRunnerBehavior(entryRelativePath: manifest.entry),
        ])
        let materializer = BunPluginMaterializer(commandRunner: runner)
        _ = try await materialize(materializer, manifest: manifest)

        let requestCount = await runner.requests.count
        XCTAssertEqual(requestCount, 2)
    }

    /// 传递依赖命中同版本但根工作空间缺失时必须拒绝，不能把 packages 下的条目当根依赖。
    func testMaterializeRejectsTransitiveDependencyWithoutRootLock() async throws {
        let manifest = makeManifest()
        let lockfile = """
        {"workspaces":{"":{"dependencies":{}},"node_modules/@example/other":{"dependencies":{"@example/polygate-plugin-foo":"1.2.3"}}}}
        """
        let behavior = MaterializerRunnerBehavior(
            entryRelativePath: manifest.entry,
            lockfileContents: lockfile
        )
        let runner = MaterializerFakeCommandRunner(behaviors: [behavior, behavior])
        let materializer = BunPluginMaterializer(commandRunner: runner)
        await assertThrowsCode(.pluginIntegrityFailed) {
            try await self.materialize(materializer, manifest: manifest)
        }
        let requestCount = await runner.requests.count
        XCTAssertEqual(requestCount, 2)
    }

    func testMaterializeFailsAfterRetryStillHasMissingLockfileDependency() async throws {
        let manifest = makeManifest()
        let missingDependencyLock = "{\"workspaces\": {\"\": {\"dependencies\": {}}}}\n"
        let wrong = MaterializerRunnerBehavior(
            entryRelativePath: manifest.entry,
            lockfileContents: missingDependencyLock
        )
        let runner = MaterializerFakeCommandRunner(behaviors: [wrong, wrong])
        let materializer = BunPluginMaterializer(commandRunner: runner)
        do {
            _ = try await materialize(materializer, manifest: manifest)
            XCTFail("重试后锁文件仍缺依赖应失败")
        } catch let error as PluginManagementError {
            XCTAssertEqual(error.code, .pluginIntegrityFailed)
            XCTAssertEqual(error.diagnostic, .integrityMismatch)
            XCTAssertTrue(error.message.contains("bun.lock"), error.message)
            XCTAssertTrue(error.message.contains("重试后仍失败"), error.message)
        }
        let requestCount = await runner.requests.count
        XCTAssertEqual(requestCount, 2)
    }

    func testMaterializeClearsPluginCacheEntriesBeforeRetry() async throws {
        let manifest = makeManifest()
        let fm = FileManager.default
        let scoped = cache.appendingPathComponent("@example", isDirectory: true)
        let staleVersionDirectory = scoped.appendingPathComponent("polygate-plugin-foo@1.2.3", isDirectory: true)
        let stalePackageDirectory = scoped.appendingPathComponent("polygate-plugin-foo", isDirectory: true)
        let otherScoped = scoped.appendingPathComponent("other-plugin@1.0.0", isDirectory: true)
        let unscoped = cache.appendingPathComponent("other@1.0.0", isDirectory: true)
        for directory in [staleVersionDirectory, stalePackageDirectory, otherScoped, unscoped] {
            try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        try Data("broken".utf8).write(
            to: staleVersionDirectory.appendingPathComponent("index.js")
        )
        let runner = MaterializerFakeCommandRunner(behaviors: [
            MaterializerRunnerBehavior(
                entryRelativePath: manifest.entry,
                lockfileContents: "{\"workspaces\": {\"\": {\"dependencies\": {}}}}\n"
            ),
            MaterializerRunnerBehavior(entryRelativePath: manifest.entry),
        ])
        let materializer = BunPluginMaterializer(commandRunner: runner)

        _ = try await materialize(materializer, manifest: manifest)

        XCTAssertFalse(fm.fileExists(atPath: staleVersionDirectory.path))
        XCTAssertFalse(fm.fileExists(atPath: stalePackageDirectory.path))
        XCTAssertTrue(fm.fileExists(atPath: otherScoped.path))
        XCTAssertTrue(fm.fileExists(atPath: unscoped.path))
    }

    func testMaterializeRejectsUnterminatedBlockCommentInLockfile() async throws {
        let manifest = makeManifest()
        let lockfile = """
        {
          "workspaces": {
            "": {
              "dependencies": {
                "@example/polygate-plugin-foo": "1.2.3"
              }
            }
          }
        } /* 未闭合
        """
        let runner = MaterializerFakeCommandRunner(
            behavior: MaterializerRunnerBehavior(
                entryRelativePath: manifest.entry,
                lockfileContents: lockfile
            )
        )
        let materializer = BunPluginMaterializer(commandRunner: runner)

        await assertThrowsCode(.pluginIntegrityFailed) {
            try await self.materialize(materializer, manifest: manifest)
        }
    }

    func testMaterializeAcceptsJSONCLockfileWithRootDependency() async throws {
        let manifest = makeManifest()
        let jsonc = """
        {
          // 根工作空间依赖注释
          /* 块注释覆盖开始 */
          "workspaces": {
            "" : {
              "note": "escaped \\\"quote\\\", http://example.com, keep /* not comment */",
              "dependencies": {
                "@example/polygate-plugin-foo": "1.2.3", /* 尾逗号后块注释 */
              },
            },
          },
        }
        """
        let runner = MaterializerFakeCommandRunner(
            behavior: MaterializerRunnerBehavior(
                entryRelativePath: manifest.entry,
                lockfileContents: jsonc
            )
        )
        let materializer = BunPluginMaterializer(commandRunner: runner)

        let result = try await materialize(materializer, manifest: manifest)

        XCTAssertEqual(result.entryRelativePath, manifest.entry)
        let requestCount = await runner.requests.count
        XCTAssertEqual(requestCount, 1)
    }
}

private actor StageRecorder {
    private(set) var stages: [PluginInstallStage] = []

    func record(_ stage: PluginInstallStage) {
        stages.append(stage)
    }
}
