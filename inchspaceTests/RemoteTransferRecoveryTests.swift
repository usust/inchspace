import Foundation
import Testing
@testable import inchspace

/// Each case has its own login, trust store, preferences, recovery records and file trees.
@MainActor
final class RemoteTransferRecoveryTests {
    private let root: URL
    private let defaults: UserDefaults
    private let server = Server(name: "Recovery", host: "recovery.test", user: "dev", credentialID: UUID())
    private let bytes = Data(repeating: 0x21, count: 192 * 1024) + Data(repeating: 0xcc, count: 256 * 1024)
    private let original = Data("approved original".utf8)
    private var local: URL { root.appending(path: "local") }
    private var remote: URL { root.appending(path: "remote") }
    private var knownHosts: URL { root.appending(path: "known_hosts") }
    private var prefix: URL { root.appending(path: "prefix") }
    private var hostKey = "fixture"
    private var manager: ServerManager?
    private lazy var workspace = makeWorkspace()
    private var queue: TransferManager { workspace.transfers }
    private var commands: [String] = []
    private var interrupted: Set<String> = []
    private var initialGeneration: UUID?
    private var failAfterPrefix = false

    init() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        root = directory
        defaults = try #require(UserDefaults(suiteName: directory.lastPathComponent))
        for folder in [local, remote] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        defaults.set(local.path, forKey: "remoteFiles.lastLocalPath")
        try bytes.prefix(192 * 1024).write(to: prefix)
    }

    deinit {
        UserDefaults.standard.removePersistentDomain(forName: root.lastPathComponent)
        try? FileManager.default.removeItem(at: root)
    }

    @Test(arguments: [TransferDirection.upload, .download])
    func rapidReconnectRebindsTheOriginalJobWhileItsOldAttemptIsStopping(_ direction: TransferDirection) async throws {
        defer { workspace.disconnectAll() }
        let job = try await start(direction)
        let manager = try #require(self.manager)
        workspace.active.disconnect()
        // No wait for the interrupted attempt to finish recording its checkpoint.
        let offline = try #require(row(job.id))
        workspace.reconnect(offline, in: manager)
        workspace.reconnect(offline, in: manager)
        try await expectCompleted(job)
        let recovered = try #require(row(job.id))
        #expect(recovered.connectionGeneration != job.connectionGeneration)
        #expect(workspace.owner(of: recovered) === workspace.active)
        #expect(queue.transfers.count == 1)
        await restart()
        #expect(queue.transfers.isEmpty)
    }

    @Test(arguments: [TransferDirection.upload, .download])
    func terminationRestoresRunningAndWaitingJobsExactlyOnce(_ direction: TransferDirection) async throws {
        defer { workspace.disconnectAll() }
        let source = direction == .upload ? local : remote
        for index in 1...4 { try bytes.write(to: source.appending(path: "file \(index).bin")) }
        try await connect()
        enqueue(direction)
        // Three running slots, plus one job that has never created a staging file.
        try await wait { self.interrupted.count == 3 && self.queue.transfers.count == 4 }
        let jobs = queue.transfers
        #expect(jobs.filter { $0.state == .waiting }.count == 1)
        await restart()
        try expectOffline(jobs)
        try await connect()
        for job in jobs { try await expectCompleted(job, resumed: job.state == .transferring) }
        #expect(Set(queue.transfers.map(\.id)) == Set(jobs.map(\.id)))
        #expect(queue.transfers.count == 4)
        #expect(try stagingFiles(in: direction == .upload ? remote : local).isEmpty)
    }

    @Test(arguments: [TransferDirection.upload, .download], [true, false])
    func manualPauseAndFailedCopyNeedExplicitResumeAfterRestart(_ direction: TransferDirection, failure: Bool) async throws {
        defer { workspace.disconnectAll() }
        failAfterPrefix = failure
        let job = try await start(direction)
        if !failure { queue.pause(job.id) }
        try await wait { self.row(job.id)?.state == (failure ? .failed : .paused) && self.row(job.id)?.hasPartialData == true }
        await restart()
        try expectOffline([job])
        try await connect()
        try await wait { self.row(job.id)?.awaitingConnection == false }
        let paused = try #require(row(job.id))
        #expect(paused.state == .paused)
        #expect(paused.canResume)
        #expect(paused.transferredBytes == 192 * 1024)
        #expect(try Data(contentsOf: URL(fileURLWithPath: job.destination)) == original)
        #expect(resumeCommands(for: job).isEmpty)
        queue.resume(job.id)
        try await expectCompleted(job)
    }

    enum MissingStage: CaseIterable {
        case upload, downloadDirectory, downloadPayload
    }

    @Test(arguments: MissingStage.allCases)
    func removedStagingAreaRestartsWithAFreshNameAndIntactDestination(_ missing: MissingStage) async throws {
        defer { workspace.disconnectAll() }
        let direction: TransferDirection = missing == .upload ? .upload : .download
        let job = try await start(direction)
        await restart()
        let old = try #require(queue.record(for: job.id)?.plan.stagingPath)
        try FileManager.default.removeItem(atPath: missing == .downloadPayload ? old + "/payload" : old)
        #expect(try Data(contentsOf: URL(fileURLWithPath: job.destination)) == original)
        let previousCount = commands.count
        try await connect()
        try await wait { self.row(job.id)?.state == .completed || self.row(job.id)?.state == .failed }
        #expect(row(job.id)?.state == .completed)
        #expect(resumeCommands(for: job).isEmpty)
        let copies = commands.dropFirst(previousCount).filter { $0.hasPrefix(direction == .upload ? "put " : "get ") }
        #expect(copies.count == 1)
        #expect(copies.first?.contains(old) == false)
        #expect(try stagingFiles(in: direction == .upload ? remote : local).isEmpty)
        #expect(try Data(contentsOf: URL(fileURLWithPath: job.destination)) == bytes)
    }

    @Test(arguments: [TransferDirection.upload, .download])
    func replacingADirectoryRequiresFreshApprovalForTheReconnectedAttempt(_ direction: TransferDirection) async throws {
        defer { workspace.disconnectAll() }
        let job = try await start(direction, replacingDirectory: true)
        await restart()
        let child = URL(fileURLWithPath: job.destination).appending(path: "child.txt")
        try Data("new edits".utf8).write(to: child)
        try await connect()
        let restored = try #require(row(job.id))
        #expect(restored.requiresDirectoryConfirmation)
        queue.resume(job.id)
        queue.resume(job.id, confirmingDirectoryFor: job.attemptID)
        #expect(row(job.id)?.state == .paused)
        #expect(try String(contentsOf: child, encoding: .utf8) == "new edits")
        queue.resume(job.id, confirmingDirectoryFor: restored.attemptID)
        try await expectCompleted(job)
    }

    @Test(arguments: [TransferDirection.upload, .download])
    func cancellingAnOfflineJobCannotResurrectItOnRestart(_ direction: TransferDirection) async throws {
        defer { workspace.disconnectAll() }
        let job = try await start(direction)
        workspace.disconnectAll()
        try await wait { self.row(job.id)?.awaitingConnection == true && self.row(job.id)?.hasPartialData == true }
        try expectOffline([job])
        queue.cancel(job.id)
        #expect(row(job.id) == nil || row(job.id)?.state == .cancelled)
        await restart()
        #expect(row(job.id) == nil)
        if direction == .download { #expect(try stagingFiles(in: local).isEmpty) }
        else { #expect(try stagingFiles(in: remote).count == 1) }
        try await connect()
        #expect(queue.transfers.isEmpty)
        #expect(resumeCommands(for: job).isEmpty)
        #expect(try Data(contentsOf: URL(fileURLWithPath: job.destination)) == original)
    }

    @Test(arguments: [TransferDirection.upload, .download], [true, false])
    func changedSourceOrDestinationInvalidatesTheOldApproval(_ direction: TransferDirection, changeSource: Bool) async throws {
        defer { workspace.disconnectAll() }
        let job = try await start(direction)
        workspace.active.disconnect()
        try await wait { self.row(job.id)?.awaitingConnection == true && self.row(job.id)?.hasPartialData == true }
        let source = URL(fileURLWithPath: job.source)
        let destination = URL(fileURLWithPath: job.destination)
        let changed = Data("a newer destination".utf8)
        if changeSource {
            // Match the old size and timestamp to exercise the local identity or reget overlap check.
            let date = try #require(try source.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
            try Data(repeating: 0x8a, count: bytes.count).write(to: source, options: .atomic)
            try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: source.path)
        } else {
            try changed.write(to: destination, options: .atomic)
        }
        await restart()
        try expectOffline([job])
        try await connect()
        try await wait { self.row(job.id)?.state == .failed || self.row(job.id)?.state == .completed }
        #expect(row(job.id)?.state == .failed)
        #expect(!queue.canRetry(job.id))
        #expect(try Data(contentsOf: destination) == (changeSource ? original : changed))
    }

    @Test func onlyTheOriginalServerIDEndpointAndPinnedHostKeyCanResumeAnUpload() async throws {
        defer { workspace.disconnectAll() }
        let job = try await start(.upload)
        await restart()
        var otherID = server
        otherID.id = UUID()
        var otherEndpoint = server
        otherEndpoint.user = "another-user"
        for (candidate, key) in [(otherID, "fixture"), (otherEndpoint, "fixture"), (server, "rotated")] {
            // The new key is already trusted. A successful login alone must not release the old job.
            try await connect(candidate, key: key)
            queue.resume(job.id)
            try expectOffline([job])
            #expect(resumeCommands(for: job).isEmpty)
            #expect(try Data(contentsOf: URL(fileURLWithPath: job.destination)) == original)
            workspace.disconnectAll()
        }
        try await connect()
        try await expectCompleted(job)
    }

    private func makeWorkspace() -> RemoteFileWorkspace {
        let transport = SFTPTransport(knownHostsURL: knownHosts, password: { _ in throw RemoteFileError.noServer }) { [weak self] exe, args, _, _, _ in
            guard exe == "/usr/bin/ssh-keyscan", let self, let host = args.last else { throw RemoteFileError.noServer }
            return ProcessResult(status: 0, output: "\(host) ssh-ed25519 \(self.hostKey)\n")
        }
        return RemoteFileWorkspace(defaults: defaults, recoveryDirectory: root.appending(path: "recovery")) { [weak self] suffix, jump in
            RemoteFileService(controlSuffix: suffix, jumpHost: jump, transport: transport) { [weak self] commands, token in
                guard let self else { throw CancellationError() }
                return try await self.run(commands, token: token)
            }
        }
    }

    private func connect(_ candidate: Server? = nil, key: String = "fixture") async throws {
        let target = candidate ?? server
        hostKey = key
        try Data("\(target.host) ssh-ed25519 \(key)\n".utf8).write(to: knownHosts)
        let persistence = ServerPersistence(fileURL: root.appending(path: "servers.json"))
        try persistence.save(ServerLibrary(servers: [target]))
        let manager = ServerManager(persistence: persistence)
        self.manager = manager
        workspace.open(target, in: manager)
        try await wait { self.workspace.active.connectionState == .connected && !self.workspace.active.isRemoteLoading }
        #expect(workspace.active.selectedServerID == target.id)
    }

    private func restart() async {
        await workspace.prepareForTermination()
        manager = nil
        workspace = makeWorkspace()
    }

    private func enqueue(_ direction: TransferDirection) {
        let tab = workspace.active
        initialGeneration = tab.connectionGeneration
        if direction == .upload { tab.upload(tab.localItems) } else { tab.download(tab.remoteItems) }
    }

    private func start(_ direction: TransferDirection, replacingDirectory: Bool = false) async throws -> FileTransfer {
        let source = direction == .upload ? local : remote
        let destination = direction == .upload ? remote : local
        let name = "可恢复 文件.bin"
        try bytes.write(to: source.appending(path: name))
        let target = destination.appending(path: name)
        if replacingDirectory { try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false) }
        let existing = replacingDirectory ? target.appending(path: "child.txt") : target
        try original.write(to: existing)
        try await connect()
        enqueue(direction)
        try await wait { self.workspace.active.pendingConflict != nil }
        workspace.active.resolveConflict(.replace)
        workspace.active.conflictSheetDismissed()
        try await wait { self.interrupted.count == 1 }
        let job = try #require(queue.transfers.first)
        #expect(job.isResumable)
        #expect(try Data(contentsOf: existing) == original)
        return job
    }

    private func row(_ id: UUID) -> FileTransfer? { queue.transfers.first { $0.id == id } }

    private func expectOffline(_ jobs: [FileTransfer]) throws {
        for job in jobs {
            let offline = try #require(row(job.id))
            #expect(offline.state == .paused)
            #expect(offline.awaitingConnection)
            #expect(!offline.canResume)
        }
    }

    private func resumeCommands(for job: FileTransfer) -> [String] {
        let verb = job.direction == .upload ? "reput" : "reget"
        return commands.filter { $0.hasPrefix("\(verb) \"\(job.source)\" ") }
    }

    private func expectCompleted(_ job: FileTransfer, resumed: Bool = true) async throws {
        try await wait { self.row(job.id)?.state == .completed || self.row(job.id)?.state == .failed }
        let final = try #require(row(job.id))
        #expect(final.state == .completed, "\(final.error ?? "")")
        #expect(!final.awaitingConnection && !final.hasPartialData)
        #expect(final.transferredBytes == job.totalBytes)
        #expect(resumeCommands(for: job).count == (resumed ? 1 : 0))
        let first = job.direction == .upload ? "put" : "get"
        #expect(commands.filter { $0.hasPrefix("\(first) \"\(job.source)\" ") }.count == 1)
        #expect(try Data(contentsOf: URL(fileURLWithPath: job.destination)) == bytes)
    }

    private func stagingFiles(in folder: URL) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { $0.hasPrefix(".inchspace-transfer-") }
    }

    private func wait(line: UInt = #line, _ ready: () -> Bool) async throws {
        for _ in 0..<600 {
            if ready() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        let status = queue.transfers.map { "\($0.filename) · \($0.state.rawValue) \($0.error ?? "")" }
        throw RemoteFileError.processFailed("第 \(line) 行等待超时，连接状态 \(workspace.active.connectionState.title)，队列 \(status)")
    }

    private func run(_ batch: String, token: CancellableProcess?) async throws -> ProcessResult {
        if batch == "pwd\n" { return ProcessResult(status: 0, output: "Remote working directory: \(remote.path)\n") }
        commands.append(batch)
        // Transfer a real prefix using OpenSSH. Hold the first copy open until pause/disconnect,
        // so the test doesn't have to race a process or depend on machine throughput.
        let first = batch.hasPrefix("get ") || batch.hasPrefix("put ")
        let source = first ? batch.split(separator: "\"").dropFirst().first.map(String.init) : nil
        let interrupt = initialGeneration == workspace.active.connectionGeneration && source.map { !interrupted.contains($0) } == true
        var commands = batch
        if let source, interrupt { commands = batch.replacingOccurrences(of: source, with: prefix.path) }
        let result = try await OpenSSHProcess.run(executable: "/usr/bin/sftp", arguments: ["-q", "-b", "-", "-D", "/usr/libexec/sftp-server"],
                                                  input: Data(commands.utf8), environment: RemoteFileService.sftpEnvironment, cancellation: token)
        if let source, interrupt, result.status == 0 {
            interrupted.insert(source)
            if !failAfterPrefix { try await Task.sleep(for: .seconds(15)) }
            throw RemoteFileError.timeout
        }
        return result
    }
}
