import AppKit
import SwiftUI
import XCTest
@testable import inchspace

@MainActor
final class TransferEstimateViewTests: XCTestCase {
    private func host(_ model: TransferEstimateModel, board: NSPasteboard) throws -> (NSWindow, NSView) {
        let suite = "TransferEstimateViewTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let host = NSHostingView(rootView: TransferEstimateView(model: model, pasteboard: { board })
            .environment(\.compactToolHeader, true).environment(\.accessibilityEnabled, true)
            .defaultAppStorage(defaults))
        let window = NSWindow(contentRect: .init(x: -20_000, y: -20_000, width: 540, height: 460),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.alphaValue = 0
        window.orderBack(nil)
        host.layoutSubtreeIfNeeded()
        return (window, host)
    }

    private func labels(_ object: Any, depth: Int = 0) -> [String] {
        guard depth < 20, let node = object as? NSObject else { return [] }
        func attribute(_ name: String) -> Any? {
            node.responds(to: NSSelectorFromString(name)) ? node.value(forKey: name) : nil
        }
        let text = ["accessibilityLabel", "accessibilityTitle", "accessibilityValue"].compactMap { attribute($0) as? String }
        let children = attribute("accessibilityChildren") as? [Any] ?? []
        return text + children.flatMap { labels($0, depth: depth + 1) }
    }

    private func content(_ host: NSView, expecting expected: String) async throws -> String {
        let deadline = ContinuousClock.now + .seconds(2)
        var text = labels(host).joined(separator: " ")
        while !text.contains(expected), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(15))
            host.layoutSubtreeIfNeeded()
            text = labels(host).joined(separator: " ")
        }
        XCTAssertTrue(text.contains(expected), text)
        return text
    }

    func testMenuDistinguishesBitsDecimalBytesAndBinaryBytes() {
        let titles = TransferEstimateCalculator.SpeedUnit.allCases.map(\.menuTitle)
        XCTAssertEqual(Set(titles).count, 4)
        XCTAssertTrue(titles.contains("Mbps（兆比特/秒）"))
        XCTAssertTrue(titles.contains("MB/s（兆字节/秒）"))
        XCTAssertTrue(titles.contains("MiB/s（二进制兆字节/秒）"))
    }

    func testCompactRateFormExposesRoundedRateAndExactThreshold() async throws {
        let model = TransferEstimateModel()
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        model.mode = .rate
        model.sizeUnit = .mib
        model.targetUnit = .mebibytesPerSecond
        model.sizeBinding.wrappedValue = "1"
        model.minutesBinding.wrappedValue = "16"
        model.secondsBinding.wrappedValue = "40"
        model.calculate()
        let (window, host) = try host(model, board: board)
        defer { window.close(); model.leave() }
        let text = try await content(host, expecting: "0.001 MiB/s")
        XCTAssertTrue(text.contains("8389 bit/s"))
        XCTAssertTrue(text.contains("复制摘要"))
        XCTAssertTrue(text.contains("1048576 B"))
        XCTAssertLessThanOrEqual(host.bounds.width, 540)
        XCTAssertLessThanOrEqual(host.bounds.height, 460)
        model.secondsBinding.wrappedValue = "60"
        model.calculate()
        let error = try await content(host, expecting: "秒必须")
        XCTAssertFalse(error.contains("0.001 MiB/s"))
        XCTAssertFalse(error.contains("复制摘要"))
        XCTAssertNil(board.string(forType: .string))
    }

    func testDurationFormExposesTimeAndWithdrawsResultOnModeChange() async throws {
        let model = TransferEstimateModel()
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        model.sizeBinding.wrappedValue = "1"
        model.speedBinding.wrappedValue = "100"
        model.calculate()
        let (window, host) = try host(model, board: board)
        defer { window.close(); model.leave() }
        let text = try await content(host, expecting: "0 小时 1 分 20 秒")
        XCTAssertTrue(text.contains("1000000000 B"))
        XCTAssertTrue(text.contains("80 秒"))
        model.mode = .rate
        let changed = try await content(host, expecting: "目标时长")
        XCTAssertFalse(changed.contains("复制摘要"))
        XCTAssertFalse(changed.contains("80 秒"))
        XCTAssertNil(board.string(forType: .string))
    }
}
