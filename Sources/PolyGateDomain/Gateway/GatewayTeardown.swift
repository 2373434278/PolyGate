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
    /// SIGKILL 等待按整秒向上取整的秒数。
    private static let sigkillWaitSeconds = (sigkillWaitMilliseconds + 999) / 1000
    /// App 退出时等待全部根调用收尾的秒数；由四个阶段等待（SIGKILL 向上取整）加 1 秒余量派生，
    /// 确保优雅收尾阶梯能在硬杀兜底前走完，调整任一阶段常量时该关系自动保持。
    public static let appShutdownSeconds =
        cancelWaitSeconds + stdinCloseWaitSeconds + terminateWaitSeconds + sigkillWaitSeconds + 1
}
