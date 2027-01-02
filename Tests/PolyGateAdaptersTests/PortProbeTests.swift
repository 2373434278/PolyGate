import Darwin
import XCTest
@testable import PolyGateAdapters

/// 端口探测与真实 bind 的一致性测试。
final class PortProbeTests: XCTestCase {
    /// 监听中的端口必须报告为占用。
    func testBoundPortReportsNotFree() throws {
        let listener = try makeListener()
        defer { close(listener.descriptor) }
        XCTAssertFalse(PortProbe.isFree(port: Int(listener.port)))
    }

    /// 释放后的监听端口应恢复可用。
    func testClosedPortReportsFree() throws {
        let listener = try makeListener()
        let port = Int(listener.port)
        close(listener.descriptor)
        XCTAssertTrue(PortProbe.isFree(port: port))
    }

    /// 超出端口范围时保守返回可用，交由真实 bind 报错。
    func testOutOfRangePortIsConservativelyFree() {
        XCTAssertTrue(PortProbe.isFree(port: -1))
        XCTAssertTrue(PortProbe.isFree(port: 70_000))
    }

    /// 创建绑定在 127.0.0.1 随机端口上的监听 socket。
    private func makeListener() throws -> (descriptor: Int32, port: UInt16) {
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(descriptor, 0)
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = 0
        address.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        let bindResult = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { socketAddress in
                Darwin.bind(descriptor, socketAddress, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        XCTAssertEqual(bindResult, 0)
        var bound = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameResult = withUnsafeMutablePointer(to: &bound) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { socketAddress in
                getsockname(descriptor, socketAddress, &length)
            }
        }
        XCTAssertEqual(nameResult, 0)
        XCTAssertEqual(listen(descriptor, 1), 0)
        return (descriptor, UInt16(bigEndian: bound.sin_port))
    }
}
