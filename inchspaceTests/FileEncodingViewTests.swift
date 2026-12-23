import AppKit
import SwiftUI
import XCTest
@testable import inchspace

@MainActor
final class FileEncodingViewTests: XCTestCase {
    private func host(_ model: FileEncodingModel) throws -> (NSWindow, NSView) {
        let suite = "FileEncodingViewTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let view = FileEncodingView(model: model).environment(\.compactToolHeader, true)
            .environment(\.accessibilityEnabled, true).defaultAppStorage(defaults)
        let host = NSHostingView(rootView: view)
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
        guard depth < 24, let node = object as? NSObject else { return [] }
        // SwiftUI also exposes accessibility elements that implement the accessors
        // without declaring conformance to NSAccessibilityProtocol.
        func attribute(_ key: String) -> Any? {
            node.responds(to: NSSelectorFromString(key)) ? node.value(forKey: key) : nil
        }
        let items = ["accessibilityLabel", "accessibilityTitle", "accessibilityValue"].compactMap { attribute($0) as? String }
        let children = (attribute("accessibilityChildren") as? [Any]) ?? []
        return items + children.flatMap { labels($0, depth: depth + 1) }
    }

    private func waitForScan(_ model: FileEncodingModel) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while model.isBusy {
            guard ContinuousClock.now < deadline else { throw CocoaError(.coderValueNotFound) }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    func testDescriptionSeparatesEmptyBOMASCIIAndInvalidStates() throws {
        let empty = FileEncodingDescription(try FileEncodingScanner.analyze(Data()))
        XCTAssertEqual(empty.title, "空文件")
        XCTAssertTrue(empty.explanation.contains("无法根据内容判断"))

        let utf8Only = FileEncodingDescription(try FileEncodingScanner.analyze(Data([0xEF, 0xBB, 0xBF])))
        XCTAssertEqual(utf8Only.title, "仅含 BOM")
        XCTAssertTrue(utf8Only.mark.contains("UTF-8"))

        let ascii = FileEncodingDescription(try FileEncodingScanner.analyze(Data("ASCII".utf8)))
        XCTAssertEqual(ascii.title, "符合 UTF-8 字节格式")
        XCTAssertTrue(ascii.explanation.contains("ASCII"))

        let invalid = FileEncodingDescription(try FileEncodingScanner.analyze(Data([0x41, 0xFF])))
        XCTAssertEqual(invalid.title, "不符合 UTF-8 字节格式")
        XCTAssertEqual(invalid.firstInvalid, "从第 2 字节开始")
        XCTAssertEqual(invalid.severity, .warning)
    }

    func testDescriptionExplainsBOMValidityAndRawVsDecodedZeroCounts() throws {
        let utf16 = Data([0xFF, 0xFE, 0x41, 0x00, 0x00, 0x00])
        let report = try FileEncodingScanner.analyze(utf16)
        let description = FileEncodingDescription(report)
        XCTAssertEqual(description.title, "符合 UTF-16 LE 格式")
        XCTAssertTrue(description.zeroBytes.contains("3"))
        XCTAssertTrue(description.nullCharacters.contains("1"))
        XCTAssertTrue(description.explanation.contains("BOM"))
        let invalid = FileEncodingDescription(try FileEncodingScanner.analyze(Data([0xFF, 0xFE, 0, 0, 65])))
        XCTAssertEqual(invalid.title, "不符合 UTF-32 LE 格式")
        XCTAssertEqual(invalid.firstInvalid, "从第 5 字节开始")
        XCTAssertEqual(invalid.nullCharacters, "解码失败，无法统计")
    }

    func testResultsFitCompactWindowAndExposeOnlySafeLabels() async throws {
        let report = try FileEncodingScanner.analyze(Data([0xEF, 0xBB, 0xBF]) + Data("safe".utf8))
        let model = FileEncodingModel { _ in report }
        model.load(URL(fileURLWithPath: "/synthetic/encoding.fixture"))
        try await waitForScan(model)
        XCTAssertEqual(model.report, report)
        let (window, host) = try host(model)
        defer { window.close(); model.leave() }
        let deadline = ContinuousClock.now + .seconds(2)
        var text = labels(host).joined(separator: " ")
        while !text.contains("选择文件"), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(15))
            host.layoutSubtreeIfNeeded()
            text = labels(host).joined(separator: " ")
        }
        XCTAssertLessThanOrEqual(host.bounds.width, 540)
        XCTAssertLessThanOrEqual(host.bounds.height, 460)
        XCTAssertFalse(host.subviews.isEmpty)
        XCTAssertFalse(text.contains("safe"))
        XCTAssertFalse(text.contains("encoding.fixture"))
        XCTAssertTrue(text.contains("选择文件"), text)
    }

    func testLoadingReplacementAndWindowCloseClearOnlyThisModel() async throws {
        let first = try FileEncodingScanner.analyze(Data("first".utf8))
        let second = try FileEncodingScanner.analyze(Data([0xFE, 0xFF, 0, 0x41]))
        let model = FileEncodingModel { url in
            url.lastPathComponent == "second" ? second : first
        }
        model.load(URL(fileURLWithPath: "/synthetic/first"))
        try await waitForScan(model)
        XCTAssertEqual(model.report, first)
        let (window, _) = try host(model)
        model.load(URL(fileURLWithPath: "/synthetic/second"))
        try await waitForScan(model)
        XCTAssertEqual(model.report, second)
        let other = NSWindow()
        other.isReleasedWhenClosed = false
        other.close()
        XCTAssertEqual(model.report, second)
        window.close()
        XCTAssertNil(model.report)
        XCTAssertFalse(model.isBusy)
        XCTAssertNil(model.errorMessage)
    }

    func testErrorBannerNeverContainsPathOrFileBody() async throws {
        let model = FileEncodingModel { _ in
            throw NSError(domain: NSCocoaErrorDomain, code: CocoaError.fileReadNoPermission.rawValue,
                          userInfo: [NSFilePathErrorKey: "/private/secret/body.txt",
                                     NSLocalizedDescriptionKey: "private-body 0xFF"])
        }
        model.load(URL(fileURLWithPath: "/synthetic/body.txt"))
        try await waitForScan(model)
        let message = try XCTUnwrap(model.errorMessage)
        XCTAssertEqual(message, "无法检查文件编码，请重新选择。")
        XCTAssertFalse(message.contains("private"))
        XCTAssertFalse(message.contains("body.txt"))
        XCTAssertNil(model.report)
        model.leave()
    }

    func testClosingWhileBusyImmediatelyClearsTheInFlightCheck() throws {
        let model = FileEncodingModel { _ in
            try await Task.sleep(for: .seconds(3))
            return try FileEncodingScanner.analyze(Data())
        }
        model.load(URL(fileURLWithPath: "/synthetic/pending"))
        let (window, _) = try host(model)
        XCTAssertTrue(model.isBusy)
        window.close()
        XCTAssertFalse(model.isBusy)
        XCTAssertNil(model.report)
    }
}
