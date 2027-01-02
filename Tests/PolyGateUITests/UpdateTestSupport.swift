import Foundation
import XCTest
import PolyGateCore
import PolyGateDomain
@testable import PolyGateUI

/// 可手动控制可用性（开合或阻塞）并通过租约记录释放的测试闸门。
final class UpdateTestGate: @unchecked Sendable {
    private enum Mode: Sendable {
        case open
        case busy
        case blocked
    }

    private let lock = NSLock()
    private var mode: Mode
    /// 只弱引用当前租约；调用方丢弃租约时租约自动释放并清理。
    private weak var currentLease: UpdateInstallLease?
    private var releaseCountValue = 0

    init(isOpen: Bool) {
        self.mode = isOpen ? .open : .busy
    }

    /// 返回当前可用性；开启时创建（或复用仍存活的）安装租约。
    var availability: UpdateInstallAvailability {
        lock.lock()
        defer { lock.unlock() }
        switch mode {
        case .busy:
            return .busy
        case .blocked:
            return .blocked
        case .open:
            if let currentLease {
                return .available(currentLease)
            }
            let lease = UpdateInstallLease { [weak self] in
                guard let self else { return }
                self.noteLeaseRelease()
            }
            currentLease = lease
            return .available(lease)
        }
    }

    /// 已记录的租约释放次数。
    var releaseCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return releaseCountValue
    }

    func set(isOpen: Bool) {
        lock.lock()
        mode = isOpen ? .open : .busy
        if !isOpen {
            currentLease = nil
        }
        lock.unlock()
    }

    func setAvailability(_ newValue: UpdateInstallAvailability) {
        lock.lock()
        switch newValue {
        case .available:
            mode = .open
        case .busy:
            mode = .busy
            currentLease = nil
        case .blocked:
            mode = .blocked
            currentLease = nil
        }
        lock.unlock()
    }

    private func noteLeaseRelease() {
        lock.lock()
        releaseCountValue += 1
        currentLease = nil
        lock.unlock()
    }
}

/// 记录控制器回调（重启请求与 toast）的 MainActor 记录器。
@MainActor
final class UpdateTestRecorder {
    var relaunchCount = 0
    var releaseCount = 0
    var toasts: [(text: String, kind: ToastKind)] = []

    func noteRelaunch() {
        relaunchCount += 1
    }

    func noteRelease() {
        releaseCount += 1
    }

    func noteToast(_ text: String, _ kind: ToastKind) {
        toasts.append((text: text, kind: kind))
    }
}

/// 内存更新服务替身：可配置发布版本、暂存/安装错误与上次安装结果，并记录调用次数。
actor FakeAppUpdateService: AppUpdateServicing {
    nonisolated let currentVersion: AppVersion?
    nonisolated let installSupport: UpdateInstallSupport

    private var release: UpdateRelease?
    private var stagingError: AppUpdateError?
    private var installError: AppUpdateError?
    private var installResult: UpdateInstallResult?
    private var readResultDelay: Duration?
    private var resultAvailabilityCountdown = 0

    private(set) var latestReleaseCallCount = 0
    private(set) var stageCallCount = 0
    private(set) var installCallCount = 0
    private(set) var readResultCallCount = 0
    private(set) var clearResultCallCount = 0
    private(set) var discardCallCount = 0
    private(set) var lastInstalledProcessID: Int32?

    init(
        currentVersion: AppVersion? = AppVersion("0.1.0"),
        installSupport: UpdateInstallSupport = .supported,
        releaseVersion: AppVersion? = nil
    ) {
        self.currentVersion = currentVersion
        self.installSupport = installSupport
        if let releaseVersion {
            self.release = Self.makeRelease(version: releaseVersion)
        }
    }

    static func makeRelease(version: AppVersion) -> UpdateRelease {
        let base = URL(fileURLWithPath: "/tmp/polygate-update-tests/v\(version)", isDirectory: true)
        return UpdateRelease(
            version: version,
            assetURL: base.appendingPathComponent("PolyGate-\(version)-macos-universal.zip"),
            checksumURL: base.appendingPathComponent("SHA256SUMS.txt"),
            assetSize: 42
        )
    }

    func setRelease(_ release: UpdateRelease?) {
        self.release = release
    }

    func setStagingError(_ error: AppUpdateError?) {
        stagingError = error
    }

    func setInstallError(_ error: AppUpdateError?) {
        installError = error
    }

    func setInstallResult(_ result: UpdateInstallResult?, availableAfterAttempts: Int = 0) {
        installResult = result
        resultAvailabilityCountdown = availableAfterAttempts
    }

    /// 设置读取安装结果前的延迟，用于并发时序测试。
    func setReadResultDelay(_ delay: Duration?) {
        readResultDelay = delay
    }

    func latestRelease() async throws -> UpdateRelease {
        latestReleaseCallCount += 1
        guard let release else {
            throw AppUpdateError.invalidRelease("测试未配置发布信息")
        }
        return release
    }

    func stage(_ release: UpdateRelease) async throws -> StagedUpdate {
        stageCallCount += 1
        if let stagingError {
            throw stagingError
        }
        return StagedUpdate(
            version: release.version,
            applicationURL: URL(fileURLWithPath: "/tmp/polygate-update-tests/PolyGate.app")
        )
    }

    func install(_ update: StagedUpdate, currentProcessID: Int32) async throws {
        installCallCount += 1
        lastInstalledProcessID = currentProcessID
        if let installError {
            throw installError
        }
    }

    func readInstallResult() async -> UpdateInstallResult? {
        readResultCallCount += 1
        if let readResultDelay {
            try? await Task.sleep(for: readResultDelay)
        }
        if resultAvailabilityCountdown > 0 {
            resultAvailabilityCountdown -= 1
            return nil
        }
        return installResult
    }

    func clearInstallResult() async {
        clearResultCallCount += 1
        installResult = nil
    }

    func discardPreparedUpdate() async {
        discardCallCount += 1
    }
}

/// 创建隔离的 UserDefaults；`automatic` 为 nil 时保持未写入状态。
func makeUpdateDefaults(automatic: Bool? = nil) -> UserDefaults {
    let suiteName = "PolyGateUpdateTests.\(UUID().uuidString)"
    guard let defaults = UserDefaults(suiteName: suiteName) else {
        fatalError("无法创建测试 UserDefaults")
    }
    defaults.removePersistentDomain(forName: suiteName)
    if let automatic {
        defaults.set(automatic, forKey: UpdateController.automaticUpdatesKey)
    }
    return defaults
}

/// 轮询等待条件成立，超时则让测试失败。
@MainActor
func waitForUpdateCondition(
    timeout: Duration = .seconds(2),
    file: StaticString = #filePath,
    line: UInt = #line,
    _ condition: @MainActor () async -> Bool
) async {
    let deadline = ContinuousClock.now + timeout
    while ContinuousClock.now < deadline {
        if await condition() {
            return
        }
        try? await Task.sleep(for: .milliseconds(5))
    }
    XCTFail("等待更新条件超时", file: file, line: line)
}
