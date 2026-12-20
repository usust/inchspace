import Foundation
import XCTest
@testable import inchspace

@MainActor
final class PetBatchAlertTests: XCTestCase {
    private func fixture() throws -> (PetAlertSink, URL) {
        let name = "PetBatchAlertTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        addTeardownBlock { UserDefaults(suiteName: name)?.removePersistentDomain(forName: name) }
        let root = FileManager.default.temporaryDirectory.appending(path: name, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let sink = PetAlertSink(defaults: defaults, factory: { _, _ in nil })
        for kind in [PetAlertKind.downloads, .screenshots] {
            try sink.setFolder(root, for: kind)
            sink.setEnabled(kind, true)
        }
        sink.setPetVisible(true)
        return (sink, root)
    }

    private func files(_ kind: PetAlertKind, in root: URL) throws -> [PetFile] {
        let png = try XCTUnwrap(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="))
        return try (1...4).map { number in
            let name = kind == .downloads ? "report-\(number).txt" : "Screenshot 2026-12-19 \(number).png"
            let url = root.appending(path: name)
            let data = kind == .downloads ? Data(name.utf8) : png
            try data.write(to: url)
            return try XCTUnwrap(PetFile(url))
        }
    }

    func testDownloadAndScreenshotMergePreferencesAreIndependentForInterleavedFiles() throws {
        let (sink, root) = try fixture()
        defer { sink.setPetVisible(false) }
        let downloads = try files(.downloads, in: root)
        let screenshots = try files(.screenshots, in: root)
        for mergeDownloads in [true, false] {
            for mergeScreenshots in [true, false] {
                sink.options.merge = mergeDownloads
                sink.options.mergeScreenshots = mergeScreenshots
                let visible = downloads[0].alert(kind: .downloads, sink: sink, thumbnail: nil)
                sink.post(visible)
                for index in 1...3 {
                    sink.post(downloads[index].alert(kind: .downloads, sink: sink, thumbnail: nil))
                    sink.post(screenshots[index].alert(kind: .screenshots, sink: sink, thumbnail: nil))
                }
                XCTAssertEqual(sink.notice?.id, visible.id)
                XCTAssertEqual(sink.notice?.files, [downloads[0]])
                sink.respond(to: visible.id)
                var alerts: [PetAlert] = []
                while let notice = sink.notice, alerts.count < 6 {
                    alerts.append(notice)
                    sink.respond(to: notice.id)
                }
                XCTAssertNil(sink.notice)
                let downloadsShown = alerts.filter { $0.kind == .downloads }
                let screenshotsShown = alerts.filter { $0.kind == .screenshots }
                XCTAssertEqual(downloadsShown.map(\.fileCount), mergeDownloads ? [3] : [1, 1, 1])
                XCTAssertEqual(screenshotsShown.map(\.fileCount), mergeScreenshots ? [3] : [1, 1, 1])
                XCTAssertEqual(downloadsShown.flatMap(\.files), Array(downloads.dropFirst()))
                XCTAssertEqual(screenshotsShown.flatMap(\.files), Array(screenshots.dropFirst()))
            }
        }
    }

    func testRealBatchesOfferNonDestructivePreviewAndExpireWhenLastOriginalMoves() throws {
        let (sink, root) = try fixture()
        defer { sink.setPetVisible(false) }
        sink.options.merge = true
        sink.options.mergeScreenshots = true
        sink.options.keepMissed = true
        let destination = root.appending(path: "archive", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
        for kind in [PetAlertKind.downloads, .screenshots] {
            let originals = try files(kind, in: root)
            for file in originals { sink.post(file.alert(kind: kind, sink: sink, thumbnail: nil)) }
            let first = try XCTUnwrap(sink.notice)
            XCTAssertEqual(first.files, [originals[0]])
            sink.respond(to: first.id)
            let batch = try XCTUnwrap(sink.notice)
            XCTAssertEqual(batch.kind, kind)
            XCTAssertEqual(batch.fileCount, 3)
            XCTAssertEqual(batch.files, Array(originals.dropFirst()))
            XCTAssertEqual(batch.actions.map(\.title), ["打开文件夹", "预览整理…"])
            XCTAssertFalse(batch.actions.contains(where: \.destructive))
            XCTAssertTrue(batch.isValid())
            sink.remember(alert: batch)
            XCTAssertEqual(sink.missed.first?.alert?.id, batch.id)

            // Inspect the preview plan without invoking the folder chooser or confirming a move.
            let moved = try XCTUnwrap(batch.files.first)
            try FileManager.default.moveItem(at: moved.url, to: destination.appending(path: moved.url.lastPathComponent))
            try Data("replacement".utf8).write(to: moved.url)
            sink.pruneInvalid()
            XCTAssertEqual(sink.notice?.id, batch.id)
            let available = batch.files.filter(\.current)
            XCTAssertEqual(available, Array(originals.suffix(2)))
            let plan = try PetFileBatch.plan(available, destination: destination)
            XCTAssertEqual(plan.map(\.file), available)
            XCTAssertTrue(plan.allSatisfy { $0.target.deletingLastPathComponent().lastPathComponent == (kind == .downloads ? "文档" : "截图") })
            XCTAssertTrue(available.allSatisfy(\.current))
            for file in available {
                try FileManager.default.moveItem(at: file.url, to: destination.appending(path: file.url.lastPathComponent))
            }
            XCTAssertFalse(batch.isValid())
            sink.pruneInvalid()
            XCTAssertNil(sink.notice)
            XCTAssertTrue(sink.missed.isEmpty)
            sink.post(batch)
            XCTAssertNil(sink.notice)
            XCTAssertTrue(originals[0].current)
            XCTAssertEqual(try Data(contentsOf: moved.url), Data("replacement".utf8))
        }
    }
}
