import Foundation
import XCTest
@testable import PolyGateDomain

final class AgentCommandIdentityTests: XCTestCase {
    func testWrappedCommandPackageFlagIsNotTreatedAsRunnerFlag() {
        let wrapped = AgentCommandIdentity(command: "npx", arguments: ["some-other-agent", "-p", "gemini"])
        XCTAssertFalse(wrapped.matches(aliases: ["gemini"]))
        XCTAssertFalse(wrapped.matches(aliases: ["@google/gemini-cli"]))
        XCTAssertTrue(wrapped.matches(aliases: ["some-other-agent"]))
    }

    func testWrappedCommandPromptFlagDoesNotReplacePackageSpec() {
        let identity = AgentCommandIdentity(
            command: "npx",
            arguments: ["@google/gemini-cli", "-p", "hello prompt"]
        )
        XCTAssertTrue(identity.matches(aliases: ["@google/gemini-cli"]))
        XCTAssertFalse(identity.matches(aliases: ["hello prompt"]))
    }

    func testPackageFlagAfterWrappedCommandIsIgnored() {
        let identity = AgentCommandIdentity(command: "npx", arguments: ["foo", "--package=bar"])
        XCTAssertTrue(identity.matches(aliases: ["foo"]))
        XCTAssertFalse(identity.matches(aliases: ["bar"]))
    }

    func testRunnerPrefixFlagsStillSelectPackage() {
        let explicitLong = AgentCommandIdentity(command: "npx", arguments: ["--package=acp-gemini", "anything"])
        XCTAssertTrue(explicitLong.matches(aliases: ["acp-gemini"]))
        XCTAssertFalse(explicitLong.matches(aliases: ["anything"]))

        let shortFlag = AgentCommandIdentity(command: "npx", arguments: ["-p", "acp-gemini", "anything"])
        XCTAssertTrue(shortFlag.matches(aliases: ["acp-gemini"]))

        let scoped = AgentCommandIdentity(
            command: "npx",
            arguments: ["-p", "@google/gemini-cli@2.1.0", "anything"]
        )
        XCTAssertTrue(scoped.matches(aliases: ["@google/gemini-cli"]))
    }

    func testPnpmDlxUsesOnlyPrefixFlagsAfterDlx() {
        let runnerFlag = AgentCommandIdentity(command: "pnpm", arguments: ["dlx", "-p", "acp-gemini", "ignored"])
        XCTAssertTrue(runnerFlag.matches(aliases: ["acp-gemini"]))

        let wrappedFlag = AgentCommandIdentity(command: "pnpm", arguments: ["dlx", "other-agent", "-p", "gemini"])
        XCTAssertFalse(wrappedFlag.matches(aliases: ["gemini"]))
        XCTAssertTrue(wrappedFlag.matches(aliases: ["other-agent"]))
    }
}
