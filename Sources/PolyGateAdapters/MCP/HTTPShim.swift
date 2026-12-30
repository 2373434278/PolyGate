import HTTPTypes
import Hummingbird

// Hummingbird 与 MCP 模块存在同名类型（如 Request），在同时 import 两者的文件中使用这些别名。
/// Hummingbird 请求类型别名，避免与 MCP 模块同名类型冲突。
typealias HBRequest = Request
/// Hummingbird 响应类型别名，避免与 MCP 模块同名类型冲突。
typealias HBResponse = Response
/// Hummingbird 响应体类型别名。
typealias HBResponseBody = ResponseBody
/// HTTP 头字段集合类型别名（`HTTPTypes`）。
typealias HBFields = HTTPFields
/// HTTP 响应状态类型别名（`HTTPTypes`）。
typealias HBStatus = HTTPResponse.Status
