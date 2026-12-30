import Foundation
import XCTest
@testable import PolyGateAdapters
@testable import PolyGateCore
@testable import PolyGateUI

// MARK: - Fixtures

private enum FixtureBehavior: Sendable, Equatable {
    case success
    case failRuntimeBuild
    case missingRuntimeArtifact
    case missingExtractedRoot
}

private func makeTemporaryRoot() throws -> URL {
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("polygate-source-build-tests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    return directory
}

private func makeFakeTools(at directory: URL) throws {
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    for tool in ["curl", "tar", "make", "go"] {
        let url = directory.appendingPathComponent(tool)
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    }
}

private func materializeOCRBinaries(in directory: URL?) throws {
    guard let directory else { return }
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    for name in ["ocr-acp", "ocr"] {
        let url = directory.appendingPathComponent(name)
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    }
}

private func makeInstalledBinaries(in managed: URL, itemID: String) -> SourceBuildInstalledBinaries {
    let adapterPath = managed.appendingPathComponent("ocr-acp").standardizedFileURL.path
    let runtimePath = managed.appendingPathComponent("ocr").standardizedFileURL.path
    return SourceBuildInstalledBinaries(
        itemID: itemID,
        adapterPath: adapterPath,
        runtimePath: runtimePath,
        launchArguments: ["--ocr-binary", runtimePath]
    )
}

/// 用假的子进程执行器模拟 curl / tar / make 的确定性目录与产物变化。
private actor FixtureBuildRunner: SourceBuildCommandRunning {
    let sourceDirectoryName: String
    let behavior: FixtureBehavior
    private var recorded: [SourceBuildCommandRequest] = []

    init(sourceDirectoryName: String, behavior: FixtureBehavior = .success) {
        self.sourceDirectoryName = sourceDirectoryName
        self.behavior = behavior
    }

    func requests() -> [SourceBuildCommandRequest] {
        recorded
    }

    func run(_ request: SourceBuildCommandRequest) async throws -> SourceBuildCommandResult {
        recorded.append(request)
        let fm = FileManager.default
        let tool = URL(fileURLWithPath: request.executable).lastPathComponent
        switch tool {
        case "curl":
            guard let outputIndex = request.arguments.firstIndex(of: "-o"),
                  request.arguments.indices.contains(outputIndex + 1) else {
                return SourceBuildCommandResult(exitCode: 64, output: "missing archive path")
            }
            let archive = request.arguments[outputIndex + 1]
            try Data().write(to: URL(fileURLWithPath: archive))
            return SourceBuildCommandResult(exitCode: 0, output: "downloaded")
        case "tar":
            if behavior == .missingExtractedRoot {
                return SourceBuildCommandResult(exitCode: 0, output: "extracted empty archive")
            }
            guard let extractDir = request.arguments.last else {
                return SourceBuildCommandResult(exitCode: 64, output: "missing extraction directory")
            }
            let repo = URL(fileURLWithPath: extractDir, isDirectory: true)
                .appendingPathComponent(sourceDirectoryName, isDirectory: true)
            try fm.createDirectory(
                at: repo.appendingPathComponent("dist", isDirectory: true),
                withIntermediateDirectories: true
            )
            return SourceBuildCommandResult(exitCode: 0, output: "extracted")
        case "make":
            let isAdapter = request.arguments.contains("-C")
            if !isAdapter && behavior == .failRuntimeBuild {
                return SourceBuildCommandResult(exitCode: 2, output: "go: build failed: fixture boom")
            }
            if !isAdapter && behavior == .missingRuntimeArtifact {
                return SourceBuildCommandResult(exitCode: 0, output: "runtime target skipped")
            }
            let artifactName = isAdapter ? "ocr-acp" : "opencodereview"
            let artifact = request.workingDirectory
                .appendingPathComponent("dist", isDirectory: true)
                .appendingPathComponent(artifactName)
            try fm.createDirectory(at: artifact.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("#!/bin/sh\nexit 0\n".utf8).write(to: artifact)
            return SourceBuildCommandResult(exitCode: 0, output: "built \(artifactName)")
        default:
            return SourceBuildCommandResult(exitCode: 127, output: "unexpected tool \(tool)")
        }
    }
}

private actor PhaseRecorder {
    private var recorded: [LibrarySourceBuildPhase] = []

    func record(_ phase: LibrarySourceBuildPhase) {
        recorded.append(phase)
    }

    func phases() -> [LibrarySourceBuildPhase] {
        recorded
    }

    func stages() -> [LibrarySourceBuildStage] {
        recorded.compactMap(\.runningStage)
    }
}

private actor AsyncGate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }

    func open() {
        isOpen = true
        for waiter in waiters {
            waiter.resume()
        }
        waiters.removeAll()
    }
}

private actor GatedSourceBuilder: LibrarySourceBuilding {
    let gate: AsyncGate
    let binaries: SourceBuildInstalledBinaries
    let directory: URL?
    private var callCount = 0

    init(gate: AsyncGate, binaries: SourceBuildInstalledBinaries, directory: URL?) {
        self.gate = gate
        self.binaries = binaries
        self.directory = directory
    }

    func calls() -> Int {
        callCount
    }

    func buildAndInstall(
        spec: LibrarySourceBuildSpec,
        onPhase: @escaping @MainActor @Sendable (LibrarySourceBuildPhase) async -> Void
    ) async throws -> SourceBuildInstalledBinaries {
        callCount += 1
        await onPhase(.running(.downloading))
        await gate.wait()
        try materializeOCRBinaries(in: directory)
        return binaries
    }
}

private actor StubSourceBuilder: LibrarySourceBuilding {
    let result: Result<SourceBuildInstalledBinaries, LibrarySourceBuildFailure>
    let directory: URL?
    private var recordedSpecs: [LibrarySourceBuildSpec] = []

    init(
        result: Result<SourceBuildInstalledBinaries, LibrarySourceBuildFailure>,
        directory: URL? = nil
    ) {
        self.result = result
        self.directory = directory
    }

    func calls() -> Int {
        recordedSpecs.count
    }

    func specs() -> [LibrarySourceBuildSpec] {
        recordedSpecs
    }

    func buildAndInstall(
        spec: LibrarySourceBuildSpec,
        onPhase: @escaping @MainActor @Sendable (LibrarySourceBuildPhase) async -> Void
    ) async throws -> SourceBuildInstalledBinaries {
        recordedSpecs.append(spec)
        await onPhase(.running(.downloading))
        switch result {
        case .success(let binaries):
            try materializeOCRBinaries(in: directory)
            return binaries
        case .failure(let failure):
            throw failure
        }
    }
}

// MARK: - Tests

@MainActor
final class SourceBuildInstallerTests: XCTestCase {
    private func openCodeReviewItem() throws -> PolyGateUI.LibraryItem {
        try XCTUnwrap(LibraryCatalog.find("acp-opencodereview"))
    }

    func testCatalogSpecDescribesCodeloadBuildAndManagedRuntimeArguments() throws {
        let item = try openCodeReviewItem()
        XCTAssertEqual(item.name, "OpenCodeReview")
        XCTAssertEqual(item.kind, .acp)
        XCTAssertEqual(item.agentCommand, "~/Library/Application Support/PolyGate/agents/ocr-acp")
        let installCommand = try XCTUnwrap(item.installCommand)
        XCTAssertTrue(installCommand.contains("codeload.github.com/alibaba/open-code-review"))

        let spec = try XCTUnwrap(item.sourceBuildSpec)
        XCTAssertEqual(spec.itemID, "acp-opencodereview")
        XCTAssertEqual(
            spec.archiveURL,
            "https://codeload.github.com/alibaba/open-code-review/tar.gz/refs/tags/v1.15.6"
        )
        XCTAssertEqual(spec.sourceDirectoryName, "open-code-review-1.15.6")
        XCTAssertEqual(spec.adapterExecutableName, "ocr-acp")
        XCTAssertEqual(spec.runtimeExecutableName, "ocr")
        XCTAssertEqual(spec.runtimeArgumentFlag, "--ocr-binary")
        XCTAssertEqual(spec.requiredTools, ["curl", "tar", "make", "go"])
        XCTAssertEqual(spec.buildSteps.map(\.stage), [.buildingRuntime, .buildingAdapter])

        let managedRuntime = "/tmp/managed/ocr"
        XCTAssertEqual(
            item.runtimeLaunchArguments(runtimePath: managedRuntime),
            ["--ocr-binary", managedRuntime]
        )
        XCTAssertEqual(spec.runtimeLaunchArguments(runtimePath: managedRuntime), ["--ocr-binary", managedRuntime])
    }

    func testInstallerDownloadsExtractsBuildsAndInstallsExecutables() async throws {
        let root = try makeTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let toolDir = root.appendingPathComponent("tools", isDirectory: true)
        try makeFakeTools(at: toolDir)
        let managed = root.appendingPathComponent("managed", isDirectory: true)
        let tempBase = root.appendingPathComponent("work", isDirectory: true)
        try FileManager.default.createDirectory(at: tempBase, withIntermediateDirectories: true)

        let spec = try XCTUnwrap(try openCodeReviewItem().sourceBuildSpec)
        let runner = FixtureBuildRunner(sourceDirectoryName: spec.sourceDirectoryName)
        let recorder = PhaseRecorder()
        let toolPath = toolDir.path
        let installer = SourceBuildInstaller(
            runner: runner,
            searchPathsProvider: { [toolPath] },
            managedDirectory: managed,
            temporaryDirectory: tempBase
        )

        let binaries = try await installer.buildAndInstall(spec: spec) { phase in
            await recorder.record(phase)
        }

        let expectedAdapter = managed.appendingPathComponent("ocr-acp").standardizedFileURL.path
        let expectedRuntime = managed.appendingPathComponent("ocr").standardizedFileURL.path
        XCTAssertEqual(binaries.itemID, spec.itemID)
        XCTAssertEqual(binaries.adapterPath, expectedAdapter)
        XCTAssertEqual(binaries.runtimePath, expectedRuntime)
        XCTAssertEqual(binaries.launchArguments, ["--ocr-binary", expectedRuntime])

        let fm = FileManager.default
        for path in [expectedAdapter, expectedRuntime] {
            XCTAssertTrue(fm.isExecutableFile(atPath: path), "\(path) 应可执行")
            let attributes = try fm.attributesOfItem(atPath: path)
            let permissions = (attributes[.posixPermissions] as? NSNumber)?.intValue ?? 0
            XCTAssertEqual(permissions & 0o111, 0o111)
        }

        let stages = await recorder.stages()
        XCTAssertEqual(stages, LibrarySourceBuildStage.allCases)
        XCTAssertEqual(stages, [
            .checkingToolchain, .downloading, .extracting, .buildingRuntime, .buildingAdapter, .installing,
        ])

        let requests = await runner.requests()
        XCTAssertEqual(requests.map { URL(fileURLWithPath: $0.executable).lastPathComponent }, [
            "curl", "tar", "make", "make",
        ])
        let curl = try XCTUnwrap(requests.first)
        XCTAssertEqual(curl.arguments.last, spec.archiveURL)
        XCTAssertEqual(curl.environment["PATH"], toolPath)
        let archivePath = try XCTUnwrap(curl.arguments.first { $0.hasSuffix("source.tar.gz") })
        XCTAssertTrue(archivePath.hasPrefix(tempBase.path + "/"), "源码包应放在临时目录：\(archivePath)")

        let tar = requests[1]
        XCTAssertEqual(Array(tar.arguments.prefix(1)), ["-xzf"])
        XCTAssertEqual(requests[2].arguments, spec.buildSteps[0].makeArguments)
        XCTAssertEqual(requests[3].arguments, spec.buildSteps[1].makeArguments)
        XCTAssertEqual(requests[2].workingDirectory.lastPathComponent, spec.sourceDirectoryName)
        XCTAssertTrue(
            requests[2].workingDirectory.path.hasPrefix(tempBase.path + "/"),
            "make 应在临时解压目录内运行：\(requests[2].workingDirectory.path)"
        )

        let leftovers = try fm.contentsOfDirectory(atPath: tempBase.path)
        XCTAssertTrue(leftovers.isEmpty, "临时构建目录应在结束后清理：\(leftovers)")
    }

    func testInstallerFailsBeforeRunningCommandsWhenToolchainIsMissing() async throws {
        let root = try makeTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let emptyTools = root.appendingPathComponent("empty-tools", isDirectory: true)
        try FileManager.default.createDirectory(at: emptyTools, withIntermediateDirectories: true)
        let managed = root.appendingPathComponent("managed", isDirectory: true)
        let tempBase = root.appendingPathComponent("work", isDirectory: true)
        try FileManager.default.createDirectory(at: tempBase, withIntermediateDirectories: true)

        let spec = try XCTUnwrap(try openCodeReviewItem().sourceBuildSpec)
        let runner = FixtureBuildRunner(sourceDirectoryName: spec.sourceDirectoryName)
        let recorder = PhaseRecorder()
        let emptyPath = emptyTools.path
        let installer = SourceBuildInstaller(
            runner: runner,
            searchPathsProvider: { [emptyPath] },
            managedDirectory: managed,
            temporaryDirectory: tempBase
        )

        do {
            _ = try await installer.buildAndInstall(spec: spec) { phase in
                await recorder.record(phase)
            }
            XCTFail("缺少构建工具时应失败")
        } catch let failure as LibrarySourceBuildFailure {
            XCTAssertEqual(failure, .missingTool("curl"))
            XCTAssertEqual(failure.outputTail, "")
        }

        let requests = await runner.requests()
        XCTAssertTrue(requests.isEmpty, "缺少工具时不应启动任何命令")
        let stages = await recorder.stages()
        XCTAssertEqual(stages, [.checkingToolchain])
        XCTAssertFalse(FileManager.default.fileExists(atPath: managed.path), "失败时不应创建托管目录")
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: tempBase.path)
        XCTAssertTrue(leftovers.isEmpty)
    }

    func testInstallerReportsCommandFailureWithStageExitCodeAndOutputTail() async throws {
        let root = try makeTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let toolDir = root.appendingPathComponent("tools", isDirectory: true)
        try makeFakeTools(at: toolDir)
        let managed = root.appendingPathComponent("managed", isDirectory: true)
        let tempBase = root.appendingPathComponent("work", isDirectory: true)
        try FileManager.default.createDirectory(at: tempBase, withIntermediateDirectories: true)

        let spec = try XCTUnwrap(try openCodeReviewItem().sourceBuildSpec)
        let runner = FixtureBuildRunner(sourceDirectoryName: spec.sourceDirectoryName, behavior: .failRuntimeBuild)
        let recorder = PhaseRecorder()
        let toolPath = toolDir.path
        let installer = SourceBuildInstaller(
            runner: runner,
            searchPathsProvider: { [toolPath] },
            managedDirectory: managed,
            temporaryDirectory: tempBase
        )

        do {
            _ = try await installer.buildAndInstall(spec: spec) { phase in
                await recorder.record(phase)
            }
            XCTFail("make 退出码非 0 时应失败")
        } catch let failure as LibrarySourceBuildFailure {
            let expected = LibrarySourceBuildFailure.commandFailed(
                stage: .buildingRuntime,
                exitCode: 2,
                output: "go: build failed: fixture boom"
            )
            XCTAssertEqual(failure, expected)
            XCTAssertEqual(failure.outputTail, "go: build failed: fixture boom")
            XCTAssertEqual(failure.outputTail, expected.outputTail)
            XCTAssertTrue(failure.message == expected.message)
        }

        let stages = await recorder.stages()
        XCTAssertEqual(stages, [.checkingToolchain, .downloading, .extracting, .buildingRuntime])
        let fm = FileManager.default
        XCTAssertFalse(fm.fileExists(atPath: managed.path))
        let leftovers = try fm.contentsOfDirectory(atPath: tempBase.path)
        XCTAssertTrue(leftovers.isEmpty)
    }

    func testInstallerReportsMissingRuntimeArtifact() async throws {
        let root = try makeTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let toolDir = root.appendingPathComponent("tools", isDirectory: true)
        try makeFakeTools(at: toolDir)
        let managed = root.appendingPathComponent("managed", isDirectory: true)
        let tempBase = root.appendingPathComponent("work", isDirectory: true)
        try FileManager.default.createDirectory(at: tempBase, withIntermediateDirectories: true)

        let spec = try XCTUnwrap(try openCodeReviewItem().sourceBuildSpec)
        let runner = FixtureBuildRunner(
            sourceDirectoryName: spec.sourceDirectoryName,
            behavior: .missingRuntimeArtifact
        )
        let recorder = PhaseRecorder()
        let toolPath = toolDir.path
        let installer = SourceBuildInstaller(
            runner: runner,
            searchPathsProvider: { [toolPath] },
            managedDirectory: managed,
            temporaryDirectory: tempBase
        )

        do {
            _ = try await installer.buildAndInstall(spec: spec) { phase in
                await recorder.record(phase)
            }
            XCTFail("未生成 dist/opencodereview 时应失败")
        } catch let failure as LibrarySourceBuildFailure {
            XCTAssertEqual(failure, .missingArtifact(stage: .buildingRuntime, path: "dist/opencodereview"))
            XCTAssertEqual(failure.outputTail, "")
        }

        let stages = await recorder.stages()
        XCTAssertEqual(stages, [.checkingToolchain, .downloading, .extracting, .buildingRuntime])
        let requests = await runner.requests()
        XCTAssertEqual(requests.count, 3, "运行时产物缺失后不应继续构建适配器")
        XCTAssertFalse(FileManager.default.fileExists(atPath: managed.path))
    }

    func testInstallerReportsMissingExtractedSourceDirectory() async throws {
        let root = try makeTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let toolDir = root.appendingPathComponent("tools", isDirectory: true)
        try makeFakeTools(at: toolDir)
        let managed = root.appendingPathComponent("managed", isDirectory: true)
        let tempBase = root.appendingPathComponent("work", isDirectory: true)
        try FileManager.default.createDirectory(at: tempBase, withIntermediateDirectories: true)

        let spec = try XCTUnwrap(try openCodeReviewItem().sourceBuildSpec)
        let runner = FixtureBuildRunner(
            sourceDirectoryName: spec.sourceDirectoryName,
            behavior: .missingExtractedRoot
        )
        let recorder = PhaseRecorder()
        let toolPath = toolDir.path
        let installer = SourceBuildInstaller(
            runner: runner,
            searchPathsProvider: { [toolPath] },
            managedDirectory: managed,
            temporaryDirectory: tempBase
        )

        do {
            _ = try await installer.buildAndInstall(spec: spec) { phase in
                await recorder.record(phase)
            }
            XCTFail("压缩包未解出源码目录时应失败")
        } catch let failure as LibrarySourceBuildFailure {
            XCTAssertEqual(
                failure,
                .missingArtifact(stage: .extracting, path: spec.sourceDirectoryName)
            )
        }

        let stages = await recorder.stages()
        XCTAssertEqual(stages, [.checkingToolchain, .downloading, .extracting])
        let requests = await runner.requests()
        XCTAssertEqual(requests.count, 2)
    }

    func testStorePublishesPhasesRejectsConcurrentBuildAndRefreshesDetection() async throws {
        let root = try makeTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let managed = root.appendingPathComponent("managed", isDirectory: true)
        let item = try openCodeReviewItem()
        let binaries = makeInstalledBinaries(in: managed, itemID: item.id)
        let gate = AsyncGate()
        let builder = GatedSourceBuilder(gate: gate, binaries: binaries, directory: managed)
        let store = makeLibraryStore(
            catalog: [item],
            sourceBuilder: builder,
            systemSearchPaths: [managed.path]
        )

        let build = Task { await store.buildAndInstallSource(item) }
        try await waitUntil(timeout: .seconds(3)) {
            store.sourceBuildPhase(for: item)?.runningStage == .downloading
        }
        XCTAssertTrue(store.isBuildingSource(item))
        XCTAssertEqual(store.sourceBuildPhase(for: item), .running(.downloading))

        let secondResult = await store.buildAndInstallSource(item)
        XCTAssertNil(secondResult, "同一资源构建进行中应拒绝重复触发")
        let callsDuring = await builder.calls()
        XCTAssertEqual(callsDuring, 1)

        await gate.open()
        let result = await build.value
        switch result {
        case .success(let installed):
            XCTAssertEqual(installed, binaries)
        default:
            XCTFail("构建应成功，实际为 \(String(describing: result))")
        }

        if case .completed = store.sourceBuildPhase(for: item) {
            // expected
        } else {
            XCTFail("构建完成后 phase 应为 .completed")
        }
        XCTAssertFalse(store.isBuildingSource(item))
        let installation = store.systemInstallation(for: item)
        XCTAssertEqual(installation?.status, .installed)
        XCTAssertEqual(store.installedSystemAgentCount, 1)
    }

    func testStoreRecordsFailurePhase() async throws {
        let root = try makeTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let managed = root.appendingPathComponent("managed", isDirectory: true)
        try FileManager.default.createDirectory(at: managed, withIntermediateDirectories: true)
        let item = try openCodeReviewItem()
        let failure = LibrarySourceBuildFailure.missingTool("go")
        let builder = StubSourceBuilder(result: .failure(failure))
        let store = makeLibraryStore(
            catalog: [item],
            sourceBuilder: builder,
            systemSearchPaths: [managed.path]
        )
        await store.detectSystemAgents(force: true)
        XCTAssertEqual(store.systemInstallation(for: item)?.status, .missing)

        let result = await store.buildAndInstallSource(item)
        switch result {
        case .failure(let recorded):
            XCTAssertEqual(recorded, failure)
        default:
            XCTFail("构建应失败")
        }
        XCTAssertEqual(store.sourceBuildPhase(for: item), .failed(failure))
        XCTAssertFalse(store.isBuildingSource(item))
        XCTAssertFalse(store.isInstalled(item, agents: []))
    }

    func testAppModelInstallBuildsAndRegistersOpenCodeReviewWithAbsoluteRuntimeArguments() async throws {
        let root = try makeTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let managed = root.appendingPathComponent("managed", isDirectory: true)
        let item = try openCodeReviewItem()
        let binaries = makeInstalledBinaries(in: managed, itemID: item.id)
        let builder = StubSourceBuilder(result: .success(binaries), directory: managed)
        let store = makeLibraryStore(
            catalog: [item],
            sourceBuilder: builder,
            systemSearchPaths: [managed.path]
        )
        let harness = await makeUIHarness(agents: [], libraryStore: store)
        await store.detectSystemAgents(force: true)
        XCTAssertEqual(store.systemInstallation(for: item)?.status, .missing)

        harness.model.libraryActions.install(item)
        try await waitUntil(timeout: .seconds(4)) {
            harness.model.agents.contains { $0.libraryId == item.id }
        }

        let agent = try XCTUnwrap(harness.model.agents.first { $0.libraryId == item.id })
        XCTAssertEqual(agent.name, "OpenCodeReview")
        XCTAssertEqual(agent.command, binaries.adapterPath)
        XCTAssertTrue(agent.command.hasPrefix("/"), "注册命令必须是绝对路径：\(agent.command)")
        XCTAssertEqual(agent.arguments, ["--ocr-binary", binaries.runtimePath])
        XCTAssertTrue(agent.enabled)

        let calls = await builder.calls()
        XCTAssertEqual(calls, 1)
        let specs = await builder.specs()
        XCTAssertEqual(specs.first, item.sourceBuildSpec)
        if case .completed = store.sourceBuildPhase(for: item) {
            // expected
        } else {
            XCTFail("构建完成后 phase 应为 .completed")
        }
        XCTAssertTrue(store.isInstalled(item, agents: harness.model.agents))
        XCTAssertEqual(store.systemInstallation(for: item)?.status, .installed)

        harness.model.libraryActions.install(item)
        try await Task.sleep(for: .milliseconds(80))
        let callsAfterReinstall = await builder.calls()
        XCTAssertEqual(callsAfterReinstall, 1, "已检测到安装结果后再次点击不应重复构建")
    }

    func testAppModelInstallFailureShowsErrorToastAndLeavesAgentsUnchanged() async throws {
        let root = try makeTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let managed = root.appendingPathComponent("managed", isDirectory: true)
        try FileManager.default.createDirectory(at: managed, withIntermediateDirectories: true)
        let item = try openCodeReviewItem()
        let failure = LibrarySourceBuildFailure.commandFailed(
            stage: .buildingRuntime,
            exitCode: 2,
            output: "boom"
        )
        let builder = StubSourceBuilder(result: .failure(failure))
        let store = makeLibraryStore(
            catalog: [item],
            sourceBuilder: builder,
            systemSearchPaths: [managed.path]
        )
        let harness = await makeUIHarness(agents: [], libraryStore: store)
        await store.detectSystemAgents(force: true)

        harness.model.libraryActions.install(item)
        try await waitUntil(timeout: .seconds(3)) {
            harness.model.toast?.kind == .error
        }

        XCTAssertTrue(harness.model.agents.isEmpty)
        XCTAssertEqual(store.sourceBuildPhase(for: item), .failed(failure))
        let toast = try XCTUnwrap(harness.model.toast)
        XCTAssertEqual(toast.kind, .error)
        XCTAssertEqual(toast.text, failure.message)
        let calls = await builder.calls()
        XCTAssertEqual(calls, 1)
    }

    func testAppModelInstallRegistersExistingOpenCodeReviewBinariesWithoutRebuilding() async throws {
        let root = try makeTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let managed = root.appendingPathComponent("managed", isDirectory: true)
        try materializeOCRBinaries(in: managed)
        let item = try openCodeReviewItem()
        let binaries = makeInstalledBinaries(in: managed, itemID: item.id)
        let builder = StubSourceBuilder(result: .success(binaries), directory: managed)
        let store = makeLibraryStore(
            catalog: [item],
            sourceBuilder: builder,
            systemSearchPaths: [managed.path]
        )
        let harness = await makeUIHarness(agents: [], libraryStore: store)
        await store.detectSystemAgents(force: true)
        XCTAssertEqual(store.systemInstallation(for: item)?.status, .installed)

        harness.model.libraryActions.install(item)
        try await waitUntil(timeout: .seconds(3)) {
            harness.model.agents.contains { $0.libraryId == item.id }
        }

        let agent = try XCTUnwrap(harness.model.agents.first { $0.libraryId == item.id })
        XCTAssertEqual(agent.command, binaries.adapterPath)
        XCTAssertTrue(agent.command.hasPrefix("/"))
        XCTAssertEqual(agent.arguments, ["--ocr-binary", binaries.runtimePath])
        XCTAssertTrue(agent.enabled)
        XCTAssertNil(store.sourceBuildPhase(for: item), "已有产物时只登记到 Agents，不应启动构建")
        let calls = await builder.calls()
        XCTAssertEqual(calls, 0)
    }

    func testAtomicInstallRollsBackFirstExecutableWhenSecondReplacementFails() throws {
        let root = try makeTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let sourceDir = root.appendingPathComponent("sources", isDirectory: true)
        let destinationDir = root.appendingPathComponent("managed", isDirectory: true)
        try FileManager.default.createDirectory(at: sourceDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: destinationDir, withIntermediateDirectories: true)

        let adapterSource = sourceDir.appendingPathComponent("ocr-acp")
        let runtimeSource = sourceDir.appendingPathComponent("ocr")
        try Data("new-adapter".utf8).write(to: adapterSource)
        try Data("new-runtime".utf8).write(to: runtimeSource)
        let adapterDestination = destinationDir.appendingPathComponent("ocr-acp")
        let runtimeDestination = destinationDir.appendingPathComponent("ocr")
        try Data("old-adapter".utf8).write(to: adapterDestination)
        try Data("old-runtime".utf8).write(to: runtimeDestination)

        var replaceCount = 0
        XCTAssertThrowsError(try SourceBuildInstaller.installExecutablesAtomically(
            [
                (source: adapterSource, destination: adapterDestination),
                (source: runtimeSource, destination: runtimeDestination),
            ],
            replaceItem: { destination, staging in
                replaceCount += 1
                if replaceCount == 2 {
                    throw CocoaError(.fileWriteUnknown)
                }
                _ = try FileManager.default.replaceItemAt(destination, withItemAt: staging)
            }
        ))

        XCTAssertEqual(replaceCount, 2)
        XCTAssertEqual(try String(contentsOf: adapterDestination, encoding: .utf8), "old-adapter")
        XCTAssertEqual(try String(contentsOf: runtimeDestination, encoding: .utf8), "old-runtime")
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: destinationDir.path)
        XCTAssertEqual(Set(leftovers), ["ocr-acp", "ocr"], "回滚后不应遗留 staging 或 backup 文件：\(leftovers)")
    }

    func testAppModelDoubleInstallWhileBuildInFlightRegistersSingleAgent() async throws {
        let root = try makeTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let managed = root.appendingPathComponent("managed", isDirectory: true)
        try FileManager.default.createDirectory(at: managed, withIntermediateDirectories: true)
        let item = try openCodeReviewItem()
        let binaries = makeInstalledBinaries(in: managed, itemID: item.id)
        let gate = AsyncGate()
        let builder = GatedSourceBuilder(gate: gate, binaries: binaries, directory: managed)
        let store = makeLibraryStore(
            catalog: [item],
            sourceBuilder: builder,
            systemSearchPaths: [managed.path]
        )
        let harness = await makeUIHarness(agents: [], libraryStore: store)
        await store.detectSystemAgents(force: true)
        XCTAssertEqual(store.systemInstallation(for: item)?.status, .missing)

        harness.model.libraryActions.install(item)
        harness.model.libraryActions.install(item)
        let callDeadline = ContinuousClock.now.advanced(by: .seconds(2))
        while ContinuousClock.now < callDeadline {
            if await builder.calls() == 1 { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        let callsWhileInFlight = await builder.calls()
        XCTAssertEqual(callsWhileInFlight, 1, "构建进行中再次点击不应启动第二次构建")

        await gate.open()
        try await waitUntil(timeout: .seconds(4)) {
            harness.model.agents.contains { $0.libraryId == item.id }
        }
        let matchingAgents = harness.model.agents.filter { $0.libraryId == item.id }
        XCTAssertEqual(matchingAgents.count, 1)
        let callsAfterFinish = await builder.calls()
        XCTAssertEqual(callsAfterFinish, 1)
    }

    func testDetectingInstalledBinariesDoesNotClearPreviousSourceBuildFailure() async throws {
        let root = try makeTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let managed = root.appendingPathComponent("managed", isDirectory: true)
        try FileManager.default.createDirectory(at: managed, withIntermediateDirectories: true)
        let item = try openCodeReviewItem()
        let failure = LibrarySourceBuildFailure.commandFailed(
            stage: .buildingRuntime,
            exitCode: 2,
            output: "boom"
        )
        let builder = StubSourceBuilder(result: .failure(failure))
        let store = makeLibraryStore(
            catalog: [item],
            sourceBuilder: builder,
            systemSearchPaths: [managed.path]
        )
        await store.detectSystemAgents(force: true)
        _ = await store.buildAndInstallSource(item)
        XCTAssertEqual(store.sourceBuildPhase(for: item), .failed(failure))

        try materializeOCRBinaries(in: managed)
        await store.detectSystemAgents(force: true)

        XCTAssertEqual(store.systemInstallation(for: item)?.status, .installed)
        XCTAssertEqual(store.sourceBuildPhase(for: item), .failed(failure))
    }
}
