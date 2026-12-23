import Darwin
import Foundation
import Testing
@testable import inchspace

@MainActor
struct FileSyncHistoryTests {
    private struct Fixture {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        let task = UUID()
        var local: URL { root.appending(path: "local", directoryHint: .isDirectory) }
        var privateRoot: URL { root.appending(path: "private", directoryHint: .isDirectory) }
        var edit: URL { local.appending(path: "sub/图.txt") }
        let history: FileSyncHistory
        init() throws {
            history = FileSyncHistory(root: root.appending(path: "private", directoryHint: .isDirectory))
            try FileManager.default.createDirectory(at: local.appending(path: "sub"), withIntermediateDirectories: true)
            try write("first")
        }
        func write(_ value: String) throws { try Data(value.utf8).write(to: edit, options: .atomic) }
        func close() { try? FileManager.default.removeItem(at: root) }
        func capture(_ text: String, success: Bool = true, policy: FileSyncHistoryPolicy = .init(), now: Date = .now) async throws {
            let snapshot = try await history.begin(taskID: task, name: "演示", destination: local, now: now)
            try write(text)
            _ = try await history.finish(snapshot, taskID: task, success: success, policy: policy, now: now)
        }
    }

    @Test func restoresDeletedAndOverwrittenFilesWithoutClobberingAnyCurrentFiles() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        let deleted = fixture.local.appending(path: "before.txt")
        try Data("keep old".utf8).write(to: deleted)
        try Data("untouched".utf8).write(to: fixture.local.appending(path: "static"))
        let history = fixture.history
        let snapshot = try await history.begin(taskID: fixture.task, name: "演示", destination: fixture.local)
        #expect(try await history.list().isEmpty)
        try FileManager.default.removeItem(at: deleted)
        try fixture.write("new")
        _ = try await history.finish(snapshot, taskID: fixture.task, success: true, policy: .init())
        let versions = try await history.list(taskID: fixture.task)
        let version = try #require(versions.first)
        #expect(version.complete)
        #expect(version.entries.count == 2)
        #expect(version.entries.first { $0.deleted }?.path == "before.txt")
        #expect(try FileManager.default.attributesOfItem(atPath: fixture.privateRoot.path)[.posixPermissions] as? Int == 0o700)
        let restored = try await history.restore(version, only: nil, into: fixture.root, excluding: [fixture.local.path])
        #expect(try String(contentsOf: restored.appending(path: "sub/图.txt"), encoding: .utf8) == "first")
        #expect(try String(contentsOf: restored.appending(path: "before.txt"), encoding: .utf8) == "keep old")
        #expect(try String(contentsOf: fixture.edit, encoding: .utf8) == "new")
        let search = try await FileSyncHistorySearch.search(versions, request: .init(revision: UUID(), term: "before", page: 0))
        let hit = try #require(search.hits.first)
        let located = try #require(hit.resolve(in: versions))
        let single = try await history.restore(located, only: hit.id.entry, into: fixture.root, excluding: [])
        #expect(single != restored)
        #expect(try FileManager.default.contentsOfDirectory(atPath: single.path) == ["before.txt"])
        #expect(try String(contentsOf: single.appending(path: "before.txt"), encoding: .utf8) == "keep old")
        await #expect(throws: (any Error).self) { try await history.restore(version, only: nil, into: fixture.local, excluding: []) }
        await #expect(throws: (any Error).self) { try await history.restore(version, only: nil, into: fixture.privateRoot, excluding: []) }
        try await history.remove(version)
        #expect(try await history.list().isEmpty)
        await #expect(throws: (any Error).self) { try await history.restore(located, only: hit.id.entry, into: fixture.root, excluding: []) }
    }

    @Test func failedAndInterruptedRunsSurviveRetentionAndUnchangedRunsAreEmpty() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        let history = fixture.history
        let pending = try await history.begin(taskID: fixture.task, name: "演示", destination: fixture.local)
        let reloaded = FileSyncHistory(root: fixture.privateRoot)
        #expect(try await reloaded.list().first?.complete == false)
        _ = try await history.finish(pending, taskID: fixture.task, success: true, policy: .init())
        #expect(try await history.list().isEmpty)
        let now = Date()
        try await fixture.capture("second", now: now.addingTimeInterval(-86401))
        try await fixture.capture("third", success: false, policy: .init(days: 1), now: now)
        #expect(try await history.list().count == 2)
        try await fixture.capture("four", policy: .init(days: 1), now: now.addingTimeInterval(1))
        #expect(try await history.list().count == 2)
        try await fixture.capture("last", policy: .init(versions: 1), now: now.addingTimeInterval(2))
        #expect(try await history.list().count == 2)
        try await fixture.capture("end", policy: .init(bytes: 3), now: now.addingTimeInterval(3))
        let versions = try await history.list()
        #expect(versions.count == 2)
        #expect(versions.first?.complete == true && versions.last?.complete == false)
        #expect(try await history.list(taskID: UUID()).isEmpty)
    }

    @Test func protectionRejectsOverlapsSymlinksAndChangedBackups() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        let history = fixture.history
        let fm = FileManager.default
        await #expect(throws: (any Error).self) { try await history.begin(taskID: fixture.task, name: "演示", destination: fixture.root) }
        let alias = fixture.local.appending(path: "alias")
        try fm.createSymbolicLink(at: alias, withDestinationURL: fixture.edit)
        await #expect(throws: (any Error).self) { try await history.begin(taskID: fixture.task, name: "演示", destination: fixture.local) }
        try fm.removeItem(at: alias)
        try await fixture.capture("changed")
        let versions = try await history.list()
        let version = try #require(versions.first)
        let entry = try #require(version.entries.first)
        let backup = fixture.privateRoot.appending(path: version.id.uuidString).appending(path: entry.id.uuidString)
        try fm.removeItem(at: backup)
        try fm.createSymbolicLink(at: backup, withDestinationURL: fixture.edit)
        let before = try fm.contentsOfDirectory(atPath: fixture.root.path).sorted()
        await #expect(throws: (any Error).self) { try await history.restore(version, only: nil, into: fixture.root, excluding: []) }
        #expect(try fm.contentsOfDirectory(atPath: fixture.root.path).sorted() == before)
        for path in ["../file", "/file", "sub/..", "sub/./file", "a//b", "", "bad\0name", "/\u{301}file", "../\u{301}file"] {
            #expect(!FileSyncHistory.validPath(path))
        }
    }

    @Test func unreadableVersionLeavesGoodVersionsRecoverableAndSuspendsPruning() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        let history = fixture.history
        let instant = Date()
        try await fixture.capture("second", now: instant)
        let original = try #require(try await history.list().first)
        let damaged = fixture.privateRoot.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: damaged, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let manifest = damaged.appending(path: "version.json")
        try PrivateFile.writeAtomically(Data("{".utf8), to: manifest)
        try await fixture.capture("third", policy: .init(versions: 1), now: instant.addingTimeInterval(1))
        let result = try await history.inventory(taskID: fixture.task)
        #expect(result.unreadable.map(\.lastPathComponent) == [damaged.lastPathComponent])
        #expect(result.versions.count == 2)
        let query = FileSyncHistorySearch.Request(revision: UUID(), term: "图.txt", page: 0)
        let search = try await FileSyncHistorySearch.search(result.versions, request: query)
        #expect(search.versionCount == 2)
        #expect(search.hits.last?.resolve(in: result.versions) == original)
        let otherTask = try await history.inventory(taskID: UUID())
        #expect(try await FileSyncHistorySearch.search(otherTask.versions, request: query).count == 0)
        #expect(try Data(contentsOf: manifest) == Data("{".utf8))
        let restored = try await history.restore(original, only: nil, into: fixture.root, excluding: [])
        #expect(try String(contentsOf: restored.appending(path: "sub/图.txt"), encoding: .utf8) == "first")
        try FileManager.default.removeItem(at: damaged)
        try await fixture.capture("last", policy: .init(versions: 1), now: instant.addingTimeInterval(2))
        #expect(try await history.list().count == 1)
    }

    @Test func fileNamesBeginningWithCombiningScalarsRemainInsideTheirOriginalFolders() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        let relative = "\u{301}accent/\u{301}file"
        let file = fixture.local.appending(path: relative)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("keep".utf8).write(to: file)
        let before = try await fixture.history.begin(taskID: fixture.task, name: "测试", destination: fixture.local)
        try FileManager.default.removeItem(at: file)
        _ = try await fixture.history.finish(before, taskID: fixture.task, success: true, policy: .init())
        let version = try #require(try await fixture.history.list().first)
        #expect(version.entries.first?.path == relative)
        let restored = try await fixture.history.restore(version, only: nil, into: fixture.root, excluding: [])
        #expect(try Data(contentsOf: restored.appending(path: relative)) == Data("keep".utf8))
    }

    @Test func countsAllActualChangesAndKeepsSchedulingSeparateFromHistory() async throws {
        var task = FileSyncTask(name: "任务", serverID: UUID(), remotePath: "/src", localPath: "/tmp/local", localBookmark: Data())
        #expect(task.historyPolicy == nil)
        let instant = Date()
        task.lastAttempt = instant
        #expect(task.nextScheduledSync == instant.addingTimeInterval(300))
        task.mode = .realtime
        #expect(task.nextScheduledSync == instant.addingTimeInterval(60))
        task.enabled = false
        #expect(task.nextScheduledSync == nil)
        task.historyPolicy = .init(bytes: -1)
        #expect(task.validationError != nil)
        let output = String(repeating: ">f.st.... sample\n", count: 2000) + "*deleting old\n.d..t.... ./\nNumber of files: 2000\n"
        let summary = await FileSyncPreview.summary(output)
        #expect(summary.count == 2001 && summary.log.count == 12000)
        let deletes = String(repeating: "*deleting old\n", count: 570) + "*deleting 最后\n"
        let preview = try await FileSyncPreview.parse(deletes)
        #expect(preview.page(5, matching: "", kind: .delete).rows.count == 71)
        #expect(preview.page(0, matching: "最后", kind: .delete).count == 1)
    }
}
