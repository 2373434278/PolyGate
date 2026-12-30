import Foundation
import os

/// 通过登录 shell 解析用户 PATH：
/// `/bin/zsh -lc 'printf "__POLYGATE_PATH__%s\0" "$PATH"'`，2 秒超时；
/// 只取 `__POLYGATE_PATH__` 之后到 NUL 终止符的文本；标记或终止符缺失、超时均回退到固定默认值。
public enum LoginShellPath {
    /// 登录 shell 解析失败或 PATH 为空时使用的固定默认 PATH。
    public static let fallback = "/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin:/usr/local/bin"
    /// 包裹 `$PATH` 输出的标记，用于与 shell 启动时可能打印的其他文本区分。
    static let marker = "__POLYGATE_PATH__"
    private static let logger = Logger(subsystem: "dev.polygate.app", category: "login-shell")

    /// 跨线程收集登录 shell stdout 的线程安全容器；`readabilityHandler` 与解析线程共享它。
    private final class OutputBox: @unchecked Sendable {
        private let lock = NSLock()
        private var data = Data()

        /// 在锁内追加读取到的字节块。
        func append(_ chunk: Data) {
            lock.lock()
            defer { lock.unlock() }
            data.append(chunk)
        }

        /// 返回当前已收集数据的一份快照。
        func snapshot() -> Data {
            lock.lock()
            defer { lock.unlock() }
            return data
        }
    }

    /// 同步解析（供 App 启动时在后台 Task 中调用一次）。
    public static func resolve(timeout: Duration = .seconds(2)) -> String {
        let seconds = durationToSeconds(timeout)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/zsh")
        process.arguments = ["-lc", "printf \"\(marker)%s\\0\" \"$PATH\""]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            logger.debug("login shell failed to launch: \(error.localizedDescription, privacy: .public)")
            return fallback
        }

        let box = OutputBox()
        let eof = DispatchSemaphore(value: 0)
        let readHandle = pipe.fileHandleForReading
        readHandle.readabilityHandler = { handle in
            let chunk = handle.availableData
            if chunk.isEmpty {
                handle.readabilityHandler = nil
                eof.signal()
            } else {
                box.append(chunk)
            }
        }

        let exited = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .utility).async {
            process.waitUntilExit()
            exited.signal()
        }

        if exited.wait(timeout: .now() + seconds) == .timedOut {
            // 先终止子进程，再等待读取端收尾；避免关闭仍在被 readabilityHandler 使用的句柄。
            if process.isRunning {
                process.terminate()
                if exited.wait(timeout: .now() + .milliseconds(200)) == .timedOut {
                    if process.isRunning, kill(process.processIdentifier, SIGKILL) != 0 {
                        logger.debug("login shell SIGKILL failed: errno \(errno, privacy: .public)")
                    }
                    _ = exited.wait(timeout: .now() + .milliseconds(300))
                }
            }
            _ = eof.wait(timeout: .now() + .milliseconds(250))
            readHandle.readabilityHandler = nil
            try? readHandle.close()
            logger.debug("login shell timed out")
            return fallback
        }

        // 终止符已到达时无需等待 EOF：后台子进程继承 stdout 时 EOF 可能永远不会到达。
        if !Self.hasCompletePath(in: box.snapshot()) {
            _ = eof.wait(timeout: .now() + .milliseconds(250))
        }
        readHandle.readabilityHandler = nil
        try? readHandle.close()
        let data = box.snapshot()
        let output = String(decoding: data, as: UTF8.self)
        guard let range = output.range(of: marker) else {
            logger.debug("login shell marker missing")
            return fallback
        }
        let rest = output[range.upperBound...]
        guard let terminator = rest.firstIndex(of: "\0") else {
            logger.debug("login shell PATH terminator missing")
            return fallback
        }
        let path = rest[..<terminator]
        guard !path.isEmpty else {
            logger.debug("login shell PATH empty")
            return fallback
        }
        return String(path)
    }

    /// 判断已收集数据是否包含标记及其后的 NUL 终止符（表示 PATH 已完整写出）。
    private static func hasCompletePath(in data: Data) -> Bool {
        let output = String(decoding: data, as: UTF8.self)
        guard let range = output.range(of: marker) else { return false }
        return output[range.upperBound...].firstIndex(of: "\0") != nil
    }

    /// 将 `Duration` 转换为秒（含 attoseconds 小数部分），用于 `DispatchTime` 超时计算。
    private static func durationToSeconds(_ duration: Duration) -> Double {
        let components = duration.components
        return Double(components.seconds) + Double(components.attoseconds) / 1e18
    }
}
