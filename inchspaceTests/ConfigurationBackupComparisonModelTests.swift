import Darwin
import Foundation
import XCTest
@testable import inchspace

@MainActor
final class ConfigurationBackupComparisonModelTests: XCTestCase {
    private func document() throws -> Data {
        try ConfigurationBackup(library: .init(), preferences: .init(hidesAfterOpen: true, windowPosition: .screenCenter),
                                appVersion: "1.0").encoded()
    }

    private func directory() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: folder) }
        return folder
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while !condition() {
            guard ContinuousClock.now < deadline else { throw CocoaError(.coderValueNotFound) }
            try await Task.sleep(for: .milliseconds(3))
        }
    }

    func testLoadsRealLocalBackupsComparesSwapsAndResetsSelectionNumbers() async throws {
        let folder = try directory()
        let aURL = folder.appendingPathComponent("第一份 #25%.inchspacebackup")
        let bURL = folder.appendingPathComponent("b.inchspacebackup")
        let legacy = try document()
        let modular = try ConfigurationBackup(library: nil, preferences: .init(hidesAfterOpen: false, windowPosition: .screenCenter),
                                              layout: nil, tools: .init(archiveLayout: "icons", petSize: "large",
                                                                        bubbleSeconds: 8, chatSidebarVisible: false),
                                              appVersion: "2.1").encoded()
        try legacy.write(to: aURL)
        try modular.write(to: bURL)

        let model = ConfigurationBackupComparisonModel()
        model.load(aURL, for: .a)
        try await waitUntil { !model.isBusy }
        XCTAssertEqual(model.snapshot(.a)?.sections, [.library, .preferences])
        model.compare()
        XCTAssertFalse(model.isBusy)
        XCTAssertEqual(model.selectionNumber(.a), 1)
        model.load(bURL, for: .b)
        try await waitUntil { !model.isBusy }
        XCTAssertEqual(model.selectionNumber(.b), 2)
        XCTAssertTrue(model.canCompare)
        XCTAssertNil(model.report)
        model.compare()
        try await waitUntil { !model.isBusy }
        XCTAssertEqual(model.report?.shared, [.preferences])
        XCTAssertEqual(model.report?.onlyA, [.library])
        XCTAssertEqual(model.report?.onlyB, [.tools])
        XCTAssertEqual(model.report?.count(), 1)

        model.swap()
        XCTAssertNil(model.report)
        XCTAssertEqual(model.selectionNumber(.a), 2)
        XCTAssertEqual(model.selectionNumber(.b), 1)
        model.compare()
        model.cancel()
        XCTAssertNil(model.report)
        XCTAssertTrue(model.canCompare)
        model.compare()
        try await waitUntil { !model.isBusy }
        XCTAssertEqual(model.report?.onlyA, [.tools])
        XCTAssertEqual(model.report?.onlyB, [.library])
        model.clear()
        XCTAssertNil(model.snapshot(.a))
        XCTAssertNil(model.selectionNumber(.a))
        XCTAssertFalse(model.canCompare)
        model.load(aURL, for: .a)
        try await waitUntil { !model.isBusy }
        XCTAssertEqual(model.selectionNumber(.a), 1)
        model.leave()
        XCTAssertEqual(try Data(contentsOf: aURL), legacy)
        XCTAssertEqual(try Data(contentsOf: bURL), modular)
        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: folder.path)), [aURL.lastPathComponent, bURL.lastPathComponent])
    }

    func testFailedReplacementClearsOnlyItsSideAndDoesNotExposeURL() async throws {
        let good = try document()
        let model = ConfigurationBackupComparisonModel(reader: { url in
            if url.lastPathComponent == "bad" {
                throw NSError(domain: "fixture", code: 7,
                              userInfo: [NSLocalizedDescriptionKey: "private /Users/secret/bad"])
            }
            return good
        })
        model.load(URL(fileURLWithPath: "/synthetic/good"), for: .a)
        try await waitUntil { !model.isBusy }
        model.load(URL(fileURLWithPath: "/synthetic/good"), for: .b)
        try await waitUntil { !model.isBusy }
        model.compare()
        try await waitUntil { !model.isBusy }
        XCTAssertNotNil(model.report)
        model.load(URL(fileURLWithPath: "/synthetic/bad"), for: .b)
        XCTAssertNil(model.report)
        XCTAssertNil(model.selectionNumber(.b))
        XCTAssertEqual(model.loadingSide, .b)
        try await waitUntil { !model.isBusy }
        XCTAssertNotNil(model.snapshot(.a))
        XCTAssertNil(model.snapshot(.b))
        let error = try XCTUnwrap(model.errorMessage)
        XCTAssertTrue(error.hasPrefix("备份 B"))
        XCTAssertFalse(error.contains("private"))
        XCTAssertFalse(error.contains("/Users"))
        model.load(URL(fileURLWithPath: "/synthetic/good"), for: .b)
        try await waitUntil { !model.isBusy }
        XCTAssertNil(model.errorMessage)
        XCTAssertEqual(model.selectionNumber(.b), 3)
    }

    func testRejectsOversizeNonregularLinkedPlaceholderAndInvalidFilesWithoutNamesInErrors() async throws {
        let folder = try directory()
        let regular = folder.appending(path: "sensitive.inchspacebackup")
        let link = folder.appending(path: "sensitive-link")
        let parent = folder.appending(path: "sensitive-parent", directoryHint: .isDirectory)
        let placeholder = folder.appending(path: ".sensitive.icloud")
        let fifo = folder.appending(path: "sensitive-pipe")
        try document().write(to: regular)
        try document().write(to: placeholder)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: regular)
        try FileManager.default.createSymbolicLink(at: parent, withDestinationURL: folder)
        XCTAssertEqual(mkfifo(fifo.path, 0o600), 0)
        let host = try XCTUnwrap(URL(string: "file://remote.invalid/sensitive"))
        let model = ConfigurationBackupComparisonModel()
        for url in [link, parent.appending(path: regular.lastPathComponent), fifo, placeholder, folder, host] {
            model.load(url, for: .a)
            try await waitUntil { !model.isBusy }
            let message = try XCTUnwrap(model.errorMessage)
            XCTAssertTrue(message.contains("普通备份文件"))
            XCTAssertFalse(message.contains("sensitive"))
            XCTAssertNil(model.snapshot(.a))
        }
        try Data("sensitive malformed input".utf8).write(to: regular)
        model.load(regular, for: .a)
        try await waitUntil { !model.isBusy }
        XCTAssertTrue(try XCTUnwrap(model.errorMessage).contains("格式"))
        XCTAssertFalse(try XCTUnwrap(model.errorMessage).contains("sensitive"))
        let file = try FileHandle(forWritingTo: regular)
        try file.truncate(atOffset: UInt64(ConfigurationBackup.maximumFileSize + 1))
        try file.close()
        model.load(regular, for: .a)
        try await waitUntil { !model.isBusy }
        XCTAssertTrue(try XCTUnwrap(model.errorMessage).contains("10 MiB"))
        XCTAssertNil(model.selectionNumber(.a))
    }

    func testSettingsSearchOnlyNavigatesToBackup() {
        for query in ["备份对比", "对比两份备份", "备份差异", "比较备份"] {
            let entries = SettingsSearchEntry.matches(query)
            XCTAssertEqual(entries.map(\.anchor), ["backup"], query)
            XCTAssertEqual(entries.first?.tab, .backup, query)
            XCTAssertNil(entries.first?.target)
            XCTAssertNil(entries.first?.action)
        }
    }

    @MainActor private final class DelayedReader {
        private var continuations: [String: CheckedContinuation<Data, Error>] = [:]
        private(set) var returned: Set<String> = []

        func pending(_ name: String) -> Bool { continuations[name] != nil }

        func read(_ url: URL) async throws -> Data {
            let name = url.lastPathComponent
            defer { returned.insert(name) }
            return try await withCheckedThrowingContinuation { continuation in
                continuations[name] = continuation
            }
        }

        func finish(_ name: String, with result: Result<Data, Error>) {
            continuations.removeValue(forKey: name)?.resume(with: result)
        }
    }

    func testCancelledAndLateReadersCannotReplaceCurrentSelectionOrError() async throws {
        let reader = DelayedReader()
        let good = try document()
        let model = ConfigurationBackupComparisonModel(reader: { try await reader.read($0) })
        let old = URL(fileURLWithPath: "/synthetic/old")
        model.load(old, for: .a)
        try await waitUntil { reader.pending("old") }
        model.cancel()
        reader.finish("old", with: .success(good))
        try await waitUntil { reader.returned.contains("old") }
        XCTAssertNil(model.snapshot(.a))
        XCTAssertNil(model.errorMessage)

        model.load(URL(fileURLWithPath: "/synthetic/superseded"), for: .b)
        try await waitUntil { reader.pending("superseded") }
        let current = URL(fileURLWithPath: "/synthetic/current")
        model.load(current, for: .a)
        try await waitUntil { reader.pending("current") }
        reader.finish("superseded", with: .failure(LocalFileSnapshot.Failure.changed))
        try await waitUntil { reader.returned.contains("superseded") }
        XCTAssertTrue(model.isBusy)
        XCTAssertNil(model.errorMessage)
        XCTAssertEqual(model.loadingSide, .a)
        reader.finish("current", with: .success(good))
        try await waitUntil { !model.isBusy }
        XCTAssertEqual(model.selectionNumber(.a), 1)

        let late = URL(fileURLWithPath: "/synthetic/late")
        model.load(late, for: .b)
        try await waitUntil { reader.pending("late") }
        model.leave()
        reader.finish("late", with: .failure(NSError(domain: "fixture", code: 1)))
        try await waitUntil { reader.returned.contains("late") }
        XCTAssertNil(model.snapshot(.a))
        XCTAssertNil(model.snapshot(.b))
        XCTAssertNil(model.errorMessage)
    }
}
