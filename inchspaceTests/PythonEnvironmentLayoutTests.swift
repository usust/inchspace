import AppKit
import SwiftUI
import XCTest
@testable import inchspace

@MainActor
final class PythonEnvironmentLayoutTests: XCTestCase {
    func testToolbarActionsFitWithAndWithoutDiscoveryProgress() {
        for discovering in [false, true] {
            for width: CGFloat in [320, 619, 660, 699, 900, 1180] {
                let host = NSHostingView(rootView: HStack {
                    PythonEnvironmentActions(discovering: discovering, onDiscover: {}, onAdd: {}, onCreate: {})
                }.frame(width: width))
                host.frame.size.width = width
                host.layoutSubtreeIfNeeded()
                XCTAssertEqual(host.fittingSize.width, width, accuracy: 1)
                XCTAssertLessThan(host.fittingSize.height, 260)
            }
        }
    }

    func testEnvironmentBrowserAndDetailFitSharedSplit() {
        let environment = PythonEnvironment(name: "示例", path: "/inert-layout-fixture/" + String(repeating: "directory/", count: 20) + ".venv", workingDirectory: "/inert-layout-fixture")
        for width: CGFloat in [720, 980, 1050, 1500] {
            let split = AppSplit(storageKey: "test.python.\(UUID().uuidString)", ideal: 320, minLeading: 240, minTrailing: 420) {
                List(0..<30, id: \.self) { index in Text("Python 环境 \(index)") }.listStyle(.inset)
            } trailing: {
                PythonEnvironmentDetailView(environment: environment, opening: false, onOpen: { _ in }, onCopy: {}, onEdit: {}, onPackages: {}, onScript: {}, onReview: {}, onRemove: {})
            }
            let host = NSHostingView(rootView: split.frame(width: width, height: 560))
            host.frame = CGRect(x: 0, y: 0, width: width, height: 560)
            host.layoutSubtreeIfNeeded()
            XCTAssertEqual(host.fittingSize.width, width, accuracy: 1)
            XCTAssertEqual(host.fittingSize.height, 560, accuracy: 1)
        }
    }
}
