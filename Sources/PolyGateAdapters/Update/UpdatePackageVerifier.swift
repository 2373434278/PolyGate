import Foundation
import PolyGateCore
import PolyGateDomain

/// 更新包本地校验器：哈希、解压、Info.plist、架构与代码签名。
///
/// 不执行下载包内的任何代码；所有子进程都以固定绝对路径与参数数组直接启动，不经过 shell。
public struct UpdatePackageVerifier: Sendable {
    private static let dittoPath = "/usr/bin/ditto"
    private static let lipoPath = "/usr/bin/lipo"
    private static let codesignPath = "/usr/bin/codesign"
    private static let bundleIdentifier = "dev.polygate.app"
    private static let appBundleName = "PolyGate.app"

    /// 创建校验器（无状态）。
    public init() {}

    /// 按固定顺序校验暂存 zip 并返回解压出的应用路径。
    ///
    /// 1. zip SHA-256 与期望值比较；
    /// 2. `ditto -x -k` 解压并确认根目录下存在 `PolyGate.app`；
    /// 3. 直接解析 `Contents/Info.plist`（bundle id、目标版本、可执行文件、最低系统版本）；
    /// 4. `lipo -archs` 必须包含当前进程架构；
    /// 5. `codesign --verify --deep --strict` 退出码为 0。
    ///
    /// - Parameters:
    ///   - zipURL: 已下载的 zip。
    ///   - expectedHash: `SHA256SUMS.txt` 期望的小写 SHA-256。
    ///   - extractionDirectory: 本次解压目标目录（调用方确保位于版本暂存目录内）。
    ///   - targetVersion: 目标版本。
    /// - Returns: 解压并通过校验的 `PolyGate.app` 路径。
    /// - Throws: `AppUpdateError.checksumMismatch`、`.invalidPackage`、`.incompatibleSystem`、`.io`。
    public func verify(
        zipURL: URL,
        expectedHash: String,
        extractionDirectory: URL,
        targetVersion: AppVersion
    ) throws -> URL {
        let fm = FileManager.default
        try Task.checkCancellation()

        // 1. 哈希校验
        let actualHash = try UpdateChecksums.sha256Hex(of: zipURL)
        guard actualHash.lowercased() == expectedHash.lowercased() else {
            throw AppUpdateError.checksumMismatch
        }
        try Task.checkCancellation()

        // 2. 解压并检查根结构
        if fm.fileExists(atPath: extractionDirectory.path) {
            do {
                try fm.removeItem(at: extractionDirectory)
            } catch {
                throw AppUpdateError.io("无法清理旧解压目录: \(error.localizedDescription)")
            }
        }
        let ditto = try runProcess(
            executable: Self.dittoPath,
            arguments: ["-x", "-k", zipURL.path, extractionDirectory.path],
            captureOutput: false
        )
        guard ditto.status == 0 else {
            throw AppUpdateError.invalidPackage("ditto 解压失败 (exit \(ditto.status))")
        }
        let appURL = extractionDirectory.appendingPathComponent(Self.appBundleName, isDirectory: true)
        var appIsDirectory: ObjCBool = false
        guard fm.fileExists(atPath: appURL.path, isDirectory: &appIsDirectory),
              appIsDirectory.boolValue else {
            throw AppUpdateError.invalidPackage("压缩包根目录缺少 PolyGate.app")
        }
        if try isSymbolicLink(appURL, fm: fm) {
            throw AppUpdateError.invalidPackage("PolyGate.app 不能是符号链接")
        }
        try Task.checkCancellation()

        // 3. 直接解析 Info.plist
        let plistURL = appURL.appendingPathComponent("Contents/Info.plist")
        guard fm.fileExists(atPath: plistURL.path),
              let plistData = try? Data(contentsOf: plistURL) else {
            throw AppUpdateError.invalidPackage("缺少 Contents/Info.plist")
        }
        let plistObject: Any
        do {
            plistObject = try PropertyListSerialization.propertyList(
                from: plistData,
                options: [],
                format: nil
            )
        } catch {
            throw AppUpdateError.invalidPackage("Info.plist 解析失败: \(error.localizedDescription)")
        }
        guard let plist = plistObject as? [String: Any] else {
            throw AppUpdateError.invalidPackage("Info.plist 顶层不是字典")
        }
        guard let bundleID = plist["CFBundleIdentifier"] as? String,
              bundleID == Self.bundleIdentifier else {
            throw AppUpdateError.invalidPackage("CFBundleIdentifier 不匹配")
        }
        guard let versionString = plist["CFBundleShortVersionString"] as? String,
              let packageVersion = AppVersion(versionString),
              packageVersion == targetVersion else {
            throw AppUpdateError.invalidPackage("CFBundleShortVersionString 与目标版本不匹配")
        }
        guard let executableName = plist["CFBundleExecutable"] as? String,
              !executableName.isEmpty,
              !executableName.contains("/"),
              executableName != ".",
              executableName != ".." else {
            throw AppUpdateError.invalidPackage("CFBundleExecutable 非法")
        }
        let executableURL = appURL
            .appendingPathComponent("Contents/MacOS", isDirectory: true)
            .appendingPathComponent(executableName)
        var executableIsDirectory: ObjCBool = false
        guard fm.fileExists(atPath: executableURL.path, isDirectory: &executableIsDirectory),
              !executableIsDirectory.boolValue,
              fm.isExecutableFile(atPath: executableURL.path) else {
            throw AppUpdateError.invalidPackage("Contents/MacOS/\(executableName) 缺失或不可执行")
        }
        if try isSymbolicLink(executableURL, fm: fm) {
            throw AppUpdateError.invalidPackage("更新包可执行文件不能是符号链接")
        }
        guard let minSystemString = plist["LSMinimumSystemVersion"] as? String,
              let minimumSystem = Self.parseSystemVersion(minSystemString) else {
            throw AppUpdateError.invalidPackage("LSMinimumSystemVersion 缺失或格式非法")
        }
        let os = ProcessInfo.processInfo.operatingSystemVersion
        let currentSystem = (os.majorVersion, max(os.minorVersion, 0), max(os.patchVersion, 0))
        guard Self.compareSystemVersions(minimumSystem, currentSystem) != .orderedDescending else {
            throw AppUpdateError.incompatibleSystem(
                "要求 macOS \(minSystemString)，当前为 \(currentSystem.0).\(currentSystem.1).\(currentSystem.2)"
            )
        }

        // 4. 处理器架构
        try Task.checkCancellation()
        let lipo = try runProcess(
            executable: Self.lipoPath,
            arguments: ["-archs", executableURL.path],
            captureOutput: true
        )
        guard lipo.status == 0 else {
            throw AppUpdateError.invalidPackage(
                "无法读取更新包可执行文件架构 (exit \(lipo.status): \(lipo.output))"
            )
        }
        let architectures = lipo.output
            .split(whereSeparator: { $0.isWhitespace })
            .map(String.init)
        guard let requiredArchitecture = Self.currentArchitecture,
              architectures.contains(requiredArchitecture) else {
            let found = architectures.joined(separator: ", ")
            let required = Self.currentArchitecture ?? "unknown"
            throw AppUpdateError.incompatibleSystem("更新包架构（\(found)）不包含当前架构 \(required)")
        }

        // 5. 代码签名校验
        try Task.checkCancellation()
        let codesign = try runProcess(
            executable: Self.codesignPath,
            arguments: ["--verify", "--deep", "--strict", appURL.path],
            captureOutput: false
        )
        guard codesign.status == 0 else {
            throw AppUpdateError.invalidPackage("codesign 校验失败 (exit \(codesign.status))")
        }
        return appURL
    }

    // MARK: - 子进程与系统版本

    private struct ProcessOutcome {
        let status: Int32
        let output: String
    }

    /// 以文件属性判断路径是否为符号链接；属性读取失败视为校验失败。
    private func isSymbolicLink(_ url: URL, fm: FileManager) throws -> Bool {
        do {
            let attributes = try fm.attributesOfItem(atPath: url.path)
            return (attributes[.type] as? FileAttributeType) == .typeSymbolicLink
        } catch {
            throw AppUpdateError.invalidPackage(
                "无法读取 \(url.lastPathComponent) 文件属性: \(error.localizedDescription)"
            )
        }
    }

    /// 以固定绝对路径启动子进程并等待退出；不经过 shell。
    private func runProcess(
        executable: String,
        arguments: [String],
        captureOutput: Bool
    ) throws -> ProcessOutcome {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        let pipe: Pipe?
        if captureOutput {
            let outputPipe = Pipe()
            process.standardOutput = outputPipe
            process.standardError = outputPipe
            pipe = outputPipe
        } else {
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            pipe = nil
        }
        do {
            try process.run()
        } catch {
            throw AppUpdateError.io("无法启动 \(executable): \(error.localizedDescription)")
        }
        let data = pipe?.fileHandleForReading.readDataToEndOfFile() ?? Data()
        process.waitUntilExit()
        return ProcessOutcome(
            status: process.terminationStatus,
            output: String(decoding: data, as: UTF8.self)
        )
    }

    /// 当前进程编译架构对应的 lipo 架构名。
    private static var currentArchitecture: String? {
        #if arch(arm64)
        return "arm64"
        #elseif arch(x86_64)
        return "x86_64"
        #else
        return nil
        #endif
    }

    /// 解析最多三段的系统版本号；缺段按 0 补全，拒绝空段与非数字。
    private static func parseSystemVersion(_ raw: String) -> (Int, Int, Int)? {
        let parts = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .split(separator: ".", omittingEmptySubsequences: false)
        guard (1...3).contains(parts.count) else { return nil }
        var numbers = [0, 0, 0]
        for (index, part) in parts.enumerated() {
            guard !part.isEmpty,
                  part.allSatisfy({ $0.isASCII && $0.isNumber }),
                  let value = Int(part) else {
                return nil
            }
            numbers[index] = value
        }
        return (numbers[0], numbers[1], numbers[2])
    }

    /// 比较两个三段系统版本号。
    private static func compareSystemVersions(
        _ lhs: (Int, Int, Int),
        _ rhs: (Int, Int, Int)
    ) -> ComparisonResult {
        if lhs.0 != rhs.0 { return lhs.0 < rhs.0 ? .orderedAscending : .orderedDescending }
        if lhs.1 != rhs.1 { return lhs.1 < rhs.1 ? .orderedAscending : .orderedDescending }
        if lhs.2 != rhs.2 { return lhs.2 < rhs.2 ? .orderedAscending : .orderedDescending }
        return .orderedSame
    }
}
