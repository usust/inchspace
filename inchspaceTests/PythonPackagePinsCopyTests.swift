import AppKit
import XCTest
@testable import inchspace

@MainActor
final class PythonPackagePinsCopyTests: XCTestCase {
    private func snapshot(_ packages: [(String, String)]) -> PythonPackageSnapshot {
        PythonPackageSnapshot(environmentID: UUID(), packages: packages.map {
            PythonInstalledPackage(name: $0.0, version: $0.1)
        })
    }

    func testCopyUsesPrivateCurrentHostOnlyItemAndPreservesGeneratedText() async throws {
        let source = snapshot([("Requests", "2.32.3"), ("uvicorn", "0.30")])
        let pins = try await PythonPackageRequirements.generate(from: source)
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        XCTAssertTrue(board.setString("before", forType: .string))
        let before = board.changeCount

        XCTAssertTrue(pins.copy(to: board, ifCurrent: { true }))
        XCTAssertGreaterThan(board.changeCount, before)
        let item = try XCTUnwrap(board.pasteboardItems?.first)
        XCTAssertEqual(item.data(forType: .string), Data(try XCTUnwrap(pins.text).utf8))
        XCTAssertTrue(item.types.contains(.init("org.nspasteboard.ConcealedType")))
        XCTAssertTrue(item.types.contains(.init("org.nspasteboard.TransientType")))
        XCTAssertEqual(item.string(forType: .string), "Requests==2.32.3\nuvicorn==0.30\n")
    }

    func testStaleOrInvalidPinsDoNotTouchPasteboard() async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        XCTAssertTrue(board.setString("unchanged", forType: .string))
        let initial = board.changeCount

        let source = snapshot([("requests", "2.32.3")])
        let pins = try await PythonPackageRequirements.generate(from: source)
        XCTAssertFalse(pins.copy(to: board, ifCurrent: { false }))
        XCTAssertEqual(board.changeCount, initial)
        XCTAssertEqual(board.string(forType: .string), "unchanged")

        let invalid = try await PythonPackageRequirements.generate(from: snapshot([("bad name", "1")]))
        XCTAssertNil(invalid.text)
        XCTAssertFalse(invalid.copy(to: board, ifCurrent: { true }))
        XCTAssertEqual(board.changeCount, initial)
        XCTAssertEqual(board.string(forType: .string), "unchanged")

        let empty = try await PythonPackageRequirements.generate(from: snapshot([]))
        XCTAssertFalse(empty.copy(to: board, ifCurrent: { true }))
        XCTAssertEqual(board.changeCount, initial)
    }

    func testCurrentCheckRunsBeforeWriting() async throws {
        let pins = try await PythonPackageRequirements.generate(from: snapshot([("a", "1")]))
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        XCTAssertTrue(board.setString("unchanged", forType: .string))
        let initial = board.changeCount
        var checks = 0
        XCTAssertFalse(pins.copy(to: board, ifCurrent: {
            checks += 1
            return false
        }))
        XCTAssertEqual(checks, 1)
        XCTAssertEqual(board.changeCount, initial)
    }
}
