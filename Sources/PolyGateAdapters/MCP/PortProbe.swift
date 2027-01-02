import Darwin

/// 在启动前探测 127.0.0.1:port 是否可绑定（用于把端口占用映射为可读错误）。
enum PortProbe {
    /// 尝试在 `127.0.0.1:port` 上 bind 后立即关闭，判断端口是否可用。
    /// - Parameter port: 待探测端口；超出 `0...65535` 时保守返回 true，由真正的 bind 报错。
    /// - Returns: 可绑定、端口值无效或错误不是 `EADDRINUSE` 时为 true；socket 创建失败时保守返回 true。
    static func isFree(port: Int) -> Bool {
        guard let port16 = UInt16(exactly: port) else { return true }
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        guard descriptor >= 0 else { return true }
        defer { close(descriptor) }
        var reuse: Int32 = 1
        _ = setsockopt(descriptor, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port16.bigEndian
        address.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        let result = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { socketAddress in
                bind(descriptor, socketAddress, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if result == 0 { return true }
        return errno != EADDRINUSE
    }
}
