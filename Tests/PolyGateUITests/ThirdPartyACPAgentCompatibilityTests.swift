import Foundation
import XCTest
import PolyGateDomain
import PolyGateTestSupport
@testable import PolyGateAdapters
@testable import PolyGateCore
@testable import PolyGateUI

final class ThirdPartyACPAgentCompatibilityTests: XCTestCase {
    private var temporaryDirectory: URL?

    override func tearDown() {
        if let temporaryDirectory {
            try? FileManager.default.removeItem(at: temporaryDirectory)
        }
        temporaryDirectory = nil
        super.tearDown()
    }

    private func makeWrapperDirectory(fixturePath: String) throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("polygate-third-party-acp-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for executable in [
            "kimi", "kilo", "vibe-acp", "pi-acp", "pi", "deepagents-acp", "crush",
            "codewhale", "hermes-acp", "hermes"
        ] {
            let url = directory.appendingPathComponent(executable)
            let script = "#!/bin/sh\nexec /usr/bin/python3 \"\(fixturePath)\" \"$@\"\n"
            try Data(script.utf8).write(to: url)
            try FileManager.default.setAttributes(
                [.posixPermissions: 0o755],
                ofItemAtPath: url.path
            )
        }
        return directory
    }

    func testAllThirdPartyCatalogEntriesDetectAndCompleteMinimalACPPrompt() async throws {
        let fixturePath = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .appendingPathComponent("Fixtures/acp_minimal_fixture.py").path
        let directory = try makeWrapperDirectory(fixturePath: fixturePath)
        temporaryDirectory = directory

        let ids = [
            "acp-kimi", "acp-kilo", "acp-mistral-vibe", "acp-pi", "acp-deepagents", "acp-crush",
            "acp-codewhale", "acp-hermes"
        ]
        let items = try ids.map { id in
            try XCTUnwrap(LibraryCatalog.find(id), "missing catalog item \(id)")
        }
        let installations = SystemAgentProbe.detect(
            catalog: items.map(\.systemAgentCatalogEntry),
            searchPaths: [directory.path]
        )
        XCTAssertEqual(installations.count, ids.count)

        let factory = ACPAgentSessionFactory(
            limits: GatewayLimits(invocationTimeout: .seconds(60)),
            loginPath: LoginShellPath.resolve()
        )

        for item in items {
            let installation = try XCTUnwrap(installations[item.id], "\(item.id) 缺少探测结果")
            let adapter = try XCTUnwrap(installation.adapter, "\(item.id) 应探测到适配器")
            XCTAssertTrue(installation.isSystemInstalled, "\(item.id) 应视为已安装")
            let config = AgentConfig(
                name: item.name,
                command: adapter.path,
                arguments: item.systemLaunchArguments,
                enabled: true,
                libraryId: item.id
            )
            let session = try await factory.makeSession(
                config: config,
                cwd: directory.path,
                invocationID: UUID().uuidString
            )
            do {
                let capabilities = try await session.initialize()
                XCTAssertEqual(capabilities.protocolVersion, 1, item.id)
                XCTAssertFalse(capabilities.supportsHTTPMCP, item.id)

                let sessionID = try await session.newSession(cwd: directory.path, mcpServers: [])
                XCTAssertEqual(sessionID, "compat-1", item.id)

                let outcome = try await session.prompt(sessionID: sessionID, text: "ping")
                XCTAssertEqual(outcome.stopReason, "end_turn", item.id)

                var textDeltas: [String] = []
                for await event in session.events {
                    if case .update(.textDelta(let text)) = event {
                        textDeltas.append(text)
                    }
                }
                XCTAssertEqual(textDeltas.joined(), "compat-ok", item.id)
                await session.shutdown()
            } catch {
                await session.shutdown()
                throw error
            }
        }
    }
}
