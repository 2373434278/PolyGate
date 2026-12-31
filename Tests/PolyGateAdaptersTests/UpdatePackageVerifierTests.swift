import Foundation
import XCTest
import PolyGateCore
import PolyGateDomain
@testable import PolyGateAdapters

final class UpdatePackageVerifierTests: XCTestCase {
    private func makeTempDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("PolyGateVerifierTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func runTool(_ executable: String, _ arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        process.waitUntilExit()
        if process.terminationStatus != 0 {
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            let output = String(data: data, encoding: .utf8) ?? ""
            throw NSError(
                domain: "UpdatePackageVerifierTests",
                code: Int(process.terminationStatus),
                userInfo: [
                    NSLocalizedDescriptionKey: "\(executable) 失败（\(process.terminationStatus)）: \(output)"
                ]
            )
        }
    }

    private func makeAppZip(in directory: URL, version: String) throws -> URL {
        let appURL = directory.appendingPathComponent("PolyGate.app", isDirectory: true)
        let contents = appURL.appendingPathComponent("Contents", isDirectory: true)
        let macos = contents.appendingPathComponent("MacOS", isDirectory: true)
        try FileManager.default.createDirectory(at: macos, withIntermediateDirectories: true)
        guard let executableURL = Bundle.main.executableURL?.resolvingSymlinksInPath() else {
            throw NSError(
                domain: "UpdatePackageVerifierTests",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "无法定位当前测试进程可执行文件"]
            )
        }
        let targetExecutable = macos.appendingPathComponent("PolyGateTest")
        try FileManager.default.copyItem(at: executableURL, to: targetExecutable)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755],
            ofItemAtPath: targetExecutable.path
        )
        let info: [String: Any] = [
            "CFBundleIdentifier": "dev.polygate.app",
            "CFBundleName": "PolyGate",
            "CFBundleDisplayName": "PolyGate",
            "CFBundlePackageType": "APPL",
            "CFBundleExecutable": "PolyGateTest",
            "CFBundleShortVersionString": version,
            "CFBundleVersion": "1",
            "LSMinimumSystemVersion": "14.0"
        ]
        let plistData = try PropertyListSerialization.data(
            fromPropertyList: info,
            format: .xml,
            options: 0
        )
        try plistData.write(to: contents.appendingPathComponent("Info.plist"))
        try runTool("/usr/bin/codesign", ["--force", "--deep", "--sign", "-", appURL.path])
        let zipURL = directory.appendingPathComponent("PolyGate-\(version)-macos-universal.zip")
        try runTool(
            "/usr/bin/ditto",
            ["-c", "-k", "--keepParent", appURL.path, zipURL.path]
        )
        return zipURL
    }

    private func assertVerifyThrows(
        _ matches: @escaping (AppUpdateError) -> Bool,
        file: StaticString = #filePath,
        line: UInt = #line,
        _ body: () async throws -> URL
    ) async {
        do {
            _ = try await body()
            XCTFail("预期校验失败", file: file, line: line)
        } catch let error as AppUpdateError {
            XCTAssertTrue(matches(error), "错误类型不符: \(error)", file: file, line: line)
        } catch {
            XCTFail("抛出非 AppUpdateError: \(error)", file: file, line: line)
        }
    }

    func testVerifierAcceptsValidPackage() async throws {
        guard let targetVersion = AppVersion("0.2.0") else {
            XCTFail("版本解析失败")
            return
        }
        let temp = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: temp) }
        let zipURL = try makeAppZip(in: temp, version: "0.2.0")
        let hash = try await UpdateChecksums.sha256Hex(of: zipURL)
        let extraction = temp.appendingPathComponent("extracted", isDirectory: true)

        let appURL = try await UpdatePackageVerifier().verify(
            zipURL: zipURL,
            expectedHash: hash,
            extractionDirectory: extraction,
            targetVersion: targetVersion
        )

        XCTAssertEqual(appURL.lastPathComponent, "PolyGate.app")
        XCTAssertTrue(FileManager.default.fileExists(atPath: appURL.path))
        XCTAssertTrue(appURL.path.hasPrefix(extraction.path))
    }

    func testVerifierRejectsTamperedZipChecksum() async throws {
        guard let targetVersion = AppVersion("0.2.0") else {
            XCTFail("版本解析失败")
            return
        }
        let temp = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: temp) }
        let zipURL = try makeAppZip(in: temp, version: "0.2.0")
        let originalHash = try await UpdateChecksums.sha256Hex(of: zipURL)
        let tampered = temp.appendingPathComponent("tampered.zip")
        try FileManager.default.copyItem(at: zipURL, to: tampered)
        let handle = try FileHandle(forWritingTo: tampered)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data([0x00]))
        try handle.close()
        let extraction = temp.appendingPathComponent("extracted", isDirectory: true)

        await assertVerifyThrows({ error in
            if case .checksumMismatch = error { return true }
            return false
        }, {
            try await UpdatePackageVerifier().verify(
                zipURL: tampered,
                expectedHash: originalHash,
                extractionDirectory: extraction,
                targetVersion: targetVersion
            )
        })
    }

    func testVerifierRejectsVersionMismatchInInfoPlist() async throws {
        guard let expectedVersion = AppVersion("0.3.0") else {
            XCTFail("版本解析失败")
            return
        }
        let temp = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: temp) }
        let zipURL = try makeAppZip(in: temp, version: "0.2.0")
        let hash = try await UpdateChecksums.sha256Hex(of: zipURL)
        let extraction = temp.appendingPathComponent("extracted", isDirectory: true)

        await assertVerifyThrows({ error in
            if case .invalidPackage = error { return true }
            return false
        }, {
            try await UpdatePackageVerifier().verify(
                zipURL: zipURL,
                expectedHash: hash,
                extractionDirectory: extraction,
                targetVersion: expectedVersion
            )
        })
    }

    func testChecksumParsingHandlesTextAndBinaryMarkers() throws {
        let asset = "PolyGate-0.2.0-macos-universal.zip"
        let upperHash = String(repeating: "A", count: 64)
        let lowerHash = String(repeating: "b", count: 64)
        let textData = Data("\n\(upperHash)  \(asset)\n".utf8)
        let binaryData = Data("\n\(lowerHash) *\(asset)\n".utf8)
        let crlfData = Data("\(upperHash)  \(asset)\r\n".utf8)
        var bomData = Data([0xEF, 0xBB, 0xBF])
        bomData.append(Data("\(upperHash)  \(asset)\n".utf8))

        XCTAssertEqual(
            try UpdateChecksums.expectedHash(forAsset: asset, in: textData),
            String(repeating: "a", count: 64)
        )
        XCTAssertEqual(
            try UpdateChecksums.expectedHash(forAsset: asset, in: binaryData),
            lowerHash
        )
        XCTAssertEqual(
            try UpdateChecksums.expectedHash(forAsset: asset, in: crlfData),
            String(repeating: "a", count: 64)
        )
        XCTAssertEqual(
            try UpdateChecksums.expectedHash(forAsset: asset, in: bomData),
            String(repeating: "a", count: 64)
        )
    }

    func testChecksumParsingRejectsMissingAndDuplicateEntries() throws {
        let asset = "PolyGate-0.2.0-macos-universal.zip"
        let hash = String(repeating: "a", count: 64)
        let missingData = Data("\(hash)  Other.zip\n".utf8)
        let duplicateData = Data("\(hash)  \(asset)\n\(hash) *\(asset)\n".utf8)

        for data in [missingData, duplicateData] {
            do {
                _ = try UpdateChecksums.expectedHash(forAsset: asset, in: data)
                XCTFail("预期 SHA256SUMS 解析失败")
            } catch let error as AppUpdateError {
                guard case .invalidRelease = error else {
                    XCTFail("错误类型不符: \(error)")
                    continue
                }
            } catch {
                XCTFail("抛出非 AppUpdateError: \(error)")
            }
        }
    }

    func testRunProcessTimeoutTerminatesChild() async throws {
        let verifier = UpdatePackageVerifier()
        let start = ContinuousClock.now
        do {
            _ = try await verifier.runProcess(
                executable: "/bin/sleep",
                arguments: ["5"],
                captureOutput: false,
                timeout: .milliseconds(100)
            )
            XCTFail("预期超时抛出 io 错误")
        } catch let error as AppUpdateError {
            guard case .io = error else {
                XCTFail("错误类型不符: \(error)")
                return
            }
        }
        let elapsed = ContinuousClock.now - start
        XCTAssertLessThan(elapsed, .seconds(2))
    }

    func testRunProcessCancellationTerminatesChild() async {
        let verifier = UpdatePackageVerifier()
        let task = Task {
            try await verifier.runProcess(
                executable: "/bin/sleep",
                arguments: ["5"],
                captureOutput: false,
                timeout: .seconds(5)
            ).status
        }
        try? await Task.sleep(for: .milliseconds(100))
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("预期抛出 CancellationError")
        } catch is CancellationError {
            // 预期取消
        } catch {
            XCTFail("错误类型不符: \(error)")
        }
    }
}
