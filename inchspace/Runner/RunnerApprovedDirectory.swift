import Darwin
import Foundation

/// A bookmark can follow a renamed folder. A one-time approval covers the displayed path
/// and, while a restart waits for the old process, the specific directory at that path.
struct RunnerApprovedDirectory: Equatable {
    private let path: String
    private let device: dev_t
    private let inode: ino_t

    /// The caller holds any security scope needed to inspect the resolved URL.
    init(savedPath: String, resolvedURL: URL) throws {
        let expanded = (savedPath as NSString).expandingTildeInPath
        path = try Self.normalized(expanded)
        var info = stat()
        guard resolvedURL.isFileURL, (resolvedURL.host ?? "").isEmpty,
              try Self.normalized(resolvedURL.path) == path,
              fstatat(AT_FDCWD, path, &info, AT_SYMLINK_NOFOLLOW_ANY) == 0,
              info.st_mode & S_IFMT == S_IFDIR else { throw RunnerError.accessExpired }
        device = info.st_dev
        inode = info.st_ino
    }

    private static func normalized(_ path: String) throws -> String {
        let parts = path.split(separator: "/").filter { $0 != "." }
        guard path.hasPrefix("/"), !parts.contains(".."), !path.utf8.contains(0) else {
            throw RunnerError.accessExpired
        }
        // macOS bookmarks may use the physical spelling of these system aliases.
        let prefix = parts.first == "tmp" || parts.first == "var" || parts.first == "etc" ? "/private/" : "/"
        return prefix + parts.joined(separator: "/")
    }
}
