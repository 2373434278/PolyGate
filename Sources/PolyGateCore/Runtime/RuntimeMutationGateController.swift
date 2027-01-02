import Foundation

/// 调用协调器在独占变更闸门上的阻塞状态快照。
public struct ExclusiveMutationUsage: Sendable, Equatable {
    /// 活动调用数。
    public let active: Int
    /// 已预占但尚未消费的并发名额数。
    public let reserved: Int
    /// 正在创建或探测的会话数。
    public let probesInFlight: Int
    /// 正在关闭的会话数。
    public let sessionsClosing: Int
    /// 当前运行时切换/独占许可嵌套计数。
    public let runtimeSwitchDepth: Int

    /// 创建阻塞状态快照。
    public init(
        active: Int,
        reserved: Int,
        probesInFlight: Int,
        sessionsClosing: Int,
        runtimeSwitchDepth: Int
    ) {
        self.active = active
        self.reserved = reserved
        self.probesInFlight = probesInFlight
        self.sessionsClosing = sessionsClosing
        self.runtimeSwitchDepth = runtimeSwitchDepth
    }

    /// 是否存在需要等待排空的调用或会话收尾工作。
    public var hasDrainingWork: Bool {
        active > 0 || reserved > 0 || probesInFlight > 0 || sessionsClosing > 0
    }

    /// 是否已有其他运行时切换或独占变更许可持有。
    public var isSwitching: Bool {
        runtimeSwitchDepth > 0
    }
}

/// 运行时变更闸门所需的调用协调器能力。
public protocol RuntimeMutationGateCoordinating: AnyObject, Sendable {
    /// 尝试原子获取独占变更许可。
    func beginExclusiveMutation() async -> Bool
    /// 释放独占变更许可。
    func endExclusiveMutation() async
    /// 登记等待排空期间的调用准入暂停，阻止新的预占、探测与启动。
    func beginExclusiveMutationDeferral() async
    /// 结束等待排空期间的调用准入暂停；必须与一次 `beginExclusiveMutationDeferral` 配对。
    func endExclusiveMutationDeferral() async
    /// 查询当前阻塞状态。
    func exclusiveMutationUsage() async -> ExclusiveMutationUsage
}

extension InvocationCoordinator: RuntimeMutationGateCoordinating {}

/// 托管运行时状态切换的独占准入闸门：仅在无活动调用、无运行时切换时取得独占许可，
/// 持有期间阻止新调用并阻止其他托管变更。
///
/// 存在活动调用、预占名额、探测会话或正在关闭的会话时先等待其排空（最多
/// `maximumActiveInvocationDeferral`），超时返回 `.inUse`，取消返回 `.cancelled`；
/// 已有其他切换/独占许可持有或宿主动作阻塞时立即返回 `.busy`，不排队。
@MainActor
public final class RuntimeMutationGateController {
    /// 默认等待活动调用排空的最长时间；超时返回 `.inUse`，不无限排队。
    public static let defaultMaximumActiveInvocationDeferral: Duration = .seconds(60)
    /// 默认等待期间检查活动调用状态的间隔。
    public static let defaultDeferralPollInterval: Duration = .milliseconds(200)

    /// 等待活动调用排空的最长时间。
    public let maximumActiveInvocationDeferral: Duration
    /// 等待期间检查活动调用状态的间隔。
    public let deferralPollInterval: Duration

    /// 当前运行时依赖图对应的调用协调器。
    public var activeCoordinator: (any RuntimeMutationGateCoordinating)?
    /// 宿主是否处于引导或安装闸门探活中；返回 true 时立即 `.busy`。
    public var isHostWorkBlocked: @MainActor () -> Bool
    /// 宿主运行时是否被其他切换或独占许可锁定；返回 true 时立即 `.busy`。
    public var isHostRuntimeLocked: @MainActor () -> Bool
    /// 独占许可持有状态变化回调（由宿主镜像到自身锁定标记）。
    public var onMutationHoldChanged: @MainActor (Bool) -> Void

    /// 当前是否持有独占许可。
    public private(set) var isHoldingMutation = false

    /// 当前已持有独占许可的协调器；同一时刻最多一个。
    private var heldCoordinator: (any RuntimeMutationGateCoordinating)?
    /// 无运行时依赖图时仍持有独占租约的标记。
    private var heldWithoutCoordinator = false
    /// 当前独占租约代次；每次成功获取递增，用于拒绝过期租约的重复释放。
    private var holdGeneration: UInt64 = 0
    /// 当前时间提供者（测试注入）。
    private let now: @MainActor () -> ContinuousClock.Instant
    /// 等待步进实现（测试注入）。
    private let sleep: @MainActor (Duration) async throws -> Void

    /// 创建闸门控制器。
    /// - Parameters:
    ///   - maximumActiveInvocationDeferral: 等待活动调用排空的最长时间。
    ///   - deferralPollInterval: 等待期间的轮询间隔。
    ///   - now: 当前时间提供者。
    ///   - sleep: 等待实现。
    public init(
        maximumActiveInvocationDeferral: Duration = RuntimeMutationGateController
            .defaultMaximumActiveInvocationDeferral,
        deferralPollInterval: Duration = RuntimeMutationGateController.defaultDeferralPollInterval,
        now: @escaping @MainActor () -> ContinuousClock.Instant = { ContinuousClock.now },
        sleep: @escaping @MainActor (Duration) async throws -> Void = {
            try await Task.sleep(for: $0)
        }
    ) {
        self.maximumActiveInvocationDeferral = maximumActiveInvocationDeferral
        self.deferralPollInterval = deferralPollInterval
        self.now = now
        self.sleep = sleep
        self.isHostWorkBlocked = { false }
        self.isHostRuntimeLocked = { false }
        self.onMutationHoldChanged = { _ in }
    }

    /// 尝试取得独占变更许可；无运行时依赖图时仍持有闸门，调用方必须释放租约，否则后续获取返回 `.busy`。
    /// - Returns: 获取结果；成功时调用方必须释放租约。
    public func acquire() async -> ManagedRuntimeMutationGateResult {
        let deadline = now() + maximumActiveInvocationDeferral
        var deferredCoordinator: (any RuntimeMutationGateCoordinating)?
        func endDeferral() async {
            guard let deferred = deferredCoordinator else { return }
            deferredCoordinator = nil
            await deferred.endExclusiveMutationDeferral()
        }
        while true {
            if Task.isCancelled {
                await endDeferral()
                return .cancelled
            }
            if isHostWorkBlocked() || isHostRuntimeLocked() {
                await endDeferral()
                return .busy
            }
            if heldCoordinator != nil || heldWithoutCoordinator || isHoldingMutation {
                await endDeferral()
                return .busy
            }
            guard let coordinator = activeCoordinator else {
                await endDeferral()
                heldWithoutCoordinator = true
                isHoldingMutation = true
                holdGeneration &+= 1
                let generation = holdGeneration
                onMutationHoldChanged(true)
                return .acquired(ManagedRuntimeMutationLease { [weak self] in
                    await self?.releaseWithoutCoordinator(generation: generation)
                })
            }
            if await coordinator.beginExclusiveMutation() {
                await endDeferral()
                if Task.isCancelled {
                    await coordinator.endExclusiveMutation()
                    return .cancelled
                }
                if heldCoordinator != nil || heldWithoutCoordinator || isHostWorkBlocked() || isHostRuntimeLocked() {
                    await coordinator.endExclusiveMutation()
                    return .busy
                }
                heldCoordinator = coordinator
                isHoldingMutation = true
                holdGeneration &+= 1
                let generation = holdGeneration
                onMutationHoldChanged(true)
                return .acquired(ManagedRuntimeMutationLease { [weak self] in
                    await self?.release(coordinator, generation: generation)
                })
            }
            if deferredCoordinator !== coordinator {
                await endDeferral()
                await coordinator.beginExclusiveMutationDeferral()
                deferredCoordinator = coordinator
            }
            let usage = await coordinator.exclusiveMutationUsage()
            if usage.isSwitching {
                await endDeferral()
                return .busy
            }
            if now() >= deadline {
                await endDeferral()
                return .inUse
            }
            // 排空工作可能刚在快照前完成；重试获取而不是误报忙碌。
            if !usage.hasDrainingWork {
                continue
            }
            do {
                try await sleep(deferralPollInterval)
            } catch {
                await endDeferral()
                return .cancelled
            }
        }
    }

    /// 释放独占许可；重复释放、错配协调器或过期代次为空操作。
    /// - Parameters:
    ///   - coordinator: 申请时绑定的调用协调器。
    ///   - generation: 申请时生成的租约代次。
    public func release(_ coordinator: any RuntimeMutationGateCoordinating, generation: UInt64) async {
        guard heldCoordinator === coordinator, holdGeneration == generation else { return }
        heldCoordinator = nil
        await coordinator.endExclusiveMutation()
        isHoldingMutation = false
        onMutationHoldChanged(false)
    }

    /// 释放无协调器租约；重复释放或过期代次为空操作。
    /// - Parameter generation: 申请时生成的租约代次。
    private func releaseWithoutCoordinator(generation: UInt64) {
        guard heldWithoutCoordinator, holdGeneration == generation else { return }
        heldWithoutCoordinator = false
        isHoldingMutation = false
        onMutationHoldChanged(false)
    }
}
