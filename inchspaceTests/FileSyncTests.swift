import Foundation
import Testing
@testable import inchspace

@MainActor
struct FileSyncTests {
    @Test func duplicatePreservesRemoteConfigurationAndRequiresDistinctLocalFolder() {
        let task = FileSyncTask(name: "备份", serverID: UUID(), remotePath: "/srv/source", localPath: "/tmp/source", localBookmark: Data([1]), excludes: "*.tmp", lastSuccess: Date(), log: "同步失败：示例")
        let copy = task.duplicateDraft
        #expect(copy.id != task.id && copy.name == "备份 副本")
        #expect(copy.serverID == task.serverID && copy.remotePath == task.remotePath && copy.excludes == "*.tmp")
        #expect(copy.localPath.isEmpty && copy.localBookmark == nil && copy.lastSuccess == nil)
        #expect(copy.validationError != nil && task.lastFailure == "示例" && copy.lastFailure == nil)
    }

    @Test func batchPauseEnableAndDeletePersistAcrossReloads() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("tasks.json")
        let store = FileSyncStore(fileURL: file)
        let tasks = ["a", "b"].map { FileSyncTask(name: $0, serverID: UUID(), remotePath: "/fixture", localPath: root.appendingPathComponent($0).path, localBookmark: Data([1]), enabled: false) }
        for task in tasks { #expect(store.save(task)); try await store.perform(.enable, id: task.id) }
        let enabled = FileSyncStore(fileURL: file).tasks.map(\.enabled)
        #expect(enabled == [true, true])
        for task in tasks { try await store.perform(.pause, id: task.id) }
        #expect(FileSyncStore(fileURL: file).tasks.allSatisfy { !$0.enabled })
        for task in tasks { try await store.perform(.delete, id: task.id) }
        #expect(FileSyncStore(fileURL: file).tasks.isEmpty)
    }

    @Test func oldTaskConfigurationsRemainScheduled() throws {
        let old = FileSyncTask(name: "旧任务", serverID: UUID())
        var object = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(old)) as? [String: Any])
        object.removeValue(forKey: "realtime")
        var decoded = try JSONDecoder().decode(FileSyncTask.self, from: JSONSerialization.data(withJSONObject: object))
        #expect(decoded.mode == .scheduled)
        decoded.mode = .realtime
        #expect(decoded.realtime?.executable == "/usr/local/bin/inchspace-sync-watch")
        let restored = try JSONDecoder().decode(FileSyncTask.self, from: JSONEncoder().encode(decoded))
        #expect(restored.mode == .realtime)
        decoded.mode = .scheduled
        #expect(decoded.realtime == nil)
    }

    @Test func watchProtocolValidatesErrorsAndVersion() throws {
        #expect(try FileSyncWatchEvent.parse(Data(#"{"protocol":1,"type":"ready"}"#.utf8)).type == "ready")
        #expect(throws: (any Error).self) { try FileSyncWatchEvent.parse(Data(#"{"protocol":2,"type":"ready"}"#.utf8)) }
        #expect(throws: (any Error).self) { try FileSyncWatchEvent.parse(Data(#"{"protocol":1,"type":"error","message":"permission denied"}"#.utf8)) }
        #expect(throws: (any Error).self) { try FileSyncWatchEvent.parse(Data("sh: missing watcher".utf8)) }
    }

    @Test func eventStreamDeliversEventsAndStopsRemoteInput() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let script = root.appendingPathComponent("watch.sh")
        let stopped = root.appendingPathComponent("stopped")
        let body = "printf '%s\\n' '{\"protocol\":1,\"type\":\"ready\"}' '{\"protocol\":1,\"type\":\"change\"}'\ncat >/dev/null\nprintf done > " + FileSyncTask.shellQuote(stopped.path)
        try Data(body.utf8).write(to: script)
        let session = FileSyncWatchSession()
        var received: [String] = []
        do {
            for try await event in session.events(executable: "/bin/sh", arguments: [script.path]) {
                received.append(event.type)
                if received.count == 2 { session.stop() }
            }
        } catch { /* A stopped stream terminates with cancellation. */ }
        #expect(received == ["ready", "change"])
    }

    @Test func canceledStreamDoesNotLaunchProcess() async {
        let session = FileSyncWatchSession()
        session.stop()
        do {
            for try await _ in session.events(executable: "/bin/sh", arguments: ["-c", "exit 0"]) {
                Issue.record("Canceled stream should not yield events")
            }
        } catch { #expect(error is CancellationError) }
    }

    @Test func canceledTransferDoesNotLaunchProcess() async {
        let cancellation = CancellableProcess()
        cancellation.cancel()
        do {
            _ = try await OpenSSHProcess.run(executable: "/bin/sh", arguments: ["-c", "exit 0"], cancellation: cancellation)
            Issue.record("Canceled transfer should not launch a process")
        } catch { #expect(error is CancellationError) }
    }

    @Test func shellQuotingPreservesSpecialCharacters() async throws {
        let value = "/files with spaces/a'b;$HOME`id`/"
        let result = try await OpenSSHProcess.run(executable: "/bin/sh", arguments: ["-c", "printf '%s' " + FileSyncTask.shellQuote(value)])
        #expect(result.status == 0)
        #expect(result.output == value)
    }

    @Test func deletionRequiresExplicitSettingAndExcludesAreArguments() {
        var task = FileSyncTask(serverID: UUID(), remotePath: "user@host:'/data/'", excludes: "*.log\n.git/\n--delete")
        let args = FileSyncTask.arguments(task, destination: "/tmp/My Files", ssh: ["/usr/bin/ssh"])
        #expect(!args.contains("--delete-after"))
        #expect(args.suffix(3) == ["--", task.remotePath, "/tmp/My Files/"])
        #expect(args.contains("--exclude"))
        task.deletesLocalFiles = true
        #expect(FileSyncTask.arguments(task, destination: "/tmp/My Files", ssh: []).contains("--delete-after"))
    }

    @Test func overlappingDirectoriesAreRejected() {
        #expect(FileSyncStore.overlaps("/tmp/sync", "/tmp/sync/sub"))
        #expect(FileSyncStore.overlaps("/tmp/sync/sub", "/tmp/sync"))
        #expect(FileSyncStore.overlaps("/tmp/sync/../sync", "/tmp/sync"))
        #expect(!FileSyncStore.overlaps("/tmp/sync", "/tmp/sync-other"))
    }

    @Test func configurationSurvivesRestartAndRejectsOverlap() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let destination = root.appendingPathComponent("files")
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        let file = root.appendingPathComponent("tasks.json")
        let store = FileSyncStore(fileURL: file)
        var task = FileSyncTask(name: "备份", serverID: UUID(), remotePath: "/data", localPath: destination.path,
                                localBookmark: Data("bookmark-fixture".utf8))
        #expect(store.save(task))
        #expect(FileSyncStore(fileURL: file).tasks.first?.id == task.id)
        task.id = UUID()
        #expect(!store.save(task))
        store.delete(store.tasks[0])
        #expect(FileSyncStore(fileURL: file).tasks.isEmpty)
        #expect(FileManager.default.fileExists(atPath: destination.path))
    }

    @Test func rsyncCopiesUpdatesExcludesAndDeletesOnlyWhenEnabled() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let source = root.appendingPathComponent("remote files 'quoted'")
        let destination = root.appendingPathComponent("local files")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let ssh = root.appendingPathComponent("test-ssh")
        try Data("#!/bin/sh\nshift\nexec /bin/sh -c \"$*\"\n".utf8).write(to: ssh)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: ssh.path)
        let input = source.appendingPathComponent("hello.txt")
        try Data("first".utf8).write(to: input)
        try Data("excluded".utf8).write(to: source.appendingPathComponent("debug.log"))
        var task = FileSyncTask(serverID: UUID(), remotePath: "fixture:" + FileSyncTask.shellQuote(source.path + "/"), excludes: "*.log")
        let first = try await OpenSSHProcess.run(executable: "/usr/bin/rsync", arguments: FileSyncTask.arguments(task, destination: destination.path, ssh: [ssh.path]))
        #expect(first.status == 0, "\(first.output)")
        #expect(try String(contentsOf: destination.appendingPathComponent("hello.txt"), encoding: .utf8) == "first")
        #expect(!FileManager.default.fileExists(atPath: destination.appendingPathComponent("debug.log").path))
        try Data("updated file".utf8).write(to: input)
        let updated = try await OpenSSHProcess.run(executable: "/usr/bin/rsync", arguments: FileSyncTask.arguments(task, destination: destination.path, ssh: [ssh.path]))
        #expect(updated.status == 0)
        #expect(try String(contentsOf: destination.appendingPathComponent("hello.txt"), encoding: .utf8) == "updated file")
        try FileManager.default.removeItem(at: input)
        let preserved = try await OpenSSHProcess.run(executable: "/usr/bin/rsync", arguments: FileSyncTask.arguments(task, destination: destination.path, ssh: [ssh.path]))
        #expect(preserved.status == 0)
        #expect(FileManager.default.fileExists(atPath: destination.appendingPathComponent("hello.txt").path))
        task.deletesLocalFiles = true
        let deleted = try await OpenSSHProcess.run(executable: "/usr/bin/rsync", arguments: FileSyncTask.arguments(task, destination: destination.path, ssh: [ssh.path]))
        #expect(deleted.status == 0, "\(deleted.output)")
        #expect(!FileManager.default.fileExists(atPath: destination.appendingPathComponent("hello.txt").path))
    }

    @Test func realtimeChecksumDetectsSameSizeSameTimestampRewrite() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let source = root.appendingPathComponent("source")
        let destination = root.appendingPathComponent("destination")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let input = source.appendingPathComponent("same.txt")
        let output = destination.appendingPathComponent("same.txt")
        try Data("AAAA".utf8).write(to: input)
        try Data("BBBB".utf8).write(to: output)
        let date = Date(timeIntervalSince1970: 1700000000)
        for file in [input, output] { try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: file.path) }
        var task = FileSyncTask(serverID: UUID(), remotePath: source.path + "/")
        task.mode = .realtime
        let result = try await OpenSSHProcess.run(executable: "/usr/bin/rsync", arguments: FileSyncTask.arguments(task, destination: destination.path, ssh: []))
        #expect(result.status == 0, "\(result.output)")
        #expect(try String(contentsOf: output, encoding: .utf8) == "AAAA")
    }

    @Test func installerCommandPreservesPathsAndCleansStaging() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let source = root.appendingPathComponent("source")
        let bin = root.appendingPathComponent("bin")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let record = root.appendingPathComponent("arguments")
        let body = "#!/bin/sh\nprintf '%s\\n' \"$@\" > " + FileSyncTask.shellQuote(record.path)
        try Data(body.utf8).write(to: source.appendingPathComponent("install.sh"))
        try Data("fixture".utf8).write(to: source.appendingPathComponent("SHA256SUMS"))
        for (name, script) in [("id", "#!/bin/sh\necho 0\n"), ("sha256sum", "#!/bin/sh\nexit 0\n")] {
            let url = bin.appendingPathComponent(name)
            try Data(script.utf8).write(to: url)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
        }
        let archive = root.appendingPathComponent("archive 'quoted'.tar.gz")
        let packed = try await OpenSSHProcess.run(executable: "/usr/bin/tar", arguments: ["-czf", archive.path, "-C", source.path, "install.sh", "SHA256SUMS"])
        #expect(packed.status == 0)
        let directory = "/data/a'b; $(printf nope) % directory"
        let command = RemoteFileService.watcherInstallCommand(archivePath: archive.path, remoteDirectory: directory, user: "capture")
        let result = try await OpenSSHProcess.run(executable: "/bin/sh", arguments: ["-c", command], environment: ["PATH": bin.path + ":/usr/bin:/bin"])
        #expect(result.status == 0, "\(result.output)")
        #expect(try String(contentsOf: record, encoding: .utf8) == "--path\n" + directory + "\n--user\ncapture\n")
        #expect(!FileManager.default.fileExists(atPath: archive.path))
    }

    @Test func invalidRemotePathsAndIntervalsAreRejected() {
        var task = FileSyncTask(name: "备份", serverID: UUID(), remotePath: "relative", localPath: "/tmp/sync", localBookmark: Data())
        #expect(task.validationError != nil)
        task.remotePath = "/data\ninvalid"
        #expect(task.validationError != nil)
        task.remotePath = "/data"
        task.interval = 0
        #expect(task.validationError != nil)
        task.interval = 60
        #expect(task.validationError == nil)
    }
}
