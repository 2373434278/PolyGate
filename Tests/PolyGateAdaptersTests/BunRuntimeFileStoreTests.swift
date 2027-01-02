import Foundation
import XCTest
import PolyGateAdapters
import PolyGateCore
import PolyGateDomain

/// 验证 `BunRuntimeFileStore` 插件状态持久化与损坏保护。
final class BunRuntimeFileStoreTests: XCTestCase {
    private var temporaryDirectory: URL!

    override func setUpWithError() throws {
        temporaryDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("PolyGateFileStoreTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: temporaryDirectory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
    }

    override func tearDownWithError() throws {
        if let temporaryDirectory {
            try? FileManager.default.removeItem(at: temporaryDirectory)
        }
        temporaryDirectory = nil
    }

    /// 写入 ISO-8601 标记后必须能回读同一安装记录并通过校验。
    func testCommitPluginInstallationPersistsAndValidates() throws {
        let store = BunRuntimeFileStore(dataDirectory: temporaryDirectory)
        let manifest = makeManifest(id: "acp-demo", package: "@demo/acp")
        let (installation, staging) = try makeStagedInstallation(manifest: manifest, store: store)

        try store.commitPluginInstallation(
            installation,
            manifest: manifest,
            stagingDirectory: staging
        )

        let loaded = try store.loadPluginInstallations()
        XCTAssertEqual(loaded, [installation])
        XCTAssertNil(store.validatePluginInstallation(installation))
    }

    /// 状态文件损坏时提交必须失败且不得覆盖损坏文件或移动暂存目录。
    func testCommitPluginInstallationRejectsCorruptStateWithoutOverwriting() throws {
        let store = BunRuntimeFileStore(dataDirectory: temporaryDirectory)
        let manifest = makeManifest(id: "acp-demo", package: "@demo/acp")
        let (installation, staging) = try makeStagedInstallation(manifest: manifest, store: store)

        try FileManager.default.createDirectory(
            at: store.paths.pluginsRootURL,
            withIntermediateDirectories: true
        )
        let corruptData = Data("not-json".utf8)
        try corruptData.write(to: store.paths.pluginStateURL)

        XCTAssertThrowsError(
            try store.commitPluginInstallation(installation, manifest: manifest, stagingDirectory: staging)
        ) { error in
            XCTAssertEqual((error as? PluginManagementError)?.code, .pluginCorruptState)
        }
        XCTAssertEqual(try Data(contentsOf: store.paths.pluginStateURL), corruptData)
        XCTAssertTrue(FileManager.default.fileExists(atPath: staging.path))
    }

    /// 提交第二版后应保留旧版本为可回退版本，回退后互换。
    func testRuntimeCommitRetainsPreviousAndRollbackSwapsVersions() throws {
        let store = BunRuntimeFileStore(dataDirectory: temporaryDirectory)
        let first = makeRuntimeInstallation(version: "1.4.0")
        try commitRuntime(first, store: store)
        let second = makeRuntimeInstallation(version: "1.5.0")
        try commitRuntime(second, store: store)

        XCTAssertEqual(try store.loadRuntimeInstallation(), second)
        XCTAssertEqual(try store.loadPreviousRuntimeInstallation(), first)

        let rolledBack = try store.activatePreviousRuntimeInstallation()
        XCTAssertEqual(rolledBack, first)
        XCTAssertEqual(try store.loadRuntimeInstallation(), first)
        XCTAssertEqual(try store.loadPreviousRuntimeInstallation(), second)
    }

    /// 重新安装旧版本时仍应把当前版本保留为上一版本。
    func testRuntimeCommitOlderVersionRetainsCurrentAsPrevious() throws {
        let store = BunRuntimeFileStore(dataDirectory: temporaryDirectory)
        let first = makeRuntimeInstallation(version: "1.4.0")
        try commitRuntime(first, store: store)
        let second = makeRuntimeInstallation(version: "1.5.0")
        try commitRuntime(second, store: store)
        let reinstalled = makeRuntimeInstallation(
            version: "1.4.0",
            installedAt: Date(timeIntervalSince1970: 1_767_225_900)
        )
        try commitRuntime(reinstalled, store: store)

        XCTAssertEqual(try store.loadRuntimeInstallation(), reinstalled)
        XCTAssertEqual(try store.loadPreviousRuntimeInstallation(), second)
    }

    /// 运行时状态文件损坏时提交仍应继续，使修复安装不被永久阻塞。
    func testRuntimeCommitRecoversFromCorruptStateFile() throws {
        let store = BunRuntimeFileStore(dataDirectory: temporaryDirectory)
        try FileManager.default.createDirectory(
            at: store.paths.runtimesRootURL,
            withIntermediateDirectories: true
        )
        try Data("not-json".utf8).write(to: store.paths.runtimeStateURL)
        let installation = makeRuntimeInstallation(version: "1.5.0")

        try commitRuntime(installation, store: store)

        XCTAssertEqual(try store.loadRuntimeInstallation(), installation)
        XCTAssertNil(try store.loadPreviousRuntimeInstallation())
    }

    /// 不支持的运行时状态 schema 必须拒绝提交并保留已有状态文件，避免覆盖未知版本记录。
    func testRuntimeCommitRejectsUnsupportedSchemaWithoutOverwriting() throws {
        let store = BunRuntimeFileStore(dataDirectory: temporaryDirectory)
        let first = makeRuntimeInstallation(version: "1.4.0")
        try commitRuntime(first, store: store)
        let unsupported = Data("{\"schemaVersion\":99,\"runtime\":null,\"previous\":null}".utf8)
        try unsupported.write(to: store.paths.runtimeStateURL)
        let staging = try store.makeRuntimeStagingDirectory()
        let binary = staging.appendingPathComponent("bun", isDirectory: false)
        try Data("#!/bin/sh\n".utf8).write(to: binary)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: binary.path)
        let second = makeRuntimeInstallation(version: "1.5.0")

        XCTAssertThrowsError(try store.commitRuntimeInstallation(second, stagingDirectory: staging)) { error in
            XCTAssertEqual((error as? RuntimeManagementError)?.code, .installFailed)
        }
        XCTAssertEqual(try Data(contentsOf: store.paths.runtimeStateURL), unsupported)
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: store.paths.runtimeVersionDirectoryURL(version: "1.4.0").path
        ))
    }

    /// 依赖缓存按 30 天、续传目录按 7 天清理，符号链接无条件删除。
    func testPrunePluginCacheRemovesExpiredEntriesAndSymlinks() throws {
        let store = BunRuntimeFileStore(dataDirectory: temporaryDirectory)
        let root = store.paths.runtimeCacheRootURL
        let fm = FileManager.default
        let downloads = store.paths.resumeDownloadCacheURL
        let npmOld = root.appendingPathComponent("npm-old", isDirectory: true)
        let npmNew = root.appendingPathComponent("npm-new", isDirectory: true)
        let emptyOld = root.appendingPathComponent("empty-old", isDirectory: true)
        for directory in [downloads, npmOld, npmNew, emptyOld] {
            try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let oldPartial = downloads.appendingPathComponent("old.partial")
        let recentPartial = downloads.appendingPathComponent("recent.partial")
        let hiddenOld = downloads.appendingPathComponent(".abc.partial.uuid.tmp")
        let oldPackage = npmOld.appendingPathComponent("index.json")
        let recentPackage = npmNew.appendingPathComponent("index.json")
        let staleInsideFreshDirectory = npmNew.appendingPathComponent("stale-entry.json")
        for file in [oldPartial, recentPartial, hiddenOld, oldPackage, recentPackage, staleInsideFreshDirectory] {
            try Data("x".utf8).write(to: file)
        }
        try fm.setAttributes(
            [.modificationDate: now.addingTimeInterval(-31 * 24 * 60 * 60)],
            ofItemAtPath: staleInsideFreshDirectory.path
        )
        try fm.setAttributes(
            [.modificationDate: now.addingTimeInterval(-3_600)],
            ofItemAtPath: npmNew.path
        )
        try fm.setAttributes(
            [.modificationDate: now.addingTimeInterval(-8 * 24 * 60 * 60)],
            ofItemAtPath: oldPartial.path
        )
        try fm.setAttributes(
            [.modificationDate: now.addingTimeInterval(-8 * 24 * 60 * 60)],
            ofItemAtPath: hiddenOld.path
        )
        try fm.setAttributes(
            [.modificationDate: now.addingTimeInterval(-3_600)],
            ofItemAtPath: recentPartial.path
        )
        try fm.setAttributes(
            [.modificationDate: now.addingTimeInterval(-31 * 24 * 60 * 60)],
            ofItemAtPath: oldPackage.path
        )
        try fm.setAttributes(
            [.modificationDate: now.addingTimeInterval(-31 * 24 * 60 * 60)],
            ofItemAtPath: npmOld.path
        )
        try fm.setAttributes(
            [.modificationDate: now.addingTimeInterval(-31 * 24 * 60 * 60)],
            ofItemAtPath: emptyOld.path
        )
        try fm.setAttributes(
            [.modificationDate: now.addingTimeInterval(-3_600)],
            ofItemAtPath: recentPackage.path
        )
        let link = downloads.appendingPathComponent("link.partial")
        try fm.createSymbolicLink(at: link, withDestinationURL: recentPartial)
        let hiddenLink = downloads.appendingPathComponent(".hidden-link.partial")
        try fm.createSymbolicLink(at: hiddenLink, withDestinationURL: recentPartial)
        let rootLink = root.appendingPathComponent("root-link")
        try fm.createSymbolicLink(at: rootLink, withDestinationURL: recentPartial)
        let scoped = root.appendingPathComponent("@scope", isDirectory: true)
        let oldScoped = scoped.appendingPathComponent("old-pkg", isDirectory: true)
        let freshScoped = scoped.appendingPathComponent("fresh-pkg", isDirectory: true)
        for directory in [oldScoped, freshScoped] {
            try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        let oldScopedFile = oldScoped.appendingPathComponent("index.json")
        let freshScopedFile = freshScoped.appendingPathComponent("index.json")
        for file in [oldScopedFile, freshScopedFile] {
            try Data("x".utf8).write(to: file)
            try fm.setAttributes(
                [.modificationDate: now.addingTimeInterval(-31 * 24 * 60 * 60)],
                ofItemAtPath: file.path
            )
        }
        try fm.setAttributes(
            [.modificationDate: now.addingTimeInterval(-31 * 24 * 60 * 60)],
            ofItemAtPath: oldScoped.path
        )
        try fm.setAttributes(
            [.modificationDate: now.addingTimeInterval(-3_600)],
            ofItemAtPath: freshScoped.path
        )

        store.prunePluginCache(now: now)

        XCTAssertFalse(fm.fileExists(atPath: oldScoped.path))
        XCTAssertTrue(fm.fileExists(atPath: freshScopedFile.path))
        XCTAssertFalse(fm.fileExists(atPath: oldPartial.path))
        XCTAssertTrue(fm.fileExists(atPath: recentPartial.path))
        XCTAssertFalse(fm.fileExists(atPath: hiddenOld.path))
        XCTAssertTrue(fm.fileExists(atPath: downloads.path))
        XCTAssertFalse(fm.fileExists(atPath: npmOld.path))
        XCTAssertTrue(fm.fileExists(atPath: recentPackage.path))
        XCTAssertFalse(fm.fileExists(atPath: emptyOld.path))
        XCTAssertFalse(fm.fileExists(atPath: link.path))
        XCTAssertFalse(fm.fileExists(atPath: hiddenLink.path))
        XCTAssertFalse(fm.fileExists(atPath: rootLink.path))
        XCTAssertTrue(fm.fileExists(atPath: staleInsideFreshDirectory.path))
    }

    /// 版本目录根是符号链接时，回退清理不得遍历或删除链接目标中的内容。
    func testRuntimeRollbackDoesNotPruneThroughSymlinkedVersionsRoot() throws {
        let store = BunRuntimeFileStore(dataDirectory: temporaryDirectory)
        let first = makeRuntimeInstallation(version: "1.4.0")
        let second = makeRuntimeInstallation(version: "1.5.0")
        try commitRuntime(first, store: store)
        try commitRuntime(second, store: store)
        let fm = FileManager.default
        let outside = temporaryDirectory.appendingPathComponent("outside", isDirectory: true)
        try fm.copyItem(at: store.paths.runtimeVersionsRootURL, to: outside)
        let outsideSentinel = outside.appendingPathComponent("sentinel", isDirectory: true)
        try fm.createDirectory(at: outsideSentinel, withIntermediateDirectories: true)
        try fm.removeItem(at: store.paths.runtimeVersionsRootURL)
        try fm.createSymbolicLink(
            at: store.paths.runtimeVersionsRootURL,
            withDestinationURL: outside
        )

        let activated = try store.activatePreviousRuntimeInstallation()

        XCTAssertEqual(activated.version, "1.4.0")
        XCTAssertTrue(fm.fileExists(atPath: outsideSentinel.path))
    }

    private func makeRuntimeInstallation(
        version: String,
        plan: BunRuntimePlan? = nil,
        installedAt: Date = Date(timeIntervalSince1970: 1_767_225_600)
    ) -> BunRuntimeInstallation {
        let asset = BunRuntimePlan.current.arm64
        return BunRuntimeInstallation(
            version: version,
            architecture: .arm64,
            sha256: asset.sha256,
            binaryRelativePath: "bun",
            sourceURL: asset.url,
            byteSize: asset.byteSize,
            installedAt: installedAt,
            plan: plan
        )
    }

    private func commitRuntime(
        _ installation: BunRuntimeInstallation,
        store: BunRuntimeFileStore
    ) throws {
        let staging = try store.makeRuntimeStagingDirectory()
        let binary = staging.appendingPathComponent("bun", isDirectory: false)
        try Data("#!/bin/sh\n".utf8).write(to: binary)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o700],
            ofItemAtPath: binary.path
        )
        try store.commitRuntimeInstallation(installation, stagingDirectory: staging)
    }

    private func makeManifest(id: String, package: String) -> PluginManifest {
        PluginManifest(
            id: id,
            name: "Demo ACP",
            summary: "Demo plugin",
            authors: ["Demo"],
            license: "MIT",
            distribution: PluginDistribution(kind: .npm, package: package, version: "1.0.0"),
            entry: "node_modules/\(package)/index.js",
            runtimeRequirement: ">=1.5.0 <2.0.0",
            source: .builtin
        )
    }

    private func makeStagedInstallation(
        manifest: PluginManifest,
        store: BunRuntimeFileStore
    ) throws -> (PluginInstallation, URL) {
        let staging = try store.makePluginStagingDirectory()
        try writeEntry(entry: manifest.entry, in: staging)
        let digest = try PluginManifestDigest.digest(of: manifest)
        let installation = PluginInstallation(
            pluginID: manifest.id,
            version: manifest.version,
            manifestDigest: digest,
            entryRelativePath: manifest.entry,
            requiredRuntimeRange: manifest.runtimeRequirement,
            installedAt: Date(timeIntervalSince1970: 1_767_225_600),
            source: manifest.source
        )
        return (installation, staging)
    }

    private func writeEntry(entry: String, in root: URL) throws {
        let entryURL = root.appendingPathComponent(entry, isDirectory: false)
        try FileManager.default.createDirectory(
            at: entryURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data("export {}\n".utf8).write(to: entryURL)
    }
}
