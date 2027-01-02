import Foundation
import os

/// 以非陷阱方式定位 PolyGateUI 的资源包，避免资源包缺失时 `Bundle.module` 触发 `fatalError`。
enum PGResourceBundle {
    /// 当前包名与目标名组合出的 SwiftPM 资源包文件名。
    private static let bundleName = "PolyGate_PolyGateUI"
    /// 资源包解析失败的日志记录器。
    private static let logger = Logger(subsystem: "dev.polygate.app", category: "resources")

    /// 解析到的资源包；找不到时回退到 `Bundle.main`，由调用方按资源缺失处理。
    static let bundle: Bundle = resolve()

    private final class BundleToken {}

    private static func resolve() -> Bundle {
        let mainBundle = Bundle.main
        let tokenBundle = Bundle(for: BundleToken.self)
        let bundleFileName = "\(bundleName).bundle"
        let candidates: [URL?] = [
            mainBundle.resourceURL?.appendingPathComponent(bundleFileName),
            mainBundle.bundleURL.appendingPathComponent(bundleFileName),
            mainBundle.bundleURL.deletingLastPathComponent().appendingPathComponent(bundleFileName),
            tokenBundle.resourceURL?.appendingPathComponent(bundleFileName),
            tokenBundle.resourceURL?.deletingLastPathComponent().appendingPathComponent(bundleFileName),
            tokenBundle.bundleURL.deletingLastPathComponent().appendingPathComponent(bundleFileName),
            mainBundle.resourceURL?.deletingLastPathComponent().appendingPathComponent(bundleFileName)
        ]
        for candidate in candidates.compactMap({ $0 }) {
            if let bundle = Bundle(url: candidate) {
                return bundle
            }
        }
        if let bundle = Bundle.allBundles.first(where: { $0.bundleURL.lastPathComponent == bundleFileName }) {
            return bundle
        }
        let attemptedPaths = candidates.compactMap { $0?.path }.joined(separator: ", ")
        logger.fault("PolyGateUI resource bundle \(bundleFileName, privacy: .public) not found; tried \(attemptedPaths, privacy: .public)")
        return mainBundle
    }
}
