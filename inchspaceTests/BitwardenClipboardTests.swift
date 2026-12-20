import AppKit
import XCTest
@testable import inchspace

@MainActor
final class BitwardenClipboardTests: XCTestCase {
    func testCopiesAnExactMarkedStringIgnoredByPet() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let clipboard = BitwardenClipboard(board: board)
        let fixture = "  测试 abc\n "
        XCTAssertTrue(clipboard.copy(fixture))
        let item = try XCTUnwrap(board.pasteboardItems?.first)
        XCTAssertEqual(item.string(forType: .string), fixture)
        XCTAssertTrue(item.types.contains(.init("org.nspasteboard.ConcealedType")))
        XCTAssertTrue(item.types.contains(.init("org.nspasteboard.TransientType")))
        XCTAssertNil(PetClipboardReader.input(item, excluding: []))
        clipboard.clearIfOwned()
        XCTAssertNil(board.string(forType: .string))
    }

    func testNewCopyEvenWithIdenticalTextBelongsToTheUser() {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let clipboard = BitwardenClipboard(board: board)
        XCTAssertTrue(clipboard.copy("sample"))
        board.clearContents()
        XCTAssertTrue(board.setString("sample", forType: .string))
        XCTAssertFalse(clipboard.copy(""))
        clipboard.clearIfOwned()
        XCTAssertEqual(board.string(forType: .string), "sample")
    }

    func testTimeoutOutlivesThePanelAndClearsLatestCopy() async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        do {
            let clipboard = BitwardenClipboard(board: board, lifetime: .milliseconds(25))
            XCTAssertTrue(clipboard.copy("first"))
            XCTAssertTrue(clipboard.copy("second"))
        }
        XCTAssertEqual(board.string(forType: .string), "second")
        let deadline = ContinuousClock.now + .seconds(2)
        while board.string(forType: .string) != nil && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNil(board.string(forType: .string))
    }

    func testAuthenticationRejectsReentryAndDiscardsCancelledApproval() async {
        weak var owner: BitwardenDeviceAuth?
        var attempts = 0
        let auth = BitwardenDeviceAuth { _ in
            attempts += 1
            if attempts == 1 {
                let reentrant = await owner?.authenticate()
                XCTAssertEqual(reentrant, false)
                owner?.cancel()
            }
            return true
        }
        owner = auth
        let cancelled = await auth.authenticate()
        XCTAssertFalse(cancelled)
        let fresh = await auth.authenticate()
        XCTAssertTrue(fresh)
        XCTAssertEqual(attempts, 2)
    }

    func testCancelledTaskCannotUseSuccessfulAuthentication() async {
        let auth = BitwardenDeviceAuth { _ in
            withUnsafeCurrentTask { $0?.cancel() }
            return true
        }
        let granted = await Task { await auth.authenticate() }.value
        XCTAssertFalse(granted)
    }
}
