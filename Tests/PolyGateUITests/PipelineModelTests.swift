import XCTest
@testable import PolyGateCore
@testable import PolyGateUI
import PolyGateDomain

@MainActor
final class PipelineModelTests: XCTestCase {
    // MARK: - 空态

    func testEmptyStateHasNoRowsAndCannotClear() async {
        let harness = await makeUIHarness()
        let model = harness.model
        XCTAssertTrue(model.rows.isEmpty)
        XCTAssertFalse(model.clearFinishedEnabled)
        XCTAssertEqual(model.activeInvocationCount, 0)
        XCTAssertNil(model.selectedSnapshot)
        XCTAssertFalse(model.isGatewayRunning)
        XCTAssertEqual(model.displayPort, 7432)
        XCTAssertTrue(model.mcpURLString.hasSuffix(":7432/mcp"))
        await model.shutdown()
    }

    // MARK: - 运行 → 完成 → 清除

    func testRunningThenCompletedThenClearedReturnsToEmptyState() async {
        let harness = await makeUIHarness(textFlushInterval: .milliseconds(30))
        let model = harness.model
        let id = "inv-1"

        model.ingest(event(1, .invocationUpdated(testSnapshot(id: id, state: .starting))))
        XCTAssertEqual(model.rows.map(\.id), [id])
        XCTAssertEqual(model.activeInvocationCount, 1)
        XCTAssertEqual(model.rows.first?.snapshot.state, .starting)

        model.ingest(event(2, .invocationUpdated(testSnapshot(id: id, state: .prompting))))
        XCTAssertEqual(model.rows.first?.snapshot.state, .prompting)

        model.ingest(event(3, .textDelta(invocationID: id, text: "echo: ")))
        model.ingest(event(4, .textDelta(invocationID: id, text: "ping")))
        // 文本增量先缓冲，不立即发布
        XCTAssertEqual(model.snapshots[id]?.output, "")

        try? await waitUntil { model.snapshots[id]?.output == "echo: ping" }
        XCTAssertEqual(model.snapshots[id]?.output, "echo: ping")
        XCTAssertEqual(model.rows.first?.snapshot.output, "echo: ping")

        let completed = testSnapshot(id: id, state: .completed, output: "echo: ping", stopReason: "end_turn")
        model.ingest(event(5, .invocationUpdated(completed)))
        // 终态立即刷新
        XCTAssertEqual(model.snapshots[id]?.state, .completed)
        XCTAssertEqual(model.activeInvocationCount, 0)
        XCTAssertEqual(model.clearFinishedEnabled, true)

        model.ingest(event(6, .cleared(invocationIDs: [id])))
        XCTAssertTrue(model.rows.isEmpty)
        XCTAssertNil(model.snapshots[id])
        XCTAssertFalse(model.clearFinishedEnabled)
        XCTAssertNil(model.selectedInvocationID)
        await model.shutdown()
    }

    // MARK: - 嵌套行排序

    func testNestedRowOrderingPlacesActiveRootsThenTerminalRoots() async {
        let harness = await makeUIHarness()
        let model = harness.model

        // 先完成的根 D（终态）
        model.ingest(event(1, .invocationUpdated(testSnapshot(id: "root-d", state: .completed, output: "d"))))
        // 活动根 A 及其后代：B → E，C
        model.ingest(event(2, .invocationUpdated(testSnapshot(id: "root-a", targetAgentID: "a", path: ["a"], state: .prompting))))
        model.ingest(event(3, .invocationUpdated(testSnapshot(id: "child-b", rootID: "root-a", parentID: "root-a", callerAgentID: "a", targetAgentID: "b", path: ["a", "b"], state: .prompting))))
        model.ingest(event(4, .invocationUpdated(testSnapshot(id: "grandchild-e", rootID: "root-a", parentID: "child-b", callerAgentID: "b", targetAgentID: "e", path: ["a", "b", "e"], state: .completed))))
        model.ingest(event(5, .invocationUpdated(testSnapshot(id: "child-c", rootID: "root-a", parentID: "root-a", callerAgentID: "a", targetAgentID: "c", path: ["a", "c"], state: .completed))))

        XCTAssertEqual(model.rows.map(\.id), ["root-a", "child-b", "grandchild-e", "child-c", "root-d"])
        XCTAssertEqual(model.rows.map(\.depth), [0, 1, 2, 1, 0])
        XCTAssertEqual(model.rows.last?.snapshot.state, .completed)
        XCTAssertEqual(model.activeInvocationCount, 2)

        // D 是可清除的终态根；A 有活动后代，不可清除
        XCTAssertEqual(PipelineProjection().snapshots.count, 0)
        XCTAssertTrue(model.clearFinishedEnabled)

        // 清掉 D 后 A 树仍在
        model.ingest(event(6, .cleared(invocationIDs: ["root-d"])))
        XCTAssertEqual(model.rows.map(\.id), ["root-a", "child-b", "grandchild-e", "child-c"])
        XCTAssertFalse(model.clearFinishedEnabled)
        await model.shutdown()
    }

    func testStoreRemovableRootsIgnoreActiveRootsWithTerminalChildren() async {
        var store = PipelineProjection()
        store.apply(event(1, .invocationUpdated(testSnapshot(id: "root-a", targetAgentID: "a", path: ["a"], state: .prompting))))
        store.apply(event(2, .invocationUpdated(testSnapshot(id: "child-b", rootID: "root-a", parentID: "root-a", callerAgentID: "a", targetAgentID: "b", path: ["a", "b"], state: .completed))))
        XCTAssertFalse(store.clearFinishedEnabled)
        XCTAssertTrue(store.removableRootIDs.isEmpty)
        XCTAssertEqual(store.rows.map(\.id), ["root-a", "child-b"])
        // 活动根下的终态子调用保留显示
        XCTAssertEqual(store.rows.last?.snapshot.state, .completed)

        store.apply(event(3, .invocationUpdated(testSnapshot(id: "root-a", targetAgentID: "a", path: ["a"], state: .completed, output: "done"))))
        XCTAssertTrue(store.clearFinishedEnabled)
        XCTAssertEqual(store.removableRootIDs, ["root-a"])
    }

    func testOrphanTerminalChildWithoutParentSnapshotCountsAsRemovableRoot() {
        var store = PipelineProjection()
        store.apply(event(1, .invocationUpdated(
            testSnapshot(
                id: "orphan",
                rootID: "missing-root",
                parentID: "missing-root",
                path: ["a", "b"],
                state: .completed,
                output: "orphan done"
            )
        )))
        XCTAssertEqual(store.rows.map(\.id), ["orphan"])
        XCTAssertTrue(store.clearFinishedEnabled)
        XCTAssertEqual(store.removableRootIDs, ["orphan"])
    }

    // MARK: - 权限出现 / 消失

    func testPermissionsAppearInOrderAndDisappearOnResolveOrTerminal() async {
        let harness = await makeUIHarness()
        let model = harness.model
        let snapshot = testSnapshot(id: "inv-p", state: .prompting)
        model.ingest(event(1, .invocationUpdated(snapshot)))
        model.ingest(event(2, .invocationUpdated(testSnapshot(id: "inv-p", state: .waitingForPermission))))

        let p1 = PermissionRequest(
            id: "perm-1",
            invocationID: "inv-p",
            toolCallTitle: "读取文件",
            options: [PermissionOption(optionId: "allow-once", name: "Allow once")]
        )
        let p2 = PermissionRequest(
            id: "perm-2",
            invocationID: "inv-p",
            toolCallTitle: "写入文件",
            options: [PermissionOption(optionId: "allow-once", name: "Allow once")]
        )
        model.ingest(event(3, .permissionRequested(p1)))
        model.ingest(event(4, .permissionRequested(p2)))
        XCTAssertEqual(model.pendingPermissions.map(\.id), ["perm-1", "perm-2"])
        XCTAssertEqual(model.permissions(for: "inv-p").map(\.id), ["perm-1", "perm-2"])

        model.ingest(event(5, .permissionResolved(permissionID: "perm-1", invocationID: "inv-p", resolution: .selected("allow-once"))))
        XCTAssertEqual(model.pendingPermissions.map(\.id), ["perm-2"])
        let permissionItem = SessionItem(
            id: "perm-item-1",
            invocationID: "inv-p",
            kind: .permission,
            text: "读取文件",
            permissionID: "perm-1"
        )
        model.ingest(event(6, .sessionItem(permissionItem)))
        model.ingest(event(7, .permissionResolved(permissionID: "perm-1", invocationID: "inv-p", resolution: .selected("allow-once"))))
        XCTAssertEqual(
            model.sessionItems(for: "inv-p").first { $0.id == "perm-item-1" }?.permissionResolution,
            .selected("allow-once"),
            "权限解析应立即写回会话条目，避免等待 sessionItem 更新期间闪现错误状态"
        )

        // 调用进入终态后，剩余权限区必须消失
        model.ingest(event(8, .invocationUpdated(testSnapshot(id: "inv-p", state: .cancelled, error: GatewayError(code: .cancelled, message: "调用已取消")))))
        XCTAssertTrue(model.pendingPermissions.isEmpty)
        XCTAssertTrue(model.permissions(for: "inv-p").isEmpty)
        await model.shutdown()
    }

    // MARK: - 20 Hz 合并与终态不丢

    func testTextUpdatesAreCoalescedAtAbout20HzAndFlushCountIsBounded() async {
        // 使用更宽合并窗口避免 CI 负载下 immediate 断言竞态；语义仍是合并为一次 flush。
        let harness = await makeUIHarness(textFlushInterval: .milliseconds(300))
        let model = harness.model
        let id = "inv-stream"
        model.ingest(event(1, .invocationUpdated(testSnapshot(id: id, state: .prompting))))

        // 连续 10 个增量在同一个窗口内应只合并发布一次
        for index in 0..<10 {
            model.ingest(event(2 + index, .textDelta(invocationID: id, text: "a")))
        }
        // 合并窗口内视图看到的输出仍为空
        XCTAssertEqual(model.snapshots[id]?.output, "")

        try? await waitUntil(timeout: .milliseconds(1200)) { model.snapshots[id]?.output == "aaaaaaaaaa" }
        XCTAssertEqual(model.snapshots[id]?.output, "aaaaaaaaaa")
        let flushCountAfterFirstBatch = model.textFlushCount
        XCTAssertEqual(flushCountAfterFirstBatch, 1, "同一合并窗口内的连续文本应合并为一次发布")

        for index in 0..<5 {
            model.ingest(event(20 + index, .textDelta(invocationID: id, text: "b")))
        }
        try? await waitUntil(timeout: .milliseconds(1500)) { model.snapshots[id]?.output == "aaaaaaaaaabbbbb" }
        XCTAssertEqual(model.textFlushCount, 2)
        await model.shutdown()
    }

    func testTerminalStateNeverLosesPendingTextAndFlushesImmediately() async {
        let harness = await makeUIHarness(textFlushInterval: .seconds(60))
        let model = harness.model
        let id = "inv-terminal"
        model.ingest(event(1, .invocationUpdated(testSnapshot(id: id, state: .prompting))))

        let repeated = String(repeating: "x", count: 1000)
        model.ingest(event(2, .textDelta(invocationID: id, text: repeated)))
        // 尚未到合并窗口：输出还是空
        XCTAssertEqual(model.snapshots[id]?.output, "")

        let finalSnapshot = testSnapshot(id: id, state: .completed, output: repeated, stopReason: "end_turn")
        model.ingest(event(3, .invocationUpdated(finalSnapshot)))
        // 终态立即刷新，不丢输出
        XCTAssertEqual(model.snapshots[id]?.state, .completed)
        XCTAssertEqual(model.snapshots[id]?.output, repeated)
        XCTAssertEqual(model.snapshots[id]?.output.count, 1000)
        await model.shutdown()
    }

    func testFlushTruncatesAt32000CharactersWithMarker() async {
        let harness = await makeUIHarness(textFlushInterval: .milliseconds(20))
        let model = harness.model
        let id = "inv-big"
        model.ingest(event(1, .invocationUpdated(testSnapshot(id: id, state: .prompting))))
        let chunk = String(repeating: "y", count: 20_000)
        model.ingest(event(2, .textDelta(invocationID: id, text: chunk)))
        model.ingest(event(3, .textDelta(invocationID: id, text: chunk)))
        try? await waitUntil(timeout: .seconds(2)) { (model.snapshots[id]?.output.count ?? 0) > 32_000 }
        let output = model.snapshots[id]?.output ?? ""
        XCTAssertTrue(output.hasPrefix(String(repeating: "y", count: 32_000)))
        XCTAssertTrue(output.hasSuffix("\n\n[PolyGate truncated output at 32000 characters]"))
        await model.shutdown()
    }

    // MARK: - 网关状态、配置与端口

    func testGatewayStatusEventsUpdatePillAndDerivedValues() async {
        let harness = await makeUIHarness()
        let model = harness.model
        model.ingest(event(1, .gatewayStatus(.running(port: 7432))))
        XCTAssertEqual(model.gatewayStatus, .running(port: 7432))
        XCTAssertTrue(model.isGatewayRunning)
        XCTAssertEqual(model.gatewayPillText, PGI18n.t("运行中 · 127.0.0.1:7432"))
        XCTAssertEqual(model.displayPort, 7432)
        XCTAssertEqual(model.gatewayToggleTitle, PGI18n.t("stop_gateway"))

        model.ingest(event(2, .gatewayStatus(.failed(message: "网关启动失败：x"))))
        XCTAssertEqual(model.gatewayFailureReason, "网关启动失败：x")
        XCTAssertFalse(model.isGatewayRunning)
        XCTAssertEqual(model.gatewayToggleTitle, PGI18n.t("start_gateway"))

        model.ingest(event(3, .gatewayStatus(.stopped)))
        XCTAssertEqual(model.gatewayPillText, PGI18n.t("gateway_stopped"))
        await model.shutdown()
    }

    func testSaveAndStartWritesConfigThenStartsGateway() async {
        let harness = await makeUIHarness(config: GatewayConfig(port: 7432, ingressToken: "token-abc"))
        let model = harness.model
        model.portDraft = "17432"
        await model.saveAndStart()

        XCTAssertEqual(harness.configProvider.saves(), 1)
        XCTAssertEqual(harness.configProvider.saved().port, 17432)
        XCTAssertEqual(harness.configProvider.saved().ingressToken, "token-abc")
        XCTAssertEqual(model.config?.port, 17432)
        XCTAssertEqual(model.gatewayStatus, .running(port: 17432))
        XCTAssertEqual(model.displayPort, 17432)
        XCTAssertEqual(model.mcpURLString, "http://127.0.0.1:17432/mcp")
        XCTAssertEqual(
            model.mcpConfigJSON,
            "{\"mcpServers\":{\"polygate\":{\"type\":\"http\",\"url\":\"http://127.0.0.1:17432/mcp\",\"headers\":{\"Authorization\":\"Bearer token-abc\"}}}}"
        )
        let startCalls = await harness.gateway.startCalls
        XCTAssertEqual(startCalls, [17432])
        await model.shutdown()
    }

    func testPortInUseShowsPersistentBannerUntilResolved() async {
        let harness = await makeUIHarness(config: GatewayConfig(port: 7432, ingressToken: "token-abc"))
        let model = harness.model
        await harness.gateway.setPortInUse([17432])

        model.portDraft = "17432"
        await model.saveAndStart()
        // 配置仍写入成功
        XCTAssertEqual(harness.configProvider.saved().port, 17432)
        XCTAssertEqual(model.portInUseMessage, "端口 17432 已被占用")
        XCTAssertEqual(model.gatewayStatus, .failed(message: "端口 17432 已被占用"))
        XCTAssertNil(model.errorBanner, "端口占用走持久横幅，不是可关闭的错误横幅")
        XCTAssertFalse(model.isGatewayRunning)

        // 改端口后成功启动，横幅消失
        model.portDraft = "17433"
        await model.saveAndStart()
        XCTAssertNil(model.portInUseMessage)
        XCTAssertEqual(model.gatewayStatus, .running(port: 17433))
        XCTAssertEqual(model.displayPort, 17433)
        await model.shutdown()
    }

    func testInvalidPortDoesNotWriteOrStart() async {
        let harness = await makeUIHarness()
        let model = harness.model
        model.portDraft = "80"
        await model.saveAndStart()
        XCTAssertEqual(harness.configProvider.saves(), 0)
        XCTAssertNotNil(model.errorBanner)
        XCTAssertFalse(model.isGatewayRunning)

        model.portDraft = "abc"
        await model.saveAndStart()
        XCTAssertEqual(harness.configProvider.saves(), 0)
        let startCalls = await harness.gateway.startCalls
        XCTAssertTrue(startCalls.isEmpty)
        await model.shutdown()
    }

    // MARK: - 可调限额

    func testSaveGatewayLimitsWritesConfigAndApplies() async {
        let harness = await makeUIHarness()
        let model = harness.model
        var applyCount = 0
        var appliedConfig: GatewayConfig?
        model.limitsApplyHandler = {
            applyCount += 1
            appliedConfig = model.config
            return nil
        }
        model.limitsDraft.maxConcurrent = "24"
        model.limitsDraft.maxDepth = "8"
        model.limitsDraft.invocationTimeout = "900"
        model.limitsDraft.permissionTimeout = "45"
        model.limitsDraft.maxPromptBytes = "128000"
        model.limitsDraft.maxOutputCharacters = "64000"

        await model.saveGatewayLimits()

        let expected = GatewayLimitSettings(
            maxConcurrent: 24,
            maxDepth: 8,
            invocationTimeoutSeconds: 900,
            permissionTimeoutSeconds: 45,
            maxPromptBytes: 128_000,
            maxOutputCharacters: 64_000
        )
        XCTAssertEqual(harness.configProvider.saves(), 1)
        XCTAssertEqual(harness.configProvider.saved().limits, expected)
        XCTAssertEqual(appliedConfig?.limits, expected)
        XCTAssertEqual(applyCount, 1)
        XCTAssertEqual(model.config?.limits, expected)
        XCTAssertNil(model.errorBanner)
        XCTAssertFalse(model.isApplyingLimits)
        await model.shutdown()
    }

    func testSaveGatewayLimitsReportsApplyFailureAfterSaving() async {
        let harness = await makeUIHarness()
        let model = harness.model
        model.limitsApplyHandler = { "restart failed" }
        model.limitsDraft.maxConcurrent = "32"

        await model.saveGatewayLimits()

        XCTAssertEqual(harness.configProvider.saves(), 1)
        XCTAssertEqual(harness.configProvider.saved().limits.maxConcurrent, 32)
        XCTAssertEqual(
            model.errorBanner,
            PGI18n.source("gateway_limits_saved_but_apply_failed") + "restart failed"
        )
        XCTAssertFalse(model.isApplyingLimits)
        await model.shutdown()
    }

    func testSaveGatewayLimitsPortInUseKeepsBannerAndSkipsToast() async {
        let harness = await makeUIHarness()
        let model = harness.model
        await harness.gateway.setPortInUse([7432])
        model.errorBanner = "existing"
        model.limitsApplyHandler = {
            await model.startGateway()
            return nil
        }
        model.limitsDraft.maxConcurrent = "32"

        await model.saveGatewayLimits()

        XCTAssertEqual(harness.configProvider.saves(), 1)
        XCTAssertEqual(harness.configProvider.saved().limits.maxConcurrent, 32)
        XCTAssertNotNil(model.gatewayFailureReason)
        XCTAssertEqual(model.errorBanner, "existing")
        XCTAssertNil(model.toast)
        XCTAssertFalse(model.isApplyingLimits)
        await model.shutdown()
    }

    func testSaveGatewayLimitsRejectsInvalidInputAndActiveCalls() async {
        let harness = await makeUIHarness()
        let model = harness.model
        var applyCount = 0
        model.limitsApplyHandler = {
            applyCount += 1
            return nil
        }

        model.limitsDraft.maxConcurrent = "0"
        await model.saveGatewayLimits()
        XCTAssertEqual(harness.configProvider.saves(), 0)
        XCTAssertEqual(applyCount, 0)
        XCTAssertEqual(model.errorBanner, "gateway_limits_out_of_range")

        model.errorBanner = nil
        model.limitsDraft.maxConcurrent = "abc"
        await model.saveGatewayLimits()
        XCTAssertEqual(harness.configProvider.saves(), 0)
        XCTAssertEqual(applyCount, 0)
        XCTAssertEqual(
            model.errorBanner,
            GatewayLimitsDraftError.notAnInteger(field: .maxConcurrent).errorDescription
        )

        model.errorBanner = nil
        model.limitsDraft = GatewayLimitsDraft(settings: .default)
        model.ingest(event(1, .invocationUpdated(testSnapshot(id: "active-limits", state: .prompting))))
        XCTAssertEqual(model.activeInvocationCount, 1)
        await model.saveGatewayLimits()
        XCTAssertEqual(harness.configProvider.saves(), 0)
        XCTAssertEqual(applyCount, 0)
        XCTAssertEqual(model.errorBanner, "gateway_limits_active_calls_block")
        await model.shutdown()
    }

    func testStopThenEditPortThenSaveAndStart() async {
        let harness = await makeUIHarness()
        let model = harness.model
        await model.startGateway()
        XCTAssertTrue(model.isGatewayRunning)

        await model.stopGateway()
        XCTAssertEqual(model.gatewayStatus, .stopped)
        XCTAssertEqual(harness.configProvider.saves(), 0, "停止不应写配置")

        model.portDraft = "18080"
        await model.saveAndStart()
        XCTAssertEqual(harness.configProvider.saved().port, 18080)
        XCTAssertEqual(model.gatewayStatus, .running(port: 18080))
        await model.shutdown()
    }

    // MARK: - Agent 编辑锁

    func testAgentCannotBeEditedOrDeletedWhileActive() async throws {
        let agent = AgentConfig(
            id: AgentConfig.newID(),
            name: "Agent A",
            command: "/usr/bin/true",
            arguments: ["--flag"],
            environment: ["FOO": "bar"],
            enabled: true
        )
        let harness = await makeUIHarness(agents: [agent])
        let model = harness.model
        XCTAssertEqual(model.agents.map(\.id), [agent.id])
        XCTAssertFalse(model.hasActiveInvocation(agentID: agent.id))

        // 产生一个针对该 Agent 的活动调用
        model.ingest(event(1, .invocationUpdated(testSnapshot(
            id: "inv-live",
            targetAgentID: agent.id,
            path: [agent.id],
            state: .prompting
        ))))
        XCTAssertTrue(model.hasActiveInvocation(agentID: agent.id))

        var changedCommand = agent
        changedCommand.command = "/usr/bin/false"
        do {
            try await model.updateAgent(changedCommand)
            XCTFail("活动调用期间不允许修改命令")
        } catch let error as AgentEditError {
            XCTAssertEqual(error, .activeInvocation)
        }
        // 原配置未被改写
        let storedAfterFailedEdit = await harness.registry.find(id: agent.id)
        XCTAssertEqual(storedAfterFailedEdit?.command, "/usr/bin/true")

        do {
            try await model.deleteAgent(id: agent.id)
            XCTFail("活动调用期间不允许删除")
        } catch let error as AgentEditError {
            XCTAssertEqual(error, .activeInvocation)
        }
        let stillThere = await harness.registry.find(id: agent.id)
        XCTAssertNotNil(stillThere)

        // 启用开关可随时修改（仅影响新调用）
        var toggled = agent
        toggled.enabled = false
        try await model.updateAgent(toggled)
        XCTAssertEqual(model.agents.first?.enabled, false)

        // 调用结束后恢复可编辑/删除
        model.ingest(event(2, .invocationUpdated(testSnapshot(
            id: "inv-live",
            targetAgentID: agent.id,
            path: [agent.id],
            state: .completed
        ))))
        XCTAssertFalse(model.hasActiveInvocation(agentID: agent.id))
        var renamed = agent
        renamed.name = "Agent A2"
        renamed.command = "/usr/bin/false"
        renamed.arguments = ["--other"]
        try await model.updateAgent(renamed)
        XCTAssertEqual(model.agents.first?.name, "Agent A2")
        XCTAssertEqual(model.agents.first?.command, "/usr/bin/false")
        try await model.deleteAgent(id: agent.id)
        XCTAssertTrue(model.agents.isEmpty)
        await model.shutdown()
    }

    func testAgentValidationErrorsAreSurfaced() async {
        let harness = await makeUIHarness()
        let model = harness.model
        do {
            _ = try await model.addAgent(name: "  ", command: "/bin/true", arguments: [], enabled: true)
            XCTFail("空名称应失败")
        } catch let error as AgentEditError {
            XCTAssertEqual(error, .invalid(PGI18n.t("name_is_required")))
        } catch {
            XCTFail("意外错误：\(error)")
        }
        do {
            _ = try await model.addAgent(name: "Ok", command: " ", arguments: [], enabled: true)
            XCTFail("空命令应失败")
        } catch let error as AgentEditError {
            XCTAssertEqual(error, .invalid(PGI18n.t("command_is_required")))
        } catch {
            XCTFail("意外错误：\(error)")
        }
        let created = try? await model.addAgent(name: " Ok ", command: " /bin/true ", arguments: ["a b", "c"], enabled: true)
        XCTAssertEqual(created?.name, "Ok")
        XCTAssertEqual(created?.command, "/bin/true")
        XCTAssertEqual(created?.arguments, ["a b", "c"])
        XCTAssertEqual(created?.environment, [:])
        await model.shutdown()
    }

    // MARK: - 子代理记录与会话消息

    func testSubagentProjectionUpsertOrderAndClearRevisions() {
        var store = PipelineProjection()
        let rec1 = SubagentSessionRecord(
            id: "child-1",
            invocationID: "inv-1",
            parentSessionID: "root",
            title: "First",
            capabilities: SubagentCapabilities(canCancel: true),
            state: .running
        )
        let rec1Updated = SubagentSessionRecord(
            id: "child-1",
            invocationID: "inv-1",
            parentSessionID: "root",
            title: "First updated",
            capabilities: SubagentCapabilities(canCancel: true),
            state: .idle(stopReason: "end_turn", error: nil)
        )
        let rec2 = SubagentSessionRecord(
            id: "child-2",
            invocationID: "inv-1",
            parentSessionID: "root",
            title: "Second",
            state: .requiresAction
        )

        store.apply(event(1, .subagentUpdated(invocationID: "inv-1", subagent: rec1)))
        XCTAssertEqual(store.revisions.subagents, 1)
        XCTAssertEqual(store.subagents["inv-1"]?.map(\.id), ["child-1"])

        store.apply(event(2, .subagentUpdated(invocationID: "inv-1", subagent: rec2)))
        XCTAssertEqual(store.revisions.subagents, 2)
        XCTAssertEqual(store.subagents["inv-1"]?.map(\.id), ["child-1", "child-2"])

        store.apply(event(3, .subagentUpdated(invocationID: "inv-1", subagent: rec1Updated)))
        XCTAssertEqual(store.revisions.subagents, 3)
        XCTAssertEqual(store.subagents["inv-1"]?.map(\.id), ["child-1", "child-2"], "同 id upsert 保持首次出现顺序")
        XCTAssertEqual(store.subagents["inv-1"]?.first?.title, "First updated")
        XCTAssertEqual(store.subagents["inv-1"]?.first?.state, .idle(stopReason: "end_turn", error: nil))

        store.apply(event(4, .cleared(invocationIDs: ["inv-unknown"])))
        XCTAssertEqual(store.revisions.subagents, 3, "清除不存在的调用不推进子代理修订号")

        store.apply(event(5, .cleared(invocationIDs: ["inv-1"])))
        XCTAssertEqual(store.revisions.subagents, 4)
        XCTAssertNil(store.subagents["inv-1"])
    }

    func testAppModelSyncsSubagentsAndSubagentItems() async {
        let harness = await makeUIHarness(textFlushInterval: .milliseconds(20))
        let model = harness.model
        let inv = "inv-sub"
        let child1 = SubagentSessionRecord(
            id: "child-1",
            invocationID: inv,
            parentSessionID: "root",
            title: "Researcher",
            capabilities: SubagentCapabilities(canCancel: true),
            state: .running
        )
        let child2 = SubagentSessionRecord(
            id: "child-2",
            invocationID: inv,
            parentSessionID: "root",
            title: "Writer",
            state: .requiresAction
        )
        model.ingest(event(1, .invocationUpdated(testSnapshot(id: inv, state: .prompting))))
        model.ingest(event(2, .subagentUpdated(invocationID: inv, subagent: child1)))
        model.ingest(event(3, .subagentUpdated(invocationID: inv, subagent: child2)))

        var updatedChild1 = child1
        updatedChild1.title = "Researcher v2"
        updatedChild1.state = .idle(stopReason: "end_turn", error: nil)
        model.ingest(event(4, .subagentUpdated(invocationID: inv, subagent: updatedChild1)))
        XCTAssertEqual(model.subagents(for: inv).map(\.id), ["child-1", "child-2"])
        XCTAssertEqual(model.subagents(for: inv).first?.title, "Researcher v2")
        XCTAssertEqual(model.subagents(for: inv).first?.state, .idle(stopReason: "end_turn", error: nil))
        XCTAssertTrue(model.subagents(for: "missing").isEmpty)

        let childItem = SessionItem(
            id: "subagent:child-1:msg-1",
            invocationID: inv,
            kind: .message,
            text: "child text",
            sessionID: "child-1"
        )
        let rootItem = SessionItem(id: "msg-root", invocationID: inv, kind: .message, text: "root text")
        let rootMessageItem = SessionItem(
            id: "sessionmsg-m1",
            invocationID: inv,
            kind: .sessionMessage,
            text: "Please investigate",
            sessionMessage: SessionMessageMetadata(
                messageID: "m1",
                senderSessionID: "root",
                recipientSessionID: "child-1"
            )
        )
        model.ingest(event(5, .sessionItem(childItem)))
        model.ingest(event(6, .sessionItem(rootItem)))
        model.ingest(event(7, .sessionItem(rootMessageItem)))
        try? await waitUntil { model.sessionItems(for: inv).count == 3 }

        XCTAssertEqual(model.subagentItems(for: inv, sessionID: "child-1").map(\.id), ["subagent:child-1:msg-1"])
        XCTAssertTrue(model.subagentItems(for: inv, sessionID: "child-2").isEmpty)
        XCTAssertEqual(
            model.sessionItems(for: inv).filter { $0.sessionID == nil }.map(\.id),
            ["msg-root", "sessionmsg-m1"]
        )
        XCTAssertEqual(
            model.sessionItems(for: inv).first { $0.kind == .sessionMessage }?.sessionMessage?.senderSessionID,
            "root"
        )

        model.ingest(event(8, .cleared(invocationIDs: [inv])))
        XCTAssertTrue(model.subagents(for: inv).isEmpty)
        XCTAssertTrue(model.subagentItems(for: inv, sessionID: "child-1").isEmpty)
        XCTAssertTrue(model.sessionItems(for: inv).isEmpty)
        await model.shutdown()
    }

    func testSubagentLimitEvictsOldestAndKeepsUpsertOrder() {
        var store = PipelineProjection(subagentLimit: 2)
        let first = SubagentSessionRecord(id: "child-1", invocationID: "inv", parentSessionID: "root", title: "One")
        let second = SubagentSessionRecord(id: "child-2", invocationID: "inv", parentSessionID: "root", title: "Two")
        let third = SubagentSessionRecord(id: "child-3", invocationID: "inv", parentSessionID: "root", title: "Three")
        store.apply(event(1, .subagentUpdated(invocationID: "inv", subagent: first)))
        store.apply(event(2, .subagentUpdated(invocationID: "inv", subagent: second)))
        store.apply(event(3, .subagentUpdated(invocationID: "inv", subagent: third)))
        XCTAssertEqual(store.subagents["inv"]?.map(\.id), ["child-2", "child-3"], "超出上限应淘汰最旧记录")
        XCTAssertEqual(store.revisions.subagents, 3)

        var updatedSecond = second
        updatedSecond.title = "Two updated"
        store.apply(event(4, .subagentUpdated(invocationID: "inv", subagent: updatedSecond)))
        XCTAssertEqual(store.subagents["inv"]?.map(\.id), ["child-2", "child-3"], "upsert 不改变顺序")
        XCTAssertEqual(store.subagents["inv"]?.first?.title, "Two updated")
        XCTAssertEqual(store.revisions.subagents, 4)
    }

    func testSubagentLimitEvictsInactiveBeforeActive() {
        var store = PipelineProjection(subagentLimit: 3)
        func record(_ id: String, state: SubagentState?) -> SubagentSessionRecord {
            SubagentSessionRecord(
                id: id,
                invocationID: "inv",
                parentSessionID: "root",
                state: state
            )
        }
        store.apply(event(1, .subagentUpdated(
            invocationID: "inv",
            subagent: record("active-a", state: .running)
        )))
        store.apply(event(2, .subagentUpdated(
            invocationID: "inv",
            subagent: record("idle-b", state: .idle(stopReason: "end_turn", error: nil))
        )))
        store.apply(event(3, .subagentUpdated(
            invocationID: "inv",
            subagent: record("active-c", state: .requiresAction)
        )))
        XCTAssertEqual(
            store.subagents["inv"]?.map(\.id),
            ["active-a", "idle-b", "active-c"]
        )

        store.apply(event(4, .subagentUpdated(
            invocationID: "inv",
            subagent: record("active-d", state: .running)
        )))
        XCTAssertEqual(
            store.subagents["inv"]?.map(\.id),
            ["active-a", "active-c", "active-d"],
            "超出上限时应先淘汰非活动的 idle 记录，保留仍在运行的子代理"
        )

        store.apply(event(5, .subagentUpdated(
            invocationID: "inv",
            subagent: record("idle-e", state: nil)
        )))
        XCTAssertEqual(
            store.subagents["inv"]?.map(\.id),
            ["active-a", "active-c", "active-d"],
            "没有其他非活动记录时，新加入的非活动记录自身被淘汰，活动记录不受影响"
        )

        store.apply(event(6, .subagentUpdated(
            invocationID: "inv",
            subagent: record("active-f", state: .requiresAction)
        )))
        XCTAssertEqual(
            store.subagents["inv"]?.map(\.id),
            ["active-c", "active-d", "active-f"],
            "全部为活动记录时仍需按最旧顺序强制满足上限"
        )
        XCTAssertEqual(store.revisions.subagents, 6)
    }

    func testRootSessionItemsExcludeChildItems() async {
        let harness = await makeUIHarness(textFlushInterval: .milliseconds(20))
        let model = harness.model
        let inv = "inv-root-filter"
        model.ingest(event(1, .invocationUpdated(testSnapshot(id: inv, state: .prompting))))
        model.ingest(event(2, .sessionItem(SessionItem(
            id: "msg-root",
            invocationID: inv,
            kind: .message,
            text: "root"
        ))))
        model.ingest(event(3, .sessionItem(SessionItem(
            id: "subagent:child-1:msg-1",
            invocationID: inv,
            kind: .message,
            text: "child",
            sessionID: "child-1"
        ))))
        try? await waitUntil { model.sessionItems(for: inv).count == 2 }
        XCTAssertEqual(model.rootSessionItems(for: inv).map(\.id), ["msg-root"])
        XCTAssertEqual(model.sessionItems(for: inv).count, 2, "底层存储仍保留子会话条目")
        await model.shutdown()
    }

    // MARK: - Agent 配置磁盘同步

    func testSyncAgentsFromDiskReloadsExternalAgentsAndShowsToast() async {
        let harness = await makeUIHarness()
        let model = harness.model
        let external = AgentConfig(
            id: AgentConfig.newID(),
            name: "External",
            command: "/bin/true"
        )
        await harness.registry.queueReload(.success([external]))

        await model.syncAgentsFromDisk()

        XCTAssertEqual(model.agents.map(\.id), [external.id])
        XCTAssertEqual(model.toast?.text, PGI18n.t("agents_sync_applied"))
        XCTAssertEqual(model.toast?.kind, .success)
        await model.shutdown()
    }

    func testSyncAgentsFromDiskReportsErrorAndKeepsAgents() async {
        let harness = await makeUIHarness()
        let model = harness.model
        await harness.registry.queueReload(.failure(.persistence("disk failed")))

        await model.syncAgentsFromDisk()

        XCTAssertTrue(model.agents.isEmpty)
        XCTAssertTrue(model.errorBanner?.hasPrefix(PGI18n.source("agents_sync_failed")) == true)
        XCTAssertNil(model.toast)
        await model.shutdown()
    }

    func testSyncAgentsFromDiskSuccessClearsStaleAgentsErrorBanner() async {
        let harness = await makeUIHarness()
        let model = harness.model
        await harness.registry.queueReload(.success([]))
        model.errorBanner = PGI18n.source("agents_sync_failed") + "old"

        await model.syncAgentsFromDisk()

        XCTAssertNil(model.errorBanner)
        XCTAssertNil(model.toast)
        await model.shutdown()
    }

    func testSyncAgentsFromDiskSuccessPreservesUnrelatedErrorBanner() async {
        let harness = await makeUIHarness()
        let model = harness.model
        let external = AgentConfig(
            id: AgentConfig.newID(),
            name: "External",
            command: "/bin/true"
        )
        await harness.registry.queueReload(.success([external]))
        model.errorBanner = "existing"

        await model.syncAgentsFromDisk()

        XCTAssertEqual(model.errorBanner, "existing")
        XCTAssertEqual(model.agents.map(\.id), [external.id])
        XCTAssertEqual(model.toast?.text, PGI18n.t("agents_sync_applied"))
        await model.shutdown()
    }
}
