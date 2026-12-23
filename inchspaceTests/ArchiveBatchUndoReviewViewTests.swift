import AppKit
import SwiftUI
import XCTest
@testable import inchspace

@MainActor
final class ArchiveBatchUndoReviewViewTests: XCTestCase {
    func testStaleReviewStaysCompactAndOnlyItsOwnWindowCancelsIt() throws {
        let suite = "ArchiveBatchUndoReview.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = ArchiveViewModel(defaults: defaults)
        let root = try ArchiveFileSystem.physicalFolder(FileManager.default.temporaryDirectory)
            .appending(path: suite, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }

        // A presentation-only snapshot. No service, registered workspace or permission to execute.
        let folder = ArchiveFolder(role: .workspace, url: root, bookmark: Data([1]))
        let scope = try ArchiveWorkspaceScope(.init(folders: [folder]))
        let actions: [ArchiveBatchUndo.Action] = (1...50).map { index in
            let name = String(repeating: "长目录名", count: 12) + "\n\u{202E}\(index)"
            return .directory(.init(action: .move, rootID: folder.id.uuidString, target: root.appending(path: name),
                                    reason: "", status: .complete, source: root.appending(path: "位置\(index)")))
        }
        let batch = ArchiveBatchUndo(id: UUID(), createdAt: .now, actions: actions,
                                     alreadyUndone: 2, skipped: 3, issue: nil)
        let request = ArchiveBatchUndoRequest(batch: batch, scope: scope, revision: UUID())
        XCTAssertFalse(model.canConfirmBatch(request))
        var cancelled = false
        let view = ArchiveBatchUndoReviewView(model: model, request: request,
                                              confirm: { XCTFail("A stale review must not execute") },
                                              cancel: { cancelled = true })
        let host = NSHostingView(rootView: view.defaultAppStorage(defaults))
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 540, height: 460),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(host.fittingSize.height, 300)
        XCTAssertLessThanOrEqual(host.fittingSize.height, 460)
        XCTAssertLessThanOrEqual(host.fittingSize.width, 540)

        let other = NSWindow()
        other.isReleasedWhenClosed = false
        other.close()
        XCTAssertFalse(cancelled)
        window.close()
        XCTAssertTrue(cancelled)
    }
}
