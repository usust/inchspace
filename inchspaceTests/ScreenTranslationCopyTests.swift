import AppKit
import Translation
import XCTest
@testable import inchspace

@MainActor
final class ScreenTranslationCopyTests: XCTestCase {
    private func response(_ block: ScreenTextBlock, _ translation: String) -> TranslationSession.Response {
        TranslationSession.Response(sourceLanguage: .init(identifier: "en"), targetLanguage: .init(identifier: "zh-Hans"),
                                    sourceText: block.source, targetText: translation, clientIdentifier: block.id.uuidString)
    }

    func testCopiesSourceAndOrderedParagraphPairsWithReversedResponses() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let first = try XCTUnwrap(ScreenTextBlock("Open settings"))
        let second = try XCTUnwrap(ScreenTextBlock("Save changes"))
        let job = ScreenTranslationJob(blocks: [first, second])
        XCTAssertEqual(job.phase, .translating)
        XCTAssertTrue(job.copy(.original, to: board))
        XCTAssertEqual(board.string(forType: .string), "Open settings\n\nSave changes")
        job.finish([response(second, "保存更改"), response(first, "打开设置")])
        XCTAssertEqual(job.phase, .ready)
        XCTAssertTrue(job.copy(.bilingual, to: board))
        XCTAssertEqual(board.string(forType: .string), "Open settings\n打开设置\n\nSave changes\n保存更改")
        XCTAssertTrue(job.copy(.translated, to: board))
        XCTAssertEqual(board.string(forType: .string), "打开设置\n\n保存更改")
        XCTAssertTrue(job.copy(.original, to: board))
        XCTAssertEqual(board.string(forType: .string), "Open settings\n\nSave changes")
    }

    func testIncompleteOrBlankTranslationsCannotTakeOverTheClipboard() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let first = try XCTUnwrap(ScreenTextBlock("Same text"))
        let second = try XCTUnwrap(ScreenTextBlock("Same text"))
        let job = ScreenTranslationJob(blocks: [first, second])
        XCTAssertTrue(board.setString("untouched", forType: .string))
        let change = board.changeCount
        for missing in [[], [response(first, "一")], [response(first, "一"), response(second, " \t\n　")]] {
            XCTAssertFalse(job.copy(.translated, to: board))
            XCTAssertFalse(job.copy(.bilingual, to: board))
            job.finish(missing)
            guard case .failed = job.phase else { return XCTFail("Missing and blank segments must be retriable") }
            XCTAssertTrue(job.translatedText.isEmpty)
            XCTAssertFalse(job.copy(.translated, to: board))
            XCTAssertFalse(job.copy(.bilingual, to: board))
            XCTAssertEqual(board.changeCount, change)
            XCTAssertEqual(board.string(forType: .string), "untouched")
            job.retry()
        }
        job.finish([])
        XCTAssertTrue(job.copy(.original, to: board))
        XCTAssertEqual(board.string(forType: .string), "Same text\n\nSame text")
        job.retry()
        job.finish([response(second, "二"), response(first, "一")])
        XCTAssertTrue(job.copy(.bilingual, to: board))
        XCTAssertEqual(board.string(forType: .string), "Same text\n一\n\nSame text\n二")
    }

    func testEmptyInputRecognitionAndFailureWithoutBlocksLeaveClipboardUnchanged() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        XCTAssertTrue(board.setString("untouched", forType: .string))
        let change = board.changeCount
        let context = try XCTUnwrap(CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                              space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        let image = try XCTUnwrap(context.makeImage())
        for job in [ScreenTranslationJob(image: image), ScreenTranslationJob(text: "  \t\n"),
                    ScreenTranslationJob(text: "123"), ScreenTranslationJob(error: "识别失败")] {
            XCTAssertFalse(job.copy(.original, to: board))
            XCTAssertFalse(job.copy(.translated, to: board))
            XCTAssertFalse(job.copy(.bilingual, to: board))
            XCTAssertEqual(board.changeCount, change)
            XCTAssertEqual(board.string(forType: .string), "untouched")
        }
    }

    func testSelectionPreservesInternalParagraphsAndUnicodeSpelling() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let source = "Cafe\u{301} ☕️\n\nOpen settings"
        let job = ScreenTranslationJob(text: source)
        job.finish([response(try XCTUnwrap(job.blocks.first), "咖啡 ☕️\n\n打开设置")])
        XCTAssertTrue(job.copy(.bilingual, to: board))
        let result = try XCTUnwrap(board.string(forType: .string))
        XCTAssertTrue(result.utf8.elementsEqual((source + "\n咖啡 ☕️\n\n打开设置").utf8))
    }
}
