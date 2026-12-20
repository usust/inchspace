import Foundation

nonisolated enum SFTPResumeError: LocalizedError {
    case sourceChanged, partialChanged, incomplete, invalidCheckpoint, privateStagingUnavailable

    var errorDescription: String? {
        switch self {
        case .sourceChanged: "源文件已更改，请刷新目录并重新选择文件。"
        case .partialChanged: "暂存文件已更改，请从头重试。"
        case .incomplete: "文件大小与源文件不一致，请重试。"
        case .invalidCheckpoint: "传输记录不完整或路径无效，请重新选择文件。"
        case .privateStagingUnavailable: "此位置无法创建仅本人可访问的下载暂存目录。请改用支持私有权限的本地文件夹。"
        }
    }
}

extension RemoteFileService {
    func resumePlan(for item: FileItem, direction: TransferDirection, destination: String,
                    replacing existing: FileItem? = nil) -> SFTPResumePlan? {
        guard item.kind == .file, item.size > 0, (item.permissions?.first ?? "-") == "-" else { return nil }
        return SFTPResumePlan(service: self, source: item, direction: direction, destination: destination, existing: existing)
    }
}

/// One queue row owns one staging area. Only the queue binds a saved plan to a verified server.
@MainActor
final class SFTPResumePlan {
    nonisolated struct Snapshot: Codable, Equatable, Sendable {
        let source: FileItem
        let direction: TransferDirection
        let destination: String
        let existing: FileItem?
        // Upload source, or the original local item approved for replacement on download.
        fileprivate let localVersion: LocalTransferVersion?
        fileprivate let localParent: LocalFileIdentity?
        fileprivate var stagingID: UUID?
        fileprivate var ownership: LocalDownload.Ownership?
        fileprivate var localCheckpoint: LocalTransferVersion?
        fileprivate var remoteCheckpoint: FileItem?
        fileprivate(set) var partialBytes: Int64 = 0
        // While a process is writing the last saved length is only a hint. A clean pause replaces
        // this marker with an exact version, so subsequent edits cannot be adopted as progress.
        fileprivate var isCopying = false

        var stagingPath: String? {
            guard let stagingID else { return nil }
            let parent = (destination as NSString).deletingLastPathComponent
            return (parent as NSString).appendingPathComponent(".inchspace-transfer-\(stagingID.uuidString)")
        }

        fileprivate var localTarget: LocalDownload? {
            guard direction == .download, let stagingID else { return nil }
            return LocalDownload(destination: destination, stagingID: stagingID)
        }

        fileprivate static func parentIdentity(of path: String) throws -> LocalFileIdentity {
            try LocalFileIdentity(URL(fileURLWithPath: path, isDirectory: false).deletingLastPathComponent(), followingLinks: true)
        }

        func validate() throws {
            let invalid = SFTPResumeError.invalidCheckpoint
            func validatePath(_ path: String) throws {
                try RemoteFileService.validateTransferPath(path)
                guard path.hasPrefix("/"), path.dropFirst().split(separator: "/", omittingEmptySubsequences: false)
                    .allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else { throw invalid }
            }
            func validateItem(_ item: FileItem, at path: String) throws {
                guard item.path == path, item.id == path, item.name == (path as NSString).lastPathComponent,
                      item.size >= 0 else { throw invalid }
            }
            try validatePath(source.path)
            try validatePath(destination)
            try validateItem(source, at: source.path)
            if let existing { try validateItem(existing, at: destination) }
            guard source.kind == .file, source.size > 0, source.linkTarget == nil,
                  (source.permissions?.first ?? "-") == "-", (0...source.size).contains(partialBytes) else { throw invalid }
            if let stagingPath {
                guard stagingPath.caseInsensitiveCompare(destination) != .orderedSame else { throw invalid }
            } else {
                guard partialBytes == 0, !isCopying, localCheckpoint == nil, remoteCheckpoint == nil,
                      ownership == nil else { throw invalid }
            }
            switch direction {
            case .upload:
                guard localVersion?.size == source.size, localParent == nil, ownership == nil,
                      localCheckpoint == nil else { throw invalid }
                if let remoteCheckpoint {
                    guard let stagingPath, !isCopying, remoteCheckpoint.size == partialBytes,
                          remoteCheckpoint.kind == .file, remoteCheckpoint.permissions?.first == "-" else { throw invalid }
                    try validateItem(remoteCheckpoint, at: stagingPath)
                } else if !isCopying && partialBytes != 0 { throw invalid }
            case .download:
                guard localParent != nil, (existing == nil) == (localVersion == nil), remoteCheckpoint == nil,
                      (stagingID == nil) == (ownership == nil) else { throw invalid }
                if let localCheckpoint {
                    guard !isCopying, localCheckpoint.identity == ownership?.payload,
                          localCheckpoint.size == partialBytes else { throw invalid }
                } else if stagingID != nil && !isCopying { throw invalid }
            }
        }

        @concurrent func discardLocal() async -> String? {
            guard direction == .download, let stagingPath else { return nil }
            do {
                try validate()
                guard let localTarget, let ownership, try Self.parentIdentity(of: destination) == localParent else {
                    throw SFTPResumeError.partialChanged
                }
                try localTarget.discardPartial(ownership, maximumSize: source.size, checkpoint: localCheckpoint)
                return nil
            } catch { return "未能清理本地暂存目录，请检查 \(stagingPath)。" }
        }

        fileprivate mutating func reset() {
            stagingID = nil
            ownership = nil
            localCheckpoint = nil
            remoteCheckpoint = nil
            partialBytes = 0
            isCopying = false
        }
    }

    private let service: RemoteFileService
    private let restored: Bool
    private var beganCopy = false
    private(set) var snapshot: Snapshot
    var onCheckpoint: ((_ verifiedOffset: Int64?) -> Void)?
    var isDisconnecting = false
    private var source: FileItem { snapshot.source }
    private var destination: String { snapshot.destination }
    private var existing: FileItem? { snapshot.existing }
    private var remotePath: String? { snapshot.direction == .upload ? snapshot.stagingPath : nil }
    var partialBytes: Int64 { snapshot.partialBytes }
    var hasStaging: Bool { snapshot.stagingID != nil }
    var hasCheckpoint: Bool { partialBytes > 0 || snapshot.isCopying }

    fileprivate init(service: RemoteFileService, source: FileItem, direction: TransferDirection,
                     destination: String, existing: FileItem?) {
        self.service = service
        restored = false
        let localVersion = direction == .upload ? try? LocalTransferVersion(source.path)
            : existing.flatMap { _ in try? LocalTransferVersion(destination: destination) }
        snapshot = Snapshot(source: source, direction: direction, destination: destination, existing: existing,
                            localVersion: localVersion, localParent: direction == .download ? try? Snapshot.parentIdentity(of: destination) : nil)
    }

    init(service: RemoteFileService, snapshot: Snapshot) throws {
        try snapshot.validate()
        self.service = service
        self.snapshot = snapshot
        restored = true
    }

    func progressSize() async -> Int64 {
        if let remotePath { return await service.remoteSize(remotePath) }
        if let target = snapshot.localTarget, let owner = snapshot.ownership {
            return await target.partialSize(owner, maximumSize: source.size)
        }
        return 0
    }

    @discardableResult
    func transfer(cancellation: CancellableProcess, shouldPublish: @MainActor () -> Bool = { true }) async throws -> String? {
        beganCopy = false
        do {
            try cancellation.checkCancellation()
            try RemoteFileService.validateTransferPath(source.path)
            try RemoteFileService.validateTransferPath(destination)
            switch snapshot.direction {
            case .upload: return try await upload(cancellation, shouldPublish: shouldPublish)
            case .download: return try await download(cancellation, shouldPublish: shouldPublish)
            }
        } catch {
            switch error {
            case SFTPResumeError.partialChanged where snapshot.direction == .upload:
                // A mismatched tail disproves ownership even if the SFTP listing still reports
                // the same length and rounded timestamp. Never use that listing to authorize rm.
                cancellation.publishWarning = remotePath.map { "远程暂存文件已被更改，已保留，请检查 \($0)。" }
                snapshot.reset()
            case SFTPResumeError.sourceChanged, SFTPResumeError.partialChanged, RemoteFileError.destinationChanged:
                cancellation.publishWarning = await Task { await discard() }.value
            default:
                // A preflight failure must not turn an edited partial into an approved checkpoint.
                if beganCopy { await Task { await recordCheckpoint() }.value }
            }
            throw error
        }
    }

    private func validateLocalSource() throws {
        // An unavailable volume is retryable. Only a successful stat can prove that the source changed.
        guard let localSource = snapshot.localVersion, localSource.size == source.size,
              try LocalTransferVersion(source.path) == localSource else { throw SFTPResumeError.sourceChanged }
        if let modified = source.modifiedAt,
           try LocalFileService().item(at: URL(fileURLWithPath: source.path)).modifiedAt != modified {
            throw SFTPResumeError.sourceChanged
        }
    }

    private func upload(_ token: CancellableProcess, shouldPublish: @MainActor () -> Bool) async throws -> String? {
        try validateLocalSource()
        var offset: Int64 = 0
        if restored || hasStaging {
            // A queued job can outlive its connection before its first put.
            guard try await service.existingItem(at: destination, cancellation: token) == existing else { throw RemoteFileError.destinationChanged }
        }
        if let remotePath {
            if let partial = try await service.existingItem(at: remotePath, cancellation: token) {
                guard partial.kind == .file, partial.permissions?.first == "-", partial.size <= source.size,
                      snapshot.isCopying || partial == snapshot.remoteCheckpoint else { throw SFTPResumeError.partialChanged }
                offset = partial.size
                if offset > 0 { try await verifyUploadedTail(at: remotePath, size: offset, cancellation: token) }
            } else { snapshot.reset() }
        }
        try token.checkCancellation()
        if !hasStaging {
            snapshot.stagingID = UUID()
            onCheckpoint?(0)
        }
        guard let path = remotePath else { throw SFTPResumeError.invalidCheckpoint }
        if offset < source.size {
            try validateLocalSource()
            beginCopy(at: offset)
            try await service.copyRegularFile(.upload, from: source.path, to: path, resuming: offset > 0, cancellation: token)
        }
        try validateLocalSource()
        let warning = try await service.publishUpload(path, to: destination, replacing: existing, isDirectory: false,
                                                      expectedSize: source.size, shouldPublish: shouldPublish, cancellation: token)
        snapshot.reset()
        return warning
    }

    // The OpenSSH batch interface cannot seek a remote file directly. A sparse local probe makes
    // reget read only the last overlap window of the partial upload, even after a long interruption.
    private func verifyUploadedTail(at path: String, size: Int64, cancellation: CancellableProcess) async throws {
        let overlap = try FileOverlap(url: URL(fileURLWithPath: source.path), length: size)
        let probe = LocalDownload(destination: FileManager.default.temporaryDirectory.appending(path: "probe").path)
        try probe.createStagingDirectory()
        defer { try? FileManager.default.removeItem(at: probe.directory) }
        try Data().write(to: probe.payload, options: .withoutOverwriting)
        try overlap.truncate(probe.payload)
        try await service.copyRegularFile(.download, from: path, to: probe.payload.path, resuming: true, cancellation: cancellation)
        guard try LocalTransferVersion(probe.payload.path, staging: true).size == size,
              try overlap.matches(probe.payload) else { throw SFTPResumeError.partialChanged }
    }

    private func validateRemoteSource(_ token: CancellableProcess) async throws {
        guard let current = try await service.existingItem(at: source.path, cancellation: token), current.permissions?.first == "-",
              current.size == source.size, current.modifiedAt == source.modifiedAt,
              source.permissions == nil || current.permissions == source.permissions else { throw SFTPResumeError.sourceChanged }
    }

    private func validateLocalDestination() throws {
        guard let parent = snapshot.localParent, try Snapshot.parentIdentity(of: destination) == parent else {
            throw RemoteFileError.destinationChanged
        }
        if let existing {
            guard let approved = snapshot.localVersion, try LocalTransferVersion(destination: destination) == approved,
                  try LocalFileService().item(at: URL(fileURLWithPath: destination)) == existing else {
                throw RemoteFileError.destinationChanged
            }
        } else if try LocalFileService().existingItem(at: destination) != nil {
            throw RemoteFileError.destinationChanged
        }
    }

    private func download(_ token: CancellableProcess, shouldPublish: @MainActor () -> Bool) async throws -> String? {
        try await validateRemoteSource(token)
        try validateLocalDestination()
        try token.checkCancellation()
        let version: LocalTransferVersion
        if let target = snapshot.localTarget, let owner = snapshot.ownership,
           let partial = try target.existingPartial(owner, maximumSize: source.size, checkpoint: snapshot.localCheckpoint) {
            version = partial
        } else {
            snapshot.reset()
            let id = UUID()
            let target = LocalDownload(destination: destination, stagingID: id)
            try target.createStagingDirectory()
            let (ownership, initial) = try target.createPartial(inNewDirectory: LocalFileIdentity(target.directory), permissions: source.permissions)
            version = initial
            snapshot.stagingID = id
            snapshot.ownership = ownership
            snapshot.localCheckpoint = version
            onCheckpoint?(0)
        }
        guard let target = snapshot.localTarget, let owner = snapshot.ownership else {
            throw SFTPResumeError.invalidCheckpoint
        }
        // Re-read the overlap even after an unclean exit. The durable marker must precede the
        // truncate, since a kill during that window leaves a shorter but still resumable prefix.
        let overlap = version.size > 0 ? try FileOverlap(url: target.payload, length: version.size) : nil
        beginCopy(at: version.size)
        try overlap?.truncate(target.payload)
        do {
            try await service.copyRegularFile(.download, from: source.path, to: target.payload.path,
                                              resuming: overlap != nil, cancellation: token)
        } catch {
            _ = try target.checkedPartial(owner, maximumSize: source.size)
            try overlap?.restoreAfterInterruption(target.payload)
            throw error
        }
        let completed = try target.checkedPartial(owner, maximumSize: source.size)
        guard completed.size == source.size else { throw SFTPResumeError.incomplete }
        if let overlap, try !overlap.matches(target.payload) { throw SFTPResumeError.sourceChanged }
        try await validateRemoteSource(token)
        try validateLocalDestination()
        _ = try target.checkedPartial(owner, maximumSize: source.size, checkpoint: completed)
        guard shouldPublish() else { throw CancellationError() }
        try token.beginPublishing()
        try target.publish(replacing: existing)
        defer { snapshot.reset() }
        return await target.cleanupPublished(owner, replaced: snapshot.localVersion?.identity)
    }

    private func beginCopy(at offset: Int64) {
        beganCopy = true
        snapshot.isCopying = true
        snapshot.partialBytes = offset
        snapshot.remoteCheckpoint = nil
        snapshot.localCheckpoint = nil
        onCheckpoint?(offset)
    }

    private func recordCheckpoint() async {
        defer { onCheckpoint?(snapshot.isCopying ? nil : snapshot.partialBytes) }
        if let remotePath {
            guard !isDisconnecting else { return }
            do {
                guard let partial = try await service.existingItem(at: remotePath) else {
                    snapshot.reset()
                    return
                }
                guard partial.kind == .file, partial.permissions?.first == "-", partial.size <= source.size else { return }
                snapshot.remoteCheckpoint = partial
                snapshot.partialBytes = partial.size
            } catch {
                // The last confirmed offset may have advanced. Verify the overlap after reconnecting.
                return
            }
        } else if let target = snapshot.localTarget, let owner = snapshot.ownership {
            guard let version = try? target.checkedPartial(owner, maximumSize: source.size) else { return }
            snapshot.localCheckpoint = version
            snapshot.partialBytes = version.size
        }
        snapshot.isCopying = false
    }

    @discardableResult
    func discard() async -> String? {
        defer { snapshot.reset() }
        if snapshot.direction == .download { return await snapshot.discardLocal() }
        if let remotePath {
            do {
                if let item = try await service.existingItem(at: remotePath) {
                    guard item.permissions?.first == "-", item.size <= source.size,
                          snapshot.isCopying || item == snapshot.remoteCheckpoint else { throw SFTPResumeError.partialChanged }
                    if restored, snapshot.isCopying, item.size > 0 {
                        try validateLocalSource()
                        try await verifyUploadedTail(at: remotePath, size: item.size, cancellation: CancellableProcess())
                    }
                    try await service.removePartialUpload(at: remotePath)
                }
            } catch { return "未能清理远程暂存文件，请检查 \(remotePath)。" }
        }
        return nil
    }
}

private struct FileOverlap {
    let offset: UInt64
    let bytes: Data

    init(url: URL, length: Int64) throws {
        let count = Int(min(length, 64 * 1024))
        offset = UInt64(length) - UInt64(count)
        bytes = try Self.read(url, offset: offset, count: count)
        guard bytes.count == count else { throw SFTPResumeError.incomplete }
    }

    func truncate(_ url: URL) throws {
        let file = try FileHandle(forWritingTo: url)
        defer { try? file.close() }
        try file.truncate(atOffset: offset)
    }

    func matches(_ url: URL) throws -> Bool {
        try Self.read(url, offset: offset, count: bytes.count) == bytes
    }

    // A second pause before reget has filled the overlap must not consume the original checkpoint.
    func restoreAfterInterruption(_ url: URL) throws {
        let length = try LocalTransferVersion(url.path, staging: true).size
        guard length >= offset else { throw SFTPResumeError.partialChanged }
        let actual = try Self.read(url, offset: offset, count: bytes.count)
        guard bytes.starts(with: actual) else { throw SFTPResumeError.sourceChanged }
        if actual.count < bytes.count {
            let file = try FileHandle(forWritingTo: url)
            defer { try? file.close() }
            try file.seek(toOffset: offset)
            try file.write(contentsOf: bytes)
        }
    }

    private static func read(_ url: URL, offset: UInt64, count: Int) throws -> Data {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        try file.seek(toOffset: offset)
        return try file.read(upToCount: count) ?? Data()
    }
}
