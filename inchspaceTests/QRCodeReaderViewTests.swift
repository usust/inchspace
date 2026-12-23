import AppKit
import SwiftUI
import XCTest
@testable import inchspace

@MainActor
final class QRCodeReaderViewTests: XCTestCase {
    func testFramesUseTheFittedImageAndPositionsStartAtTheTopLeft() {
        let bounds = CGRect(x: 0.25, y: 0.5, width: 0.5, height: 0.125)
        XCTAssertEqual(QRCodePreviewLayout.frame(bounds, in: .init(width: 320, height: 160)),
                       CGRect(x: 80, y: 80, width: 160, height: 20))
        let positions = (0..<9).map { index in
            let x = CGFloat(index % 3) * 0.4
            let y = CGFloat(index / 3) * 0.4
            return QRCodePreviewLayout.position(.init(x: x, y: y, width: 0.2, height: 0.2))
        }
        XCTAssertEqual(positions, ["左上方", "上方", "右上方", "左侧", "中央", "右侧", "左下方", "下方", "右下方"])
    }

    func testTextAreaGrowsWithWindowAndLeavesRoomForPreview() {
        XCTAssertEqual(QRCodePreviewLayout.textHeight(in: 408), 56)
        XCTAssertGreaterThan(QRCodePreviewLayout.textHeight(in: 600), 140)
        XCTAssertLessThanOrEqual(QRCodePreviewLayout.textHeight(in: 1200), 300)
    }

    func testCompactReaderHidesOnFocusLossAndClearsOnlyWhenItsWindowCloses() async throws {
        let suite = "QRCodeReaderViewTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let board = NSPasteboard.withUniqueName()
        defer { defaults.removePersistentDomain(forName: suite); board.releaseGlobally() }
        let canvas = try XCTUnwrap(CGContext(data: nil, width: 16, height: 16, bitsPerComponent: 8, bytesPerRow: 0,
                                             space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0))
        let image = try XCTUnwrap(canvas.makeImage())
        let codes = (0..<256).map { index in
            let x = CGFloat(index % 16) / 16
            let y = CGFloat(index / 16) / 16
            return QRCodeDetection(id: index + 1, bounds: .init(x: x, y: y, width: 0.05, height: 0.05), text: "same")
        }
        let model = QRCodeReaderModel(scanner: { _ in QRCodeScan(image: image, codes: codes) }, pasteboard: board)
        model.load(URL(fileURLWithPath: "/synthetic/test.png"))
        let deadline = ContinuousClock.now + .seconds(3)
        while model.isBusy && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(model.selectedID, 1)
        let view = QRCodeReaderView(model: model).environment(\.compactToolHeader, true).defaultAppStorage(defaults)
        let host = NSHostingView(rootView: view)
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 540, height: 460),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        func table(in view: NSView) -> NSTableView? {
            if let table = view as? NSTableView { return table }
            return view.subviews.lazy.compactMap { table(in: $0) }.first
        }
        let list = try XCTUnwrap(table(in: host))
        XCTAssertEqual(list.numberOfRows, 256)
        XCTAssertGreaterThanOrEqual(list.visibleRect.height, 120)
        XCTAssertLessThanOrEqual(host.bounds.width, 540)
        XCTAssertLessThanOrEqual(host.bounds.height, 460)

        model.toggleReveal()
        let other = NSWindow()
        other.isReleasedWhenClosed = false
        NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: other)
        other.close()
        XCTAssertEqual(model.displayText, "same")
        NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: window)
        XCTAssertNil(model.displayText)
        XCTAssertEqual(model.selectedID, 1)
        window.close()
        XCTAssertNil(model.scan)
        XCTAssertNil(model.selectedID)
    }
}
