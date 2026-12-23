import AppKit
import SwiftUI
import XCTest
@testable import inchspace

@MainActor
final class FileSyncEstimateViewTests: XCTestCase {
    private func host(bytes: Int64, back: @escaping () -> Void = {}) throws -> (NSWindow, NSView) {
        let suite = "FileSyncEstimateViewTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let host = NSHostingView(rootView: FileSyncEstimateView(bytes: bytes, onBack: back)
            .environment(\.compactToolHeader, true).environment(\.accessibilityEnabled, true)
            .defaultAppStorage(defaults))
        let window = NSWindow(contentRect: .init(x: -20_000, y: -20_000, width: 640, height: 469), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = host; window.alphaValue = 0; window.orderBack(nil)
        host.layoutSubtreeIfNeeded()
        return (window, host)
    }

    private func editable(_ host: NSView) -> [NSTextField] {
        func all(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(all) }
        return all(host).compactMap { $0 as? NSTextField }.filter(\.isEditable)
    }

    func testLockedBytesAndBackAreLocalOnly() throws {
        var backs = 0
        let (window, host) = try host(bytes: 1_000_000_000) { backs += 1 }
        defer { window.close() }
        let fields = editable(host)
        XCTAssertEqual(fields.count, 1)
        XCTAssertFalse(fields[0].stringValue.contains("1000000000"))
        XCTAssertTrue(host.bounds.width <= 640)
        XCTAssertTrue(host.bounds.height <= 469)
        window.makeFirstResponder(fields[0])
        fields[0].stringValue = "100"
        host.layoutSubtreeIfNeeded()
        XCTAssertEqual(backs, 0)
    }

    func testNoKnownBytesShowsSafeEmptyState() throws {
        let (window, host) = try host(bytes: 0)
        defer { window.close() }
        XCTAssertTrue(editable(host).isEmpty)
        XCTAssertFalse(host.subviews.isEmpty)
    }

    func testCalculatorUsesFullKnownBytesAndInvalidatesAfterEditing() throws {
        let model = TransferEstimateModel()
        model.sizeUnit = .b
        model.sizeBinding.wrappedValue = "1000000"
        model.speedBinding.wrappedValue = "100"
        model.calculate()
        XCTAssertEqual(model.output?.bytes, 1_000_000)
        XCTAssertEqual(model.output?.durationSeconds, 1)
        let revision = model.revision
        model.speedBinding.wrappedValue = "0"
        XCTAssertNil(model.output)
        XCTAssertNotEqual(model.revision, revision)
    }
}
