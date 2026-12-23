import AppKit
import SwiftUI
import XCTest
@testable import inchspace

@MainActor
final class FileSyncDirectoryReviewViewTests: XCTestCase {
    private func review() async throws -> FileSyncDirectoryReview {
        let groups = (1...112).map { "*deleting folder-\($0)/old" }
        let files = (1...205).map { "INCH|>f+++++++++|\($0)|photos/item-\($0)" }
        let preview = try await FileSyncPreview.parse((groups + files).joined(separator: "\n"))
        return try await FileSyncDirectoryReview.build(preview)
    }

    func testBackFromSecondDetailPageRestoresDirectorySelectionBeforeLeaving() async throws {
        let review = try await review()
        var navigation = FileSyncDirectoryReviewSelection()
        var exits = 0
        navigation.page = 1
        let id = try XCTUnwrap(review.page(1, sort: navigation.sort).rows.last?.id)
        navigation.open(id, in: review)
        XCTAssertEqual(review.group(id)?.title, "photos/")
        navigation.detailPage = 1
        XCTAssertEqual(review.details(navigation.detailPage, groupID: id)?.rows.first?.path, "photos/item-101")
        navigation.back { exits += 1 }
        XCTAssertEqual(exits, 0)
        XCTAssertEqual(navigation.page, 1)
        XCTAssertEqual(navigation.selection, id)
        XCTAssertNil(navigation.groupID)
        XCTAssertEqual(navigation.detailPage, 0)
        navigation.back { exits += 1 }
        XCTAssertEqual(exits, 1)
    }

    func testOnlyVisibleGroupsCanOpenAndChangingSortResetsPagination() async throws {
        let review = try await review()
        var navigation = FileSyncDirectoryReviewSelection()
        let id = try XCTUnwrap(review.page(0, sort: .size).rows.first?.id)
        navigation.open(id, in: review)
        XCTAssertNil(navigation.groupID)
        navigation.page = 1
        navigation.open(id, in: review)
        XCTAssertEqual(navigation.groupID, id)
        navigation.back { XCTFail("Unexpected exit") }
        navigation.sort = .size
        XCTAssertNil(navigation.selection)
        XCTAssertEqual(navigation.page, 0)
        navigation.open(id, in: review)
        XCTAssertEqual(navigation.groupID, id)
        navigation.back { XCTFail("Unexpected exit") }
        navigation.page = 1
        XCTAssertNil(navigation.selection)
        navigation.open(id, in: review)
        XCTAssertNil(navigation.groupID)
    }

    func testEmptyReviewCanOnlyGoBackToPreview() async throws {
        let preview = try await FileSyncPreview.parse("")
        let report = try await FileSyncDirectoryReview.build(preview)
        var navigation = FileSyncDirectoryReviewSelection()
        navigation.open(1, in: report)
        XCTAssertNil(navigation.groupID)
        var exits = 0
        navigation.back { exits += 1 }
        XCTAssertEqual(exits, 1)
    }

    func testWideSheetFitsLongAndEscapedDirectoryNames() async throws {
        let suite = "FileSyncDirectoryReviewViewTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let long = String(repeating: "归档", count: 3000)
        let preview = try await FileSyncPreview.parse("""
        *deleting \(long)/old
        INCH|>f+++++++++|0|é/zero
        INCH|>f.st......|321|e\u{301}/other
        *deleting \u{202E}x/old
        """)
        let report = try await FileSyncDirectoryReview.build(preview)
        let content = FileSyncDirectoryReviewView(review: report) { XCTFail("Unexpected exit") }
            .defaultAppStorage(defaults)
        let host = NSHostingView(rootView: content)
        let size = host.fittingSize
        XCTAssertEqual(size.width, AppTokens.sheetWide, accuracy: 1)
        XCTAssertTrue((420...520).contains(size.height), "\(size)")
        host.setFrameSize(size)
        host.layoutSubtreeIfNeeded()
        XCTAssertEqual(report.groupCount, 4)
    }
}
