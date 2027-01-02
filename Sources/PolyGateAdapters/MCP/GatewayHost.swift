import Darwin
import Foundation
import HTTPTypes
import Hummingbird
import MCP
import NIOCore
import PolyGateCore
import PolyGateDomain

/// Hummingbird 2 HTTP 主机：只监听 `127.0.0.1`，只挂载 `/mcp`（其它路径 404）。
/// 每个请求先经 `IngressAuthenticating` 验票，再交给 `MCPHosting`。
public actor GatewayHost {
    private let mcpHost: any MCPHosting
    private let authenticator: any IngressAuthenticating
    private let endpoint: any GatewayEndpointControlling
    private let events: any EventPublishing

    private var runTask: Task<Void, Never>?
    private var runFinishedGeneration = 0
    private var runToken = 0
    private var activeGeneration: Int?
    /// 上一次 stop 超时后仍未完成收尾的代次；仅该代次允许在迟到结束时清理遗留任务。
    private var timedOutGeneration: Int?
    private var stopping = false
    private var stopCompletedGeneration: Int?
    private var shutdownTimedOut = false
    private var stopWaiters: [CheckedContinuation<Void, Never>] = []
    private var startResolved = false
    private var startContinuation: CheckedContinuation<Result<Int, Error>, Never>?
    private var boundPort: Int?
    private var requestedStartPort: Int = 0

    /// 创建 HTTP 主机（尚未开始监听）。
    /// - Parameters:
    ///   - mcpHost: 处理 MCP 请求与会话的宿主。
    ///   - authenticator: 每个 `/mcp` 请求的验票入口。
    ///   - endpoint: 记录并对外暴露实际监听端口的端点。
    ///   - events: 发布网关运行状态事件的观察者。
    public init(
        mcpHost: any MCPHosting,
        authenticator: any IngressAuthenticating,
        endpoint: any GatewayEndpointControlling,
        events: any EventPublishing
    ) {
        self.mcpHost = mcpHost
        self.authenticator = authenticator
        self.endpoint = endpoint
        self.events = events
    }

    /// 当前实际绑定的端口；未运行时返回 nil。
    public func currentPort() async -> Int? { boundPort }

    /// 启动 HTTP 主机；`port == 0` 时由系统分配并返回实际绑定端口。
    public func start(port: Int) async throws -> Int {
        if stopping {
            throw GatewayStartError.failed(reason: "网关正在停止")
        }
        if runTask != nil {
            throw GatewayStartError.failed(
                reason: shutdownTimedOut ? "网关上一次停止尚未完成" : "网关已在运行"
            )
        }
        if port != 0 && !PortProbe.isFree(port: port) {
            throw GatewayStartError.portInUse(port: port)
        }

        runToken += 1
        let generation = runToken
        startResolved = false
        startContinuation = nil
        requestedStartPort = port
        shutdownTimedOut = false

        let result: Result<Int, Error> = await withCheckedContinuation { (continuation: CheckedContinuation<Result<Int, Error>, Never>) in
            self.startContinuation = continuation

            let router = Router()
            let handler: @Sendable (HBRequest) async -> HBResponse = { [weak self] request in
                guard let self else {
                    return HBResponse(status: .internalServerError)
                }
                return await self.handleRequest(request)
            }
            // 注册所有标准方法，使 PUT/PATCH/HEAD 等方法也能进入 handleRequest 返回 JSON 405。
            let supportedMethods: [HTTPTypes.HTTPRequest.Method] = [
                .get, .head, .post, .put, .delete, .connect, .options, .trace, .patch, .query
            ]
            for method in supportedMethods {
                router.on("mcp", method: method) { request, _ in
                    await handler(request)
                }
            }

            let app = Application(
                router: router,
                configuration: .init(address: .hostname("127.0.0.1", port: port)),
                onServerRunning: { [weak self] channel in
                    let actualPort = channel.localAddress?.port
                    await self?.serverRunning(port: actualPort, generation: generation)
                }
            )

            let task = Task.detached { [weak self] in
                do {
                    try await app.run()
                    await self?.runEnded(error: nil, generation: generation)
                } catch {
                    await self?.runEnded(error: error, generation: generation)
                }
            }
            self.runTask = task
            self.activeGeneration = generation
        }

        switch result {
        case .success(let actualPort):
            guard isCurrentRun(generation) else {
                throw GatewayStartError.failed(reason: "网关已停止")
            }
            boundPort = actualPort
            guard isCurrentRun(generation) else {
                throw GatewayStartError.failed(reason: "网关已停止")
            }
            await endpoint.setPort(actualPort)
            guard isCurrentRun(generation) else {
                throw GatewayStartError.failed(reason: "网关已停止")
            }
            await events.publish(.gatewayStatus(.running(port: actualPort)))
            guard isCurrentRun(generation) else {
                throw GatewayStartError.failed(reason: "网关已停止")
            }
            return actualPort
        case .failure(let error):
            if generation == runToken {
                runTask?.cancel()
                let deadline = ContinuousClock.now.advanced(by: .seconds(1))
                while runFinishedGeneration < generation && ContinuousClock.now < deadline {
                    await pollSleep()
                }
                if generation == runToken, runFinishedGeneration >= generation {
                    boundPort = nil
                    // 先清理端点再释放 runTask，避免并发 start 在 clear 前完成绑定后被旧 clear 覆盖。
                    await endpoint.clear()
                    if generation == runToken, runFinishedGeneration >= generation {
                        runTask = nil
                        if activeGeneration == generation { activeGeneration = nil }
                    }
                }
            }
            throw error
        }
    }

    /// 判断启动代次是否仍是当前有效运行（未被 stop 取消、未提前结束且任务仍登记）。
    private func isCurrentRun(_ generation: Int) -> Bool {
        generation == runToken
            && !stopping
            && runTask != nil
            && activeGeneration == generation
            && runFinishedGeneration < generation
    }

    /// 关闭监听、断开所有 MCP 会话，并等待在途 handler 收到取消。
    /// 并发调用会等待进行中的关闭完成后再返回。
    public func stop() async {
        if stopping {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                stopWaiters.append(continuation)
            }
            return
        }
        guard runTask != nil || boundPort != nil || startContinuation != nil else { return }
        stopping = true
        shutdownTimedOut = false
        defer {
            stopping = false
            let waiters = stopWaiters
            stopWaiters.removeAll()
            for waiter in waiters { waiter.resume() }
        }
        let generation = activeGeneration ?? runFinishedGeneration
        runToken += 1
        let task = runTask
        task?.cancel()
        // 启动过程中的 stop：先唤醒等待 start() 的 continuation，避免永久挂起。
        if let continuation = startContinuation {
            startContinuation = nil
            startResolved = true
            continuation.resume(returning: .failure(GatewayStartError.failed(reason: "网关已停止")))
        }
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while runFinishedGeneration < generation && ContinuousClock.now < deadline {
            await pollSleep()
        }
        guard runFinishedGeneration >= generation else {
            // 旧 server 仍在运行：保留 runTask 防止下一次 start 重叠监听，并上报失败状态。
            shutdownTimedOut = true
            timedOutGeneration = generation
            await events.publish(.gatewayStatus(.failed(message: "网关未能及时停止")))
            return
        }
        // 监听已停止后再断开全部会话，避免 stop 期间新建会话泄漏。
        // 若 runEnded 已在新 generation 启动前完成收尾，则只保留 stop 的停止状态发布，不重复清理。
        let needsTeardown = runTask != nil || activeGeneration == generation || boundPort != nil
        if needsTeardown {
            await mcpHost.closeAllSessions()
            runTask = nil
            if activeGeneration == generation { activeGeneration = nil }
            boundPort = nil
            await endpoint.clear()
            stopCompletedGeneration = generation
            await events.publish(.gatewayStatus(.stopped))
        }
    }

    // MARK: - 事件回调

    private func serverRunning(port: Int?, generation: Int) {
        guard generation == runToken, !startResolved, let continuation = startContinuation else { return }
        startContinuation = nil
        startResolved = true
        guard let port else {
            continuation.resume(returning: .failure(GatewayStartError.failed(reason: "网关启动失败：未获取监听地址")))
            return
        }
        continuation.resume(returning: .success(port))
    }

    /// 轮询等待完成收尾：即使调用方任务已取消，也要等到 deadline 再判断结果。
    private func pollSleep() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + .milliseconds(10)) {
                continuation.resume()
            }
        }
    }

    private func runEnded(error: Error?, generation: Int) async {
        runFinishedGeneration = max(runFinishedGeneration, generation)
        guard generation == runToken else {
            // 仅清理由 stop 超时遗留、尚未被新 generation 接管的旧任务。
            guard !stopping, stopCompletedGeneration != generation, runTask != nil,
                  activeGeneration == generation, runFinishedGeneration == generation,
                  timedOutGeneration == generation else { return }
            boundPort = nil
            shutdownTimedOut = false
            timedOutGeneration = nil
            await endpoint.clear()
            guard !stopping, stopCompletedGeneration != generation, runTask != nil,
                  activeGeneration == generation, runFinishedGeneration == generation,
                  timedOutGeneration == nil else { return }
            await mcpHost.closeAllSessions()
            guard !stopping, stopCompletedGeneration != generation, runTask != nil,
                  activeGeneration == generation, runFinishedGeneration == generation,
                  timedOutGeneration == nil else { return }
            await events.publish(.gatewayStatus(.stopped))
            guard !stopping, stopCompletedGeneration != generation, runTask != nil,
                  activeGeneration == generation, runFinishedGeneration == generation,
                  timedOutGeneration == nil else { return }
            runTask = nil
            activeGeneration = nil
            return
        }
        runTask = nil
        if activeGeneration == generation { activeGeneration = nil }
        if !startResolved {
            startResolved = true
            let mapped: Error
            if let error {
                mapped = Self.mapStartupError(error, requestedPort: requestedStartPort)
            } else {
                mapped = GatewayStartError.failed(reason: "网关启动失败")
            }
            if let continuation = startContinuation {
                startContinuation = nil
                continuation.resume(returning: .failure(mapped))
            }
            return
        }
        boundPort = nil
        await endpoint.clear()
        if let error, !(error is CancellationError) {
            await events.publish(.gatewayStatus(.failed(message: "网关异常退出：\(SensitiveText.errorDescription(error))")))
        } else {
            await events.publish(.gatewayStatus(.stopped))
        }
    }

    private static func mapStartupError(_ error: Error, requestedPort: Int) -> GatewayStartError {
        if let hostError = error as? GatewayStartError {
            return hostError
        }
        if let ioError = error as? IOError, ioError.errnoCode == EADDRINUSE {
            return .portInUse(port: requestedPort)
        }
        let description = String(describing: error)
        if description.contains("Address already in use") || description.contains("errno: 48") {
            return .portInUse(port: requestedPort)
        }
        return .failed(reason: "网关启动失败：\(SensitiveText.errorDescription(error))")
    }

    // MARK: - 请求处理

    private func handleRequest(_ request: HBRequest) async -> HBResponse {
        guard request.uri.path == "/mcp" else {
            return jsonResponse(status: .notFound, text: "{\"error\":\"not found\"}")
        }
        let authorization = request.headers[.authorization]
        guard let caller = await authenticator.authenticate(authorizationHeader: authorization) else {
            // 不发送 WWW-Authenticate，避免客户端进入 OAuth 发现流程
            return jsonResponse(status: .unauthorized, text: "{\"error\":\"unauthorized\"}")
        }

        let method = request.method.rawValue
        guard method == "POST" || method == "GET" || method == "DELETE" else {
            return jsonResponse(status: .methodNotAllowed, text: "{\"error\":\"method not allowed\"}")
        }

        var bodyData: Data?
        if method == "POST" {
            var collectable = request
            do {
                let buffer = try await collectable.collectBody(upTo: 8 * 1024 * 1024)
                bodyData = Data(buffer.readableBytesView)
            } catch is NIOTooManyBytesError {
                return jsonResponse(status: .contentTooLarge, text: "{\"error\":\"payload too large\"}")
            } catch {
                return jsonResponse(status: .internalServerError, text: "{\"error\":\"failed to read request body\"}")
            }
        }

        var headers: [String: String] = [:]
        for field in request.headers {
            let name = field.name.canonicalName
            if let existing = headers[name] {
                headers[name] = existing + ", " + field.value
            } else {
                headers[name] = field.value
            }
        }
        let path: String
        if let query = request.uri.query, !query.isEmpty {
            path = "\(request.uri.path)?\(query)"
        } else {
            path = request.uri.path
        }
        let mcpRequest = MCP.HTTPRequest(
            method: method,
            headers: headers,
            body: bodyData,
            path: path
        )
        let mcpResponse = await mcpHost.handle(request: mcpRequest, caller: caller)
        return convert(mcpResponse)
    }

    private func convert(_ response: MCP.HTTPResponse) -> HBResponse {
        switch response {
        case .accepted(let headers):
            return HBResponse(status: .accepted, headers: makeFields(headers))
        case .ok(let headers):
            return HBResponse(status: .ok, headers: makeFields(headers))
        case .data(let data, let headers):
            var buffer = ByteBufferAllocator().buffer(capacity: data.count)
            buffer.writeBytes(data)
            return HBResponse(status: .ok, headers: makeFields(headers), body: HBResponseBody(byteBuffer: buffer))
        case .stream(let stream, let headers):
            let fields = makeFields(headers)
            let body = HBResponseBody { writer in
                do {
                    for try await data in stream {
                        var buffer = ByteBufferAllocator().buffer(capacity: data.count)
                        buffer.writeBytes(data)
                        try await writer.write(buffer)
                    }
                    try await writer.finish(nil)
                } catch {
                    // 上游流中断时向上抛出，让 Hummingbird 关闭/重置连接，而不是伪装成完整响应。
                    throw error
                }
            }
            return HBResponse(status: .ok, headers: fields, body: body)
        case .error(let statusCode, _, let sessionID, let extraHeaders):
            var headers = extraHeaders
            if let sessionID {
                headers[MCP.HTTPHeaderName.sessionID] = sessionID
            }
            headers["Content-Type"] = "application/json"
            let data = response.bodyData ?? Data()
            var buffer = ByteBufferAllocator().buffer(capacity: data.count)
            buffer.writeBytes(data)
            return HBResponse(
                status: HBStatus(code: statusCode),
                headers: makeFields(headers),
                body: HBResponseBody(byteBuffer: buffer)
            )
        }
    }

    private func makeFields(_ headers: [String: String]) -> HTTPFields {
        var fields = HTTPFields()
        for (name, value) in headers {
            if let fieldName = HTTPField.Name(name) {
                fields[fieldName] = value
            }
        }
        return fields
    }

    private func jsonResponse(status: HBStatus, text: String) -> HBResponse {
        let data = Data(text.utf8)
        var buffer = ByteBufferAllocator().buffer(capacity: data.count)
        buffer.writeBytes(data)
        var fields = HBFields()
        fields[.contentType] = "application/json"
        return HBResponse(status: status, headers: fields, body: HBResponseBody(byteBuffer: buffer))
    }
}

extension GatewayHost: GatewayControlling {}
