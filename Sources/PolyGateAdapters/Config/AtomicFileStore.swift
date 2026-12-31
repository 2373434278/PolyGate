import Darwin
import Foundation

/// 低层文件持久化：目录 0700、文件 0600、临时文件 + fsync + 原子改名、损坏文件备份。
enum AtomicFileStore {
    /// 过期临时文件的清理阈值（秒）。
    private static let staleTempFileAge: TimeInterval = 3600

    /// 确保目录存在；仅对本次新建的目录收紧到 0700，不改动已存在目录的权限。
    static func ensureDirectory(_ directory: URL) throws {
        let fileManager = FileManager.default
        var isDirectory: ObjCBool = false
        if fileManager.fileExists(atPath: directory.path, isDirectory: &isDirectory) {
            guard isDirectory.boolValue else {
                throw ConfigStoreError.io(
                    file: "数据目录",
                    reason: "路径已存在但不是目录：\(directory.path)"
                )
            }
            return
        }
        do {
            try fileManager.createDirectory(
                at: directory,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            try fileManager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        } catch {
            throw ConfigStoreError.io(file: "数据目录", reason: error.localizedDescription)
        }
    }

    /// 临时文件（创建即 0600）+ 完整同步 + 原子替换；文件权限 0600。
    static func atomicWrite(_ data: Data, to url: URL) throws {
        let directory = url.deletingLastPathComponent()
        try ensureDirectory(directory)
        let fileManager = FileManager.default
        removeStaleTempFiles(in: directory, for: url.lastPathComponent)
        let tempURL = directory
            .appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp")
        let fd = tempURL.path.withCString { open($0, O_RDWR | O_CREAT | O_EXCL, 0o600) }
        guard fd >= 0 else {
            let code = errno
            throw ConfigStoreError.io(
                file: url.lastPathComponent,
                reason: String(cString: strerror(code))
            )
        }
        do {
            try writeAll(data, to: fd, file: url.lastPathComponent)
            _ = fchmod(fd, 0o600)
            try synchronize(fd, file: url.lastPathComponent)
            try verifyReadBack(data, fd: fd, file: url.lastPathComponent)
        } catch let error as ConfigStoreError {
            close(fd)
            try? fileManager.removeItem(at: tempURL)
            throw error
        } catch {
            close(fd)
            try? fileManager.removeItem(at: tempURL)
            throw ConfigStoreError.io(file: url.lastPathComponent, reason: error.localizedDescription)
        }
        close(fd)
        let result = tempURL.path.withCString { source in
            url.path.withCString { destination in
                rename(source, destination)
            }
        }
        guard result == 0 else {
            let code = errno
            try? fileManager.removeItem(at: tempURL)
            throw ConfigStoreError.io(
                file: url.lastPathComponent,
                reason: String(cString: strerror(code))
            )
        }
        let dirFD = open(directory.path, O_RDONLY)
        guard dirFD >= 0 else {
            let code = errno
            throw ConfigStoreError.io(
                file: url.lastPathComponent,
                reason: String(cString: strerror(code))
            )
        }
        let dirSyncResult = fsync(dirFD)
        let dirErrno = errno
        close(dirFD)
        guard dirSyncResult == 0 else {
            throw ConfigStoreError.io(
                file: url.lastPathComponent,
                reason: String(cString: strerror(dirErrno))
            )
        }
    }

    /// 从写入临时文件的同一描述符回读并逐字节比对，在 rename 前确认内容完整。
    private static func verifyReadBack(_ data: Data, fd: Int32, file: String) throws {
        guard lseek(fd, 0, SEEK_SET) >= 0 else {
            throw ConfigStoreError.io(
                file: file,
                reason: "写入后回读失败：\(String(cString: strerror(errno)))"
            )
        }
        var bytes = [UInt8](repeating: 0, count: data.count)
        var offset = 0
        if data.count > 0 {
            try bytes.withUnsafeMutableBytes { raw in
                guard let base = raw.baseAddress else { return }
                while offset < data.count {
                    let readCount = read(fd, base.advanced(by: offset), data.count - offset)
                    if readCount < 0 {
                        if errno == EINTR { continue }
                        throw ConfigStoreError.io(
                            file: file,
                            reason: "写入后回读失败：\(String(cString: strerror(errno)))"
                        )
                    }
                    if readCount == 0 { break }
                    offset += readCount
                }
            }
        }
        guard offset == data.count, Data(bytes) == data else {
            throw ConfigStoreError.io(file: file, reason: "写入后回读内容不一致")
        }
    }

    /// 写入全部字节并处理 EINTR/短写；失败时抛出 `ConfigStoreError.io`。
    private static func writeAll(_ data: Data, to fd: Int32, file: String) throws {
        try data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var offset = 0
            while offset < raw.count {
                let written = write(fd, base.advanced(by: offset), raw.count - offset)
                if written < 0 {
                    if errno == EINTR { continue }
                    let code = errno
                    throw ConfigStoreError.io(file: file, reason: String(cString: strerror(code)))
                }
                if written == 0 {
                    throw ConfigStoreError.io(file: file, reason: "写入返回 0 字节")
                }
                offset += written
            }
        }
    }

    /// 把数据刷到稳定存储：优先 `F_FULLFSYNC`，文件系统不支持时回退 `fsync`。
    private static func synchronize(_ fd: Int32, file: String) throws {
        if fcntl(fd, F_FULLFSYNC) != 0 {
            let code = errno
            guard code == ENOTSUP || code == EINVAL else {
                throw ConfigStoreError.io(file: file, reason: String(cString: strerror(code)))
            }
            if fsync(fd) != 0 {
                let syncCode = errno
                throw ConfigStoreError.io(file: file, reason: String(cString: strerror(syncCode)))
            }
        }
    }

    /// 删除目录中同前缀且超龄的遗留临时文件，避免崩溃残留长期占用空间。
    private static func removeStaleTempFiles(in directory: URL, for fileName: String) {
        let fileManager = FileManager.default
        let prefix = ".\(fileName)."
        guard let entries = try? fileManager.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: []
        ) else { return }
        let cutoff = Date().addingTimeInterval(-staleTempFileAge)
        for entry in entries {
            let name = entry.lastPathComponent
            guard name.hasPrefix(prefix), name.hasSuffix(".tmp") else { continue }
            guard let values = try? entry.resourceValues(forKeys: [.contentModificationDateKey]),
                  let modified = values.contentModificationDate,
                  modified < cutoff else { continue }
            try? fileManager.removeItem(at: entry)
        }
    }

    /// 若文件存在则复制为 `<name>.corrupt-<timestamp>` 备份（重名时附加随机后缀），不移动原文件。
    @discardableResult
    static func backupCorruptFileIfExists(_ url: URL) throws -> URL? {
        let fileManager = FileManager.default
        guard fileManager.fileExists(atPath: url.path) else { return nil }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let stamp = formatter.string(from: Date())
        var backup = url.deletingLastPathComponent()
            .appendingPathComponent("\(url.lastPathComponent).corrupt-\(stamp)")
        if fileManager.fileExists(atPath: backup.path) {
            backup = url.deletingLastPathComponent()
                .appendingPathComponent("\(url.lastPathComponent).corrupt-\(stamp)-\(UUID().uuidString.prefix(6))")
        }
        do {
            // 保留原文件直到新内容原子替换成功：复制备份而不是先移走，避免保存失败时数据丢失。
            try fileManager.copyItem(at: url, to: backup)
            try fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: backup.path)
            return backup
        } catch {
            throw ConfigStoreError.io(file: url.lastPathComponent, reason: "无法备份损坏文件：\(error.localizedDescription)")
        }
    }
}
