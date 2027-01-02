import Foundation
import PolyGateCore
import PolyGateDomain

/// 基于当前进程编译架构提供宿主 CPU 架构（Rosetta 进程中为 `x86_64` → `x64`）。
public struct HostArchitecture: HostArchitectureProviding {
    /// 创建架构提供者。
    public init() {}

    /// 返回当前进程架构；不支持的架构抛 `RUNTIME_ARCH_UNSUPPORTED`。
    public func currentArchitecture() throws -> BunRuntimeArchitecture {
        #if arch(arm64)
        return .arm64
        #elseif arch(x86_64)
        return .x64
        #else
        throw RuntimeManagementError(
            code: .archUnsupported,
            message: "当前进程架构不在托管 Bun 支持范围内"
        )
        #endif
    }
}
