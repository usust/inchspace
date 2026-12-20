import Foundation
import Testing
@testable import inchspace

// OpenSSH's direct mode exercises the batch parser and SFTP protocol over local pipes.
@MainActor
private func runLocalSFTP(_ commands: String, _ cancellation: CancellableProcess?) async throws -> ProcessResult {
    try await OpenSSHProcess.run(
        executable: "/usr/bin/sftp", arguments: ["-q", "-b", "-", "-D", "/usr/libexec/sftp-server"],
        input: Data(commands.utf8), environment: RemoteFileService.sftpEnvironment, cancellation: cancellation
    )
}

@MainActor
final class SFTPIntegrationTests {
    private let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    private let name = #"中文 "报告" [1]"#
    private var local: URL { root.appending(path: "local").appending(path: name) }
    private var remote: URL { root.appending(path: "remote").appending(path: name) }
    private let service = RemoteFileService(batchRunner: runLocalSFTP)

    init() throws {
        for file in [local, remote] {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        }
    }

    deinit { try? FileManager.default.removeItem(at: root) }

    @Test func resolvesRelativePathsOnTheServerBeforeTheyCanEnterARecoveryRecord() async throws {
        let folder = remote.deletingLastPathComponent()
        let path = try await service.resolvedDirectory(folder.path + "/../remote/.")
        #expect(!path.split(separator: "/").contains(".."))
        #expect(try LocalFileIdentity(URL(fileURLWithPath: path)) == LocalFileIdentity(folder))
        let relative = try await service.resolvedDirectory(".")
        #expect(relative.hasPrefix("/"))
    }

    @Test func renamingToSameNameIsHarmlessAndRenamingOverAnotherFileIsRejected() async throws {
        let other = remote.deletingLastPathComponent().appending(path: "other.txt")
        try Data("source".utf8).write(to: remote)
        try Data("existing".utf8).write(to: other)
        let source = try await existingDestination(.upload)

        try await service.rename(source, to: source.name)
        #expect(try Data(contentsOf: remote) == Data("source".utf8))
        await #expect(throws: RemoteFileError.self) { try await service.rename(source, to: other.lastPathComponent) }
        #expect(try Data(contentsOf: remote) == Data("source".utf8))
        #expect(try Data(contentsOf: other) == Data("existing".utf8))
    }

    @Test func malformedListingCannotBeTreatedAsAnAvailableDestination() async {
        let incomplete = RemoteFileService { _, _ in
            ProcessResult(status: 0, output: """
            -rw-r--r-- 1 501 20 7 Apr 22 2024 ./valid.txt
            -rw-r--r-- 1 501 20 ??? Apr 22 2024 ./existing.txt
            """)
        }
        let folder = remote.deletingLastPathComponent()
        await #expect(throws: RemoteFileError.self) { try await incomplete.list(folder.path, showsHiddenFiles: true) }
        await #expect(throws: RemoteFileError.self) { try await incomplete.existingItem(at: folder.appending(path: "existing.txt").path) }
    }

    @Test func replacesQuotedFileInBothDirectionsAndPreservesLegacyStagingName() async throws {
        let legacy = local.deletingLastPathComponent().appending(path: ".\(name).inchspace-transfer")
        try Data("unrelated".utf8).write(to: legacy)
        let bytes = Data([0, 42, 128, 255])
        try bytes.write(to: local)
        try Data("original".utf8).write(to: remote)
        let oldRemote = try #require(try await service.existingItem(at: remote.path))
        try await service.upload(localPath: local.path, remotePath: remote.path, replacing: oldRemote, cancellation: CancellableProcess())
        #expect(try Data(contentsOf: remote) == bytes)

        try Data("outdated".utf8).write(to: local)
        let oldLocal = try #require(try LocalFileService().existingItem(at: local.path))
        try await service.download(remotePath: remote.path, to: LocalDownload(destination: local.path), isDirectory: false,
                                   replacing: oldLocal, cancellation: CancellableProcess())
        #expect(try Data(contentsOf: local) == bytes)
        #expect(try Data(contentsOf: legacy) == Data("unrelated".utf8))
    }

    @Test(arguments: [TransferDirection.upload, .download])
    func protectsOriginalWhenConflictIsUnapprovedOrDestinationChanges(_ direction: TransferDirection) async throws {
        try Data("local".utf8).write(to: local)
        try Data("remote".utf8).write(to: remote)
        let destination = direction == .upload ? remote : local
        let original = try Data(contentsOf: destination)
        let approved = try await existingDestination(direction)
        await #expect(throws: RemoteFileError.self) { try await transfer(direction, using: service, replacing: nil) }
        #expect(try Data(contentsOf: destination) == original)

        let changed = Data("newer content from another writer".utf8)
        try changed.write(to: destination)
        await #expect(throws: RemoteFileError.self) { try await transfer(direction, using: service, replacing: approved) }
        #expect(try Data(contentsOf: destination) == changed)
        #expect(try FileManager.default.contentsOfDirectory(atPath: destination.deletingLastPathComponent().path) == [name])
    }

    @Test(arguments: [TransferDirection.upload, .download])
    func failingOrCancellingAfterCopyKeepsOriginalAndRemovesStaging(_ direction: TransferDirection) async throws {
        try Data("local".utf8).write(to: local)
        try Data("remote".utf8).write(to: remote)
        let destination = direction == .upload ? remote : local
        let original = try Data(contentsOf: destination)
        let approved = try await existingDestination(direction)
        let missing = root.appending(path: "missing").path
        let failed = RemoteFileService { commands, token in
            // Make the batch fail after a real put/get has created the staged payload.
            try await runLocalSFTP(token == nil ? commands : commands + "cd \"\(missing)\"\n", token)
        }
        await #expect(throws: RemoteFileError.self) { try await transfer(direction, using: failed, replacing: approved) }
        #expect(try Data(contentsOf: destination) == original)

        let cancelled = RemoteFileService { commands, token in
            let result = try await runLocalSFTP(commands, token)
            if result.status == 0 { token?.cancel() }
            return result
        }
        await #expect(throws: CancellationError.self) { try await transfer(direction, using: cancelled, replacing: approved) }
        #expect(try Data(contentsOf: destination) == original)
        #expect(try FileManager.default.contentsOfDirectory(atPath: destination.deletingLastPathComponent().path) == [name])
    }

    @Test func nonemptyFolderIsRestoredIfPublishFailsAndReplacedOnRetry() async throws {
        for folder in [local, remote] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false) }
        let original = remote.appending(path: ".original")
        try Data("old".utf8).write(to: original)
        try Data("new".utf8).write(to: local.appending(path: "new.txt"))
        let existing = try await existingDestination(.upload)
        let id = UUID()
        let staging = service.stagingPath(for: remote.path, uploadID: id)
        let interrupted = RemoteFileService { commands, token in
            guard commands.hasPrefix("rename "), commands.contains(staging) else { return try await runLocalSFTP(commands, token) }
            // Let the first rename create the backup, then fail the second on a missing source.
            let result = try await runLocalSFTP(commands.replacingOccurrences(of: staging, with: staging + ".missing"), token)
            #expect(result.status != 0)
            #expect(!FileManager.default.fileExists(atPath: existing.path))
            return result
        }
        await #expect(throws: RemoteFileError.self) {
            try await interrupted.upload(localPath: local.path, remotePath: remote.path, uploadID: id,
                                         replacing: existing, cancellation: CancellableProcess())
        }
        #expect(try Data(contentsOf: original) == Data("old".utf8))
        #expect(try FileManager.default.contentsOfDirectory(atPath: remote.deletingLastPathComponent().path) == [name])
        try await service.upload(localPath: local.path, remotePath: remote.path, replacing: existing, cancellation: CancellableProcess())
        #expect(try Data(contentsOf: remote.appending(path: "new.txt")) == Data("new".utf8))
        #expect(!FileManager.default.fileExists(atPath: original.path))
        #expect(try FileManager.default.contentsOfDirectory(atPath: remote.deletingLastPathComponent().path) == [name])
    }

    @Test func cleanupFailureAfterFolderReplacementReportsRecoverableBackup() async throws {
        for folder in [local, remote] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false) }
        try Data("old".utf8).write(to: remote.appending(path: "old.txt"))
        try Data("new".utf8).write(to: local.appending(path: "new.txt"))
        let existing = try await existingDestination(.upload)
        let denied = RemoteFileService { commands, token in
            if commands.hasPrefix("rm ") { return ProcessResult(status: 1, output: "Permission denied") }
            return try await runLocalSFTP(commands, token)
        }

        let warning = try await denied.upload(localPath: local.path, remotePath: remote.path, replacing: existing,
                                              cancellation: CancellableProcess())
        let message = try #require(warning)
        let parent = remote.deletingLastPathComponent()
        let names = try FileManager.default.contentsOfDirectory(atPath: parent.path)
        let backup = parent.appending(path: try #require(names.first { $0.hasPrefix(".inchspace-backup-") }))
        #expect(message.contains(backup.path))
        #expect(try Data(contentsOf: remote.appending(path: "new.txt")) == Data("new".utf8))
        #expect(try Data(contentsOf: backup.appending(path: "old.txt")) == Data("old".utf8))
    }

    @Test func replacesNonemptyLocalFolderUsingMacOSSwap() async throws {
        let remoteFolder = root.appending(path: "remote-folder")
        let localFolder = root.appending(path: "local-folder")
        try FileManager.default.createDirectory(at: remoteFolder, withIntermediateDirectories: false)
        try FileManager.default.createDirectory(at: localFolder, withIntermediateDirectories: false)
        try Data("new payload".utf8).write(to: remoteFolder.appending(path: "new.txt"))
        try Data("old payload".utf8).write(to: localFolder.appending(path: "old.txt"))

        let existing = try #require(try LocalFileService().existingItem(at: localFolder.path))
        try await service.download(
            remotePath: remoteFolder.path,
            to: LocalDownload(destination: localFolder.path),
            isDirectory: true,
            replacing: existing,
            cancellation: CancellableProcess()
        )

        #expect(FileManager.default.fileExists(atPath: localFolder.appending(path: "new.txt").path))
        #expect(!FileManager.default.fileExists(atPath: localFolder.appending(path: "old.txt").path))
        #expect(try String(contentsOf: localFolder.appending(path: "new.txt"), encoding: .utf8) == "new payload")
        #expect(try FileManager.default.contentsOfDirectory(atPath: localFolder.path) == ["new.txt"])
    }

    @Test func rejectsLineBreaksBeforeLaunchingBatch() async throws {
        let rejecting = RemoteFileService { _, _ in
            Issue.record("A path containing a line break reached the SFTP batch runner")
            throw RemoteFileError.invalidPath
        }
        try Data().write(to: local)
        await #expect(throws: RemoteFileError.self) {
            try await rejecting.upload(localPath: local.path, remotePath: remote.path + "\nname", cancellation: CancellableProcess())
        }
        await #expect(throws: RemoteFileError.self) {
            try await rejecting.download(remotePath: remote.path + "\rname", to: LocalDownload(destination: local.path),
                                         isDirectory: false, cancellation: CancellableProcess())
        }
    }

    private func existingDestination(_ direction: TransferDirection) async throws -> FileItem {
        switch direction {
        case .upload: try #require(try await service.existingItem(at: remote.path))
        case .download: try #require(try LocalFileService().existingItem(at: local.path))
        }
    }

    private func transfer(_ direction: TransferDirection, using service: RemoteFileService, replacing existing: FileItem?) async throws {
        switch direction {
        case .upload:
            try await service.upload(localPath: local.path, remotePath: remote.path, replacing: existing, cancellation: CancellableProcess())
        case .download:
            try await service.download(remotePath: remote.path, to: LocalDownload(destination: local.path), isDirectory: false,
                                       replacing: existing, cancellation: CancellableProcess())
        }
    }
}
