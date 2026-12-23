import Darwin
import Foundation

/// Bounded, read-only input for tools that accept a single downloaded file on this Mac.
nonisolated enum LocalFileSnapshot {
    enum Failure: Error { case localFile, read, changed, oversized }

    static func read(_ url: URL, maximumSize: Int) throws -> Data {
        try Task.checkCancellation()
        let path = try localPath(url)
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        var initial = stat()
        guard fstatat(AT_FDCWD, path, &initial, AT_SYMLINK_NOFOLLOW_ANY) == 0,
              initial.st_mode & S_IFMT == S_IFREG, initial.st_flags & UInt32(SF_DATALESS) == 0 else {
            throw Failure.localFile
        }
        guard initial.st_size >= 0, initial.st_size <= maximumSize else { throw Failure.oversized }
        let fd = open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW_ANY)
        guard fd >= 0 else { throw Failure.read }
        defer { close(fd) }
        var volume = statfs()
        guard fstatfs(fd, &volume) == 0, volume.f_flags & UInt32(MNT_LOCAL) != 0 else { throw Failure.localFile }
        func matches(_ current: stat) -> Bool {
            current.st_dev == initial.st_dev && current.st_ino == initial.st_ino && current.st_size == initial.st_size
                && current.st_mtimespec.tv_sec == initial.st_mtimespec.tv_sec
                && current.st_mtimespec.tv_nsec == initial.st_mtimespec.tv_nsec
                && current.st_ctimespec.tv_sec == initial.st_ctimespec.tv_sec
                && current.st_ctimespec.tv_nsec == initial.st_ctimespec.tv_nsec
                && current.st_flags & UInt32(SF_DATALESS) == 0
        }
        var current = stat()
        guard fstat(fd, &current) == 0, matches(current) else { throw Failure.changed }
        try Task.checkCancellation()
        var data = Data(count: Int(initial.st_size))
        try data.withUnsafeMutableBytes { buffer in
            var offset = 0
            while offset < buffer.count {
                try Task.checkCancellation()
                let count = Darwin.read(fd, buffer.baseAddress!.advanced(by: offset), min(buffer.count - offset, 1 << 20))
                if count < 0, errno == EINTR { continue }
                guard count >= 0 else { throw Failure.read }
                guard count > 0 else { throw Failure.changed }
                offset += count
            }
        }
        guard fstat(fd, &current) == 0, matches(current),
              fstatat(AT_FDCWD, path, &current, AT_SYMLINK_NOFOLLOW_ANY) == 0, matches(current) else { throw Failure.changed }
        return data
    }

    private static func localPath(_ url: URL) throws -> String {
        let raw = url.path(percentEncoded: true)
        guard url.isFileURL, [nil, "", "localhost"].contains(url.host?.lowercased()),
              url.user == nil, url.password == nil, url.port == nil, url.query == nil, url.fragment == nil,
              raw.hasPrefix("/"), !raw.hasPrefix("//"), !raw.hasSuffix("/") else { throw Failure.localFile }
        let parts = try raw.split(separator: "/").map { part in
            guard let name = part.removingPercentEncoding, name != ".", name != "..",
                  !name.utf8.contains(0), !name.utf8.contains(47) else { throw Failure.localFile }
            return name
        }
        guard let first = parts.first, let name = parts.last,
              !(name.hasPrefix(".") && name.hasSuffix(".icloud")) else { throw Failure.localFile }
        // Accept the standard macOS spellings, including those in temporary file URLs.
        return (["var", "tmp", "etc"].contains(first) ? "/private/" : "/") + parts.joined(separator: "/")
    }
}
