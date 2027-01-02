import Foundation
import XCTest
@testable import PolyGateDomain

final class PluginManifestValidatorTests: XCTestCase {
    private func makeManifest(
        id: String = "acp-example",
        package: String = "@example/acp-adapter",
        version: String = "1.2.3",
        entry: String = "node_modules/@example/acp-adapter/dist/index.js",
        args: [String] = ["--acp"],
        runtimeRequirement: String = ">=1.5.0 <2.0.0",
        homepage: URL? = URL(string: "https://example.com")
    ) -> PluginManifest {
        PluginManifest(
            id: id,
            name: "Example ACP",
            summary: "Example plugin",
            authors: ["Example"],
            tags: ["acp"],
            icon: "claude",
            license: "MIT",
            homepage: homepage,
            repo: nil,
            distribution: PluginDistribution(kind: .npm, package: package, version: version),
            entry: entry,
            args: args,
            runtimeRequirement: runtimeRequirement
        )
    }

    func testValidManifestPassesAndRoundTripsJSON() throws {
        let manifest = makeManifest()
        XCTAssertNoThrow(try PluginManifestValidator.validate(manifest))
        let data = try JSONEncoder().encode(manifest)
        let decoded = try JSONDecoder().decode(PluginManifest.self, from: data)
        XCTAssertEqual(decoded, manifest)
        XCTAssertEqual(decoded.source, .marketplace)
    }

    func testRejectsUnsafeIDs() {
        for id in ["", "Example", "acp/example", "acp..example", "-acp", "acp-", "acp_plugin", "acp plugin", ".."] {
            XCTAssertThrowsError(try PluginManifestValidator.validate(makeManifest(id: id)), id)
        }
        XCTAssertTrue(PluginManifestValidator.isValidID("acp.claude-agent"))
        XCTAssertTrue(PluginManifestValidator.isValidID("acp-2"))
    }

    func testRejectsInvalidNPMPackageNamesAndVersions() {
        for package in ["", "Upper", "@scope", "@scope/", "@scope/name/extra", "../evil", "pkg name", "https://x.test/pkg", ".hidden", "a..b"] {
            XCTAssertThrowsError(try PluginManifestValidator.validate(makeManifest(package: package)), package)
        }
        for version in ["", "latest", "^1.5.0", "1.5", ">=1.5.0"] {
            XCTAssertThrowsError(try PluginManifestValidator.validate(makeManifest(version: version)), version)
        }
        XCTAssertTrue(PluginManifestValidator.isValidNPMPackageName("pkg-name_1.0"))
        XCTAssertTrue(PluginManifestValidator.isValidNPMPackageName("@scope/pkg-name"))
    }

    func testRejectsEntryTraversalAndUnsafeArguments() {
        for entry in ["", "/abs/index.js", "../escape.js", "a/../escape.js", "a//b.js", "a/./b.js", "a\\b.js", "a\0b.js", "dir/"] {
            XCTAssertThrowsError(try PluginManifestValidator.validate(makeManifest(entry: entry)), entry)
        }
        XCTAssertThrowsError(try PluginManifestValidator.validate(makeManifest(args: ["ok", "bad\0arg"])))
        XCTAssertThrowsError(try PluginManifestValidator.validate(makeManifest(runtimeRequirement: "^1.5.0")))
        XCTAssertThrowsError(try PluginManifestValidator.validate(makeManifest(homepage: URL(string: "http://example.com"))))
    }

    func testRejectsWrongSchemaAndMissingMetadata() {
        var manifest = makeManifest()
        manifest = PluginManifest(
            schemaVersion: 2,
            id: manifest.id,
            name: manifest.name,
            summary: manifest.summary,
            authors: manifest.authors,
            tags: manifest.tags,
            icon: manifest.icon,
            license: manifest.license,
            homepage: manifest.homepage,
            repo: manifest.repo,
            distribution: manifest.distribution,
            entry: manifest.entry,
            args: manifest.args,
            runtimeRequirement: manifest.runtimeRequirement
        )
        XCTAssertThrowsError(try PluginManifestValidator.validate(manifest))
        XCTAssertThrowsError(try PluginManifestValidator.validate(makeManifest(args: []).withLicense("")))
    }

    func testRejectsCredentialedURLDashPrefixedPackageAndBuildMetadataVersion() {
        XCTAssertThrowsError(try PluginManifestValidator.validate(
            makeManifest(homepage: URL(string: "https://user:pa55w0rd@example.com"))
        ))
        for package in ["-p", "--registry", "@scope/-pkg"] {
            XCTAssertThrowsError(try PluginManifestValidator.validate(makeManifest(package: package)), package)
        }
        XCTAssertThrowsError(try PluginManifestValidator.validate(makeManifest(version: "1.2.3+build.7")))
        XCTAssertNoThrow(try PluginManifestValidator.validate(makeManifest(version: "1.2.3-beta.1")))
    }

    func testRejectsOversizedOrControlCharacterMetadata() {
        let longTag = String(repeating: "a", count: 41)
        XCTAssertThrowsError(try PluginManifestValidator.validate(makeManifest().withTags([longTag])))
        XCTAssertThrowsError(try PluginManifestValidator.validate(makeManifest().withTags(["   "])))
        XCTAssertThrowsError(try PluginManifestValidator.validate(makeManifest().withTags(["bad\ntag"])))
        let tooManyTags = Array(repeating: "acp", count: PluginManifestValidator.maxTagCount + 1)
        XCTAssertThrowsError(try PluginManifestValidator.validate(makeManifest().withTags(tooManyTags)))
        let longAuthor = String(repeating: "a", count: PluginManifestValidator.maxAuthorLength + 1)
        XCTAssertThrowsError(try PluginManifestValidator.validate(makeManifest().withAuthors([longAuthor])))
        let tooManyAuthors = Array(repeating: "Author", count: PluginManifestValidator.maxAuthorCount + 1)
        XCTAssertThrowsError(try PluginManifestValidator.validate(makeManifest().withAuthors(tooManyAuthors)))
        XCTAssertThrowsError(try PluginManifestValidator.validate(makeManifest().withLicense("")))
        XCTAssertThrowsError(try PluginManifestValidator.validate(makeManifest().withLicense("bad\u{0001}license")))
        let longArgs = Array(repeating: "a", count: PluginManifestValidator.maxArgumentCount + 1)
        XCTAssertThrowsError(try PluginManifestValidator.validate(makeManifest().withArgs(longArgs)))
        XCTAssertThrowsError(try PluginManifestValidator.validate(makeManifest().withArgs(
            [String(repeating: "a", count: PluginManifestValidator.maxTextLength + 1)]
        )))
    }

    func testManifestDecodeIgnoresSelfDeclaredSourceAndToleratesEmptyOptionalURL() throws {
        let json = """
        {
          "schemaVersion": 1,
          "id": "acp-example",
          "name": "Example",
          "summary": "Example plugin",
          "authors": ["Example"],
          "tags": ["acp"],
          "license": "MIT",
          "homepage": "",
          "repo": null,
          "distribution": { "kind": "npm", "package": "@example/acp-adapter", "version": "1.2.3" },
          "entry": "node_modules/@example/acp-adapter/dist/index.js",
          "args": [],
          "runtimeRequirement": ">=1.5.0 <2.0.0",
          "source": "builtin"
        }
        """
        let manifest = try JSONDecoder().decode(PluginManifest.self, from: Data(json.utf8))
        XCTAssertEqual(manifest.source, .marketplace)
        XCTAssertNil(manifest.homepage)
        XCTAssertNil(manifest.repo)
        XCTAssertNoThrow(try PluginManifestValidator.validate(manifest))
    }

    func testCatalogValidatorRejectsDuplicateIDsAndInvalidGeneratedAt() throws {
        let manifest = makeManifest()
        let valid = PluginCatalogIndex(generatedAt: "2027-01-01T00:00:00Z", plugins: [manifest])
        XCTAssertNoThrow(try PluginCatalogValidator.validate(valid))
        let duplicate = PluginCatalogIndex(generatedAt: "2027-01-01T00:00:00Z", plugins: [manifest, manifest])
        XCTAssertThrowsError(try PluginCatalogValidator.validate(duplicate))
        let badDate = PluginCatalogIndex(generatedAt: "yesterday", plugins: [manifest])
        XCTAssertThrowsError(try PluginCatalogValidator.validate(badDate))
    }
}

private extension PluginManifest {
    func withLicense(_ license: String) -> PluginManifest { rebuilt(license: license) }
    func withTags(_ tags: [String]) -> PluginManifest { rebuilt(tags: tags) }
    func withAuthors(_ authors: [String]) -> PluginManifest { rebuilt(authors: authors) }
    func withArgs(_ args: [String]) -> PluginManifest { rebuilt(args: args) }
    private func rebuilt(
        authors: [String]? = nil,
        tags: [String]? = nil,
        license: String? = nil,
        args: [String]? = nil
    ) -> PluginManifest {
        PluginManifest(
            schemaVersion: schemaVersion,
            id: id,
            name: name,
            summary: summary,
            authors: authors ?? self.authors,
            tags: tags ?? self.tags,
            icon: icon,
            license: license ?? self.license,
            homepage: homepage,
            repo: repo,
            distribution: distribution,
            entry: entry,
            args: args ?? self.args,
            runtimeRequirement: runtimeRequirement,
            source: source
        )
    }
}
