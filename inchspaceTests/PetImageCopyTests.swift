import AppKit
import XCTest
@testable import inchspace

// Decode a real screenshot into a private pasteboard, never the system clipboard.
@MainActor
final class PetImageCopyTests: XCTestCase {
    func testCopyAfterClickBeforeAsyncWorkKeepsNewerContents() async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let suite = "PetImageCopyTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let sink = PetAlertSink(defaults: defaults, factory: { _, _ in nil })
        sink.setEnabled(.screenshots, true)
        sink.setPetVisible(true)
        defer { sink.setPetVisible(false) }
        let completion = expectation(description: "Delayed copy completed")
        let action = PetAlertAction("复制") {
            let reservation = PetCopyReservation(board)
            await Task.yield()
            defer { completion.fulfill() }
            try reservation.write("旧内容" as NSString, sink: sink)
        }
        let alert = PetAlert(kind: .screenshots, title: "截图", actions: [action])
        sink.post(alert)
        sink.respond(to: alert.id, action: 0)
        board.clearContents()
        XCTAssertTrue(board.setString("新内容", forType: .string))
        let revision = board.changeCount
        await fulfillment(of: [completion], timeout: 2)
        XCTAssertEqual(board.changeCount, revision)
        XCTAssertEqual(board.string(forType: .string), "新内容")
    }

    func testNewerCopyShouldSurviveDelayedImageDecode() async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let suite = "PetImageCopyTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let sink = PetAlertSink(defaults: defaults, factory: { _, _ in nil })
        sink.setEnabled(.screenshots, true)
        sink.setPetVisible(true)
        defer { sink.setPetVisible(false) }
        let file = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString).appendingPathExtension("png")
        defer { try? FileManager.default.removeItem(at: file) }
        let canvas = try XCTUnwrap(CGContext(data: nil, width: 4096, height: 3072, bitsPerComponent: 8, bytesPerRow: 0,
                                             space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        canvas.setFillColor(CGColor(red: 0.4, green: 0.6, blue: 0.8, alpha: 1))
        canvas.fill(CGRect(x: 0, y: 0, width: 4096, height: 3072))
        try PetClipboardTools.save(XCTUnwrap(canvas.makeImage()), to: file)
        let shot = try XCTUnwrap(PetFile(file))
        let alert = shot.alert(kind: .screenshots, sink: sink, thumbnail: nil, copyBoard: board)
        let copy = try XCTUnwrap(alert.actions.first { $0.title == "复制" })
        let test = ImageTestState()
        board.clearContents()
        let task = Task { @MainActor in
            test.started = true
            try await copy.run()
            test.done = true
        }
        while !test.started { await Task.yield() }
        XCTAssertFalse(test.done)
        board.clearContents()
        XCTAssertTrue(board.setString("later text", forType: .string))
        let revision = board.changeCount
        XCTAssertEqual(board.string(forType: .string), "later text")
        do {
            try await task.value
            XCTFail("A stale action should not overwrite the newer copy")
        } catch PetClipboardError.changed {}
        XCTAssertEqual(revision, board.changeCount)
        XCTAssertFalse(PetAlertSink.isOwnCopy(board))
        XCTAssertEqual(board.string(forType: .string), "later text")
        try await copy.run()
        XCTAssertTrue(PetAlertSink.isOwnCopy(board))
        XCTAssertNotNil(NSImage(pasteboard: board))
    }
}
@MainActor private final class ImageTestState { var started = false; var done = false }
