import Foundation

/// 进程取消/退出收尾的固定时序常量，供 ACP 会话、协调器关机与设置页展示共用。
public enum GatewayTeardown {
    /// 取消后等待 prompt 会话收尾的最长秒数。
    public static let cancelWaitSeconds = 2
    /// 关闭 stdin 后等待进程退出的秒数。
    public static let stdinCloseWaitSeconds = 1
    /// 发送 SIGTERM 后等待进程退出的秒数。
    public static let terminateWaitSeconds = 1
    /// 发送 SIGKILL 后等待进程退出的毫秒数。
    public static let sigkillWaitMilliseconds = 300
    /// App 退出时等待全部根调用收尾的秒数；严格大于各阶段等待之和（含 SIGKILL 余量），
    /// 确保优雅收尾阶梯能在硬杀兜底前走完。
    public static let appShutdownSeconds = cancelWaitSeconds + stdinCloseWaitSeconds + terminateWaitSeconds + 1
}
