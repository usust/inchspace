import AppKit
import XCTest
@testable import inchspace

@MainActor final class QRCodeReaderModelTests: XCTestCase {
    private let imageURL = URL(fileURLWithPath: "/synthetic/private-image.png")

    private func result(_ words: [String?]) throws -> QRCodeScan {
        let context = try XCTUnwrap(CGContext(data: nil, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 0,
                                              space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0))
        return QRCodeScan(image: try XCTUnwrap(context.makeImage()), codes: words.enumerated().map { index, text in
            .init(id: index + 1, bounds: .init(x: 0, y: 0, width: 0.1, height: 0.1), text: text)
        })
    }

    private func wait(for condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while !condition() {
            guard ContinuousClock.now < deadline else { throw CocoaError(.coderValueNotFound) }
            try await Task.sleep(for: .milliseconds(3))
        }
    }

    func testChoosingACodeHidesItsTextEvenWhenThePayloadIsIdentical() async throws {
        let scan = try result(["00123", "00123", nil, ""])
        let model = QRCodeReaderModel(scanner: { _ in scan })
        XCTAssertNil(model.scan)
        XCTAssertFalse(model.isBusy)
        model.load(imageURL)
        try await wait { !model.isBusy }
        XCTAssertEqual(model.selectedID, 1)
        XCTAssertNil(model.displayText)
        XCTAssertTrue(model.canCopy)
        model.toggleReveal()
        XCTAssertEqual(model.displayText, "00123")
        model.select(2)
        XCTAssertEqual(model.selectedID, 2)
        XCTAssertNil(model.displayText)
        model.select(99)
        XCTAssertEqual(model.selectedID, 2)
        for id in [3, 4] {
            model.select(id)
            model.toggleReveal()
            XCTAssertFalse(model.canCopy)
            XCTAssertFalse(model.isRevealed)
            XCTAssertNil(model.displayText)
        }
        model.leave()
        XCTAssertNil(model.selected)
        XCTAssertNil(model.scan)
    }

    func testCopyOnlyOnRequestPublishesOnePrivateItemAndPreservesOriginalBytes() async throws {
        let raw = "  https://example.invalid/test?x=1\r\nA\tB\\n\u{202E}\u{200B}\u{0}  "
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        board.setString("unchanged", forType: .string)
        let start = board.changeCount
        let scan = try result([raw, nil, " \t\n"])
        let model = QRCodeReaderModel(scanner: { _ in scan }, pasteboard: board)
        model.load(imageURL)
        try await wait { !model.isBusy }
        model.toggleReveal()
        XCTAssertEqual(model.displayText, "  https://example.invalid/test?x=1\\r\nA\\tB\\\\n\\u{202E}\\u{200B}\\u{0}  ")
        model.hide()
        XCTAssertNil(model.displayText)
        XCTAssertEqual(board.changeCount, start)
        model.copyText()
        XCTAssertEqual(model.copyMessage, "已复制识别文字")
        XCTAssertFalse(model.isRevealed)
        XCTAssertEqual(board.pasteboardItems?.count, 1)
        let item = try XCTUnwrap(board.pasteboardItems?.first)
        XCTAssertEqual(item.data(forType: .string), Data(raw.utf8))
        XCTAssertTrue(item.types.contains(.init("org.nspasteboard.ConcealedType")))
        XCTAssertTrue(item.types.contains(.init("org.nspasteboard.TransientType")))
        XCTAssertNil(PetClipboardReader.input(item, excluding: []))
        XCTAssertFalse(item.types.contains(.URL))
        let copied = board.changeCount
        model.select(2)
        model.copyText()
        XCTAssertNil(model.copyMessage)
        XCTAssertEqual(board.changeCount, copied)
        model.select(3)
        model.toggleReveal()
        XCTAssertEqual(model.displayText, #"\u{20}\t\n"#)
        model.copyText()
        model.clear()
        XCTAssertNil(model.copyMessage)
        XCTAssertEqual(board.string(forType: .string), " \t\n")
    }

    func testNoCodesIsDistinctFromAnErrorAndNoFrameworkErrorExposesAPath() async throws {
        let noCodes = try result([])
        let initial = try result(["private payload"])
        let model = QRCodeReaderModel(scanner: { url in
            switch url.lastPathComponent {
            case "empty": return noCodes
            case "known": throw QRCodeScanError.dimensions
            case "failed": throw NSError(domain: "test", code: 1, userInfo: [NSLocalizedDescriptionKey: "private path"])
            default: return initial
            }
        })
        model.load(imageURL)
        try await wait { !model.isBusy }
        model.toggleReveal()
        XCTAssertNotNil(model.displayText)
        model.load(imageURL.appending(path: "failed"))
        XCTAssertNil(model.selected)
        XCTAssertNil(model.scan)
        XCTAssertNil(model.displayText)
        try await wait { !model.isBusy }
        XCTAssertFalse(try XCTUnwrap(model.errorMessage).contains("private"))
        model.load(imageURL.appending(path: "known"))
        try await wait { !model.isBusy }
        XCTAssertEqual(model.errorMessage, QRCodeScanError.dimensions.errorDescription)
        model.load(imageURL.appending(path: "empty"))
        try await wait { !model.isBusy }
        XCTAssertTrue(try XCTUnwrap(model.scan).codes.isEmpty)
        XCTAssertNil(model.errorMessage)
        XCTAssertNil(model.selected)
        XCTAssertFalse(model.canCopy)
    }

    func testNewImageResetsExplicitSelectionRevealAndCopyFeedback() async throws {
        let scan = try result(["first", "second"])
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let model = QRCodeReaderModel(scanner: { _ in scan }, pasteboard: board)
        model.load(imageURL)
        try await wait { !model.isBusy }
        model.select(2)
        model.toggleReveal()
        model.copyText()
        XCTAssertEqual(model.displayText, "second")
        XCTAssertNotNil(model.copyMessage)
        model.load(imageURL)
        XCTAssertNil(model.selectedID)
        XCTAssertNil(model.copyMessage)
        XCTAssertFalse(model.isRevealed)
        try await wait { !model.isBusy }
        XCTAssertEqual(model.selectedID, 1)
        XCTAssertNil(model.displayText)
        XCTAssertEqual(board.string(forType: .string), "second")
    }

    private final class DelayedReader {
        private(set) var calls: [String] = []
        private var pending: CheckedContinuation<QRCodeScan, Error>?

        func read(_ url: URL) async throws -> QRCodeScan {
            try await withCheckedThrowingContinuation { continuation in
                XCTAssertNil(pending, "A replacement must wait for the previous reader to finish")
                calls.append(url.lastPathComponent)
                pending = continuation
            }
        }

        func finish(_ result: Result<QRCodeScan, Error>) {
            pending?.resume(with: result)
            pending = nil
        }
    }

    func testPendingScansDrainInOrderWithoutPublishingCancelledResultsOrErrors() async throws {
        let reader = DelayedReader()
        let model = QRCodeReaderModel(scanner: { try await reader.read($0) })
        model.load(imageURL)
        try await wait { reader.calls.count == 1 }
        model.clear()
        XCTAssertFalse(model.isBusy)
        model.load(imageURL.appending(path: "superseded"))
        model.load(imageURL.appending(path: "new"))
        await Task.yield()
        XCTAssertEqual(reader.calls.count, 1)
        reader.finish(.success(try result(["old"])))
        try await wait { reader.calls.count == 2 }
        XCTAssertTrue(model.isBusy)
        XCTAssertNil(model.scan)
        XCTAssertEqual(reader.calls.last, "new")
        model.leave()
        reader.finish(.failure(QRCodeScanError.format))
        model.load(imageURL.appending(path: "current"))
        try await wait { reader.calls.count == 3 }
        XCTAssertNil(model.errorMessage)
        XCTAssertTrue(model.isBusy)
        reader.finish(.success(try result(["latest"])))
        try await wait { !model.isBusy }
        XCTAssertEqual(model.selected?.text, "latest")
        XCTAssertNil(model.displayText)
        XCTAssertNil(model.errorMessage)
    }
}
