import Foundation
import XCTest
@testable import PolyGateAdapters
import PolyGateCore
import PolyGateDomain

final class ConfigAndRegistryTests: XCTestCase {
    private var tempDirectories: [URL] = []

    override func tearDown() {
        for url in tempDirectories {
            try? FileManager.default.removeItem(at: url)
        }
        tempDirectories.removeAll()
        super.tearDown()
    }

    private func makeTempDirectory() -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("polygate-tests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        tempDirectories.append(url)
        return url
    }

    private func permissions(of path: String) throws -> Int {
        let attributes = try FileManager.default.attributesOfItem(atPath: path)
        let number = try XCTUnwrap(attributes[.posixPermissions] as? NSNumber)
        return number.intValue & 0o777
    }

    func testDataDirectoryOverrideAndDefault() {
        let override = AppPaths.dataDirectory(environment: ["POLYGATE_DATA_DIR": "/tmp/polygate-custom"])
        XCTAssertEqual(override.path, "/tmp/polygate-custom")
        let home = URL(fileURLWithPath: "/Users/example", isDirectory: true)
        let fallback = AppPaths.dataDirectory(environment: [:], home: home)
        XCTAssertEqual(fallback.path, "/Users/example/.polygate")
    }

    func testAgentConfigApprovalModeDefaultsToManualAndRoundTrips() throws {
        let legacyJSON = Data("""
        {"id":"00000000-0000-4000-8000-000000000001","name":"Legacy","command":"/bin/true"}
        """.utf8)
        let legacy = try JSONDecoder().decode(AgentConfig.self, from: legacyJSON)
        XCTAssertEqual(legacy.approvalMode, .manual, "旧 agents.json 缺少 approvalMode 时应保持手动审批默认值")

        let malformedJSON = Data("""
        {"id":"00000000-0000-4000-8000-000000000001","name":"Malformed","command":"/bin/true","approvalMode":"bogus"}
        """.utf8)
        let malformed = try JSONDecoder().decode(AgentConfig.self, from: malformedJSON)
        XCTAssertEqual(malformed.approvalMode, .manual, "非法 approvalMode 应回退 manual，而不是让整个配置解码失败")

        let custom = AgentConfig(
            id: "00000000-0000-4000-8000-000000000001",
            name: "Custom",
            command: "/bin/true",
            approvalMode: .mode("auto")
        )
        let encoded = try JSONEncoder().encode(custom)
        let decoded = try JSONDecoder().decode(AgentConfig.self, from: encoded)
        XCTAssertEqual(decoded.approvalMode, .mode("auto"))

        for (mode, expected) in [
            (ApprovalMode.manual, "manual"),
            (ApprovalMode.agentDefault, "agent-default"),
            (ApprovalMode.mode("approve"), "mode:approve")
        ] {
            XCTAssertEqual(ApprovalMode(rawValue: mode.rawValue), mode)
            XCTAssertEqual(expected, mode.rawValue)
        }
        XCTAssertNil(ApprovalMode(rawValue: "mode:"))
        XCTAssertNil(ApprovalMode(rawValue: "bogus"))
    }

    func testConfigStoreCreatesDefaultsWithPermissionsAndTokenShape() throws {
        let root = makeTempDirectory().appendingPathComponent("data", isDirectory: true)
        let store = ConfigStore(dataDirectory: root)
        let config = try store.loadOrCreate()

        XCTAssertEqual(config.port, 7432)
        XCTAssertFalse(config.ingressToken.isEmpty)
        XCTAssertEqual(config.ingressToken.count, 43, "32 随机字节的 base64url 无填充应为 43 字符")
        XCTAssertFalse(config.ingressToken.contains("="))
        XCTAssertFalse(config.ingressToken.contains("+"))
        XCTAssertFalse(config.ingressToken.contains("/"))

        var padded = config.ingressToken
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        while padded.count % 4 != 0 { padded += "=" }
        let decoded = try XCTUnwrap(Data(base64Encoded: padded))
        XCTAssertEqual(decoded.count, 32)

        XCTAssertEqual(try permissions(of: root.path), 0o700)
        XCTAssertEqual(try permissions(of: store.configURL.path), 0o600)
    }

    func testConfigStoreDoesNotOverwriteCorruptFileAndRecoveryBacksItUp() throws {
        let root = makeTempDirectory()
        let store = ConfigStore(dataDirectory: root)
        try store.ensureDirectory()
        let corruptContent = Data("{ this is not valid json".utf8)
        try corruptContent.write(to: store.configURL)

        do {
            _ = try store.loadOrCreate()
            XCTFail("损坏的 config.json 应抛错")
        } catch let error as ConfigStoreError {
            XCTAssertTrue(error.isCorrupt)
            XCTAssertEqual(error.fileName, "config.json")
            XCTAssertTrue(error.localizedDescription.contains("config.json"))
        }
        XCTAssertEqual(try Data(contentsOf: store.configURL), corruptContent, "损坏文件不得被覆盖")

        let recovered = try store.recoverCorruptConfig()
        XCTAssertEqual(recovered.port, 7432)
        XCTAssertNotEqual(recovered.ingressToken, "")
        let contents = try FileManager.default.contentsOfDirectory(atPath: root.path)
        let backups = contents.filter { $0.hasPrefix("config.json.corrupt-") }
        XCTAssertEqual(backups.count, 1, "坏文件应改名为 config.json.corrupt-<timestamp>")
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent(backups[0])), corruptContent)
        let reloaded = try store.loadOrCreate()
        XCTAssertEqual(reloaded.port, 7432)
    }

    func testConfigStoreRejectsInvalidFieldsWithoutOverwriting() throws {
        let root = makeTempDirectory()
        let store = ConfigStore(dataDirectory: root)
        try store.ensureDirectory()

        let invalidPort = Data("{\"port\": 80, \"ingressToken\": \"token\"}".utf8)
        try invalidPort.write(to: store.configURL)
        XCTAssertThrowsError(try store.loadOrCreate()) { error in
            XCTAssertTrue((error as? ConfigStoreError)?.isCorrupt == true)
        }
        XCTAssertEqual(try Data(contentsOf: store.configURL), invalidPort)

        let emptyToken = Data("{\"port\": 7432, \"ingressToken\": \"\"}".utf8)
        try emptyToken.write(to: store.configURL)
        XCTAssertThrowsError(try store.loadOrCreate()) { error in
            XCTAssertTrue((error as? ConfigStoreError)?.isCorrupt == true)
        }
        XCTAssertEqual(try Data(contentsOf: store.configURL), emptyToken)

        XCTAssertThrowsError(try store.save(GatewayConfig(port: 99999, ingressToken: "x"))) { error in
            guard let configError = error as? ConfigStoreError,
                  case .invalidConfig(let reason) = configError else {
                return XCTFail("端口越界应返回 invalidConfig，实际：\(error)")
            }
            XCTAssertFalse(reason.isEmpty)
        }
        XCTAssertThrowsError(try store.save(GatewayConfig(port: 7432, ingressToken: "  "))) { error in
            guard let configError = error as? ConfigStoreError,
                  case .invalidConfig(let reason) = configError else {
                return XCTFail("空 token 应返回 invalidConfig，实际：\(error)")
            }
            XCTAssertFalse(reason.isEmpty)
        }
    }

    func testGatewayLimitsRoundTripDefaultsAndValidation() throws {
        let root = makeTempDirectory()
        let store = ConfigStore(dataDirectory: root)
        let initial = try store.loadOrCreate()
        XCTAssertEqual(initial.limits, .default)

        let custom = GatewayLimitSettings(
            maxConcurrent: 32,
            maxDepth: 6,
            invocationTimeoutSeconds: 900,
            permissionTimeoutSeconds: 45,
            maxPromptBytes: 128_000,
            maxOutputCharacters: 64_000
        )
        var updated = initial
        updated.limits = custom
        try store.save(updated)
        XCTAssertEqual(try store.loadOrCreate(), updated)

        // 旧版 config.json 缺少 limits 时回退默认限额。
        var legacyObject = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(contentsOf: store.configURL)) as? [String: Any]
        )
        legacyObject.removeValue(forKey: "limits")
        try JSONSerialization.data(withJSONObject: legacyObject).write(to: store.configURL)
        XCTAssertEqual(try store.loadOrCreate().limits, .default)

        // 损坏的限额字段按 corrupt 报错且不覆盖原文件。
        let invalid = Data("{\"port\":7432,\"ingressToken\":\"token\",\"limits\":{\"maxConcurrent\":0}}".utf8)
        try invalid.write(to: store.configURL)
        XCTAssertThrowsError(try store.loadOrCreate()) { error in
            XCTAssertTrue((error as? ConfigStoreError)?.isCorrupt == true)
        }
        XCTAssertEqual(try Data(contentsOf: store.configURL), invalid)

        var invalidToSave = GatewayConfig(port: 7432, ingressToken: "token")
        invalidToSave.limits.maxOutputCharacters = 999
        XCTAssertThrowsError(try store.save(invalidToSave)) { error in
            guard let configError = error as? ConfigStoreError,
                  case .invalidConfig(let reason) = configError else {
                return XCTFail("限额越界应返回 invalidConfig，实际：\(error)")
            }
            XCTAssertFalse(reason.isEmpty)
        }
    }

    func testConfigStoreSaveRoundTripsAndKeepsPermissions() throws {
        let root = makeTempDirectory()
        let store = ConfigStore(dataDirectory: root)
        _ = try store.loadOrCreate()
        let updated = GatewayConfig(port: 17432, ingressToken: "new-token-value")
        try store.save(updated)
        let loaded = try store.loadOrCreate()
        XCTAssertEqual(loaded, updated)
        XCTAssertEqual(try permissions(of: store.configURL.path), 0o600)
        // 没有遗留临时文件
        let contents = try FileManager.default.contentsOfDirectory(atPath: root.path)
        XCTAssertFalse(contents.contains { $0.hasSuffix(".tmp") })
    }

    func testAgentRegistryCreatesMissingFileAndPersistsCrud() async throws {
        let root = makeTempDirectory()
        let store = ConfigStore(dataDirectory: root)
        _ = try store.loadOrCreate()
        let registry = try JSONAgentRegistry(configStore: store)

        let initial = await registry.all()
        XCTAssertTrue(initial.isEmpty)
        XCTAssertEqual(try permissions(of: store.agentsURL.path), 0o600)

        let agent = AgentConfig(
            id: AgentConfig.newID(),
            name: "Claude ACP",
            command: "/opt/homebrew/bin/claude-agent-acp",
            arguments: ["--flag value", "second"],
            environment: ["ANTHROPIC_API_KEY": "secret"],
            enabled: true
        )
        try await registry.add(agent)

        var updated = agent
        updated.name = "Claude Renamed"
        updated.enabled = false
        try await registry.update(updated)

        // 重新打开文件验证持久化与权限
        let reloadedRegistry = try JSONAgentRegistry(configStore: store)
        let reloaded = await reloadedRegistry.find(id: agent.id)
        XCTAssertEqual(reloaded, updated)
        XCTAssertEqual(try permissions(of: store.agentsURL.path), 0o600)
        let raw = try String(contentsOf: store.agentsURL, encoding: .utf8)
        XCTAssertTrue(raw.contains("ANTHROPIC_API_KEY"))

        try await reloadedRegistry.remove(id: agent.id)
        let afterRemove = await reloadedRegistry.all()
        XCTAssertTrue(afterRemove.isEmpty)
        let registryAfterRemove = try JSONAgentRegistry(configStore: store)
        let afterRemoveReload = await registryAfterRemove.all()
        XCTAssertTrue(afterRemoveReload.isEmpty)
    }

    func testAgentRegistrySetEnabledTogglesOnlyEnabledAndPersists() async throws {
        let root = makeTempDirectory()
        let store = ConfigStore(dataDirectory: root)
        _ = try store.loadOrCreate()
        let registry = try JSONAgentRegistry(configStore: store)

        let agent = AgentConfig(
            id: AgentConfig.newID(),
            name: "Toggle Me",
            command: "/bin/true",
            arguments: ["--flag"],
            environment: ["KEY": "value"],
            enabled: true
        )
        try await registry.add(agent)

        let disabled = try await registry.setEnabled(id: agent.id, enabled: false)
        var expected = agent
        expected.enabled = false
        XCTAssertEqual(disabled, expected)
        let loaded = await registry.find(id: agent.id)
        XCTAssertEqual(loaded, expected)

        let reloadedRegistry = try JSONAgentRegistry(configStore: store)
        let reloaded = await reloadedRegistry.find(id: agent.id)
        XCTAssertEqual(reloaded, expected)

        do {
            _ = try await registry.setEnabled(id: "missing-agent", enabled: true)
            XCTFail("不存在的 Agent 应抛 notFound")
        } catch let error as AgentRegistryError {
            XCTAssertEqual(error, .notFound("missing-agent"))
        }
    }

    func testAgentRegistryRejectsDuplicatesAndEmptyFields() async throws {
        let root = makeTempDirectory()
        let store = ConfigStore(dataDirectory: root)
        _ = try store.loadOrCreate()
        let registry = try JSONAgentRegistry(configStore: store)

        let agent = AgentConfig(id: AgentConfig.newID(), name: "A", command: "/bin/true")
        try await registry.add(agent)
        do {
            try await registry.add(agent)
            XCTFail("重复 id 应被拒绝")
        } catch let error as AgentRegistryError {
            XCTAssertEqual(error, .duplicateID(agent.id))
        }
        do {
            let blank = AgentConfig(id: AgentConfig.newID(), name: "   ", command: "/bin/true")
            try await registry.add(blank)
            XCTFail("空名称应被拒绝")
        } catch let error as AgentRegistryError {
            if case .invalid = error {} else { XCTFail("应为 invalid 错误：\(error)") }
        }
        do {
            try await registry.update(AgentConfig(id: AgentConfig.newID(), name: "X", command: "/bin/true"))
            XCTFail("更新不存在的 Agent 应报错")
        } catch let error as AgentRegistryError {
            if case .notFound = error {} else { XCTFail("应为 notFound：\(error)") }
        }
    }

    func testCorruptAgentsFileIsRejectedNotOverwrittenAndCanBeRecovered() async throws {
        let root = makeTempDirectory()
        let store = ConfigStore(dataDirectory: root)
        try store.ensureDirectory()
        let corrupt = Data("{\"not\": \"an array\"}".utf8)
        try corrupt.write(to: store.agentsURL)

        XCTAssertThrowsError(try JSONAgentRegistry(configStore: store)) { error in
            guard let storeError = error as? ConfigStoreError else {
                return XCTFail("应为 ConfigStoreError：\(error)")
            }
            XCTAssertTrue(storeError.isCorrupt)
            XCTAssertEqual(storeError.fileName, "agents.json")
        }
        XCTAssertEqual(try Data(contentsOf: store.agentsURL), corrupt, "损坏的 agents.json 不得被覆盖")

        try store.recoverCorruptAgents()
        let contents = try FileManager.default.contentsOfDirectory(atPath: root.path)
        XCTAssertTrue(contents.contains { $0.hasPrefix("agents.json.corrupt-") })
        let registry = try JSONAgentRegistry(configStore: store)
        let agents = await registry.all()
        XCTAssertTrue(agents.isEmpty)
    }

    func testAgentsFileWithDuplicateOrInvalidIDsIsCorrupt() throws {
        let root = makeTempDirectory()
        let store = ConfigStore(dataDirectory: root)
        try store.ensureDirectory()
        let duplicate = """
        [
          {"id":"00000000-0000-4000-8000-000000000001","name":"A","command":"/bin/true","arguments":[],"environment":{},"enabled":true},
          {"id":"00000000-0000-4000-8000-000000000001","name":"B","command":"/bin/true","arguments":[],"environment":{},"enabled":true}
        ]
        """
        try Data(duplicate.utf8).write(to: store.agentsURL)
        XCTAssertThrowsError(try JSONAgentRegistry(configStore: store)) { error in
            XCTAssertTrue((error as? ConfigStoreError)?.isCorrupt == true)
        }

        let invalidID = """
        [
          {"id":"NOT-A-UUID","name":"A","command":"/bin/true","arguments":[],"environment":{},"enabled":true}
        ]
        """
        try Data(invalidID.utf8).write(to: store.agentsURL)
        XCTAssertThrowsError(try JSONAgentRegistry(configStore: store)) { error in
            XCTAssertTrue((error as? ConfigStoreError)?.isCorrupt == true)
        }
    }

    func testPrepareDataDirectoryMigratesLegacyOnce() throws {
        let home = makeTempDirectory()
        let legacy = home.appendingPathComponent("Library/Application Support/PolyGate", isDirectory: true)
        try FileManager.default.createDirectory(at: legacy, withIntermediateDirectories: true)
        let legacyConfig = Data("{\"port\":7432}".utf8)
        try legacyConfig.write(to: legacy.appendingPathComponent("config.json"))

        let migrated = AppPaths.prepareDataDirectory(environment: [:], home: home)
        let expected = home.appendingPathComponent(".polygate", isDirectory: true)
        XCTAssertEqual(migrated.path, expected.path)
        XCTAssertEqual(
            try Data(contentsOf: expected.appendingPathComponent("config.json")),
            legacyConfig,
            "旧目录内容应整体迁移到新目录"
        )
        XCTAssertFalse(FileManager.default.fileExists(atPath: legacy.path), "旧目录迁移后不应残留")

        let again = AppPaths.prepareDataDirectory(environment: [:], home: home)
        XCTAssertEqual(again.path, expected.path)

        let secondHome = makeTempDirectory()
        let secondLegacy = secondHome.appendingPathComponent("Library/Application Support/PolyGate", isDirectory: true)
        try FileManager.default.createDirectory(at: secondLegacy, withIntermediateDirectories: true)
        try legacyConfig.write(to: secondLegacy.appendingPathComponent("config.json"))

        let overridden = AppPaths.prepareDataDirectory(
            environment: ["POLYGATE_DATA_DIR": "/tmp/polygate-override"],
            home: secondHome
        )
        XCTAssertEqual(overridden.path, "/tmp/polygate-override")
        XCTAssertEqual(
            try Data(contentsOf: secondLegacy.appendingPathComponent("config.json")),
            legacyConfig,
            "设置覆盖目录时不应迁移或改动旧目录"
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: secondLegacy.path))
    }

    func testLoadExistingConfigurationRejectsMissingAndCorruptWithoutOverwriting() throws {
        let root = makeTempDirectory()
        let store = ConfigStore(dataDirectory: root)

        XCTAssertThrowsError(try store.loadExistingConfiguration()) { error in
            guard let storeError = error as? ConfigStoreError else {
                return XCTFail("应为 ConfigStoreError：\(error)")
            }
            XCTAssertFalse(storeError.isCorrupt)
            XCTAssertEqual(storeError.fileName, "config.json")
        }
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: store.configURL.path),
            "读取缺失配置不应创建 config.json"
        )

        let corrupt = Data("{ this is not valid json".utf8)
        try corrupt.write(to: store.configURL)
        XCTAssertThrowsError(try store.loadExistingConfiguration()) { error in
            guard let storeError = error as? ConfigStoreError else {
                return XCTFail("应为 ConfigStoreError：\(error)")
            }
            XCTAssertTrue(storeError.isCorrupt)
            XCTAssertEqual(storeError.fileName, "config.json")
        }
        XCTAssertEqual(try Data(contentsOf: store.configURL), corrupt, "损坏文件不得被覆盖")
    }

    func testAgentRegistryReloadFromDiskPicksUpExternalChangesAndRejectsInvalid() async throws {
        let root = makeTempDirectory()
        let store = ConfigStore(dataDirectory: root)
        _ = try store.loadOrCreate()

        let registry1 = try JSONAgentRegistry(configStore: store)
        let agentA = AgentConfig(id: AgentConfig.newID(), name: "Agent A", command: "/bin/true")
        try await registry1.add(agentA)

        let registry2 = try JSONAgentRegistry(configStore: store)
        let agentB = AgentConfig(id: AgentConfig.newID(), name: "Agent B", command: "/bin/true")
        try await registry2.add(agentB)

        let changed = try await registry1.reloadFromDisk()
        XCTAssertTrue(changed)
        let reloaded = await registry1.all()
        XCTAssertEqual(Set(reloaded.map(\.id)), [agentA.id, agentB.id])

        let unchanged = try await registry1.reloadFromDisk()
        XCTAssertFalse(unchanged)

        let invalid = Data("{ not valid agents".utf8)
        try invalid.write(to: store.agentsURL)
        do {
            _ = try await registry1.reloadFromDisk()
            XCTFail("非法 agents.json 应抛错")
        } catch let error as ConfigStoreError {
            XCTAssertEqual(error.fileName, "agents.json")
            XCTAssertTrue(error.isCorrupt)
        } catch {
            XCTFail("应为 ConfigStoreError：\(error)")
        }
        let retained = await registry1.all()
        XCTAssertEqual(Set(retained.map(\.id)), [agentA.id, agentB.id], "重新加载失败时应保留当前 Agent 列表")
    }

    func testConfigLastGoodIsWrittenAndRefreshedOnValidExternalChange() throws {
        let root = makeTempDirectory()
        let store = ConfigStore(dataDirectory: root)
        let initial = try XCTUnwrap(try store.loadOrCreateWithRecovery().config)
        XCTAssertEqual(try Data(contentsOf: store.configLastGoodURL), try Data(contentsOf: store.configURL))
        XCTAssertEqual(try permissions(of: store.configLastGoodURL.path), 0o600)

        let updated = GatewayConfig(port: 18432, ingressToken: "password")
        try store.save(updated)
        XCTAssertEqual(try Data(contentsOf: store.configLastGoodURL), try Data(contentsOf: store.configURL))
        XCTAssertEqual(updated.port, 18432)
        XCTAssertNotEqual(initial.ingressToken, updated.ingressToken)

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let external = GatewayConfig(port: 19432, ingressToken: "external-token-value")
        let externalData = try encoder.encode(external)
        try externalData.write(to: store.configURL)
        XCTAssertEqual(try store.loadExistingConfiguration(), external)
        store.refreshLastGoodSnapshot()
        XCTAssertEqual(try Data(contentsOf: store.configLastGoodURL), externalData)
    }

    func testConfigRecoversCorruptFileFromLastGoodWithBackupAndNotice() throws {
        let root = makeTempDirectory()
        let store = ConfigStore(dataDirectory: root)
        let original = try XCTUnwrap(try store.loadOrCreateWithRecovery().config)
        let lastGoodData = try Data(contentsOf: store.configLastGoodURL)
        let corruptContent = Data("{ broken config".utf8)
        try corruptContent.write(to: store.configURL)

        let recovered = try store.loadOrCreateWithRecovery()
        XCTAssertEqual(recovered.config, original)
        XCTAssertEqual(recovered.notice?.file, .config)
        let backupName = try XCTUnwrap(recovered.notice?.backupFileName)
        XCTAssertTrue(backupName.hasPrefix("config.json.corrupt-"))
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent(backupName)), corruptContent)
        XCTAssertEqual(try Data(contentsOf: store.configURL), lastGoodData)
        XCTAssertEqual(try Data(contentsOf: store.configLastGoodURL), lastGoodData)
        XCTAssertEqual(try permissions(of: store.configURL.path), 0o600)
    }

    func testConfigCorruptWithoutValidLastGoodKeepsFileAndRecoveryWritesSnapshot() throws {
        let root = makeTempDirectory()
        let store = ConfigStore(dataDirectory: root)
        try store.ensureDirectory()
        let corruptContent = Data("{ broken config".utf8)
        try corruptContent.write(to: store.configURL)

        XCTAssertThrowsError(try store.loadOrCreateWithRecovery()) { error in
            guard let storeError = error as? ConfigStoreError else {
                return XCTFail("应为 ConfigStoreError：\(error)")
            }
            XCTAssertTrue(storeError.isCorrupt)
        }
        XCTAssertEqual(try Data(contentsOf: store.configURL), corruptContent)

        try Data("{ broken last good".utf8).write(to: store.configLastGoodURL)
        XCTAssertThrowsError(try store.loadOrCreateWithRecovery()) { error in
            XCTAssertTrue((error as? ConfigStoreError)?.isCorrupt == true)
        }
        XCTAssertEqual(try Data(contentsOf: store.configURL), corruptContent)
        XCTAssertEqual(try Data(contentsOf: store.configLastGoodURL), Data("{ broken last good".utf8))

        let defaults = try store.recoverCorruptConfig()
        let saved = try JSONDecoder().decode(GatewayConfig.self, from: Data(contentsOf: store.configLastGoodURL))
        XCTAssertEqual(saved, defaults)
        XCTAssertEqual(try Data(contentsOf: store.configLastGoodURL), try Data(contentsOf: store.configURL))
    }

    func testConfigIOErrorDoesNotFallBackToLastGood() throws {
        let referenceRoot = makeTempDirectory()
        let referenceStore = ConfigStore(dataDirectory: referenceRoot)
        _ = try referenceStore.loadOrCreateWithRecovery()
        let validData = try Data(contentsOf: referenceStore.configURL)

        let root = makeTempDirectory()
        let store = ConfigStore(dataDirectory: root)
        try store.ensureDirectory()
        try validData.write(to: store.configLastGoodURL)
        try FileManager.default.createDirectory(at: store.configURL, withIntermediateDirectories: true)

        XCTAssertThrowsError(try store.loadOrCreateWithRecovery()) { error in
            guard let storeError = error as? ConfigStoreError,
                  case .io(let file, _) = storeError else {
                return XCTFail("目录占位应产生 io 错误且不回退：\(error)")
            }
            XCTAssertEqual(file, "config.json")
        }
        XCTAssertEqual(try Data(contentsOf: store.configLastGoodURL), validData)
        var isDirectory: ObjCBool = false
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: store.configURL.path, isDirectory: &isDirectory)
                && isDirectory.boolValue,
            "I/O 错误不得覆盖原路径"
        )
    }

    func testAgentLastGoodTracksPersistenceAndRecoveryPolicy() async throws {
        let root = makeTempDirectory()
        let store = ConfigStore(dataDirectory: root)
        _ = try store.loadOrCreate()
        let registry = try JSONAgentRegistry(configStore: store)
        XCTAssertEqual(try Data(contentsOf: store.agentsLastGoodURL), Data("[]".utf8))

        let agent = AgentConfig(id: AgentConfig.newID(), name: "A", command: "/bin/true")
        try await registry.add(agent)
        XCTAssertEqual(try Data(contentsOf: store.agentsLastGoodURL), try Data(contentsOf: store.agentsURL))
        XCTAssertEqual(try permissions(of: store.agentsLastGoodURL.path), 0o600)

        let agentData = try Data(contentsOf: store.agentsURL)
        try await registry.remove(id: agent.id)
        XCTAssertEqual(try Data(contentsOf: store.agentsLastGoodURL), try Data(contentsOf: store.agentsURL))
        let decodedAfterRemove = try JSONDecoder().decode([AgentConfig].self, from: Data(contentsOf: store.agentsLastGoodURL))
        XCTAssertTrue(decodedAfterRemove.isEmpty)

        try agentData.write(to: store.agentsURL)
        let changed = try await registry.reloadFromDisk()
        XCTAssertTrue(changed)
        XCTAssertEqual(try Data(contentsOf: store.agentsLastGoodURL), agentData)

        let corrupt = Data("{\"not\": \"an array\"}".utf8)
        try corrupt.write(to: store.agentsURL)
        do {
            _ = try JSONAgentRegistry(configStore: store, recoveryPolicy: .strict)
            XCTFail("strict 模式应拒绝损坏文件")
        } catch let error as ConfigStoreError {
            XCTAssertTrue(error.isCorrupt)
        }
        XCTAssertEqual(try Data(contentsOf: store.agentsURL), corrupt)

        let recovered = try JSONAgentRegistry(configStore: store, recoveryPolicy: .recoverLastGood)
        let notice = await recovered.consumeStartupRecoveryNotice()
        XCTAssertEqual(notice?.file, .agents)
        let backupName = try XCTUnwrap(notice?.backupFileName)
        XCTAssertTrue(backupName.hasPrefix("agents.json.corrupt-"))
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent(backupName)), corrupt)
        XCTAssertEqual(try Data(contentsOf: store.agentsURL), agentData)
        let recoveredAgents = await recovered.all()
        XCTAssertEqual(recoveredAgents, [agent])
        let consumedAgain = await recovered.consumeStartupRecoveryNotice()
        XCTAssertNil(consumedAgain)
    }

    /// 主文件缺失时优先恢复有效 last-good，不轮换 token 或覆盖快照。
    func testMissingConfigRestoresValidLastGood() throws {
        let root = makeTempDirectory()
        let store = ConfigStore(dataDirectory: root)
        let original = try store.loadOrCreateWithRecovery().config
        let snapshot = try Data(contentsOf: store.configLastGoodURL)
        try FileManager.default.removeItem(at: store.configURL)

        let recovered = try store.loadOrCreateWithRecovery()

        XCTAssertNil(recovered.notice)
        XCTAssertEqual(recovered.config, original)
        XCTAssertEqual(try Data(contentsOf: store.configURL), snapshot)
        XCTAssertEqual(try Data(contentsOf: store.configLastGoodURL), snapshot)
    }

    /// 主文件缺失且 last-good 损坏时失败关闭，不覆盖或清理原有 last-good。
    func testMissingConfigWithCorruptLastGoodFailsClosed() throws {
        let root = makeTempDirectory()
        let store = ConfigStore(dataDirectory: root)
        let broken = Data("{ broken last good".utf8)
        try store.ensureDirectory()
        try broken.write(to: store.configLastGoodURL)

        XCTAssertThrowsError(try store.loadOrCreateWithRecovery()) { error in
            XCTAssertTrue((error as? ConfigStoreError)?.isCorrupt == true)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.configURL.path))
        XCTAssertEqual(try Data(contentsOf: store.configLastGoodURL), broken)
    }

    /// `agents.json` 缺失时优先恢复有效 last-good，不丢失 Agent 定义。
    func testMissingAgentsRestoresValidLastGood() async throws {
        let root = makeTempDirectory()
        let store = ConfigStore(dataDirectory: root)
        _ = try store.loadOrCreate()
        let registry = try JSONAgentRegistry(configStore: store)
        let agent = AgentConfig(id: AgentConfig.newID(), name: "A", command: "/bin/true")
        try await registry.add(agent)
        let snapshot = try Data(contentsOf: store.agentsURL)
        try FileManager.default.removeItem(at: store.agentsURL)

        let reloaded = try JSONAgentRegistry(configStore: store, recoveryPolicy: .recoverLastGood)

        XCTAssertEqual(try Data(contentsOf: store.agentsURL), snapshot)
        let restoredAgents = await reloaded.all()
        XCTAssertEqual(restoredAgents, [agent])
        let notice = await reloaded.consumeStartupRecoveryNotice()
        XCTAssertNil(notice)
    }

    func testCorruptAgentLastGoodDoesNotOverwriteFile() throws {
        let root = makeTempDirectory()
        let store = ConfigStore(dataDirectory: root)
        _ = try store.loadOrCreate()
        let registry = try JSONAgentRegistry(configStore: store)
        let corrupt = Data("{ broken agents".utf8)
        try corrupt.write(to: store.agentsURL)
        try Data("{ broken snapshot".utf8).write(to: store.agentsLastGoodURL)

        XCTAssertThrowsError(try JSONAgentRegistry(configStore: store, recoveryPolicy: .recoverLastGood)) { error in
            XCTAssertTrue((error as? ConfigStoreError)?.isCorrupt == true)
        }
        XCTAssertEqual(try Data(contentsOf: store.agentsURL), corrupt)
        _ = registry
    }

}
