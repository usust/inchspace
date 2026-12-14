import Foundation
import XCTest
@testable import inchspace

nonisolated final class AIChatZIPTests: XCTestCase {
    private func archive(_ files: [String] = ["资料/笔记.txt", ".DS_Store", "__MACOSX/资料/._笔记.txt"]) throws -> URL {
        let folder = URL.temporaryDirectory.appending(path: UUID().uuidString)
        let contents = folder.appending(path: "input")
        let manager = FileManager.default
        try manager.createDirectory(at: contents, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: folder) }
        for name in files {
            let url = contents.appending(path: name)
            try manager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(name.utf8).write(to: url)
        }
        let source = folder.appending(path: "私有项目 1.zip")
        let (status, detail) = try SystemToolCommand.run("/usr/bin/tar", [
            "--no-mac-metadata", "--no-recursion", "--format", "zip", "-cf", source.path, "-C", contents.path
        ] + files)
        XCTAssertEqual(status, 0, detail)
        return source
    }

    private func names(beside source: URL) throws -> Set<String> {
        Set(try FileManager.default.contentsOfDirectory(atPath: source.deletingLastPathComponent().path))
    }

    func testPreviewIsReadOnlyAndCleanCreatesVerifiedCopyWithoutOverwriting() throws {
        let source = try archive()
        let original = try Data(contentsOf: source)
        let selected = try AIChatZIP(url: source)
        let preview = try selected.preview()
        XCTAssertEqual(preview.total, 3)
        XCTAssertEqual(preview.matched, 2)
        XCTAssertEqual(try names(beside: source), [source.lastPathComponent, "input"])
        let existing = source.deletingLastPathComponent().appending(path: "私有项目 1-cleaned.zip")
        try Data("keep".utf8).write(to: existing)
        let copy = try XCTUnwrap(selected.cleanCopy())
        XCTAssertEqual(copy.output.lastPathComponent, "私有项目 1-cleaned-2.zip")
        XCTAssertEqual(copy.removedPaths.count, preview.matched)
        XCTAssertEqual(try Data(contentsOf: source), original)
        XCTAssertEqual(try Data(contentsOf: existing), Data("keep".utf8))
        let cleaned = try AIChatZIP(url: copy.output)
        let result = try cleaned.preview()
        XCTAssertEqual(result.total, 1)
        XCTAssertEqual(result.matched, 0)
        XCTAssertNil(try cleaned.cleanCopy())
        XCTAssertEqual(try names(beside: source), [source.lastPathComponent, existing.lastPathComponent,
                                                   copy.output.lastPathComponent, "input"])
    }

    func testReplacementAndInPlaceChangeAfterSelectionAreRejected() throws {
        let source = try archive()
        let bytes = try Data(contentsOf: source)
        let first = try AIChatZIP(url: source)
        try bytes.write(to: source, options: .atomic)
        let replaced = try AIChatZIP(url: source)
        XCTAssertNotEqual(first, replaced)
        XCTAssertThrowsError(try first.preview())
        XCTAssertThrowsError(try first.cleanCopy())
        try Data(bytes.dropLast()).write(to: source)
        XCTAssertThrowsError(try replaced.cleanCopy())
        XCTAssertEqual(try names(beside: source), [source.lastPathComponent, "input"])
    }

    func testRejectsLinksOversizedArchivesAndNonLocalURLs() throws {
        let source = try archive()
        let folder = source.deletingLastPathComponent()
        let link = folder.appending(path: "link.zip")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: source)
        XCTAssertThrowsError(try AIChatZIP(url: link))
        let directoryLink = folder.appending(path: "alias")
        try FileManager.default.createSymbolicLink(at: directoryLink, withDestinationURL: folder)
        XCTAssertThrowsError(try AIChatZIP(url: directoryLink.appending(path: source.lastPathComponent)))
        let remote = try XCTUnwrap(URL(string: "https://example.invalid/archive.zip"))
        XCTAssertThrowsError(try AIChatZIP(url: remote))
        let file = try FileHandle(forWritingTo: source)
        defer { try? file.close() }
        try file.truncate(atOffset: 256 * 1_024 * 1_024 + 1)
        XCTAssertThrowsError(try AIChatZIP(url: source))
    }

    func testCorruptArchiveFailsWithoutExposingFileNamesOrLeavingCopies() throws {
        let source = try archive()
        try Data("PK\u{3}\u{4}broken".utf8).write(to: source)
        let selected = try AIChatZIP(url: source)
        XCTAssertThrowsError(try selected.preview()) { error in
            XCTAssertFalse(error.localizedDescription.contains(source.lastPathComponent))
        }
        XCTAssertThrowsError(try selected.cleanCopy()) { error in
            XCTAssertFalse(error.localizedDescription.contains(source.lastPathComponent))
        }
        XCTAssertEqual(try names(beside: source), [source.lastPathComponent, "input"])
    }

    func testListingLimitsFailClosedRatherThanReturningPartialResults() throws {
        let source = try archive()
        for (entries, bytes) in [(2, 8_192), (10, 4)] {
            let limits = ArchiveCleaner.Limits(maximumEntries: entries, maximumOutputBytes: bytes,
                                               deadline: .now + .seconds(5), validateSource: {})
            XCTAssertThrowsError(try ArchiveCleaner.preview(source, limits: limits))
        }
        XCTAssertEqual(try names(beside: source), [source.lastPathComponent, "input"])
    }

    func testCancelledOperationNeverPublishesACopy() async throws {
        let source = try archive()
        let selected = try AIChatZIP(url: source)
        let cancelled = await Task.detached {
            withUnsafeCurrentTask { $0?.cancel() }
            do { _ = try selected.cleanCopy(); return false }
            catch { return error is CancellationError }
        }.value
        XCTAssertTrue(cancelled)
        XCTAssertEqual(try names(beside: source), [source.lastPathComponent, "input"])
    }
}
