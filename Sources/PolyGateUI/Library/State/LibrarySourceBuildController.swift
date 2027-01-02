import Foundation
import Observation
import PolyGateCore
import PolyGateDomain

/// 源码构建与安装的状态与生命周期：持有各资源的构建阶段，并编排构建、探测与失败映射。
@MainActor
@Observable
final class LibrarySourceBuildController {
    /// 构建器（正式编译 Go 源码，测试注入桩）。
    private let builder: any LibrarySourceBuilding
    /// 各资源的源码构建状态（item id → 阶段 / 失败 / 完成时间）。
    private(set) var phases: [String: LibrarySourceBuildPhase] = [:]

    /// 创建源码构建控制器。
    init(builder: any LibrarySourceBuilding) {
        self.builder = builder
    }

    /// 某个资源当前的源码构建状态；非源码构建项或尚未构建时为 nil。
    func phase(for item: LibraryItem) -> LibrarySourceBuildPhase? {
        phases[item.id]
    }

    /// 该资源当前是否处于源码构建流程中（`phases` 为 `.running`）。
    func isBuilding(_ item: LibraryItem) -> Bool {
        phases[item.id]?.isRunning == true
    }

    /// 后台下载源码、编译并安装到托管 Agents 目录；同一资源的并发构建会被拒绝（返回 nil）。
    /// 成功后调用 `redetectSystemAgents`（在独立于调用方取消状态的非结构化任务中执行，避免调用方取消导致重新探测被跳过）并置为 `.completed`；`LibrarySourceBuildFailure` 原样映射为 `.failed`；
    /// 其他异常复用当前正在执行的阶段映射为 `.commandFailed(exitCode: -1)`；任务取消不算构建失败（异常路径在 `Task.isCancelled` 时同样按取消处理），恢复进入构建前的阶段并返回 nil。
    @discardableResult
    func buildAndInstall(
        _ item: LibraryItem,
        redetectSystemAgents: @escaping @MainActor () async -> Void
    ) async -> Result<SourceBuildInstalledBinaries, LibrarySourceBuildFailure>? {
        guard let spec = item.sourceBuildSpec else { return nil }
        guard !isBuilding(item) else { return nil }
        let itemID = item.id
        let previousPhase = phases[itemID]
        phases[itemID] = .running(.checkingToolchain)
        do {
            let binaries = try await builder.buildAndInstall(spec: spec) { [weak self] phase in
                self?.phases[itemID] = phase
            }
            await Task { await redetectSystemAgents() }.value
            phases[itemID] = .completed(Date())
            return .success(binaries)
        } catch is CancellationError {
            phases[itemID] = previousPhase
            return nil
        } catch let failure as LibrarySourceBuildFailure {
            if Task.isCancelled {
                phases[itemID] = previousPhase
                return nil
            }
            phases[itemID] = .failed(failure)
            return .failure(failure)
        } catch {
            if Task.isCancelled {
                phases[itemID] = previousPhase
                return nil
            }
            let stage = phases[itemID]?.runningStage ?? .checkingToolchain
            let failure = LibrarySourceBuildFailure.commandFailed(
                stage: stage,
                exitCode: -1,
                output: SensitiveText.redacted(error.localizedDescription)
            )
            phases[itemID] = .failed(failure)
            return .failure(failure)
        }
    }
}
