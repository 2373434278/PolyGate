import Foundation
import PolyGateCore
import PolyGateDomain

/// 安装辅助脚本的落盘、启动与结果文件解析；不改动应用包本身，替换由脚本在旧进程退出后完成。
public struct UpdateInstaller: Sendable {
    private static let shellPath = "/bin/sh"

    private let workspace: UpdateWorkspace

    /// 使用更新工作区路径创建安装器。
    /// - Parameter workspace: 更新文件路径约定。
    public init(workspace: UpdateWorkspace) {
        self.workspace = workspace
    }

    /// 写入唯一命名的辅助脚本并启动；不等待脚本退出。
    ///
    /// 启动前再次确认目标父目录可写与暂存应用存在。脚本继承当前环境（含 `POLYGATE_DATA_DIR`），
    /// 标准输入接空设备，stdout/stderr 写入 `updates/install.log`。
    ///
    /// - Parameters:
    ///   - update: 已校验的暂存更新。
    ///   - targetAppURL: 当前运行的 `.app` 路径（保留用户重命名后的目标）。
    ///   - currentProcessID: 当前进程 PID，脚本会等待它退出后替换。
    /// - Throws: `AppUpdateError.unsupported`、`.io` 或 `.installer`。
    public func install(_ update: StagedUpdate, targetAppURL: URL, currentProcessID: Int32) throws {
        let fm = FileManager.default
        guard fm.fileExists(atPath: update.applicationURL.path) else {
            throw AppUpdateError.io("暂存应用不存在: \(update.applicationURL.path)")
        }
        let targetParent = targetAppURL.deletingLastPathComponent()
        guard fm.isWritableFile(atPath: targetParent.path) else {
            throw AppUpdateError.unsupported
        }
        try workspace.ensureRootDirectory()

        let scriptURL = workspace.helperScriptURL(id: UUID())
        do {
            try UpdateInstallHelperScript.source.write(to: scriptURL, atomically: true, encoding: .utf8)
            try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: scriptURL.path)
        } catch {
            try? fm.removeItem(at: scriptURL)
            throw AppUpdateError.io("无法写入安装辅助脚本: \(error.localizedDescription)")
        }

        let logURL = workspace.logURL
        if fm.fileExists(atPath: logURL.path) {
            try? fm.removeItem(at: logURL)
        }
        // 清理上次残留结果与确认标记，保证结果文件只可能由本次安装脚本写入。
        if fm.fileExists(atPath: workspace.resultURL.path) {
            do {
                try fm.removeItem(at: workspace.resultURL)
            } catch {
                try? fm.removeItem(at: scriptURL)
                throw AppUpdateError.io("无法清理残留安装结果: \(error.localizedDescription)")
            }
        }
        if fm.fileExists(atPath: workspace.confirmationURL.path) {
            try? fm.removeItem(at: workspace.confirmationURL)
        }
        guard fm.createFile(atPath: logURL.path, contents: nil),
              let logHandle = try? FileHandle(forWritingTo: logURL) else {
            try? fm.removeItem(at: scriptURL)
            throw AppUpdateError.io("无法创建安装日志: \(logURL.path)")
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: Self.shellPath)
        process.arguments = [
            scriptURL.path,
            update.applicationURL.path,
            targetAppURL.path,
            String(currentProcessID),
            workspace.resultURL.path,
            update.version.description
        ]
        process.currentDirectoryURL = workspace.rootURL
        process.environment = ProcessInfo.processInfo.environment
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = logHandle
        process.standardError = logHandle
        do {
            try process.run()
        } catch {
            try? logHandle.close()
            try? fm.removeItem(at: scriptURL)
            throw AppUpdateError.installer("无法启动安装辅助程序: \(error.localizedDescription)")
        }
        try? logHandle.close()
        // 新脚本已启动后再清理旧脚本，避免覆盖仍在收尾的旧辅助进程。
        workspace.removeOtherHelperScripts(keeping: scriptURL)
    }

    /// 解析 `install-result.txt`；格式损坏时删除文件并返回 `nil`。
    /// - Returns: 安装结果，或文件不存在/损坏时的 `nil`。
    public func readInstallResult() -> UpdateInstallResult? {
        let fm = FileManager.default
        let url = workspace.resultURL
        guard fm.fileExists(atPath: url.path) else { return nil }
        guard let data = try? Data(contentsOf: url),
              let text = String(data: data, encoding: .utf8) else {
            try? fm.removeItem(at: url)
            return nil
        }
        var lines = text
            .components(separatedBy: "\n")
            .map { line in line.hasSuffix("\r") ? String(line.dropLast()) : line }
        while lines.last == "" {
            lines.removeLast()
        }
        if lines.count == 2,
           lines[0] == "success",
           let version = AppVersion(lines[1]) {
            return UpdateInstallResult(version: version, outcome: .success)
        }
        if lines.count == 3,
           lines[0] == "failure",
           let version = AppVersion(lines[1]),
           !lines[2].isEmpty {
            let failure = UpdateInstallFailure(rawValue: lines[2]) ?? .unknown
            return UpdateInstallResult(version: version, outcome: .failure(failure))
        }
        try? fm.removeItem(at: url)
        return nil
    }

    /// 删除安装结果文件；启动确认标记由安装脚本与下一次安装负责清理，避免与确认轮询竞态。
    public func clearInstallResult() {
        try? FileManager.default.removeItem(at: workspace.resultURL)
    }

    /// 删除整个暂存目录（`updates/staging/`）；确认标记留给安装脚本判断，避免提前删除导致误回滚。
    public func discardPreparedUpdate() {
        workspace.removeStagingDirectory()
    }
}
