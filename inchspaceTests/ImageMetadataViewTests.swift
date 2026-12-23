import AppKit
import SwiftUI
import XCTest
@testable import inchspace

@MainActor
final class ImageMetadataViewTests: XCTestCase {
    private let report = ImageMetadataReport(format: .jpeg, width: 16_000, height: 1_500, byteCount: 64 << 20,
                                             statuses: [.location: .found, .author: .found, .description: .notFound])

    func testFiveCategoriesExplainTheirScopeWithoutInferringLocationFromContacts() {
        let categories = ImageMetadataReport.Category.allCases
        XCTAssertEqual(categories, [.location, .dateTime, .device, .author, .description])
        let rows = categories.map { ImageMetadataCategoryDescription($0, status: report.status($0)) }
        XCTAssertEqual(rows.map(\.status), [.found, .unknown, .unknown, .found, .notFound])
        XCTAssertEqual(Set(rows.map(\.symbol)).count, 5)
        XCTAssertTrue(rows[0].detail.contains("GPS"))
        XCTAssertFalse(rows[0].detail.contains("联系"))
        XCTAssertTrue(rows[2].detail.contains("序列号"))
        XCTAssertTrue(rows[3].detail.contains("作者联系方式"))
        XCTAssertTrue(rows[3].detail.contains("不代表拍摄地点"))
        XCTAssertTrue(rows[4].detail.contains("未发现"))
    }

    func testUnknownFieldsRemainDistinctFromMissingFields() {
        for category in ImageMetadataReport.Category.allCases {
            let unknown = ImageMetadataCategoryDescription(category, status: .unknown)
            let absent = ImageMetadataCategoryDescription(category, status: .notFound)
            let present = ImageMetadataCategoryDescription(category, status: .found)
            XCTAssertTrue(unknown.detail.contains("无法判读"))
            XCTAssertFalse(unknown.detail.contains("未发现"))
            XCTAssertEqual(Set([unknown.detail, absent.detail, present.detail]).count, 3)
            XCTAssertTrue(present.detail.contains("至少一个字段"))
        }
    }

    func testCompactResultsFitWithoutScrollingAndOnlyTheirWindowClearsThem() async throws {
        let suite = "ImageMetadataViewTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = ImageMetadataModel(scanner: { [report] _ in report })
        model.load(URL(fileURLWithPath: "/synthetic/metadata.jpg"))
        let deadline = ContinuousClock.now + .seconds(3)
        while model.isBusy && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(model.report, report)
        let view = ImageMetadataView(model: model).environment(\.compactToolHeader, true).defaultAppStorage(defaults)
        let host = NSHostingView(rootView: view)
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 540, height: 460),
                              styleMask: .titled, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        func scroller(_ view: NSView) -> NSScrollView? {
            if let scroll = view as? NSScrollView { return scroll }
            return view.subviews.lazy.compactMap { scroller($0) }.first
        }
        let scroll = try XCTUnwrap(scroller(host))
        let document = try XCTUnwrap(scroll.documentView)
        XCTAssertGreaterThanOrEqual(scroll.documentVisibleRect.height, 5 * AppTokens.minRowHeight)
        XCTAssertLessThanOrEqual(document.bounds.height, scroll.documentVisibleRect.height + 1)
        XCTAssertLessThanOrEqual(host.bounds.width, 540)
        XCTAssertLessThanOrEqual(host.bounds.height, 460)
        let other = NSWindow()
        other.isReleasedWhenClosed = false
        other.close()
        XCTAssertEqual(model.report, report)
        window.close()
        XCTAssertNil(model.report)
        XCTAssertFalse(model.isBusy)
    }
}
