import CryptoKit
import XCTest
import PolyGateCore
import PolyGateDomain
@testable import PolyGateAdapters

private struct MarketplaceStubResponse: Sendable {
    var statusCode: Int = 200
    var headers: [String: String] = ["Content-Type": "application/json"]
    var data: Data = Data()
    var error: URLError?
}

private final class MarketplaceStubBox: @unchecked Sendable {
    private let lock = NSLock()
    private var handler: ((URLRequest) -> MarketplaceStubResponse)?
    private var recordedRequests: [URLRequest] = []

    func install(_ handler: @escaping (URLRequest) -> MarketplaceStubResponse) {
        lock.lock()
        self.handler = handler
        lock.unlock()
    }

    func reset() {
        lock.lock()
        handler = nil
        recordedRequests = []
        lock.unlock()
    }

    func handle(_ request: URLRequest) -> MarketplaceStubResponse? {
        lock.lock()
        defer { lock.unlock() }
        recordedRequests.append(request)
        return handler?(request)
    }

    var requests: [URLRequest] {
        lock.lock()
        defer { lock.unlock() }
        return recordedRequests
    }
}

private final class MarketplaceStubURLProtocol: URLProtocol, @unchecked Sendable {
    static let box = MarketplaceStubBox()

    override class func canInit(with request: URLRequest) -> Bool {
        true
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        guard let stub = Self.box.handle(request) else {
            client?.urlProtocol(self, didFailWithError: URLError(.resourceUnavailable))
            return
        }
        if let error = stub.error {
            client?.urlProtocol(self, didFailWithError: error)
            return
        }
        guard let url = request.url,
              let response = HTTPURLResponse(
                  url: url,
                  statusCode: stub.statusCode,
                  httpVersion: "HTTP/1.1",
                  headerFields: stub.headers
              ) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: stub.data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

final class PluginMarketplaceClientTests: XCTestCase {
    private var root: URL!
    private var cacheURL: URL!
    private var endpoint: URL!
    private let fixedNow = Date(timeIntervalSince1970: 1_800_000_000)

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("polygate-marketplace-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        cacheURL = root.appendingPathComponent("marketplace/index.json", isDirectory: false)
        endpoint = try XCTUnwrap(URL(string: "https://marketplace.example/index.json"))
    }

    override func tearDownWithError() throws {
        MarketplaceStubURLProtocol.box.reset()
        if let root {
            try? FileManager.default.removeItem(at: root)
        }
        root = nil
        cacheURL = nil
        endpoint = nil
    }

    private func makeSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MarketplaceStubURLProtocol.self]
        return URLSession(configuration: configuration)
    }

    private func makeClient(
        endpoint: URL?,
        trustedKeys: [String: Data],
        maxBytes: Int = PluginMarketplaceClient.defaultMaxIndexBytes
    ) -> PluginMarketplaceClient {
        let fixedNow = self.fixedNow
        return PluginMarketplaceClient(
            session: makeSession(),
            endpoint: endpoint,
            trustedKeys: trustedKeys,
            cacheURL: cacheURL,
            maxBytes: maxBytes,
            now: { fixedNow }
        )
    }

    private func makeManifest(name: String = "Example Foo") -> PluginManifest {
        PluginManifest(
            id: "example-foo",
            name: name,
            summary: "测试插件",
            authors: ["PolyGate"],
            tags: ["acp"],
            license: "MIT",
            distribution: PluginDistribution(
                kind: .npm,
                package: "@example/polygate-plugin-foo",
                version: "1.2.3"
            ),
            entry: "node_modules/@example/polygate-plugin-foo/dist/index.js",
            args: ["--acp"],
            runtimeRequirement: ">=1.5.0 <2.0.0",
            source: .builtin
        )
    }

    private func makeIndex(
        schemaVersion: Int = 1,
        plugins: [PluginManifest]? = nil
    ) -> PluginCatalogIndex {
        PluginCatalogIndex(
            schemaVersion: schemaVersion,
            generatedAt: "2027-01-01T00:00:00Z",
            plugins: plugins ?? [makeManifest()]
        )
    }

    private func signedEnvelopeData(
        key: Curve25519.Signing.PrivateKey,
        index: PluginCatalogIndex,
        keyID: String = "test-key"
    ) throws -> (envelope: SignedPluginIndex, data: Data) {
        let payloadEncoder = JSONEncoder()
        payloadEncoder.outputFormatting = [.sortedKeys]
        let payload = try payloadEncoder.encode(index)
        let signature = try key.signature(for: payload)
        let envelope = SignedPluginIndex(
            keyID: keyID,
            payloadBase64: payload.base64EncodedString(),
            signatureBase64: signature.base64EncodedString()
        )
        let envelopeEncoder = JSONEncoder()
        envelopeEncoder.outputFormatting = [.sortedKeys]
        return (envelope, try envelopeEncoder.encode(envelope))
    }

    private func assertFetchThrows(
        _ expected: PluginManagementErrorCode,
        client: PluginMarketplaceClient,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        do {
            _ = try await client.fetchIndex()
            XCTFail("预期抛出 PluginManagementError", file: file, line: line)
        } catch let error as PluginManagementError {
            XCTAssertEqual(error.code, expected, "错误码不符: \(error)", file: file, line: line)
        } catch {
            XCTFail("抛出非 PluginManagementError: \(error)", file: file, line: line)
        }
    }

    func testFetchValidSignedIndexNormalizesSourceCachesAndRequestOptions() async throws {
        let key = Curve25519.Signing.PrivateKey()
        let signed = try signedEnvelopeData(key: key, index: makeIndex())
        MarketplaceStubURLProtocol.box.install { _ in
            MarketplaceStubResponse(data: signed.data)
        }
        let client = makeClient(
            endpoint: endpoint,
            trustedKeys: ["test-key": key.publicKey.rawRepresentation]
        )
        let snapshot = try await client.fetchIndex()

        XCTAssertFalse(snapshot.isStale)
        XCTAssertEqual(snapshot.verifiedAt, fixedNow)
        XCTAssertEqual(snapshot.index.plugins.count, 1)
        XCTAssertEqual(snapshot.index.plugins.first?.source, .marketplace)
        XCTAssertEqual(snapshot.index.plugins.first?.args, ["--acp"])

        let requests = MarketplaceStubURLProtocol.box.requests
        let request = try XCTUnwrap(requests.first)
        XCTAssertEqual(request.url, endpoint)
        XCTAssertEqual(request.httpMethod, "GET")
        XCTAssertEqual(request.timeoutInterval, PluginMarketplaceClient.defaultTimeoutSeconds, accuracy: 0.001)
        XCTAssertEqual(request.cachePolicy, .reloadIgnoringLocalCacheData)
        XCTAssertEqual(request.value(forHTTPHeaderField: "Accept"), "application/json")
        XCTAssertTrue(FileManager.default.fileExists(atPath: cacheURL.path))

        let loaded = await client.loadCachedIndex()
        let cached = try XCTUnwrap(loaded)
        XCTAssertTrue(cached.isStale)
        XCTAssertEqual(cached.verifiedAt, fixedNow)
        XCTAssertEqual(cached.index, snapshot.index)
    }

    func testConfiguredTrustedKeysParsesValidEntriesAndSkipsInvalid() throws {
        let valid = Data((0..<32).map { UInt8($0) })
        let parsed = PluginMarketplaceClient.parseTrustedKeys([
            "key-a": valid.base64EncodedString(),
            "key-b": Data([1, 2, 3]).base64EncodedString(),
            "key-c": "not-base64",
            "": valid.base64EncodedString(),
            "key-d": 42,
        ])
        XCTAssertEqual(parsed, ["key-a": valid])
        XCTAssertTrue(PluginMarketplaceClient.parseTrustedKeys([:]).isEmpty)
    }

    func testFetchWithoutTrustedKeysIsFailClosed() async throws {
        let key = Curve25519.Signing.PrivateKey()
        let signed = try signedEnvelopeData(key: key, index: makeIndex())
        MarketplaceStubURLProtocol.box.install { _ in MarketplaceStubResponse(data: signed.data) }
        let client = makeClient(endpoint: endpoint, trustedKeys: [:])
        await assertFetchThrows(.marketplaceUntrusted, client: client)
        XCTAssertFalse(FileManager.default.fileExists(atPath: cacheURL.path))
    }

    func testFetchTamperedPayloadIsRejectedAndDoesNotOverwriteCache() async throws {
        let key = Curve25519.Signing.PrivateKey()
        let keys = ["test-key": key.publicKey.rawRepresentation]
        let valid = try signedEnvelopeData(key: key, index: makeIndex())
        MarketplaceStubURLProtocol.box.install { _ in MarketplaceStubResponse(data: valid.data) }
        let client = makeClient(endpoint: endpoint, trustedKeys: keys)
        let original = try await client.fetchIndex()
        let cacheBefore = try Data(contentsOf: cacheURL)

        let tamperedIndex = makeIndex(plugins: [makeManifest(name: "Tampered")])
        let tamperedPayload = try JSONEncoder().encode(tamperedIndex)
        let forged = SignedPluginIndex(
            keyID: valid.envelope.keyID,
            payloadBase64: tamperedPayload.base64EncodedString(),
            signatureBase64: valid.envelope.signatureBase64
        )
        let forgedData = try JSONEncoder().encode(forged)
        MarketplaceStubURLProtocol.box.install { _ in MarketplaceStubResponse(data: forgedData) }
        await assertFetchThrows(.marketplaceUntrusted, client: client)

        XCTAssertEqual(try Data(contentsOf: cacheURL), cacheBefore)
        let loaded = await client.loadCachedIndex()
        let cached = try XCTUnwrap(loaded)
        XCTAssertEqual(cached.index, original.index)
        XCTAssertTrue(cached.isStale)
    }

    func testFetchUnknownKeyIsRejected() async throws {
        let key = Curve25519.Signing.PrivateKey()
        let signed = try signedEnvelopeData(key: key, index: makeIndex(), keyID: "unknown-key")
        MarketplaceStubURLProtocol.box.install { _ in MarketplaceStubResponse(data: signed.data) }
        let client = makeClient(
            endpoint: endpoint,
            trustedKeys: ["test-key": key.publicKey.rawRepresentation]
        )
        await assertFetchThrows(.marketplaceUntrusted, client: client)
        XCTAssertFalse(FileManager.default.fileExists(atPath: cacheURL.path))
    }

    func testFetchMalformedEnvelopeAndInvalidBase64AreUntrusted() async throws {
        let key = Curve25519.Signing.PrivateKey()
        let client = makeClient(
            endpoint: endpoint,
            trustedKeys: ["test-key": key.publicKey.rawRepresentation]
        )
        MarketplaceStubURLProtocol.box.install { _ in MarketplaceStubResponse(data: Data("not-json".utf8)) }
        await assertFetchThrows(.marketplaceUntrusted, client: client)

        let envelope = SignedPluginIndex(
            keyID: "test-key",
            payloadBase64: "!!!not-base64!!!",
            signatureBase64: "!!!!"
        )
        let data = try JSONEncoder().encode(envelope)
        MarketplaceStubURLProtocol.box.install { _ in MarketplaceStubResponse(data: data) }
        await assertFetchThrows(.marketplaceUntrusted, client: client)
    }

    func testFetchSignedInvalidIndexIsRejectedWithoutCache() async throws {
        let key = Curve25519.Signing.PrivateKey()
        let invalid = makeIndex(schemaVersion: 2)
        let signed = try signedEnvelopeData(key: key, index: invalid)
        MarketplaceStubURLProtocol.box.install { _ in MarketplaceStubResponse(data: signed.data) }
        let client = makeClient(
            endpoint: endpoint,
            trustedKeys: ["test-key": key.publicKey.rawRepresentation]
        )
        await assertFetchThrows(.marketplaceInvalidIndex, client: client)
        XCTAssertFalse(FileManager.default.fileExists(atPath: cacheURL.path))
    }

    func testFetchSignedIndexWithInvalidManifestIsRejected() async throws {
        let key = Curve25519.Signing.PrivateKey()
        let signed = try signedEnvelopeData(
            key: key,
            index: makeIndex(plugins: [makeManifestWith(entry: "../outside.js")])
        )
        MarketplaceStubURLProtocol.box.install { _ in MarketplaceStubResponse(data: signed.data) }
        let client = makeClient(
            endpoint: endpoint,
            trustedKeys: ["test-key": key.publicKey.rawRepresentation]
        )
        await assertFetchThrows(.marketplaceInvalidIndex, client: client)
    }

    private func makeManifestWith(entry: String) -> PluginManifest {
        PluginManifest(
            id: "example-foo",
            name: "Example Foo",
            summary: "测试插件",
            distribution: PluginDistribution(
                kind: .npm,
                package: "@example/polygate-plugin-foo",
                version: "1.2.3"
            ),
            entry: entry,
            runtimeRequirement: ">=1.5.0 <2.0.0",
            source: .marketplace
        )
    }

    func testFetchOversizedResponseIsUnavailable() async throws {
        let key = Curve25519.Signing.PrivateKey()
        let signed = try signedEnvelopeData(key: key, index: makeIndex())
        MarketplaceStubURLProtocol.box.install { _ in MarketplaceStubResponse(data: signed.data) }
        let client = makeClient(
            endpoint: endpoint,
            trustedKeys: ["test-key": key.publicKey.rawRepresentation],
            maxBytes: 32
        )
        await assertFetchThrows(.marketplaceUnavailable, client: client)
        XCTAssertFalse(FileManager.default.fileExists(atPath: cacheURL.path))
    }

    func testFetchNonHTTPSAndMissingEndpointAreRejected() async throws {
        let key = Curve25519.Signing.PrivateKey()
        let keys = ["test-key": key.publicKey.rawRepresentation]
        let httpEndpoint = try XCTUnwrap(URL(string: "http://marketplace.example/index.json"))
        let httpClient = makeClient(endpoint: httpEndpoint, trustedKeys: keys)
        await assertFetchThrows(.marketplaceUntrusted, client: httpClient)
        XCTAssertTrue(MarketplaceStubURLProtocol.box.requests.isEmpty)

        let missingClient = makeClient(endpoint: nil, trustedKeys: keys)
        await assertFetchThrows(.marketplaceUnavailable, client: missingClient)
    }

    func testFetchHTTPFailureAndNetworkErrorAreUnavailable() async throws {
        let key = Curve25519.Signing.PrivateKey()
        let client = makeClient(
            endpoint: endpoint,
            trustedKeys: ["test-key": key.publicKey.rawRepresentation]
        )
        MarketplaceStubURLProtocol.box.install { _ in MarketplaceStubResponse(statusCode: 503, data: Data()) }
        await assertFetchThrows(.marketplaceUnavailable, client: client)

        MarketplaceStubURLProtocol.box.install { _ in MarketplaceStubResponse(error: URLError(.notConnectedToInternet)) }
        await assertFetchThrows(.marketplaceUnavailable, client: client)
    }

    func testLoadCachedIndexReturnsNilForCorruptOrTamperedCache() async throws {
        let key = Curve25519.Signing.PrivateKey()
        let signed = try signedEnvelopeData(key: key, index: makeIndex())
        MarketplaceStubURLProtocol.box.install { _ in MarketplaceStubResponse(data: signed.data) }
        let client = makeClient(
            endpoint: endpoint,
            trustedKeys: ["test-key": key.publicKey.rawRepresentation]
        )
        _ = try await client.fetchIndex()

        let recordData = try Data(contentsOf: cacheURL)
        let record = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: recordData) as? [String: Any]
        )
        var tamperedRecord = record
        var envelope = try XCTUnwrap(record["envelope"] as? [String: Any])
        let changedPayload = try JSONEncoder().encode(makeIndex(plugins: [makeManifest(name: "Changed")]))
        envelope["payloadBase64"] = changedPayload.base64EncodedString()
        tamperedRecord["envelope"] = envelope
        try JSONSerialization.data(withJSONObject: tamperedRecord).write(to: cacheURL)
        let tamperedSnapshot = await client.loadCachedIndex()
        XCTAssertNil(tamperedSnapshot)

        try Data("garbage".utf8).write(to: cacheURL)
        let corruptSnapshot = await client.loadCachedIndex()
        XCTAssertNil(corruptSnapshot)
    }
}
