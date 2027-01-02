import Foundation
import MCP
import os
import PolyGateCore
import PolyGateDomain

/// MCP 入口会话管理（actor）：每个初始化会话绑定创建时的 `CallerContext` 到 Server/handler 闭包；
/// 工具 handler 通过同一个 `InvokeAgent` 驱动调用核心。
public actor MCPServerHost: MCPHosting {
    private static let maxSessionCount = 128
    private static let logger = Logger(subsystem: "dev.polygate.app", category: "mcp-server")

    private struct Session {
        let server: Server
        let transport: StatefulHTTPServerTransport
        let caller: CallerContext
    }

    private struct FixedSessionIDGenerator: SessionIDGenerator {
        let sessionID: String
        func generateSessionID() -> String { sessionID }
    }

    private let invokeAgent: any AgentInvoking
    private let registry: any AgentRegistry
    private let coordinator: any InvocationObserving
    private let events: (any EventPublishing)?
    private let sessionIdleTimeout: TimeInterval
    private var sessions: [String: Session] = [:]
    private var lastAccess: [String: Date] = [:]
    private var activeRequests: [String: Int] = [:]
    private var terminatingSessions: Set<String> = []
    private var closedGeneration = 0
    private var pendingCreations = 0
    private var pendingCreationWaiters: [CheckedContinuation<Void, Never>] = []
    private var pendingExpirations = 0
    private var pendingExpirationWaiters: [CheckedContinuation<Void, Never>] = []
    private var closing = false
    private var sweepTask: Task<Void, Never>?

    /// 创建 MCP 会话宿主；不启动监听，也不建立任何会话。
    /// - Parameters:
    ///   - invokeAgent: 执行 Agent 调用的入口。
    ///   - registry: 查询可用 Agent 的仓库。
    ///   - coordinator: 提供 Agent 观测信息与取消操作的协调器。
    ///   - events: 可选事件发布者，用于上报 MCP 协议帧。
    ///   - sessionIdleTimeout: 无在途请求的会话空闲超时秒数，负值按 0 处理；默认 3600。
    public init(
        invokeAgent: any AgentInvoking,
        registry: any AgentRegistry,
        coordinator: any InvocationObserving,
        events: (any EventPublishing)? = nil,
        sessionIdleTimeout: TimeInterval = 3600
    ) {
        self.invokeAgent = invokeAgent
        self.registry = registry
        self.coordinator = coordinator
        self.events = events
        self.sessionIdleTimeout = max(0, sessionIdleTimeout)
    }

    // MARK: - HTTP 请求路由

    /// 认证已由 `IngressAuthenticator` 在 `GatewayHost` 完成；这里按 `Mcp-Session-Id` 路由。
    public func handle(request: MCP.HTTPRequest, caller: CallerContext) async -> MCP.HTTPResponse {
        guard !closing else {
            return .error(statusCode: 503, .internalError("MCP host is shutting down"))
        }
        let sessionIDHeader = request.header("mcp-session-id")

        if let sessionID = sessionIDHeader, let session = sessions[sessionID] {
            guard session.caller == caller else {
                return .error(statusCode: 401, .invalidRequest("Unauthorized: caller context changed for existing session"))
            }
            guard !terminatingSessions.contains(sessionID) else {
                return .error(statusCode: 404, .invalidRequest("Not Found: session is terminating"))
            }
            activeRequests[sessionID, default: 0] += 1
            let response = await session.transport.handleRequest(request)
            let remaining = max(0, (activeRequests[sessionID] ?? 1) - 1)
            if remaining == 0 {
                activeRequests.removeValue(forKey: sessionID)
            } else {
                activeRequests[sessionID] = remaining
            }
            // actor 在 await 期间可被并发 DELETE/closeAll 重入；会话已移除时不能继续返回成功结果。
            guard sessions[sessionID] != nil else {
                lastAccess.removeValue(forKey: sessionID)
                activeRequests.removeValue(forKey: sessionID)
                terminatingSessions.remove(sessionID)
                return .error(statusCode: 404, .invalidRequest("Not Found: session closed concurrently"))
            }
            lastAccess[sessionID] = Date()
            if request.method.uppercased() == "DELETE" {
                if (200..<300).contains(response.statusCode) {
                    if remaining == 0 {
                        sessions.removeValue(forKey: sessionID)
                        lastAccess.removeValue(forKey: sessionID)
                        terminatingSessions.remove(sessionID)
                        await session.transport.disconnect()
                        await session.server.stop()
                    } else {
                        // 其他在途请求仍在使用 transport/server：标记终止、拒绝新请求，由最后一个完成的请求收尾。
                        terminatingSessions.insert(sessionID)
                    }
                } else {
                    Self.logger.error("MCP DELETE 未成功，保留会话：status \(response.statusCode, privacy: .public)")
                }
                return response
            }
            if remaining == 0, terminatingSessions.remove(sessionID) != nil {
                sessions.removeValue(forKey: sessionID)
                lastAccess.removeValue(forKey: sessionID)
                await session.transport.disconnect()
                await session.server.stop()
            }
            return response
        }

        // 带未知/过期会话头的请求（包括 initialize）一律 404，避免为陈旧客户端反复创建会话。
        if sessionIDHeader != nil {
            return .error(statusCode: 404, .invalidRequest("Not Found: session not found or expired"))
        }

        if request.method.uppercased() == "POST",
           let body = request.body,
           isInitializeRequest(body) {
            return await createSessionAndHandle(request: request, caller: caller)
        }

        return .error(statusCode: 400, .invalidRequest("Bad Request: missing Mcp-Session-Id header"))
    }

    /// 当前活动会话数量。
    public func sessionCount() -> Int {
        sessions.count
    }

    /// 移除并关闭全部会话（断开传输、停止各自 Server）；供网关停止时调用。
    ///
    /// 同时阻止创建中的会话在关闭后落入 `sessions`：递增代际、等待在途创建完成清理后再返回。
    public func closeAllSessions() async {
        closing = true
        closedGeneration &+= 1
        sweepTask?.cancel()
        sweepTask = nil
        let current = sessions
        sessions.removeAll()
        lastAccess.removeAll()
        activeRequests.removeAll()
        terminatingSessions.removeAll()
        for (_, session) in current {
            await session.transport.disconnect()
            await session.server.stop()
        }
        if pendingCreations > 0 {
            await withCheckedContinuation { continuation in
                if pendingCreations == 0 {
                    continuation.resume()
                } else {
                    pendingCreationWaiters.append(continuation)
                }
            }
        }
        if pendingExpirations > 0 {
            await withCheckedContinuation { continuation in
                if pendingExpirations == 0 {
                    continuation.resume()
                } else {
                    pendingExpirationWaiters.append(continuation)
                }
            }
        }
        closing = false
    }

    /// 为新建会话腾出容量：达到上限时淘汰最久未访问且无在途请求的会话；无可用淘汰对象时拒绝创建。
    private func makeRoomForNewSession() async -> Bool {
        while sessions.count + pendingCreations > Self.maxSessionCount {
            let idle = sessions
                .filter { entry in
                    (activeRequests[entry.key] ?? 0) == 0 && !terminatingSessions.contains(entry.key)
                }
                .min { lhs, rhs in
                    (lastAccess[lhs.key] ?? .distantPast) < (lastAccess[rhs.key] ?? .distantPast)
                }
            guard let candidate = idle else { return false }
            sessions.removeValue(forKey: candidate.key)
            lastAccess.removeValue(forKey: candidate.key)
            activeRequests.removeValue(forKey: candidate.key)
            await candidate.value.transport.disconnect()
            await candidate.value.server.stop()
        }
        return true
    }

    private func finishPendingCreation() {
        pendingCreations = max(0, pendingCreations - 1)
        guard pendingCreations == 0 else { return }
        let waiters = pendingCreationWaiters
        pendingCreationWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
    }

    private var sweepInterval: Duration {
        let seconds = sessionIdleTimeout <= 0 ? 0.05 : min(max(sessionIdleTimeout / 2, 0.05), 60)
        return .milliseconds(Int((seconds * 1000).rounded()))
    }

    /// 启动周期性空闲会话清理任务；仅在存在会话时确保任务运行，由 `closeAllSessions` 取消。
    private func startSweepTaskIfNeeded() {
        guard sweepTask == nil else { return }
        let interval = sweepInterval
        sweepTask = Task.detached(priority: .utility) { [weak self] in
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: interval)
                } catch {
                    return
                }
                guard let self else { return }
                await self.expireIdleSessions()
            }
        }
    }

    /// 后台清理空闲会话；先摘除条目再在 actor 外等待断开，避免阻塞当前请求路径。
    private func expireIdleSessions(now: Date = Date()) async {
        let cutoff = now.addingTimeInterval(-sessionIdleTimeout)
        let expired = sessions
            .filter { entry in
                guard (activeRequests[entry.key] ?? 0) == 0,
                      !terminatingSessions.contains(entry.key),
                      (lastAccess[entry.key] ?? .distantPast) <= cutoff else { return false }
                return true
            }
            .map(\.key)
        if !expired.isEmpty {
            pendingExpirations += 1
            for id in expired {
                guard let session = sessions.removeValue(forKey: id) else { continue }
                lastAccess.removeValue(forKey: id)
                activeRequests.removeValue(forKey: id)
                await session.transport.disconnect()
                await session.server.stop()
            }
            finishPendingExpiration()
        }
        if sessions.isEmpty {
            sweepTask?.cancel()
            sweepTask = nil
        }
    }

    /// 完成一次空闲会话清理并唤醒等待其收尾的 `closeAllSessions`。
    private func finishPendingExpiration() {
        pendingExpirations = max(0, pendingExpirations - 1)
        guard pendingExpirations == 0 else { return }
        let waiters = pendingExpirationWaiters
        pendingExpirationWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
    }

    private func isInitializeRequest(_ body: Data) -> Bool {
        guard let json = try? JSONSerialization.jsonObject(with: body) else { return false }
        if let dict = json as? [String: Any] {
            return (dict["method"] as? String) == "initialize"
        }
        if let array = json as? [[String: Any]] {
            return array.contains { ($0["method"] as? String) == "initialize" }
        }
        return false
    }

    private func createSessionAndHandle(request: MCP.HTTPRequest, caller: CallerContext) async -> MCP.HTTPResponse {
        guard !closing else {
            return .error(statusCode: 503, .internalError("MCP host is shutting down"))
        }
        let generation = closedGeneration
        pendingCreations += 1
        defer { finishPendingCreation() }

        let sessionID = UUID().uuidString
        let transport = StatefulHTTPServerTransport(
            sessionIDGenerator: FixedSessionIDGenerator(sessionID: sessionID)
        )
        let server = Server(
            name: "PolyGate",
            version: AppVersion.currentVersionString,
            capabilities: .init(tools: .init(listChanged: false))
        )
        await registerHandlers(on: server, caller: caller)
        guard generation == closedGeneration, !closing else {
            await transport.disconnect()
            await server.stop()
            return .error(statusCode: 503, .internalError("MCP host is shutting down"))
        }

        do {
            try await server.start(transport: transport)
            guard generation == closedGeneration, !closing else {
                await transport.disconnect()
                await server.stop()
                return .error(statusCode: 503, .internalError("MCP host is shutting down"))
            }
            let response = await transport.handleRequest(request)
            guard generation == closedGeneration, !closing else {
                await transport.disconnect()
                await server.stop()
                return .error(statusCode: 503, .internalError("MCP host is shutting down"))
            }
            if case .error = response {
                await transport.disconnect()
                await server.stop()
                return response
            }
            guard await makeRoomForNewSession() else {
                await transport.disconnect()
                await server.stop()
                return .error(statusCode: 503, .internalError("Too many active MCP sessions"))
            }
            guard generation == closedGeneration, !closing else {
                await transport.disconnect()
                await server.stop()
                return .error(statusCode: 503, .internalError("MCP host is shutting down"))
            }
            sessions[sessionID] = Session(server: server, transport: transport, caller: caller)
            lastAccess[sessionID] = Date()
            startSweepTaskIfNeeded()
            return response
        } catch {
            await transport.disconnect()
            await server.stop()
            return .error(statusCode: 500, .internalError("Failed to create MCP session: \(SensitiveText.errorDescription(error))"))
        }
    }

    // MARK: - Server 工具注册

    private func registerHandlers(on server: Server, caller: CallerContext) async {
        await server.withMethodHandler(ListTools.self) { _ in
            ListTools.Result(tools: MCPTools.tools)
        }
        let invokeAgent = self.invokeAgent
        let registry = self.registry
        let coordinator = self.coordinator
        let events = self.events
        await server.withMethodHandler(CallTool.self) { params in
            try await MCPToolExecutor.callTool(
                params: params,
                caller: caller,
                registry: registry,
                invokeAgent: invokeAgent,
                coordinator: coordinator,
                events: events
            )
        }
    }
}
