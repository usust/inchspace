import AppKit
import SwiftUI
import XCTest
@testable import inchspace

final class ArchiveCleanerTests: XCTestCase {
    private func makeArchive(_ names: [String]) throws -> URL {
        let manager = FileManager.default
        let directory = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let contents = directory.appendingPathComponent("contents", isDirectory: true)
        try manager.createDirectory(at: contents, withIntermediateDirectories: true)
        addTeardownBlock { try manager.removeItem(at: directory) }
        for name in names {
            let file = contents.appendingPathComponent(name)
            if name.hasSuffix("/") {
                try manager.createDirectory(at: file, withIntermediateDirectories: true)
                continue
            }
            try manager.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(name.utf8).write(to: file)
        }
        let archive = directory.appendingPathComponent("项目 1.zip")
        let (status, detail) = try SystemToolCommand.run("/usr/bin/tar", [
            "--no-mac-metadata", "--no-recursion", "--format", "zip", "-cf", archive.path, "-C", contents.path
        ] + names)
        XCTAssertEqual(status, 0, detail)
        return archive
    }

    func testDefaultReplacesOriginalAndReportsDeletedPathsWithoutCreatingCopy() throws {
        let kept = ["中文目录/笔记 1.txt", "README.md"]
        let removed = ["中文目录/.DS_Store", "__MACOSX/中文目录/._笔记 1.txt", "._README.md"]
        let source = try makeArchive(kept + removed)
        let result = try XCTUnwrap(ArchiveCleaner.clean(source))

        XCTAssertEqual(result.output, source)
        XCTAssertEqual(result.removedPaths, removed)
        let (status, listing) = try SystemToolCommand.run("/usr/bin/env", [
            "LC_ALL=en_US.UTF-8", "/usr/bin/tar", "--options", "zip:!mac-ext", "-tf", source.path
        ])
        XCTAssertEqual(status, 0)
        XCTAssertEqual(listing.split(separator: "\n").map(String.init), kept)
        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: source.deletingLastPathComponent().path)),
                       ["contents", source.lastPathComponent])
        let cleaned = try Data(contentsOf: source)
        XCTAssertNil(try ArchiveCleaner.clean(source))
        XCTAssertEqual(try Data(contentsOf: source), cleaned)
    }

    func testCleansNestedMetadataAndPreservesSourceAndExistingExport() throws {
        let kept = [".env", "src/.gitignore", "nested/.DS_Store.txt", "my__MACOSX/info", "docs/read me.txt"]
        let removed = [".Store", "a/b/.DS_Store", "._icon", "a/._image", "__MACOSX/a", "a/__MACOSX/b/file", "a/.Trashes/1"]
        let source = try makeArchive(kept + removed)
        let original = try Data(contentsOf: source)
        let existing = source.deletingLastPathComponent().appendingPathComponent("项目 1-cleaned.zip")
        try Data("existing".utf8).write(to: existing)

        let result = try XCTUnwrap(ArchiveCleaner.clean(source, mode: .copy))
        XCTAssertEqual(result.removedPaths, removed)
        let copy = result.output
        XCTAssertEqual(copy.lastPathComponent, "项目 1-cleaned-2.zip")
        let (status, listing) = try SystemToolCommand.run("/usr/bin/unzip", ["-Z1", copy.path])
        XCTAssertEqual(status, 0)
        XCTAssertEqual(Set(listing.split(separator: "\n").map(String.init)), Set(kept))
        for file in kept {
            let (status, contents) = try SystemToolCommand.run("/usr/bin/unzip", ["-p", copy.path, file])
            XCTAssertEqual(status, 0)
            XCTAssertEqual(contents, file)
        }
        XCTAssertEqual(try Data(contentsOf: source), original)
        XCTAssertEqual(try String(contentsOf: existing, encoding: .utf8), "existing")
        XCTAssertNil(try ArchiveCleaner.clean(copy, mode: .copy))
    }

    func testDeletedFilesAppearBeforeTheirDirectoryEntries() throws {
        let folders = ["__MACOSX/", "__MACOSX/资料/", "__MACOSX/资料/图片/"]
        let files = ["__MACOSX/资料/图片/._封面.png", "资料/.DS_Store"]
        let source = try makeArchive(["资料/图片/封面.png"] + folders + files)
        let result = try XCTUnwrap(ArchiveCleaner.clean(source))
        XCTAssertEqual(result.removedPaths, files + folders)
        let (status, contents) = try SystemToolCommand.run("/usr/bin/tar", ["-xOf", source.path])
        XCTAssertEqual(status, 0)
        XCTAssertEqual(contents, "资料/图片/封面.png")
    }

    func testMetadataOnlyArchiveProducesAnEmptyZip() throws {
        let source = try makeArchive([".DS_Store"])
        let result = try XCTUnwrap(ArchiveCleaner.clean(source))
        XCTAssertEqual(result.removedPaths, [".DS_Store"])
        let (status, entries) = try SystemToolCommand.run("/usr/bin/tar", ["-tf", source.path])
        XCTAssertEqual(status, 0)
        XCTAssertEqual(entries, "")
    }

    @MainActor
    private func waitForQueue(_ queue: ArchiveCleaningQueue) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while queue.batch.running && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(15)) }
        XCTAssertFalse(queue.batch.running)
    }

    @MainActor
    func testQueueDeduplicatesSourcesAndRetriesOnlyFailedArchive() async throws {
        let dirty = try makeArchive([".DS_Store", "keep.txt"])
        let clean = try makeArchive(["notes.txt"])
        let invalid = try makeArchive(["._notes", "keep.txt"])
        let validBytes = try Data(contentsOf: invalid)
        try Data("invalid".utf8).write(to: invalid)
        let queue = ArchiveCleaningQueue()
        XCTAssertEqual(queue.saveMode, .inPlace)

        queue.start([dirty, clean, invalid, dirty])
        try await waitForQueue(queue)
        XCTAssertEqual(queue.sources, [dirty, clean, invalid])
        XCTAssertEqual(queue.batch.finished, 3)
        XCTAssertTrue(queue.batch.canRetry)
        XCTAssertEqual(queue.batch.details.count, 2)
        XCTAssertEqual(queue.outputs, [dirty])
        guard case .saved(let first) = queue.outcomes[dirty] else { return XCTFail("应已清理原包") }
        XCTAssertEqual(first.removedPaths, [".DS_Store"])
        if case .unchanged = queue.outcomes[clean] {} else { XCTFail("干净的 ZIP 应跳过") }

        try validBytes.write(to: invalid)
        queue.saveMode = .copy
        queue.batch.retry()
        try await waitForQueue(queue)
        XCTAssertFalse(queue.batch.canRetry)
        XCTAssertEqual(queue.batch.finished, 1)
        XCTAssertEqual(queue.outputs.count, 2)
        XCTAssertEqual(queue.outputs.first, dirty)
        XCTAssertEqual(queue.outputs.last?.lastPathComponent, "项目 1-cleaned.zip")
        XCTAssertEqual(try Data(contentsOf: invalid), validBytes)
        guard case .saved(let retried) = queue.outcomes[invalid] else { return XCTFail("重试应生成副本") }
        XCTAssertEqual(retried.removedPaths, ["._notes"])
    }

    func testInvalidArchiveLeavesNoOutput() throws {
        let source = try makeArchive([".env"])
        try Data("invalid".utf8).write(to: source)
        XCTAssertThrowsError(try ArchiveCleaner.clean(source))
        XCTAssertEqual(try Data(contentsOf: source), Data("invalid".utf8))
        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: source.deletingLastPathComponent().path)),
                       ["contents", source.lastPathComponent])
    }

    @MainActor
    func testSaveModePickerControlsNextCleanup() async throws {
        let queue = ArchiveCleaningQueue()
        let host = NSHostingView(rootView: ArchiveCleanerContent(queue: queue, batch: queue.batch))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 615, height: 560),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }

        func findPicker(_ view: NSView) -> NSSegmentedControl? {
            if let picker = view as? NSSegmentedControl { return picker }
            return view.subviews.compactMap(findPicker).first
        }
        host.layoutSubtreeIfNeeded()
        let picker = try XCTUnwrap(findPicker(host))
        XCTAssertEqual(picker.selectedSegment, 0)
        XCTAssertEqual(picker.label(forSegment: 0), "直接修改原包")
        XCTAssertEqual(picker.label(forSegment: 1), "创建新副本")
        picker.selectedSegment = 1
        XCTAssertTrue(picker.sendAction(picker.action, to: picker.target))
        XCTAssertEqual(queue.saveMode, .copy)
        let source = try makeArchive(["作品集/说明.txt", "作品集/.DS_Store"])
        let original = try Data(contentsOf: source)
        queue.start([source])
        try await waitForQueue(queue)
        XCTAssertEqual(queue.outputs.first?.lastPathComponent, "项目 1-cleaned.zip")
        XCTAssertEqual(try Data(contentsOf: source), original)
    }
}
