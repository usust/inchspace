import CryptoKit
import Darwin
import Foundation

/// Carry the confirmed route through connection, manual host review and later automatic
/// runs. Persist only a digest and the approved local directory identity with the schedule.
nonisolated struct FileSyncTransferTarget: Sendable, Codable {
    private let digest: Data
    private let device: dev_t
    private let inode: ino_t

    @MainActor private static func fingerprint(server: Server, task: FileSyncTask) throws -> Data {
        guard task.serverID == server.id, !task.deletesLocalFiles, server.jumpHostID == nil,
              task.validationError == nil else { throw changed }
        struct Route: Encodable {
            let task: FileSyncTask
            let host: String
            let user: String
            let port: Int
            let credentialID: UUID
        }
        var configuration = task
        configuration.enabled = false
        configuration.lastAttempt = nil
        configuration.lastSuccess = nil
        configuration.log = ""
        configuration.approvedTarget = nil
        let route = Route(task: configuration, host: server.host, user: server.user, port: server.port,
                          credentialID: server.credentialID)
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return Data(SHA256.hash(data: try encoder.encode(route)))
    }

    @MainActor static func prepare(server: Server, task: FileSyncTask) async throws -> Self {
        guard let bookmark = task.localBookmark else { throw changed }
        return try await prepare(digest: fingerprint(server: server, task: task), localPath: task.localPath, bookmark: bookmark)
    }

    @concurrent private static func prepare(digest: Data, localPath: String, bookmark: Data) async throws -> Self {
        try Task.checkCancellation()
        let url = try SecurityScopedBookmarkService.resolve(bookmark)
        let granted = url.startAccessingSecurityScopedResource()
        defer { if granted { url.stopAccessingSecurityScopedResource() } }
        let path = normalized(localPath)
        guard path == normalized(url.path) else { throw changed }
        let identity = try directory(at: path)
        return Self(digest: digest, device: identity.st_dev, inode: identity.st_ino)
    }

    @MainActor func validate(task: FileSyncTask, server: Server?, destination: URL? = nil) throws {
        guard let server, let bookmark = task.localBookmark,
              try digest == Self.fingerprint(server: server, task: task) else { throw Self.changed }
        if let destination {
            try validate(path: task.localPath, destination: destination)
        } else {
            let url = try SecurityScopedBookmarkService.resolve(bookmark)
            let granted = url.startAccessingSecurityScopedResource()
            defer { if granted { url.stopAccessingSecurityScopedResource() } }
            try validate(path: task.localPath, destination: url)
        }
    }

    private func validate(path: String, destination: URL) throws {
        let path = Self.normalized(path)
        guard path == Self.normalized(destination.path) else { throw Self.changed }
        let identity = try Self.directory(at: path)
        guard device == identity.st_dev, inode == identity.st_ino else { throw Self.changed }
    }

    private static var changed: RemoteFileError { .processFailed("同步目标已变更或不可用，请核实后重新保存任务。") }

    // macOS may persist a bookmark using the canonical path of either temporary directory.
    private static func normalized(_ path: String) -> String {
        path.hasPrefix("/var/") || path.hasPrefix("/tmp/") ? "/private" + path : path
    }

    private static func directory(at path: String) throws -> stat {
        var info = stat()
        guard path != "/", path.hasPrefix("/"), !path.utf8.contains(0), !path.split(separator: "/").contains(".."),
              fstatat(AT_FDCWD, path, &info, AT_SYMLINK_NOFOLLOW_ANY) == 0, info.st_mode & S_IFMT == S_IFDIR
        else { throw changed }
        return info
    }
}
