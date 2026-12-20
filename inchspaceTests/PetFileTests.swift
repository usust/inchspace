import AppKit
import Darwin
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import inchspace

@MainActor
final class PetFileTests: XCTestCase {
    private func directory() throws -> URL {
        // Resolve /var before registering an FSEvents stream for the test directory.
        let path = try XCTUnwrap(realpath(FileManager.default.temporaryDirectory.path, nil))
        defer { free(path) }
        let folder = URL(fileURLWithPath: String(cString: path), isDirectory: true)
            .appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        return folder
    }

    private func makeSink(factory: @escaping PetAlertSink.Factory = { _, _ in nil }) throws -> PetAlertSink {
        let suite = "PetFileTests.\(UUID())"
        addTeardownBlock { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        return PetAlertSink(defaults: try XCTUnwrap(UserDefaults(suiteName: suite)), factory: factory)
    }

    private func waitUntil(_ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        let deadline = ContinuousClock.now + .seconds(6)
        while !condition() {
            guard ContinuousClock.now < deadline else { return XCTFail("Timed out waiting for file alert", file: file, line: line) }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    private func writePNG(to url: URL, width: Int = 64) throws {
        let context = try XCTUnwrap(CGContext(data: nil, width: width, height: 64, bitsPerComponent: 8,
                                              bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(red: 0.2, green: 0.4, blue: 0.8, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: 64))
        let output = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(output, try XCTUnwrap(context.makeImage()), nil)
        XCTAssertTrue(CGImageDestinationFinalize(output))
    }

    func testSnapshotsIgnoreHistoryEditsAndRepeatedEvents() throws {
        let folder = try directory()
        let old = folder.appending(path: "old.txt")
        try Data("old".utf8).write(to: old)
        var changes = PetFileChanges()
        XCTAssertTrue(changes.update(try PetFile.contents(of: folder)).isEmpty)
        let original = try XCTUnwrap(PetFile(old))
        let handle = try FileHandle(forWritingTo: old)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(" edit".utf8))
        try handle.close()
        XCTAssertFalse(original.current)
        XCTAssertTrue(changes.update(try PetFile.contents(of: folder)).isEmpty)
        let next = folder.appending(path: "new.txt")
        try Data([1]).write(to: next)
        let added = try XCTUnwrap(PetFile(next))
        XCTAssertEqual(changes.update(try PetFile.contents(of: folder) + [added]).map(\.id), [added.id])
        XCTAssertTrue(changes.update(try PetFile.contents(of: folder)).isEmpty)
    }

    func testIncrementalScansPreserveOtherFilesAndDetectCompletedPlaceholders() throws {
        let folder = try directory()
        let old = folder.appending(path: "book.txt")
        let placeholder = folder.appending(path: "other.txt")
        try Data([1]).write(to: old)
        try Data().write(to: placeholder)
        var changes = PetFileChanges()
        XCTAssertTrue(changes.needsSnapshot)
        XCTAssertTrue(changes.update(try PetFile.contents(of: folder)).isEmpty)
        XCTAssertFalse(changes.needsSnapshot)
        let handle = try FileHandle(forWritingTo: placeholder)
        try handle.write(contentsOf: Data([2]))
        try handle.close()
        let complete = try XCTUnwrap(PetFile(placeholder))
        XCTAssertEqual(changes.update([complete], snapshot: false), [complete])
        XCTAssertTrue(changes.update([try XCTUnwrap(PetFile(old))], snapshot: false).isEmpty)
        XCTAssertTrue(changes.update(try PetFile.contents(of: folder)).isEmpty)
    }

    func testIgnoresTemporaryFilesLinksAndNestedFilesUntilDownloadIsReady() throws {
        let folder = try directory()
        let nested = folder.appending(path: "nested")
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: false)
        let child = nested.appending(path: "hidden.txt")
        try Data([1]).write(to: child)
        try FileManager.default.createSymbolicLink(at: folder.appending(path: "link.txt"), withDestinationURL: child)
        for name in [".hidden", "~$temp.docx", "foo.tmp", "test.txt.PART", "foo.crdownload", "foo.download", "file.icloud"] {
            try Data([1]).write(to: folder.appending(path: name))
        }
        XCTAssertTrue(try PetFile.contents(of: folder).isEmpty)
        let url = folder.appending(path: "movie.mp4")
        try Data().write(to: url)
        XCTAssertFalse(try XCTUnwrap(PetFile(url)).accepts(.downloads, separateScreenshots: false))
        try Data([1, 2]).write(to: url)
        let item = try XCTUnwrap(PetFile(url))
        for ext in ["part", "aria2"] {
            let marker = url.appendingPathExtension(ext)
            try Data([1]).write(to: marker)
            XCTAssertFalse(item.accepts(.downloads, separateScreenshots: false))
            try FileManager.default.removeItem(at: marker)
            XCTAssertTrue(item.accepts(.downloads, separateScreenshots: false))
        }
    }

    func testScreenshotDetectionRequiresImageOrPDFAndRoutesSharedFoldersOnce() throws {
        let folder = try directory()
        for name in ["Screenshot 2026.txt", "Screenshot.png", "my-screenshot-2026.png", "photo123.png"] {
            let url = folder.appending(path: name)
            try Data([1]).write(to: url)
            let file = try XCTUnwrap(PetFile(url))
            XCTAssertFalse(file.accepts(.screenshots, separateScreenshots: false), name)
            XCTAssertTrue(file.accepts(.downloads, separateScreenshots: true), name)
        }
        let url = folder.appending(path: "截屏2026-12-18 21.00.00.png")
        try writePNG(to: url)
        let file = try XCTUnwrap(PetFile(url))
        XCTAssertTrue(file.accepts(.screenshots, separateScreenshots: false))
        XCTAssertFalse(file.accepts(.downloads, separateScreenshots: true))
        XCTAssertTrue(file.accepts(.downloads, separateScreenshots: false))
        let alert = file.alert(kind: .screenshots, sink: try makeSink(), thumbnail: file.thumbnail())
        XCTAssertNotNil(alert.thumbnail)
        XCTAssertEqual(alert.actions.prefix(2).map(\.title), ["复制", "翻译"])
    }

    func testReplacementAtSamePathInvalidatesOldAlertBeforeDestructiveAction() async throws {
        let folder = try directory()
        let archive = try directory()
        let url = folder.appending(path: "same.txt")
        try Data("old".utf8).write(to: url)
        let original = try XCTUnwrap(PetFile(url))
        var changes = PetFileChanges()
        XCTAssertTrue(changes.update([original]).isEmpty)
        let sink = try makeSink()
        sink.setEnabled(.downloads, true)
        sink.setPetVisible(true)
        defer { sink.setPetVisible(false) }
        let alert = original.alert(kind: .downloads, sink: sink, thumbnail: nil)
        let destructive = try XCTUnwrap(alert.actions.first(where: \.destructive))
        // Exercise the real validity check and dispatcher with a spy, never the system Trash.
        var rejected = false
        var ran = false
        let probe = PetAlert(kind: alert.kind, title: alert.title, actions: [
            PetAlertAction(destructive.title, destructive: true) { ran = true }
        ], isValid: {
            rejected = !alert.isValid()
            return !rejected
        })
        sink.post(probe)
        XCTAssertEqual(sink.notice?.id, probe.id)
        let replacement = Data("new".utf8)
        try replacement.write(to: url, options: .atomic)
        let next = try XCTUnwrap(PetFile(url))
        XCTAssertNotEqual(next.id, original.id)
        XCTAssertEqual(changes.update([next]), [next])
        XCTAssertFalse(original.current)
        XCTAssertFalse(alert.isValid())
        XCTAssertThrowsError(try original.archive(in: archive))
        sink.respond(to: probe.id, action: 0)
        try await waitUntil { rejected || ran }
        XCTAssertTrue(rejected)
        XCTAssertFalse(ran)
        XCTAssertNil(sink.notice)
        XCTAssertEqual(try Data(contentsOf: url), replacement)
    }

    func testFormatsSelectAppropriatePrimaryActions() throws {
        let folder = try directory()
        let sink = try makeSink()
        let cases: [(String, PetFile.Format, String)] = [
            ("bundle.ZIP", .archive, "解压"), ("bundle.tar.gz", .archive, "解压"), ("bundle.rar", .archive, "解压"),
            ("installer.dmg", .diskImage, "挂载"), ("book.pdf", .pdf, "预览"), ("photo.png", .image, "预览"),
            ("video.mkv", .media, "播放"), ("music.mp3", .media, "播放"), ("report.docx", .document, "打开"),
            ("README", .other, "在访达中显示")
        ]
        for (name, format, title) in cases {
            let url = folder.appending(path: name)
            try Data([1]).write(to: url)
            let file = try XCTUnwrap(PetFile(url))
            XCTAssertEqual(file.format, format, name)
            let alert = file.alert(kind: .downloads, sink: sink, thumbnail: nil)
            XCTAssertEqual(alert.detail, name)
            XCTAssertEqual(alert.actions.first?.title, title, name)
            XCTAssertEqual(alert.actions.last?.destructive, true, name)
        }
    }

    func testCompressionCreatesBoundedJPEGAndProtectsOriginalThroughAliases() throws {
        let folder = try directory()
        let url = folder.appending(path: "source.png")
        try writePNG(to: url, width: 3200)
        let original = try Data(contentsOf: url)
        let link = folder.appending(path: "symlink.jpg")
        let hardLink = folder.appending(path: "hardlink.jpg")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: url)
        try FileManager.default.linkItem(at: url, to: hardLink)
        let file = try XCTUnwrap(PetFile(url))
        let thumbnail = try XCTUnwrap(file.thumbnail())
        XCTAssertLessThanOrEqual(thumbnail.width, 180)
        for destination in [url, link, hardLink] {
            XCTAssertThrowsError(try file.compressed(to: destination))
        }
        let destination = folder.appending(path: "compressed.jpg")
        try file.compressed(to: destination)
        let source = try XCTUnwrap(CGImageSourceCreateWithURL(destination as CFURL, nil))
        XCTAssertEqual(CGImageSourceGetType(source) as String?, UTType.jpeg.identifier)
        let output = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        XCTAssertLessThanOrEqual(output.width, 2560)
        XCTAssertGreaterThan(output.width, thumbnail.width)
        XCTAssertEqual(try Data(contentsOf: url), original)
    }

    func testSystemPDFScreenshotCanProduceThumbnailAndCopyImage() throws {
        let url = try directory().appending(path: "Screenshot 2026-12-18.pdf")
        var box = CGRect(x: 0, y: 0, width: 640, height: 320)
        let pdf = try XCTUnwrap(CGContext(url as CFURL, mediaBox: &box, nil))
        pdf.beginPDFPage(nil)
        pdf.setFillColor(CGColor(gray: 0.3, alpha: 1))
        pdf.fill(box)
        pdf.endPDFPage()
        pdf.closePDF()
        let file = try XCTUnwrap(PetFile(url))
        XCTAssertTrue(file.screenshot)
        XCTAssertEqual(file.thumbnail()?.width, 180)
        let image = try file.image()
        XCTAssertEqual(image.width, image.height * 2)
        XCTAssertGreaterThanOrEqual(image.width, 640)
    }

    func testScreenshotsAndDownloadsSharingFolderProduceOneBubble() async throws {
        let folder = try directory()
        var monitors: [PetFileMonitor] = []
        let sink = try makeSink { kind, sink in
            let watcher = PetFileMonitor(kind: kind, sink: sink, settle: .milliseconds(100))
            monitors.append(watcher)
            return watcher
        }
        for kind in [PetAlertKind.downloads, .screenshots] {
            try sink.setFolder(folder, for: kind)
            sink.setEnabled(kind, true)
        }
        sink.setPetVisible(true)
        defer { sink.setPetVisible(false) }
        try await waitUntil { monitors.count == 2 && monitors.allSatisfy(\.isReady) }
        try writePNG(to: folder.appending(path: "截屏 2026-12-18 14.53.00.png"))
        try await waitUntil { sink.notice != nil }
        try await Task.sleep(for: .milliseconds(450))
        let alert = try XCTUnwrap(sink.notice)
        XCTAssertEqual(alert.kind, .screenshots)
        XCTAssertNotNil(alert.thumbnail)
        sink.respond(to: alert.id)
        XCTAssertNil(sink.notice)
        sink.setEnabled(.screenshots, false)
        try writePNG(to: folder.appending(path: "图片.png"))
        try await waitUntil { sink.notice != nil }
        XCTAssertEqual(sink.notice?.kind, .downloads)
    }

    func testArchiveRefusesCollisionsAndMovesOnlyToFreeDestination() throws {
        let folder = try directory()
        let archive = try directory()
        let url = folder.appending(path: "report.pdf")
        let destination = archive.appending(path: url.lastPathComponent)
        try Data([1]).write(to: url)
        try Data([2]).write(to: destination)
        let file = try XCTUnwrap(PetFile(url))
        XCTAssertThrowsError(try file.archive(in: archive))
        XCTAssertEqual(try Data(contentsOf: destination), Data([2]))
        XCTAssertEqual(try Data(contentsOf: url), Data([1]))
        try FileManager.default.removeItem(at: destination)
        try file.archive(in: archive)
        XCTAssertFalse(file.current)
        XCTAssertEqual(try Data(contentsOf: destination), Data([1]))
    }

    func testFSEventsOnlyAnnouncesNewCompletedFilesInSelectedDirectory() async throws {
        let folder = try directory()
        try Data([1]).write(to: folder.appending(path: "history.txt"))
        var monitor: PetFileMonitor?
        let sink = try makeSink { kind, sink in
            guard kind == .downloads else { return nil }
            let watcher = PetFileMonitor(kind: kind, sink: sink, settle: .milliseconds(70))
            monitor = watcher
            return watcher
        }
        try sink.setFolder(folder, for: .downloads)
        sink.setEnabled(.downloads, true)
        sink.setPetVisible(true)
        defer { sink.setPetVisible(false) }
        try await waitUntil { monitor?.isReady == true || sink.statuses[.downloads] != nil }
        XCTAssertNil(sink.statuses[.downloads])
        XCTAssertEqual(monitor?.isReady, true)
        XCTAssertNil(sink.notice)

        let pending = folder.appending(path: "pending.txt")
        let marker = pending.appendingPathExtension("part")
        try Data([1]).write(to: marker)
        try Data([2]).write(to: pending)
        let completed = folder.appending(path: "done.txt")
        let partial = completed.appendingPathExtension("part")
        try Data([3]).write(to: partial)
        try FileManager.default.moveItem(at: partial, to: completed)
        try await waitUntil { sink.notice != nil }
        let first = try XCTUnwrap(sink.notice)
        XCTAssertEqual(first.kind, .downloads)
        XCTAssertEqual(first.detail, completed.lastPathComponent)
        sink.respond(to: first.id)
        XCTAssertNil(sink.notice)

        try FileManager.default.removeItem(at: marker)
        try await waitUntil { sink.notice != nil }
        let second = try XCTUnwrap(sink.notice)
        XCTAssertEqual(second.detail, pending.lastPathComponent)
        sink.setEnabled(.downloads, false)
        XCTAssertNil(sink.notice)
    }
}

extension PetFileTests {
    func testCompletedBurstIncludesAllFortyFilesAndPreservesTheVisibleBubble() async throws {
        let folder = try directory()
        var monitor: PetFileMonitor?
        let sink = try makeSink { kind, sink in
            let watcher = PetFileMonitor(kind: kind, sink: sink, settle: .milliseconds(90))
            monitor = watcher
            return watcher
        }
        try sink.setFolder(folder, for: .downloads)
        sink.setEnabled(.downloads, true)
        sink.setPetVisible(true)
        defer { sink.setPetVisible(false) }
        try await waitUntil { monitor?.isReady == true }
        let names = (1...40).map { "burst-\($0).txt" }
        for name in names { try Data(name.utf8).write(to: folder.appending(path: name)) }
        try await waitUntil { sink.notice != nil }
        let first = try XCTUnwrap(sink.notice)
        XCTAssertEqual(first.fileCount, 1)
        // Allow a second coalesced FSEvents delivery on a loaded test host.
        try await Task.sleep(for: .milliseconds(950))
        XCTAssertEqual(sink.notice?.id, first.id)
        sink.respond(to: first.id)
        let summary = try XCTUnwrap(sink.notice)
        XCTAssertEqual(summary.fileCount, 39)
        XCTAssertEqual(Set((first.files + summary.files).map(\.url.lastPathComponent)), Set(names))
        XCTAssertEqual(summary.actions.map(\.title), ["打开文件夹", "预览整理…"])
        sink.respond(to: summary.id)
        XCTAssertNil(sink.notice)
    }

    func testPartiallyDownloadedBeforeEnablingIsEligibleWhenSidecarDisappears() async throws {
        let folder = try directory()
        let target = folder.appending(path: "in-progress.txt")
        let marker = target.appendingPathExtension("aria2")
        try Data([1]).write(to: marker)
        try Data([2]).write(to: target)
        let history = folder.appending(path: "history.txt")
        try Data([3]).write(to: history)
        let scan = try PetFolderScan.read(folder, screenshots: false)
        XCTAssertEqual(scan.files.map(\.url.lastPathComponent), [history.lastPathComponent])
        var monitor: PetFileMonitor?
        let sink = try makeSink { kind, sink in
            let value = PetFileMonitor(kind: kind, sink: sink, settle: .milliseconds(75))
            monitor = value
            return value
        }
        try sink.setFolder(folder, for: .downloads)
        sink.setEnabled(.downloads, true)
        sink.setPetVisible(true)
        defer { sink.setPetVisible(false) }
        try await waitUntil { monitor?.isReady == true }
        XCTAssertNil(sink.notice)
        try FileManager.default.removeItem(at: marker)
        try await waitUntil { sink.notice != nil }
        XCTAssertEqual(sink.notice?.detail, target.lastPathComponent)
    }

    func testDuplicateAndLargeDownloadDetectorsWorkWithoutOrdinaryDownloads() async throws {
        let folder = try directory()
        let first = folder.appending(path: "sample.txt")
        try Data("text".utf8).write(to: first)
        var monitors: [PetFileMonitor] = []
        let sink = try makeSink { kind, sink in
            let value = PetFolderInsightMonitor(kind: kind, sink: sink, settle: .milliseconds(80))
            monitors.append(value)
            return value
        }
        try sink.setFolder(folder, for: .downloads)
        sink.setEnabled(.duplicates, true)
        sink.setLimit(10, for: .largeDownloads)
        sink.setEnabled(.largeDownloads, true)
        sink.setPetVisible(true)
        defer { sink.setPetVisible(false) }
        try await waitUntil { monitors.count == 2 && monitors.allSatisfy(\.isReady) }
        XCTAssertNil(sink.notice)
        let copy = folder.appending(path: "sample (1).txt")
        try Data("text".utf8).write(to: copy)
        try await waitUntil { sink.notice != nil }
        let duplicate = try XCTUnwrap(sink.notice)
        XCTAssertEqual(duplicate.kind, .duplicates)
        XCTAssertEqual(duplicate.actions.prefix(2).map(\.title), ["比较差异", "定位原文件"])
        XCTAssertTrue(duplicate.actions.last?.destructive == true)
        sink.respond(to: duplicate.id)
        sink.setEnabled(.duplicates, false)
        let large = folder.appending(path: "large.dat")
        try Data([0]).write(to: large)
        let output = try FileHandle(forWritingTo: large)
        try output.truncate(atOffset: 10_000_000)
        try output.close()
        try await waitUntil { sink.notice != nil }
        XCTAssertEqual(sink.notice?.kind, .largeDownloads)
        XCTAssertEqual(sink.notice?.actions.prefix(2).map(\.title), ["移动到…", "查看大小"])
    }

    func testDuplicateComparisonDistinguishesIdenticalChangedAndMissingOriginal() throws {
        let folder = try directory()
        let first = folder.appending(path: "study.txt")
        try Data("study".utf8).write(to: first)
        let original = try XCTUnwrap(PetFile(first))
        let inventory = [first.lastPathComponent: original]
        for name in ["study (1).txt", "study(2).txt", "study 2.txt", "study copy.txt", "study 副本 2.txt"] {
            let copy = folder.appending(path: name)
            try Data("study".utf8).write(to: copy)
            let item = try XCTUnwrap(PetFile(copy))
            XCTAssertEqual(item.original(in: inventory), original)
            XCTAssertTrue(try item.difference(from: original).contains("相同"))
        }
        let year = folder.appending(path: "study 2026.txt")
        try Data("study".utf8).write(to: year)
        XCTAssertNil(PetFile(year)?.original(in: inventory))
        let altered = folder.appending(path: "study (3).txt")
        try Data("stunt".utf8).write(to: altered)
        let item = try XCTUnwrap(PetFile(altered))
        XCTAssertTrue(try item.difference(from: original).contains("4 个字节"))
        let alert = item.duplicateAlert(original: original, sink: try makeSink(), thumbnail: nil)
        XCTAssertTrue(alert.isValid())
        try FileManager.default.removeItem(at: first)
        XCTAssertThrowsError(try item.difference(from: original))
        XCTAssertFalse(alert.isValid())
    }

    func testAccumulationThresholdsCountEligibleFilesAndScreenshotsIndependently() async throws {
        let folder = try directory()
        for index in 1...5 { try writePNG(to: folder.appending(path: "截图 \(index).png")) }
        try Data([1]).write(to: folder.appending(path: "ordinary.txt"))
        try Data([2]).write(to: folder.appending(path: "unfinished.crdownload"))
        let sink = try makeSink { kind, sink in PetFolderInsightMonitor(kind: kind, sink: sink) }
        try sink.setFolder(folder, for: .downloads)
        try sink.setFolder(folder, for: .screenshots)
        XCTAssertEqual(sink.limit(.screenshotClutter), 20)
        XCTAssertEqual(sink.limit(.desktopClutter), 30)
        XCTAssertEqual(sink.limit(.downloadBacklog), 50)
        XCTAssertEqual(sink.limit(.largeDownloads), 500)
        sink.setLimit(2, for: .downloadBacklog)
        XCTAssertEqual(sink.limit(.downloadBacklog), 50)
        sink.setLimit(5, for: .downloadBacklog)
        sink.setEnabled(.downloadBacklog, true)
        sink.setPetVisible(true)
        defer { sink.setPetVisible(false) }
        try await waitUntil { sink.notice != nil }
        let backlog = try XCTUnwrap(sink.notice)
        XCTAssertEqual(backlog.kind, .downloadBacklog)
        XCTAssertTrue(backlog.title.contains("6 个"))
        sink.setEnabled(.downloadBacklog, false)
        sink.setLimit(5, for: .screenshotClutter)
        sink.setEnabled(.screenshotClutter, true)
        try await waitUntil { sink.notice != nil }
        XCTAssertEqual(sink.notice?.kind, .screenshotClutter)
        XCTAssertTrue(sink.notice?.title.contains("5 个") == true)
        XCTAssertEqual(sink.notice?.actions.map(\.title), ["预览整理方案…", "打开文件夹"])
        XCTAssertEqual(try PetFolderScan.recent(folder, screenshotsOnly: true).count, 5)
        XCTAssertEqual(try PetFolderScan.recent(folder, screenshotsOnly: false).count, 6)
        let desktop = PetFileBatch.clutter(.desktopClutter, count: 6, folder: folder, valid: { true })
        XCTAssertTrue(desktop.title.contains("桌面"))
        XCTAssertEqual(desktop.actions.first?.title, "预览整理方案…")
    }
}
