import MCP
import PolyGateDomain

/// MCP 请求处理端口：GatewayHost 只依赖该协议，不依赖具体会话宿主实现。
public protocol MCPHosting: Sendable {
    /// 处理一个已认证的 MCP HTTP 请求。
    func handle(request: MCP.HTTPRequest, caller: CallerContext) async -> MCP.HTTPResponse
    /// 关闭全部活跃会话（网关停止或异常退出时调用）。
    func closeAllSessions() async
}
