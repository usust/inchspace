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

    func testExplicitInPlaceReplacesOriginalAndReportsDeletedPathsWithoutCreatingCopy() throws {
        let kept = ["中文目录/笔记 1.txt", "README.md"]
        let removed = ["中文目录/.DS_Store", "__MACOSX/中文目录/._笔记 1.txt", "._README.md"]
        let source = try makeArchive(kept + removed)
        let result = try XCTUnwrap(ArchiveCleaner.clean(source, mode: .inPlace))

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
        XCTAssertNil(try ArchiveCleaner.clean(source, mode: .inPlace))
        XCTAssertEqual(try Data(contentsOf: source), cleaned)
    }

    func testCleansNestedMetadataAndPreservesSourceAndExistingExport() throws {
        let kept = [".env", "src/.gitignore", "nested/.DS_Store.txt", "my__MACOSX/info", "docs/read me.txt"]
        let removed = [".Store", "a/b/.DS_Store", "._icon", "a/._image", "__MACOSX/a", "a/__MACOSX/b/file", "a/.Trashes/1"]
        let source = try makeArchive(kept + removed)
        let original = try Data(contentsOf: source)
        let existing = source.deletingLastPathComponent().appendingPathComponent("项目 1-cleaned.zip")
        try Data("existing".utf8).write(to: existing)

        let result = try XCTUnwrap(ArchiveCleaner.clean(source))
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
        let result = try XCTUnwrap(ArchiveCleaner.clean(source, mode: .inPlace))
        XCTAssertEqual(result.removedPaths, files + folders)
        let (status, contents) = try SystemToolCommand.run("/usr/bin/tar", ["-xOf", source.path])
        XCTAssertEqual(status, 0)
        XCTAssertEqual(contents, "资料/图片/封面.png")
    }

    func testMetadataOnlyArchiveProducesAnEmptyZip() throws {
        let source = try makeArchive([".DS_Store"])
        let result = try XCTUnwrap(ArchiveCleaner.clean(source, mode: .inPlace))
        XCTAssertEqual(result.removedPaths, [".DS_Store"])
        let (status, entries) = try SystemToolCommand.run("/usr/bin/tar", ["-tf", source.path])
        XCTAssertEqual(status, 0)
        XCTAssertEqual(entries, "")
    }

    func testReviewBoundsSampleBytesAndRetainsDuplicateEntriesAndAccurateTotals() throws {
        let long = "资料/._" + String(repeating: "测试🌙", count: 22) + "封面.txt"
        let source = try makeArchive(["__MACOSX/", "__MACOSX/资料/", "keep.txt", long, "._same", "._same", ".DS_Store"])
        let bytes = try Data(contentsOf: source)
        let limits = try ArchiveCleaner.Original(at: source).limits(for: source)
        let counts = try ArchiveCleaner.preview(source, limits: limits)
        let review = try ArchiveCleaner.review(source, limits: limits)
        XCTAssertEqual(review.total, 7)
        XCTAssertEqual(review.matched, 6)
        XCTAssertEqual(counts.total, review.total)
        XCTAssertEqual(counts.matched, review.matched)
        XCTAssertEqual(review.samples.count, 3)
        let sample = try XCTUnwrap(review.samples.first)
        XCTAssertTrue(sample.hasPrefix("资料/._"))
        XCTAssertTrue(sample.hasSuffix("封面.txt"))
        XCTAssertTrue(sample.contains("…"))
        XCTAssertFalse(sample.contains("\u{fffd}"))
        XCTAssertLessThanOrEqual(sample.utf8.count, ArchiveCleaner.sampleByteLimit)
        XCTAssertEqual(Array(review.samples.dropFirst()), ["._same", "._same"])
        XCTAssertEqual(try Data(contentsOf: source), bytes)
    }

    func testReviewUsesDirectorySamplesAfterFilesAndNeverShowsAPartialListing() throws {
        let source = try makeArchive(["__MACOSX/", "__MACOSX/a/", "__MACOSX/a/b/", "__MACOSX/a/b/._photo"])
        let original = try ArchiveCleaner.Original(at: source)
        let review = try ArchiveCleaner.review(source, limits: original.limits(for: source))
        XCTAssertEqual(review.samples, ["__MACOSX/a/b/._photo", "__MACOSX/", "__MACOSX/a/"])
        for (entries, bytes) in [(3, 1_024), (10, 5)] {
            let limits = ArchiveCleaner.Limits(maximumEntries: entries, maximumOutputBytes: bytes,
                                               deadline: .now + .seconds(5), validateSource: {})
            XCTAssertThrowsError(try ArchiveCleaner.review(source, limits: limits))
        }
        XCTAssertEqual(try ArchiveCleaner.Original(at: source), original)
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
        XCTAssertEqual(queue.saveMode, .copy)

        queue.start([dirty, clean, invalid, dirty])
        try await waitForQueue(queue)
        XCTAssertEqual(queue.sources, [dirty, clean, invalid])
        XCTAssertEqual(queue.batch.finished, 3)
        XCTAssertTrue(queue.batch.canRetry)
        XCTAssertEqual(queue.batch.details.count, 2)
        let output = dirty.deletingLastPathComponent().appendingPathComponent("项目 1-cleaned.zip")
        XCTAssertEqual(queue.outputs, [output])
        guard case .saved(let first) = queue.outcomes[dirty] else { return XCTFail("应已创建副本") }
        XCTAssertEqual(first.removedPaths, [".DS_Store"])
        if case .unchanged = queue.outcomes[clean] {} else { XCTFail("干净的 ZIP 应跳过") }

        try validBytes.write(to: invalid)
        queue.saveMode = .copy
        queue.batch.retry()
        try await waitForQueue(queue)
        XCTAssertFalse(queue.batch.canRetry)
        XCTAssertEqual(queue.batch.finished, 1)
        XCTAssertEqual(queue.outputs.count, 2)
        XCTAssertEqual(queue.outputs.first, output)
        XCTAssertEqual(queue.outputs.last?.lastPathComponent, "项目 1-cleaned.zip")
        XCTAssertEqual(try Data(contentsOf: invalid), validBytes)
        guard case .saved(let retried) = queue.outcomes[invalid] else { return XCTFail("重试应生成副本") }
        XCTAssertEqual(retried.removedPaths, ["._notes"])
    }

    @MainActor
    func testInPlaceRetryIncludesPreviewFailuresAndRequiresNewApproval() async throws {
        let source = try makeArchive([".DS_Store", "first.txt"])
        let invalid = try makeArchive(["._second", "second.txt"])
        let clean = try makeArchive(["unchanged.txt"])
        let replacement = try Data(contentsOf: invalid)
        try Data("invalid".utf8).write(to: invalid)
        let queue = ArchiveCleaningQueue()
        queue.saveMode = .inPlace
        queue.start([source, invalid, clean])
        try await waitForQueue(queue)
        XCTAssertEqual(queue.pending.map(\.source), [source])
        let first = try XCTUnwrap(queue.review)
        XCTAssertEqual(first.failedCount, 1)
        XCTAssertEqual(first.unchangedCount, 1)
        XCTAssertEqual(first.items.first?.displayName, source.path)
        queue.confirmPreview(first.id)
        try await waitForQueue(queue)
        XCTAssertEqual(queue.outputs, [source])
        XCTAssertTrue(queue.batch.canRetry)
        XCTAssertEqual(queue.resultText, "成功 1，无需清理 1，失败 1")
        try replacement.write(to: invalid)
        queue.batch.retry()
        try await waitForQueue(queue)
        let retry = try XCTUnwrap(queue.review)
        XCTAssertNotEqual(first.id, retry.id)
        XCTAssertEqual(retry.failedCount, 0)
        XCTAssertEqual(retry.unchangedCount, 0)
        XCTAssertEqual(retry.items.first?.samples, ["._second"])
        XCTAssertEqual(queue.pending.map(\.source), [invalid])
        XCTAssertEqual(try Data(contentsOf: invalid), replacement)
        queue.confirmPreview(first.id)
        queue.cancelPreview(first.id)
        XCTAssertEqual(queue.review?.id, retry.id)
        XCTAssertFalse(queue.batch.running)
        queue.confirmPreview(retry.id)
        try await waitForQueue(queue)
        XCTAssertFalse(queue.batch.canRetry)
        XCTAssertEqual(queue.resultText, "成功 2，无需清理 1")
    }

    @MainActor
    func testInPlacePreviewRequiresOneApprovalAndRejectsStaleSelection() async throws {
        let source = try makeArchive([".DS_Store", "keep.txt"])
        let other = try makeArchive(["._a", "._b", "a", "b"])
        let clean = try makeArchive(["plain.txt"])
        let original = try Data(contentsOf: source)
        let modified = try source.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        let queue = ArchiveCleaningQueue()
        queue.saveMode = .inPlace
        queue.start([source, source, other, clean])
        try await waitForQueue(queue)
        let first = try XCTUnwrap(queue.review)
        XCTAssertEqual(queue.pending.map(\.matches), [1, 2])
        XCTAssertEqual(first.matches, 3)
        XCTAssertEqual(first.items.map(\.displayName), [source.path, other.path])
        XCTAssertTrue(queue.outputs.isEmpty)
        queue.cancelPreview(first.id)
        XCTAssertFalse(queue.awaitingConfirmation)
        XCTAssertEqual(try source.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate, modified)
        XCTAssertEqual(try Data(contentsOf: source), original)
        queue.start([source, other])
        try await waitForQueue(queue)
        let second = try XCTUnwrap(queue.review)
        queue.cancelPreview(first.id)
        queue.confirmPreview(first.id)
        XCTAssertEqual(queue.review?.id, second.id)
        XCTAssertFalse(queue.batch.running)
        let replacement = try Data(contentsOf: other)
        try replacement.write(to: source, options: .atomic)
        queue.confirmPreview(second.id)
        XCTAssertNil(queue.review)
        try await waitForQueue(queue)
        XCTAssertEqual(try Data(contentsOf: source), replacement)
        XCTAssertEqual(queue.outputs, [other])
        XCTAssertTrue(queue.batch.canRetry)
        queue.batch.retry()
        try await waitForQueue(queue)
        XCTAssertEqual(queue.pending.map(\.source), [source])
        XCTAssertEqual(queue.pending.first?.matches, 2)
        XCTAssertEqual(queue.pending.first?.samples, ["._a", "._b"])
        XCTAssertNotEqual(queue.review?.id, second.id)
        XCTAssertEqual(try Data(contentsOf: source), replacement)
    }

    @MainActor
    func testReviewIncludesEveryPendingPackageAndWarnsAboutEmptyResults() async throws {
        let first = try makeArchive([".DS_Store", "notes.txt"])
        let second = try makeArchive(["._one", "._two", "._three", "._four"])
        let third = try makeArchive([".Store"])
        let fourth = try makeArchive(["__MACOSX/._icon", "keep.txt"])
        let unique = fourth.deletingLastPathComponent().appendingPathComponent("唯一.zip")
        try FileManager.default.moveItem(at: fourth, to: unique)
        let sources = [first, second, third, unique]
        let originals = try sources.map { try Data(contentsOf: $0) }
        let queue = ArchiveCleaningQueue()
        queue.saveMode = .inPlace
        queue.start(sources + [first])
        try await waitForQueue(queue)
        let review = try XCTUnwrap(queue.review)
        XCTAssertEqual(review.items.map(\.source), sources)
        XCTAssertEqual(review.items.map(\.displayName), [first.path, second.path, third.path, unique.lastPathComponent])
        XCTAssertEqual(review.items.map(\.total), [2, 4, 1, 2])
        XCTAssertEqual(review.items.map(\.remaining), [0, 1, 0, 0])
        XCTAssertEqual(review.items.map(\.willBeEmpty), [false, true, true, false])
        XCTAssertEqual(review.matches, 7)
        XCTAssertEqual(review.emptyCount, 2)
        XCTAssertEqual(try sources.map { try Data(contentsOf: $0) }, originals)
        queue.start([third])
        XCTAssertEqual(queue.review?.id, review.id)
        queue.confirmPreview(review.id)
        queue.confirmPreview(review.id)
        queue.cancelPreview(review.id)
        try await waitForQueue(queue)
        XCTAssertEqual(queue.outputs, sources)
        XCTAssertEqual(queue.batch.finished, 4)
        for source in [second, third] {
            XCTAssertTrue(try ArchiveCleaner.entries(in: source, limits: nil).isEmpty)
        }
    }

    @MainActor
    func testNoReviewForUnchangedOrCancelledBatchesAndModeChangesInvalidateApproval() async throws {
        let source = try makeArchive([".DS_Store", "notes.txt"])
        let clean = try makeArchive(["notes.txt"])
        let bytes = try Data(contentsOf: source)
        let queue = ArchiveCleaningQueue()
        queue.saveMode = .inPlace
        queue.start([clean])
        try await waitForQueue(queue)
        XCTAssertNil(queue.review)
        XCTAssertTrue(queue.pending.isEmpty)
        queue.start([source, clean])
        queue.batch.cancel()
        try await waitForQueue(queue)
        XCTAssertNil(queue.review)
        queue.start([source])
        try await waitForQueue(queue)
        let review = try XCTUnwrap(queue.review)
        queue.saveMode = .copy
        XCTAssertNil(queue.review)
        queue.saveMode = .inPlace
        queue.confirmPreview(review.id)
        XCTAssertFalse(queue.batch.running)
        XCTAssertTrue(queue.outputs.isEmpty)
        XCTAssertEqual(try Data(contentsOf: source), bytes)
    }

    func testInvalidArchiveLeavesNoOutput() throws {
        let source = try makeArchive([".env"])
        try Data("invalid".utf8).write(to: source)
        XCTAssertThrowsError(try ArchiveCleaner.clean(source, mode: .inPlace))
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
        XCTAssertEqual(picker.label(forSegment: 0), "创建新副本")
        XCTAssertEqual(picker.label(forSegment: 1), "修改原包")
        picker.selectedSegment = 1
        XCTAssertTrue(picker.sendAction(picker.action, to: picker.target))
        XCTAssertEqual(queue.saveMode, .inPlace)
        picker.selectedSegment = 0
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
