import Foundation
import XCTest
@testable import PolyGateDomain

final class BunRuntimeDomainTests: XCTestCase {
    func testCurrentPlanPinsTrustedAssetsForBothArchitectures() {
        let plan = BunRuntimePlan.current
        XCTAssertEqual(plan.version, "1.5.0")
        XCTAssertEqual(plan.arm64.byteSize, 67_869_248)
        XCTAssertEqual(plan.arm64.sha256, "f194c2c97c18cf3b1e55b5be86bcc6f31d8fb614e196da266986df44027e6e67")
        XCTAssertEqual(plan.x64.byteSize, 72_715_881)
        XCTAssertEqual(plan.x64.sha256, "02fc11bf84ae4fc0ff8b63e744f4e25599a277109e144f65b0e2f491bc9e29d5")
        for asset in [plan.arm64, plan.x64] {
            XCTAssertTrue(asset.isTrustedSource)
            XCTAssertEqual(asset.sha256.count, 64)
            XCTAssertTrue(asset.sha256.allSatisfy(\.isHexDigit))
        }
        XCTAssertEqual(plan.asset(for: .arm64), plan.arm64)
        XCTAssertEqual(plan.asset(for: .x64), plan.x64)
    }

    func testAssetWithNonGitHubOrNonHTTPSURLIsNotTrusted() {
        let asset = BunRuntimeAsset(
            url: URL(fileURLWithPath: "/tmp/bun-release.zip"),
            sha256: String(repeating: "a", count: 64),
            byteSize: 1
        )
        XCTAssertFalse(asset.isTrustedSource)
    }

    func testTrustedAssetRequiresOfficialBunReleaseDownloadPath() {
        guard let valid = URL(string: "https://github.com/oven-sh/bun/releases/download/bun-v1.5.0/bun-darwin-aarch64.zip") else {
            return XCTFail("测试 URL 无效")
        }
        let trusted = BunRuntimeAsset(
            url: valid,
            sha256: String(repeating: "a", count: 64),
            byteSize: 1
        )
        XCTAssertTrue(trusted.isTrustedSource)
        let untrustedURLs = [
            "http://github.com/oven-sh/bun/releases/download/bun-v1.5.0/bun.zip",
            "https://github.com/evil/bun/releases/download/bun-v1.5.0/bun.zip",
            "https://github.com/oven-sh/bun/releases/download/bun-v1.5.0/bun.zip?token=1",
            "https://github.com/oven-sh/bun/releases/download/bun-v1.5.0/bun.zip#fragment",
            "https://user@github.com/oven-sh/bun/releases/download/bun-v1.5.0/bun.zip"
        ]
        for raw in untrustedURLs {
            guard let url = URL(string: raw) else {
                XCTFail("测试 URL 无效：\(raw)")
                continue
            }
            let asset = BunRuntimeAsset(
                url: url,
                sha256: String(repeating: "a", count: 64),
                byteSize: 1
            )
            XCTAssertFalse(asset.isTrustedSource, raw)
        }
    }

    func testManagedRelativePathRejectsTraversalAndAbsolutePaths() {
        XCTAssertTrue(ManagedRelativePath.isSafe("bun"))
        XCTAssertTrue(ManagedRelativePath.isSafe("node_modules/@scope/pkg/dist/index.js"))
        for path in ["", "/bun", "../bun", "a/../b", "a//b", "./bun", "a\\b", "a\0b", "dir/"] {
            XCTAssertFalse(ManagedRelativePath.isSafe(path), path)
        }
    }

    func testManagementErrorsFormatCodeAndMessage() {
        let error = RuntimeManagementError(code: .checksumMismatch, message: "digest differs", outputTail: "tail")
        XCTAssertEqual(error.description, "RUNTIME_CHECKSUM_MISMATCH: digest differs")
        let pluginError = PluginManagementError(code: .marketplaceUntrusted, message: "bad signature")
        XCTAssertEqual(pluginError.description, "MARKETPLACE_UNTRUSTED: bad signature")
        XCTAssertEqual(RuntimeManagementErrorCode.inUse.rawValue, "RUNTIME_IN_USE")
        XCTAssertEqual(PluginManagementErrorCode.pluginNotInstalled.rawValue, "PLUGIN_NOT_INSTALLED")
    }

    func testFailureDiagnosticClassifiesCommonMessages() {
        XCTAssertEqual(
            RuntimeFailureDiagnostic.classify(message: "fetch failed", outputTail: "getaddrinfo ENOTFOUND registry.npmjs.org"),
            .networkDNS
        )
        XCTAssertEqual(
            RuntimeFailureDiagnostic.classify(message: "error: Integrity check failed", outputTail: "npm error EINTEGRITY"),
            .integrityMismatch
        )
        XCTAssertEqual(
            RuntimeFailureDiagnostic.classify(message: "bun add 失败", outputTail: "No matching version found"),
            .versionNotFound
        )
        XCTAssertEqual(
            RuntimeFailureDiagnostic.classify(message: "spawn failed", outputTail: "ENOSPC: no space left on device"),
            .diskFull
        )
        XCTAssertNil(RuntimeFailureDiagnostic.classify(message: "unknown", outputTail: nil))
        XCTAssertNil(
            RuntimeFailureDiagnostic.classify(message: "failed to load ssl-utils/tls-client"),
            "包名中的 ssl/tls 不得误判为 TLS 故障"
        )
        XCTAssertNil(
            RuntimeFailureDiagnostic.classify(message: "offline-tools and engines-helper failed"),
            "包名中的 offline/engines 不得误判"
        )
        XCTAssertEqual(
            RuntimeFailureDiagnostic.classify(message: "TLS handshake failed"),
            .tlsFailure
        )
        XCTAssertEqual(
            RuntimeFailureDiagnostic.classify(message: "you are offline"),
            .networkConnection
        )
        XCTAssertEqual(
            RuntimeFailureDiagnostic.classify(message: "package.json engines field incompatible"),
            .runtimeIncompatible
        )
        XCTAssertEqual(
            RuntimeFailureDiagnostic.integrityMismatch.localizationKey,
            "failure_diagnostic_integrity_mismatch"
        )
    }

    func testFailureDiagnosticAvoidsSubstringFalsePositives() {
        XCTAssertNil(RuntimeFailureDiagnostic.classify(message: "ssl-utils is deprecated", outputTail: "npm warn deprecated ssl-utils"))
        XCTAssertNil(RuntimeFailureDiagnostic.classify(message: "unsupported platform"))
        XCTAssertNil(RuntimeFailureDiagnostic.classify(message: "network connection helper failed"))
        XCTAssertEqual(RuntimeFailureDiagnostic.classify(message: "unsupported bun 1.0.0"), .runtimeIncompatible)
        XCTAssertEqual(RuntimeFailureDiagnostic.classify(message: "package advisory policy blocked"), .securityPolicyRejected)
    }

    /// 持久化计划缺失字段时宽容解码为不可信占位计划，交由信任锚校验拒绝。
    func testPersistedPlanDecodingToleratesMissingFields() throws {
        let plan = try JSONDecoder().decode(BunRuntimePlan.self, from: Data("{}".utf8))
        XCTAssertEqual(plan.version, "")
        XCTAssertFalse(plan.arm64.isTrustedSource)
        XCTAssertEqual(plan.arm64.sha256, "")
        XCTAssertEqual(plan.arm64.byteSize, 0)
        let roundTrip = try JSONDecoder().decode(
            BunRuntimePlan.self,
            from: JSONEncoder().encode(BunRuntimePlan.current)
        )
        XCTAssertEqual(roundTrip, BunRuntimePlan.current)
        let huge = try JSONDecoder().decode(
            BunRuntimeAsset.self,
            from: Data("{\"byteSize\":\(Int64.max)}".utf8)
        )
        XCTAssertEqual(huge.byteSize, 0, "超大持久化字节数必须归零，避免后续乘法溢出")
    }

    func testInstallationRecordsRequireSafeRelativePaths() {
        let runtime = BunRuntimeInstallation(
            version: "1.5.0",
            architecture: .arm64,
            sha256: String(repeating: "a", count: 64),
            binaryRelativePath: "bun",
            sourceURL: BunRuntimePlan.current.arm64.url,
            byteSize: BunRuntimePlan.current.arm64.byteSize,
            installedAt: Date(timeIntervalSince1970: 0)
        )
        XCTAssertTrue(runtime.hasSafeBinaryPath)
        let plugin = PluginInstallation(
            pluginID: "acp-example",
            version: "1.0.0",
            manifestDigest: String(repeating: "b", count: 64),
            entryRelativePath: "node_modules/@scope/pkg/index.js",
            requiredRuntimeRange: ">=1.5.0 <2.0.0",
            installedAt: Date(timeIntervalSince1970: 0),
            source: .builtin
        )
        XCTAssertTrue(plugin.hasSafeEntryPath)
        XCTAssertEqual(plugin.id, "acp-example")
    }

    func testInstallationPlanConsistencyRequiresMatchingTrustedAsset() {
        let plan = BunRuntimePlan.current
        let asset = plan.arm64
        let base = BunRuntimeInstallation(
            version: plan.version,
            architecture: .arm64,
            sha256: asset.sha256,
            binaryRelativePath: "bun",
            sourceURL: asset.url,
            byteSize: asset.byteSize,
            installedAt: Date(timeIntervalSince1970: 0),
            plan: plan
        )
        XCTAssertTrue(base.hasConsistentPlan)
        let legacy = BunRuntimeInstallation(
            version: plan.version,
            architecture: .arm64,
            sha256: asset.sha256,
            binaryRelativePath: "bun",
            sourceURL: asset.url,
            byteSize: asset.byteSize,
            installedAt: Date(timeIntervalSince1970: 0)
        )
        XCTAssertTrue(legacy.hasConsistentPlan)
        let mismatches = [
            BunRuntimeInstallation(
                version: plan.version,
                architecture: .arm64,
                sha256: String(repeating: "0", count: 64),
                binaryRelativePath: "bun",
                sourceURL: asset.url,
                byteSize: asset.byteSize,
                installedAt: Date(timeIntervalSince1970: 0),
                plan: plan
            ),
            BunRuntimeInstallation(
                version: plan.version,
                architecture: .arm64,
                sha256: asset.sha256,
                binaryRelativePath: "bun",
                sourceURL: asset.url,
                byteSize: asset.byteSize + 1,
                installedAt: Date(timeIntervalSince1970: 0),
                plan: plan
            ),
            BunRuntimeInstallation(
                version: plan.version,
                architecture: .arm64,
                sha256: asset.sha256,
                binaryRelativePath: "bun",
                sourceURL: URL(string: "https://example.com/bun.zip")!,
                byteSize: asset.byteSize,
                installedAt: Date(timeIntervalSince1970: 0),
                plan: plan
            ),
            BunRuntimeInstallation(
                version: "9.9.9",
                architecture: .arm64,
                sha256: asset.sha256,
                binaryRelativePath: "bun",
                sourceURL: asset.url,
                byteSize: asset.byteSize,
                installedAt: Date(timeIntervalSince1970: 0),
                plan: plan
            ),
            BunRuntimeInstallation(
                version: plan.version,
                architecture: .arm64,
                sha256: asset.sha256,
                binaryRelativePath: "bun",
                sourceURL: asset.url,
                byteSize: asset.byteSize,
                installedAt: Date(timeIntervalSince1970: 0),
                plan: BunRuntimePlan(
                    version: plan.version,
                    arm64: asset,
                    x64: BunRuntimeAsset(
                        url: URL(string: "https://example.com/bun-x64.zip")!,
                        sha256: plan.x64.sha256,
                        byteSize: plan.x64.byteSize
                    )
                )
            ),
            BunRuntimeInstallation(
                version: plan.version,
                architecture: .arm64,
                sha256: asset.sha256,
                binaryRelativePath: "bun",
                sourceURL: asset.url,
                byteSize: asset.byteSize,
                installedAt: Date(timeIntervalSince1970: 0),
                plan: BunRuntimePlan(
                    version: plan.version,
                    arm64: asset,
                    x64: BunRuntimeAsset(
                        url: plan.x64.url,
                        sha256: "short",
                        byteSize: 0
                    )
                )
            ),
        ]
        for installation in mismatches {
            XCTAssertFalse(installation.hasConsistentPlan)
        }
    }
}
