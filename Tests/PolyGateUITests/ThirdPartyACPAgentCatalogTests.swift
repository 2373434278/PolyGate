import XCTest
import PolyGateDomain
import PolyGateTestSupport
@testable import PolyGateUI

final class ThirdPartyACPAgentCatalogTests: XCTestCase {
    private func assertUnsupportedManualPolicy(
        _ policy: PermissionModePolicy?,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws {
        let resolved = try XCTUnwrap(policy, file: file, line: line)
        XCTAssertNil(resolved.configID, file: file, line: line)
        XCTAssertNil(resolved.modeID, file: file, line: line)
        XCTAssertFalse(resolved.isSupported, file: file, line: line)
        XCTAssertFalse(resolved.requiresManualApprovalMode, file: file, line: line)
    }

    func testThirdPartyEntriesHaveCompleteMetadataAndDetectionMapping() throws {
        let expected: [(id: String, adapterExecutables: [String], cliExecutables: [String], agentArgs: [String])] = [
            ("acp-kimi", ["kimi"], [], ["acp"]),
            ("acp-kilo", ["kilo", "kilocode"], [], ["acp"]),
            ("acp-mistral-vibe", ["vibe-acp"], ["vibe"], []),
            ("acp-pi", ["pi-acp"], ["pi"], []),
            ("acp-deepagents", ["deepagents-acp"], [], []),
            ("acp-crush", ["crush"], [], ["acp"]),
            ("acp-codewhale", ["codewhale"], [], ["serve", "--acp"]),
            ("acp-hermes", ["hermes-acp"], ["hermes"], [])
        ]

        for entry in expected {
            let item = try XCTUnwrap(LibraryCatalog.find(entry.id), "missing catalog item \(entry.id)")
            XCTAssertEqual(item.kind, .acp, entry.id)
            XCTAssertFalse(try XCTUnwrap(item.version, entry.id).isEmpty, entry.id)
            XCTAssertFalse(try XCTUnwrap(item.installCommand, entry.id).isEmpty, entry.id)
            XCTAssertFalse(try XCTUnwrap(item.agentCommand, entry.id).isEmpty, entry.id)
            XCTAssertEqual(item.systemAdapterExecutables, entry.adapterExecutables, entry.id)
            XCTAssertEqual(item.systemCLIExecutables, entry.cliExecutables, entry.id)
            XCTAssertEqual(item.systemLaunchArguments, entry.agentArgs, entry.id)
        }
    }

    @MainActor
    func testThirdPartyEntriesLocalizeUserVisibleCopyInEnglish() throws {
        let previous = PGI18n.language
        defer { PGI18n.language = previous }
        PGI18n.language = .en

        let cjk: ClosedRange<UInt32> = 0x4E00...0x9FFF
        let ids = [
            "acp-kimi", "acp-kilo", "acp-mistral-vibe", "acp-pi", "acp-deepagents", "acp-crush",
            "acp-codewhale", "acp-hermes"
        ]
        for id in ids {
            let item = try XCTUnwrap(LibraryCatalog.find(id), "missing catalog item \(id)")
            var fields = [item.summary, item.note, item.installHint, item.distLabel, item.licenseFact]
            fields.append(contentsOf: item.tags)
            if let websiteLabel = item.websiteLabel, !websiteLabel.isEmpty {
                fields.append(websiteLabel)
            }
            for field in fields {
                let localized = PGI18n.t(field)
                XCTAssertFalse(
                    localized.unicodeScalars.contains { cjk.contains($0.value) },
                    "\(id) still contains Chinese in English UI: \(localized)"
                )
            }
        }
    }

    func testThirdPartyPolicyAliasesResolveToUnsupportedManualMode() throws {
        let ids = [
            "acp-kimi", "acp-kilo", "acp-mistral-vibe", "acp-pi", "acp-deepagents", "acp-crush",
            "acp-codewhale", "acp-hermes"
        ]

        for id in ids {
            let item = try XCTUnwrap(LibraryCatalog.find(id), "missing catalog item \(id)")
            let command = try XCTUnwrap(item.agentCommand, id)
            let aliasConfig = makeTestAgent(
                name: item.name,
                command: command,
                arguments: item.systemLaunchArguments
            )
            try assertUnsupportedManualPolicy(PermissionModePolicy.policy(for: aliasConfig))

            let libraryConfig = AgentConfig(
                name: item.name,
                command: "/usr/bin/true",
                arguments: [],
                enabled: true,
                libraryId: id
            )
            try assertUnsupportedManualPolicy(PermissionModePolicy.policy(for: libraryConfig))
        }
    }

    func testScopedPackageAliasRejectsGenericCLIAndStillResolvesKilo() throws {
        let genericBinary = makeTestAgent(
            name: "CLI",
            command: "/usr/local/bin/cli",
            arguments: []
        )
        XCTAssertNil(PermissionModePolicy.policy(for: genericBinary))

        let genericPackage = makeTestAgent(
            name: "CLI",
            command: "npx",
            arguments: ["cli"]
        )
        XCTAssertNil(PermissionModePolicy.policy(for: genericPackage))

        let kiloCli = makeTestAgent(
            name: "Kilo",
            command: "npx",
            arguments: ["-y", "@kilocode/cli@7.8.32", "acp"]
        )
        let policy = try XCTUnwrap(PermissionModePolicy.policy(for: kiloCli))
        XCTAssertNil(policy.configID)
        XCTAssertNil(policy.modeID)
        XCTAssertFalse(policy.isSupported)
        XCTAssertFalse(policy.requiresManualApprovalMode)
    }
}
