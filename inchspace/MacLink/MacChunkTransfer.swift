import Foundation
import CryptoKit
import Darwin

nonisolated extension MacFileChunk {
    static let failure = MacLinkError("分块校验失败或文件已变化。请刷新目录并重新选择文件。")
    static let oversized = MacLinkError("实时传输支持最大 32 GiB 的文件。")
    private static let partialPrefix = ".inchspace-part-"
    private static let maximumActivePartials = 64
    private static let checkpointAttribute = "vip.lylab.inchspace.part"

    func size() throws -> Int {
        guard total <= Self.maximum else { throw Self.oversized }
        guard digest.count == 32, total > MacFileRequest.maxBytes, offset >= 0, offset < total,
              offset % Int64(Self.bytes) == 0 else { throw Self.failure }
        return min(Self.bytes, Int(total - offset))
    }

    static func read(_ fd: Int32, version: String, chunk: Self) throws -> Data {
        let count = try chunk.size()
        var info = stat()
        func unchanged() -> Bool {
            fstat(fd, &info) == 0 && info.st_mode & S_IFMT == S_IFREG && info.st_size == chunk.total &&
            info.st_flags & UInt32(SF_DATALESS) == 0 && MacSharedDirectory.revision(info) == version &&
            version == chunk.digest.base64EncodedString()
        }
        guard unchanged() else { throw failure }
        var bytes = Data(count: count)
        try bytes.withUnsafeMutableBytes { storage in
            var cursor = 0
            while cursor < count {
                try Task.checkCancellation()
                let read = pread(fd, storage.baseAddress!.advanced(by: cursor), count - cursor, chunk.offset + Int64(cursor))
                if read < 0 && errno == EINTR { continue }
                guard read > 0 else { throw failure }
                cursor += read
            }
        }
        guard unchanged() else { throw failure }
        return bytes
    }

    private struct Marker {
        let device: UInt64
        let inode: UInt64
        let committed: Int64
        let seconds: Int64
        let nanoseconds: Int64

        func matchesIdentity(_ info: stat) -> Bool {
            info.st_dev >= 0 && UInt64(info.st_dev) == device && UInt64(info.st_ino) == inode
        }

        func matchesCheckpoint(_ info: stat) -> Bool {
            matchesIdentity(info) && Int64(info.st_size) == committed &&
                Int64(info.st_mtimespec.tv_sec) == seconds &&
                Int64(info.st_mtimespec.tv_nsec) == nanoseconds
        }
    }

    private static let maximumPartialScan = 8192

    private static func serialDigest(shareID: UUID, name: String, total: Int64, digest: Data) -> Data {
        let source = Data((shareID.uuidString + "/" + name + "/" + String(total)).utf8) + digest
        return Data(SHA256.hash(data: source))
    }

    private static func partialName(_ serial: Data) -> String {
        partialPrefix + serial.map { String(format: "%02x", $0) }.joined()
    }

    private static func markerData(serial: Data, info: stat) -> Data {
        serial + Data("/\(info.st_dev)/\(info.st_ino)/\(info.st_size)/\(info.st_mtimespec.tv_sec)/\(info.st_mtimespec.tv_nsec)".utf8)
    }

    /// The marker keeps its original five fields. A published file retains the
    /// marker (and therefore its dev/ino binding) until the caller has durably
    /// recorded the operation outcome and invokes finishPublication.
    private static func readMarker(_ fd: Int32, serial: Data, total: Int64) throws -> Marker {
        var stored = [UInt8](repeating: 0, count: 256)
        let size = fgetxattr(fd, checkpointAttribute, &stored, stored.count, 0, 0)
        guard size > serial.count, size <= stored.count else { throw failure }
        let value = Data(stored.prefix(size))
        guard value.prefix(serial.count) == serial else { throw failure }
        let suffix = String(decoding: value.dropFirst(serial.count), as: UTF8.self)
        guard suffix.hasPrefix("/") else { throw failure }
        let fields = suffix.dropFirst().split(separator: "/", omittingEmptySubsequences: false)
        guard fields.count == 5,
              let device = UInt64(fields[0]), String(device) == fields[0],
              let inode = UInt64(fields[1]), String(inode) == fields[1],
              let committed = Int64(fields[2]), String(committed) == fields[2],
              let seconds = Int64(fields[3]), String(seconds) == fields[3],
              let nanoseconds = Int64(fields[4]), String(nanoseconds) == fields[4],
              nanoseconds >= 0, nanoseconds < 1_000_000_000,
              committed >= 0, committed <= total,
              committed % Int64(Self.bytes) == 0 || committed == total else { throw failure }
        return Marker(device: device, inode: inode, committed: committed,
                      seconds: seconds, nanoseconds: nanoseconds)
    }

    private static func statIfPresent(in folder: Int32, name: String) throws -> stat? {
        var info = stat()
        guard fstatat(folder, name, &info, AT_SYMLINK_NOFOLLOW_ANY) == 0 else {
            if errno == ENOENT { return nil }
            throw failure
        }
        return info
    }

    private static func inspectPartial(_ fd: Int32, pathInfo: stat, serial: Data,
                                       total: Int64) throws -> (Marker, stat) {
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(),
              info.st_nlink == 1, info.st_mode & 0o777 == 0o600,
              info.st_dev == pathInfo.st_dev, info.st_ino == pathInfo.st_ino,
              info.st_size >= 0, info.st_size <= total else { throw failure }
        let marker = try readMarker(fd, serial: serial, total: total)
        guard marker.matchesIdentity(info), info.st_size >= marker.committed else { throw failure }
        if info.st_size == marker.committed, !marker.matchesCheckpoint(info) { throw failure }
        return (marker, info)
    }

    private static func openPublished(in folder: Int32, name: String, serial: Data, total: Int64,
                                      access: Int32 = O_RDONLY) throws -> (fd: Int32, info: stat) {
        guard let pathInfo = try statIfPresent(in: folder, name: name) else { throw failure }
        let fd = openat(folder, name, access | O_NOFOLLOW_ANY | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { throw failure }
        do {
            var info = stat()
            guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(),
                  info.st_nlink == 1, info.st_mode & 0o777 == 0o600,
                  info.st_dev == pathInfo.st_dev, info.st_ino == pathInfo.st_ino,
                  info.st_size == total else {
                throw failure
            }
            let marker = try readMarker(fd, serial: serial, total: total)
            guard marker.committed == total, marker.matchesCheckpoint(info) else { throw failure }
            return (fd, info)
        } catch {
            close(fd)
            throw error
        }
    }

    private static func pathStillMatches(in folder: Int32, name: String, info: stat) -> Bool {
        var current = stat()
        return fstatat(folder, name, &current, AT_SYMLINK_NOFOLLOW_ANY) == 0 &&
            current.st_dev == info.st_dev && current.st_ino == info.st_ino
    }

    private static func bytesMatch(_ fd: Int32, offset: Int64, data: Data) throws -> Bool {
        var stored = Data(count: data.count)
        try stored.withUnsafeMutableBytes { buffer in
            var cursor = 0
            while cursor < data.count {
                let count = pread(fd, buffer.baseAddress!.advanced(by: cursor),
                                  data.count - cursor, offset + Int64(cursor))
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else { throw failure }
                cursor += count
            }
        }
        return stored == data
    }

    func committedOffset(in folder: Int32, name: String, shareID: UUID) throws -> Int64? {
        _ = try size()
        guard MacSharedDirectory.validName(name) else { throw Self.failure }
        let serial = Self.serialDigest(shareID: shareID, name: name, total: total, digest: digest)
        let partial = Self.partialName(serial)
        guard let pathInfo = try Self.statIfPresent(in: folder, name: partial) else { return nil }
        let fd = openat(folder, partial, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { throw Self.failure }
        defer { close(fd) }
        return try Self.inspectPartial(fd, pathInfo: pathInfo, serial: serial, total: total).0.committed
    }

    func recoveryState(in folder: Int32, name: String, shareID: UUID) throws -> MacChunkRecoveryState {
        _ = try size()
        guard MacSharedDirectory.validName(name) else { throw Self.failure }
        let serial = Self.serialDigest(shareID: shareID, name: name, total: total, digest: digest)
        let partial = Self.partialName(serial)
        let target = try Self.statIfPresent(in: folder, name: name)
        let staged = try Self.statIfPresent(in: folder, name: partial)
        guard target != nil || staged != nil else { return .absent }
        guard target == nil || staged == nil else { return .conflict }
        if target != nil {
            do {
                let opened = try Self.openPublished(in: folder, name: name, serial: serial, total: total)
                defer { close(opened.fd) }
                return Self.pathStillMatches(in: folder, name: name, info: opened.info) ? .published : .conflict
            } catch {
                return .conflict
            }
        }
        guard let pathInfo = staged else { return .conflict }
        do {
            let fd = openat(folder, partial, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
            guard fd >= 0 else { return .conflict }
            defer { close(fd) }
            let marker = try Self.inspectPartial(fd, pathInfo: pathInfo, serial: serial, total: total).0
            return marker.committed == total ? .ready : .staged(marker.committed)
        } catch {
            return .conflict
        }
    }

    /// One resumable file per local destination, grant and source version. The
    /// checkpoint lives on the same inode and is retained after rename until its
    /// publication outcome is durably acknowledged.
    func accept(_ data: Data?, checksum: Data?, in folder: Int32, name: String, shareID: UUID,
                checkLocation: () throws -> Void,
                beforeRename: (() throws -> Void)? = nil) throws -> Int64 {
        let length = try size()
        guard MacSharedDirectory.validName(name) else { throw Self.failure }
        let collision = MacLinkError("目标名称已存在或不可写，请换一个名称。")
        let serial = Self.serialDigest(shareID: shareID, name: name, total: total, digest: digest)
        let partial = Self.partialName(serial)

        if try Self.statIfPresent(in: folder, name: name) != nil {
            guard try Self.statIfPresent(in: folder, name: partial) == nil else { throw collision }
            if let data {
                guard data.count == length, checksum == Data(SHA256.hash(data: data)) else { throw Self.failure }
            }
            let opened: (fd: Int32, info: stat)
            do { opened = try Self.openPublished(in: folder, name: name, serial: serial, total: total) }
            catch { throw collision }
            defer { close(opened.fd) }
            if let data, try !Self.bytesMatch(opened.fd, offset: offset, data: data) {
                throw Self.failure
            }
            try checkLocation()
            guard Self.pathStillMatches(in: folder, name: name, info: opened.info) else { throw collision }
            return total
        }

        let flags = O_RDWR | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK | O_EXLOCK
        let existing = openat(folder, partial, flags)
        let file: Int32
        let created: Bool
        if existing >= 0 {
            file = existing
            created = false
        } else {
            guard errno == ENOENT, offset == 0 else { throw Self.failure }
            guard data != nil else { return 0 }
            guard try Self.activePartials(in: folder) < Self.maximumActivePartials else {
                throw MacLinkError("续传中的临时文件过多，请先完成或清理不再需要的传输。")
            }
            file = openat(folder, partial, flags | O_CREAT | O_EXCL, 0o600)
            guard file >= 0 else { throw collision }
            created = true
        }
        defer { close(file) }
        var info = stat()
        func pinned() throws {
            var item = stat()
            guard fstat(file, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(),
                  info.st_nlink == 1, info.st_mode & 0o777 == 0o600, info.st_size >= 0, info.st_size <= total,
                  fstatat(folder, partial, &item, AT_SYMLINK_NOFOLLOW_ANY) == 0,
                  item.st_ino == info.st_ino, item.st_dev == info.st_dev else { throw Self.failure }
        }
        func saveCheckpoint() throws {
            let value = Self.markerData(serial: serial, info: info)
            let result = value.withUnsafeBytes {
                fsetxattr(file, Self.checkpointAttribute, $0.baseAddress, $0.count, 0, 0)
            }
            guard result == 0 else {
                throw MacLinkError("无法保存续传进度，请改用支持扩展属性的本机磁盘。")
            }
        }
        func restore(_ committed: Int64) {
            guard ftruncate(file, off_t(committed)) == 0, (try? pinned()) != nil,
                  (try? saveCheckpoint()) != nil else {
                unlinkat(folder, partial, 0)
                return
            }
        }
        try pinned()
        var committed: Int64
        if created {
            committed = 0
            do { try saveCheckpoint() }
            catch {
                unlinkat(folder, partial, 0)
                throw error
            }
        } else {
            guard let pathInfo = try Self.statIfPresent(in: folder, name: partial) else { throw Self.failure }
            let marker = try Self.inspectPartial(file, pathInfo: pathInfo, serial: serial, total: total).0
            committed = marker.committed
            if info.st_size > committed {
                guard ftruncate(file, off_t(committed)) == 0 else { throw Self.failure }
                try pinned()
                try saveCheckpoint()
            }
        }
        if let data {
            guard data.count == length, checksum == Data(SHA256.hash(data: data)) else {
                if created { unlinkat(folder, partial, 0) }
                throw Self.failure
            }
            do { try checkLocation() }
            catch {
                if created { unlinkat(folder, partial, 0) }
                throw error
            }
            if committed >= offset + Int64(length) {
                guard try Self.bytesMatch(file, offset: offset, data: data) else { throw Self.failure }
            } else {
                guard committed == offset else { throw Self.failure }
                do {
                    try data.withUnsafeBytes { bytes in
                        var cursor = 0
                        while cursor < length {
                            try Task.checkCancellation()
                            let done = pwrite(file, bytes.baseAddress!.advanced(by: cursor),
                                              length - cursor, offset + Int64(cursor))
                            if done < 0 && errno == EINTR { continue }
                            guard done > 0 else { throw MacLinkError("分块写入失败，请检查剩余空间。") }
                            cursor += done
                        }
                    }
                    try pinned()
                    guard info.st_size == offset + Int64(length) else { throw Self.failure }
                    try saveCheckpoint()
                    committed = offset + Int64(length)
                } catch {
                    restore(committed)
                    throw error
                }
            }
        }
        if committed == total {
            try checkLocation()
            try pinned()
            guard info.st_size == total else { throw Self.failure }
            try beforeRename?()
            guard renameatx_np(folder, partial, folder, name, UInt32(RENAME_EXCL)) == 0 else { throw collision }
            guard Self.pathStillMatches(in: folder, name: name, info: info) else { throw Self.failure }
        }
        return committed
    }

    @discardableResult
    static func finishPublication(in folder: Int32, name: String, shareID: UUID,
                                  total: Int64, digest: Data) -> Bool {
        guard total > Int64(MacFileRequest.maxBytes), total <= Self.maximum,
              digest.count == 32, MacSharedDirectory.validName(name) else { return false }
        let serial = serialDigest(shareID: shareID, name: name, total: total, digest: digest)
        let partial = partialName(serial)
        do {
            guard try statIfPresent(in: folder, name: partial) == nil else { return false }
            let opened = try openPublished(in: folder, name: name, serial: serial, total: total, access: O_RDWR)
            defer { close(opened.fd) }
            guard pathStillMatches(in: folder, name: name, info: opened.info) else { return false }
            return fremovexattr(opened.fd, checkpointAttribute, 0) == 0
        } catch {
            return false
        }
    }

    private static func activePartials(in folder: Int32) throws -> Int {
        let directory = openat(folder, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard directory >= 0 else { throw failure }
        guard let stream = fdopendir(directory) else {
            close(directory)
            throw failure
        }
        defer { closedir(stream) }
        var count = 0
        var visited = 0
        while true {
            errno = 0
            guard let entry = readdir(stream) else {
                guard errno == 0 else { throw failure }
                return count
            }
            visited += 1
            guard visited <= maximumPartialScan else {
                throw MacLinkError("此文件夹的条目过多，请在对方 Mac 上整理后重试。")
            }
            let nameLength = Int(entry.pointee.d_namlen)
            guard let offset = MemoryLayout<dirent>.offset(of: \.d_name),
                  offset + nameLength <= Int(entry.pointee.d_reclen) else { continue }
            let bytes = UnsafeRawPointer(entry).advanced(by: offset).assumingMemoryBound(to: UInt8.self)
            guard let name = String(validating: UnsafeBufferPointer(start: bytes, count: nameLength), as: UTF8.self),
                  name.hasPrefix(partialPrefix) else { continue }
            let serial = name.dropFirst(partialPrefix.count)
            guard serial.utf8.count == 64,
                  serial.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { continue }
            var item = stat()
            guard fstatat(folder, name, &item, AT_SYMLINK_NOFOLLOW) == 0,
                  item.st_mode & S_IFMT == S_IFREG, item.st_uid == geteuid(), item.st_nlink == 1 else { continue }
            count += 1
            if count >= maximumActivePartials { return count }
        }
    }
}

nonisolated enum MacChunkRecoveryState: Equatable, Sendable {
    case absent
    case staged(Int64)
    case ready
    case published
    case conflict
}

/// Hold the exact selected file open throughout an upload. The revision includes
/// inode, times and size, so replacing or editing it invalidates the next part.
nonisolated struct MacChunkSource: Sendable {
    let handle: FileHandle
    let total: Int64
    let version: String
    let digest: Data

    @concurrent static func openIfLarge(_ url: URL) async throws -> Self? {
        guard url.isFileURL, [nil, "", "localhost"].contains(url.host?.lowercased()),
              MacSharedDirectory.validName(url.lastPathComponent) else { throw MacFileChunk.failure }
        let path = url.path
        let actual = ["/var/", "/tmp/", "/etc/"].contains(where: path.hasPrefix) ? "/private/" + path.dropFirst() : path
        var info = stat()
        guard fstatat(AT_FDCWD, actual, &info, AT_SYMLINK_NOFOLLOW_ANY) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_flags & UInt32(SF_DATALESS) == 0 else { throw MacFileChunk.failure }
        guard info.st_size > MacFileRequest.maxBytes else { return nil }
        guard info.st_size <= MacFileChunk.maximum else { throw MacFileChunk.oversized }
        let version = MacSharedDirectory.revision(info)
        let fd = Darwin.open(actual, O_RDONLY | O_CLOEXEC | O_NOFOLLOW_ANY | O_NONBLOCK)
        guard fd >= 0 else { throw MacFileChunk.failure }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var fs = statfs()
        guard fstatfs(fd, &fs) == 0, fs.f_flags & UInt32(MNT_LOCAL) != 0, fstat(fd, &info) == 0,
              MacSharedDirectory.revision(info) == version, let digest = Data(base64Encoded: version) else { throw MacFileChunk.failure }
        return Self(handle: file, total: info.st_size, version: version, digest: digest)
    }

    @concurrent func part(_ chunk: MacFileChunk) async throws -> (Data, Data) {
        let bytes = try MacFileChunk.read(handle.fileDescriptor, version: version, chunk: chunk)
        return (bytes, Data(SHA256.hash(data: bytes)))
    }
}
