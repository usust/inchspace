import AppKit
import UniformTypeIdentifiers
import XCTest
@testable import inchspace

@MainActor final class ImageMetadataModelTests: XCTestCase {
    private let file = URL(fileURLWithPath: "/synthetic/private-photo.png")

    private func report(_ status: ImageMetadataReport.Status) -> ImageMetadataReport {
        .init(format: .png, width: 128, height: 96, byteCount: 80,
              statuses: Dictionary(uniqueKeysWithValues: ImageMetadataReport.Category.allCases.map { ($0, status) }))
    }

    private func wait(for condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while !condition() {
            guard ContinuousClock.now < deadline else { throw CocoaError(.coderValueNotFound) }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    func testNoTagsIsASuccessAndAReplacementNeverExposesFrameworkErrors() async throws {
        let empty = report(.notFound)
        let model = ImageMetadataModel(scanner: { url in
            switch url.lastPathComponent {
            case "framework": throw NSError(domain: "fixture", code: 1, userInfo: [NSLocalizedDescriptionKey: url.path])
            case "too-large": throw ImageMetadataScanError.oversized
            case "cancelled": throw CancellationError()
            default: return empty
            }
        })
        model.load(file)
        try await wait { !model.isBusy }
        XCTAssertEqual(model.report, empty)
        XCTAssertNil(model.errorMessage)
        model.load(file.appending(path: "framework"))
        XCTAssertTrue(model.isBusy)
        XCTAssertNil(model.report)
        try await wait { !model.isBusy }
        XCTAssertEqual(model.errorMessage, "无法检查这张图片，请重新选择。")
        XCTAssertNil(model.report)
        model.load(file.appending(path: "too-large"))
        XCTAssertNil(model.errorMessage)
        try await wait { !model.isBusy }
        XCTAssertEqual(model.errorMessage, ImageMetadataScanError.oversized.errorDescription)
        model.load(file.appending(path: "cancelled"))
        try await wait { !model.isBusy }
        XCTAssertNil(model.errorMessage)
        XCTAssertNil(model.report)
        model.load(file)
        try await wait { model.report != nil }
        model.leave()
        XCTAssertNil(model.report)
        XCTAssertNil(model.errorMessage)
        XCTAssertFalse(model.isBusy)
    }

    @MainActor private final class DelayedScanner {
        private(set) var calls: [String] = []
        private var pending: CheckedContinuation<ImageMetadataReport, Error>?

        func scan(_ url: URL) async throws -> ImageMetadataReport {
            try await withCheckedThrowingContinuation { continuation in
                XCTAssertNil(pending, "Wait until the previous scanner releases its image")
                calls.append(url.lastPathComponent)
                pending = continuation
            }
        }

        func finish(_ result: Result<ImageMetadataReport, Error>) {
            pending?.resume(with: result)
            pending = nil
        }
    }

    func testCancelledScansDrainBeforeStartingOnlyTheLatestImage() async throws {
        let scanner = DelayedScanner()
        let model = ImageMetadataModel(scanner: { try await scanner.scan($0) })
        model.load(file)
        try await wait { scanner.calls.count == 1 }
        model.clear()
        XCTAssertFalse(model.isBusy)
        model.load(file.appending(path: "skipped"))
        model.load(file.appending(path: "third"))
        await Task.yield()
        XCTAssertEqual(scanner.calls.count, 1)
        scanner.finish(.success(report(.found)))
        try await wait { scanner.calls.count == 2 }
        XCTAssertEqual(scanner.calls.last, "third")
        XCTAssertTrue(model.isBusy)
        XCTAssertNil(model.report)
        model.leave()
        model.load(file.appending(path: "last"))
        scanner.finish(.failure(ImageMetadataScanError.changed))
        try await wait { scanner.calls.count == 3 }
        XCTAssertTrue(model.isBusy)
        XCTAssertNil(model.errorMessage)
        scanner.finish(.success(report(.unknown)))
        try await wait { !model.isBusy }
        XCTAssertEqual(model.report, report(.unknown))
        XCTAssertNil(model.errorMessage)
    }

    @MainActor private final class Picker: LocalFileChoosing {
        var reply: ((URL?) -> Void)?
        var types: [UTType] = []
        var cancelled = false

        func chooseFile(in window: NSWindow, title: String, prompt: String, types: [UTType], completion: @escaping (URL?) -> Void) {
            self.types = types
            reply = completion
        }

        func cancel(_ sender: Any?) { cancelled = true }
    }

    func testPickerCancellationKeepsReportAndLateSheetCallbacksCannotSelectAnImage() async throws {
        let window = NSWindow()
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let original = report(.found)
        let session = LocalFileSession(types: [.png, .jpeg, .heic], scanner: { _ in original }, describeError: { _ in "failure" })
        session.load(file)
        var picks: [URL] = []
        var presentations = 0
        func choose(_ panel: Picker) {
            session.choose(title: "fixture", prompt: "fixture", in: window, makePanel: { panel },
                           beforePresenting: { presentations += 1 }, onSelect: { picks.append($0) })
        }
        let old = Picker(), current = Picker()
        choose(old)
        XCTAssertNil(old.reply)
        try await wait { !session.isBusy }
        choose(old)
        XCTAssertTrue(session.isChoosing)
        XCTAssertEqual(old.types, [.png, .jpeg, .heic])
        choose(current)
        XCTAssertNil(current.reply)
        XCTAssertEqual(presentations, 1)
        old.reply?(nil)
        XCTAssertFalse(session.isChoosing)
        XCTAssertEqual(session.output, original)
        choose(old)
        session.clear()
        XCTAssertTrue(old.cancelled)
        XCTAssertNil(session.output)
        choose(current)
        old.reply?(file)
        XCTAssertTrue(session.isChoosing)
        XCTAssertTrue(picks.isEmpty)
        current.reply?(file)
        current.reply?(file)
        XCTAssertEqual(picks, [file])
        XCTAssertFalse(session.isChoosing)

        let pdf = LocalFileSession(types: [.pdf], scanner: { _ in 1 }, describeError: { _ in "failure" })
        let doc = Picker()
        pdf.choose(title: "PDF", prompt: "检查", in: window, makePanel: { doc }, onSelect: { _ in XCTFail() })
        XCTAssertEqual(doc.types, [.pdf])
        XCTAssertFalse(session.isChoosing)
        pdf.clear()
        doc.reply?(file)
        XCTAssertTrue(doc.cancelled)
    }

    func testScannerDoesNotKeepClosedSessionAlive() async throws {
        let scanner = DelayedScanner()
        var session: LocalFileSession<ImageMetadataReport>? = LocalFileSession(
            types: [.png, .jpeg, .heic], scanner: { try await scanner.scan($0) }, describeError: { _ in "failure" })
        let isAlive = { [weak session] in session != nil }
        session?.load(file)
        try await wait { !scanner.calls.isEmpty }
        session = nil
        XCTAssertFalse(isAlive())
        scanner.finish(.success(report(.found)))
    }
}
