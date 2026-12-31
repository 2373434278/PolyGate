import ACPModel
import CoreFoundation
import Foundation

/// 严格 ACP/JSON-RPC 帧编解码错误。
struct ACPCodecError: Error, Equatable {
    /// 面向协议违规的逐字文案。
    let message: String
    /// 原始数据是否为语法合法的 JSON（用于决定失败帧是否记录到协议帧）。
    let isValidJSON: Bool
    /// 响应缺少 `result` 时携带已解析的 id，便于完成对应 pending 请求。
    let responseID: RequestId?

    init(_ message: String, isValidJSON: Bool = true, responseID: RequestId? = nil) {
        self.message = message
        self.isValidJSON = isValidJSON
        self.responseID = responseID
    }
}

/// 严格入站帧校验后的 JSON-RPC 消息。
enum ACPInboundMessage: Equatable {
    case request(id: RequestId, method: String, params: JsonValue?)
    case notification(method: String, params: JsonValue?)
    case response(id: RequestId, result: JsonValue)
    case error(id: RequestId, error: ACPErrorPayload)
}

/// 归一化后的 JSON-RPC error 载荷。
struct ACPErrorPayload: Equatable {
    let code: Int
    let message: String
    let data: JsonValue?
}

extension RequestId {
    /// 本地权限请求 id 使用的稳定字符串表示；整数与字符串编码加前缀且带长度，保证单射。
    var wireString: String {
        switch self {
        case .int(let value): return "i\(value)"
        case .string(let value): return "s\(value.utf8.count):\(value)"
        }
    }
}

/// 基于 ACPModel DTO 的出站编码与严格入站解析。
enum ACPWireCodec {
    private static let encoder = JSONEncoder()

    /// 把任意 Encodable DTO 转为 JsonValue（用于嵌入自定义参数包装）。
    static func jsonValue<T: Encodable>(_ value: T) -> JsonValue {
        guard let data = try? JSONEncoder().encode(value),
              let decoded = try? JSONDecoder().decode(JsonValue.self, from: data) else {
            return .null
        }
        return decoded
    }

    /// 把 JsonValue 转为 Foundation 对象（保留 NSNull），供既有 parser 复用。
    static func foundationObject(from value: JsonValue) -> Any {
        guard let data = try? JSONEncoder().encode(value),
              let object = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) else {
            return NSNull()
        }
        return object
    }

    static func encodeRequest(id: RequestId, method: String, params: JsonValue?) -> Data {
        guard let data = try? encoder.encode(JsonRpcRequest(id: id, method: method, params: params)) else {
            return Data()
        }
        return data
    }

    static func encodeNotification(method: String, params: JsonValue?) -> Data {
        guard let data = try? encoder.encode(JsonRpcNotification(method: method, params: params)) else {
            return Data()
        }
        return data
    }

    static func encodeResponse(id: RequestId, result: JsonValue) -> Data {
        guard let data = try? encoder.encode(JsonRpcResponse(id: id, result: result)) else {
            return Data()
        }
        return data
    }

    static func encodeErrorResponse(id: RequestId?, code: Int, message: String, data: JsonValue? = nil) -> Data {
        let payload = JsonRpcError.ErrorInfo(code: code, message: message, data: data)
        guard let encoded = try? encoder.encode(JsonRpcError(id: id, error: payload)) else {
            return Data()
        }
        return encoded
    }

    /// 严格解析一行 JSON-RPC 帧；错误文案与校验优先级为协议契约。
    static func decodeInbound(_ data: Data) throws -> ACPInboundMessage {
        let raw: Any
        do {
            raw = try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
        } catch {
            throw ACPCodecError("stdout 帧不是合法 JSON", isValidJSON: false)
        }
        guard let object = raw as? [String: Any] else {
            throw ACPCodecError("stdout 帧不是 JSON 对象")
        }
        let root = jsonObject(object)
        guard root["jsonrpc"]?.stringValue == "2.0" else {
            throw ACPCodecError("JSON-RPC 帧缺少 jsonrpc: \"2.0\"")
        }
        let method = root["method"]?.stringValue
        let rawID = root["id"]
        let hasID = rawID != nil && rawID != .null

        if let method {
            if hasID, let rawID {
                guard let id = parseID(rawID) else {
                    throw ACPCodecError("JSON-RPC 请求 id 非法")
                }
                return .request(id: id, method: method, params: root["params"])
            }
            return .notification(method: method, params: root["params"])
        }
        if hasID, let rawID {
            guard let id = parseID(rawID) else {
                throw ACPCodecError("JSON-RPC 响应 id 非法")
            }
            if let errorValue = root["error"], !errorValue.isNull {
                let errorObject = errorValue.objectValue
                let code = errorObject?["code"]?.intValue ?? -32000
                let message = errorObject?["message"]?.stringValue ?? "未知 JSON-RPC 错误"
                let data = errorObject?["data"].flatMap { $0.isNull ? nil : $0 }
                return .error(id: id, error: ACPErrorPayload(code: code, message: message, data: data))
            }
            guard let result = root["result"] else {
                throw ACPCodecError("JSON-RPC 响应缺少 result", responseID: id)
            }
            return .response(id: id, result: result)
        }
        throw ACPCodecError("JSON-RPC 帧缺少 method 与 id")
    }

    private static func parseID(_ value: JsonValue) -> RequestId? {
        switch value {
        case .int(let intValue):
            return .int(intValue)
        case .string(let stringValue):
            return .string(stringValue)
        default:
            return nil
        }
    }

    private static func jsonObject(_ object: [String: Any]) -> [String: JsonValue] {
        var result: [String: JsonValue] = [:]
        result.reserveCapacity(object.count)
        for (key, value) in object {
            result[key] = jsonValue(from: value)
        }
        return result
    }

    private static func jsonValue(from value: Any) -> JsonValue {
        if value is NSNull { return .null }
        if let string = value as? String { return .string(string) }
        if let number = value as? NSNumber {
            if CFGetTypeID(number) == CFBooleanGetTypeID() {
                return .bool(number.boolValue)
            }
            let encoding = String(cString: number.objCType)
            if encoding == "f" || encoding == "d" || encoding == "D" {
                return .double(number.doubleValue)
            }
            if let intValue = Int(number.stringValue) {
                return .int(intValue)
            }
            return .double(number.doubleValue)
        }
        if let array = value as? [Any] {
            return .array(array.map(jsonValue(from:)))
        }
        if let dict = value as? [String: Any] {
            return .object(jsonObject(dict))
        }
        return .null
    }
}
