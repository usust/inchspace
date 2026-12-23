import Foundation
import XCTest
@testable import inchspace

nonisolated final class DirectorySizeReviewTests: XCTestCase {
    private typealias Comparison = DirectoryComparison

    private func key(_ path: String) -> Data { Data(path.utf8) }

    private func file(_ bytes: Int64, time: Int64 = 10) -> Comparison.Item {
        .file(bytes: bytes, seconds: time, nanoseconds: 0)
    }

    func testReviewUsesWholeSnapshotAndRanksBySignedDifferenceFromAToB() async throws {
        let left: Comparison.Tree = [key("same"): file(4), key("mtime"): file(3), key("empty"): file(0),
                                     key("grow"): file(100), key("shrink"): file(99), key("left"): file(5)]
        let right: Comparison.Tree = [key("same"): file(4), key("mtime"): file(3, time: 20),
                                      key("grow"): file(101), key("shrink"): file(89), key("right"): file(8)]
        let snapshot = Comparison.Snapshots(a: left, b: right)
        let date = Date(timeIntervalSince1970: 123)
        let report = try await Comparison.Report.compare(snapshot, date: date)
        let review = report.sizes
        let filtered = try await report.page(0, filter: .changed, query: "mtime")
        XCTAssertEqual(filtered.count, 1)
        XCTAssertEqual(filtered.rows.first?.sizeDifference, 0)
        XCTAssertEqual(review.totalRows, report.count(.all))
        XCTAssertEqual(review.skippedCount, 0)
        XCTAssertEqual(review.a.files, 6)
        XCTAssertEqual(review.b.files, 5)
        XCTAssertEqual(review.a.bytes, 211)
        XCTAssertEqual(review.b.bytes, 205)
        XCTAssertEqual(review.difference, -6)
        XCTAssertEqual(review.count(.increase), 2)
        XCTAssertEqual(review.count(.decrease), 2)
        let larger = review.page(0, direction: .increase).rows
        let smaller = review.page(0, direction: .decrease).rows
        XCTAssertEqual(larger.map(\.path), ["right", "grow"])
        XCTAssertEqual(larger.compactMap(\.sizeDifference), [8, 1])
        XCTAssertEqual(smaller.map(\.path), ["shrink", "left"])
        XCTAssertEqual(smaller.compactMap(\.sizeDifference), [-10, -5])
        XCTAssertEqual(review.id, report.sizes.id)
        let repeated = try await Comparison.Report.compare(snapshot, date: date)
        XCTAssertNotEqual(review.id, repeated.sizes.id)
        let swapped = try await Comparison.Report.compare(.init(a: right, b: left)).sizes
        XCTAssertEqual(swapped.difference, -review.difference)
        XCTAssertEqual(swapped.page(0, direction: .increase).rows.map(\.id), smaller.map(\.id))
        XCTAssertEqual(swapped.page(0, direction: .decrease).rows.map(\.id), larger.map(\.id))
    }

    func testFileDirectoryReplacementIncludesChildrenAndDistinguishesZeroFromMissing() async throws {
        let left: Comparison.Tree = [key("x"): file(12), key("y"): .directory, key("y/child"): file(4),
                                     key("empty"): file(0), key("both"): .directory]
        let right: Comparison.Tree = [key("x"): .directory, key("x/child"): file(6), key("y"): file(8),
                                      key("empty"): file(2), key("both"): .directory]
        let report = try await Comparison.Report.compare(.init(a: left, b: right))
        let review = report.sizes
        XCTAssertEqual(review.a.files, 3)
        XCTAssertEqual(review.b.files, 3)
        XCTAssertEqual(review.a.bytes, 16)
        XCTAssertEqual(review.b.bytes, 16)
        XCTAssertEqual(review.difference, 0)
        let increases = review.page(0, direction: .increase).rows
        let decreases = review.page(0, direction: .decrease).rows
        XCTAssertEqual(increases.map(\.path), ["y", "x/child", "empty"])
        XCTAssertEqual(increases.map(\.a), [.directory, nil, file(0)])
        XCTAssertEqual(increases.map { $0.a?.fileBytes }, [nil, nil, 0])
        XCTAssertEqual(increases.compactMap(\.sizeDifference), [8, 6, 2])
        XCTAssertEqual(decreases.map(\.path), ["x", "y/child"])
        XCTAssertEqual(decreases.map(\.b), [.directory, nil])
        XCTAssertEqual(decreases.compactMap(\.sizeDifference), [-12, -4])
        let directories = try await report.page(0, filter: .same, query: "")
        XCTAssertEqual(directories.rows.map(\.path), ["both"])
        XCTAssertNil(directories.rows.first?.sizeDifference)
    }

    func testSkipMasksBothFilesAtThatPathAndDescendantsButNotSimilarSiblings() async throws {
        let skipped = Comparison.Item.skipped("符号链接")
        let left: Comparison.Tree = [key("parent"): skipped, key("other"): .directory, key("other/file"): file(70),
                                     key("a"): file(40), key("b"): skipped, key("parent-more"): file(3)]
        let right: Comparison.Tree = [key("parent"): .directory, key("parent/sub"): .directory,
                                      key("parent/sub/file"): file(50), key("other"): skipped,
                                      key("a"): skipped, key("b"): file(60), key("parents"): file(5)]
        let report = try await Comparison.Report.compare(.init(a: left, b: right))
        let review = report.sizes
        XCTAssertEqual(review.totalRows, 6)
        XCTAssertEqual(review.skippedCount, 4)
        XCTAssertEqual(review.skippedCount, report.count(.skipped))
        XCTAssertEqual(review.a.files, 1)
        XCTAssertEqual(review.b.files, 1)
        XCTAssertEqual(review.a.bytes, 3)
        XCTAssertEqual(review.b.bytes, 5)
        XCTAssertEqual(review.difference, 2)
        XCTAssertEqual(review.page(0, direction: .increase).rows.map(\.path), ["parents"])
        XCTAssertEqual(review.page(0, direction: .decrease).rows.map(\.path), ["parent-more"])
        let skippedRows = try await report.page(0, filter: .skipped, query: "")
        XCTAssertTrue(skippedRows.rows.allSatisfy { $0.sizeDifference == nil })
        XCTAssertNil(skipped.fileBytes)
    }

    func testEmptySkippedDirectoryAndZeroByteSnapshotsHaveDistinctSummaries() async throws {
        let cases: [(Comparison.Tree, Int, Int)] = [
            ([:], 0, 0), ([key("link"): .skipped("符号链接")], 1, 0),
            ([key("folder"): .directory], 0, 0), ([key("empty"): file(0)], 0, 1)
        ]
        for (left, skipped, files) in cases {
            let review = try await Comparison.Report.compare(.init(a: left, b: [:])).sizes
            XCTAssertEqual(review.totalRows, left.count)
            XCTAssertEqual(review.skippedCount, skipped)
            XCTAssertEqual(review.a.files, files)
            XCTAssertEqual(review.b.files, 0)
            XCTAssertEqual(review.difference, 0)
            for direction in DirectorySizeReview.Direction.allCases {
                let page = review.page(.max, direction: direction)
                XCTAssertTrue(page.rows.isEmpty)
                XCTAssertEqual(page.count, 0)
                XCTAssertEqual(page.index, 0)
                XCTAssertEqual(page.pages, 1)
            }
        }
    }

    func testTotalsAndDifferencesAreExactAboveInt64MaxInEitherDirection() async throws {
        let huge: Comparison.Tree = [key("one"): file(.max), key("two"): file(.max), key("three"): file(.max - 1)]
        let small: Comparison.Tree = [key("three"): file(1)]
        let high = Int128(Int64.max)
        let larger = try await Comparison.Report.compare(.init(a: small, b: huge)).sizes
        let smaller = try await Comparison.Report.compare(.init(a: huge, b: small)).sizes
        XCTAssertEqual(larger.b.bytes, 3 * high - 1)
        XCTAssertEqual(smaller.a.bytes, 3 * high - 1)
        XCTAssertEqual(larger.difference, 3 * high - 2)
        XCTAssertEqual(smaller.difference, -(3 * high - 2))
        XCTAssertEqual(larger.page(0, direction: .increase).rows.compactMap(\.sizeDifference), [high, high, high - 2])
        XCTAssertEqual(smaller.page(0, direction: .decrease).rows.compactMap(\.sizeDifference), [-high, -high, 2 - high])
    }

    func testTiesUseOriginalUTF8OrderAndKeepEscapedPathsAndDistinctNormalizations() async throws {
        let names = ["é", "e\u{301}", "a", "A", "x\n", "x\\n", "x\u{202E}", "x\\u{202E}"]
        let keys = names.map(key).sorted { $0.lexicographicallyPrecedes($1) }
        let tree = Dictionary(uniqueKeysWithValues: keys.reversed().map { ($0, file(20)) })
        let report = try await Comparison.Report.compare(.init(a: tree, b: [:]))
        let rows = report.sizes.page(0, direction: .decrease).rows
        XCTAssertEqual(rows.map(\.id), keys)
        XCTAssertEqual(rows.map(\.path), keys.map(Comparison.displayPath))
        XCTAssertEqual(Set(rows.map(\.id)).count, names.count)
        XCTAssertTrue(rows.allSatisfy { !$0.path.contains("\n") && !$0.path.contains("\u{202E}") })
    }

    func testPagingClampsExtremeRequestsAndKeepsOneHundredAndOneTiedRowsStable() async throws {
        let names = (0...100).map { String(format: "%03d", $0) }
        let left = Dictionary(uniqueKeysWithValues: names.map { (key("a" + $0), file(1)) })
        let right = Dictionary(uniqueKeysWithValues: names.dropLast().map { (key("b" + $0), file(2)) })
        let review = try await Comparison.Report.compare(.init(a: left, b: right)).sizes
        let first = review.page(.min, direction: .decrease)
        let last = review.page(.max, direction: .decrease)
        XCTAssertEqual(first.count, 101)
        XCTAssertEqual(first.pages, 2)
        XCTAssertEqual(first.index, 0)
        XCTAssertEqual(first.rows.count, 100)
        XCTAssertEqual(last.index, 1)
        XCTAssertEqual(last.rows.count, 1)
        XCTAssertEqual((first.rows + last.rows).map(\.path), names.map { "a" + $0 })
        let opposite = review.page(1, direction: .increase)
        XCTAssertEqual(opposite.index, 0)
        XCTAssertEqual(opposite.pages, 1)
        XCTAssertEqual(opposite.count, 100)
        XCTAssertEqual(opposite.rows.map(\.path), names.dropLast().map { "b" + $0 })
    }

    func testHardLinksAreCountedByPathAndReviewNeverReopensTheDirectories() async throws {
        let manager = FileManager.default
        let base = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        let a = base.appending(path: "A", directoryHint: .isDirectory)
        let b = base.appending(path: "B", directoryHint: .isDirectory)
        try manager.createDirectory(at: base, withIntermediateDirectories: false)
        defer { try? manager.removeItem(at: base) }
        try manager.createDirectory(at: a, withIntermediateDirectories: false)
        try manager.createDirectory(at: b, withIntermediateDirectories: false)
        let original = b.appending(path: "original")
        try Data([1, 2, 3]).write(to: original)
        try manager.linkItem(at: original, to: b.appending(path: "link"))
        let snapshot = try await DirectoryScanner.scan(a, b) { _ in }
        try manager.removeItem(at: b)
        let review = try await Comparison.Report.compare(snapshot).sizes
        XCTAssertEqual(review.b.files, 2)
        XCTAssertEqual(review.b.bytes, 6)
        XCTAssertEqual(review.page(0, direction: .increase).rows.map(\.path), ["link", "original"])
        XCTAssertFalse(manager.fileExists(atPath: b.path))
    }

    func testMalformedSizeIsNotTreatedAsAnAbsentFileOrCountedOnEitherSide() async throws {
        let report = try await Comparison.Report.compare(.init(a: [key("bad"): file(-1)], b: [key("bad"): file(10)]))
        let page = try await report.page(0, filter: .all, query: "")
        XCTAssertEqual(page.count, 1)
        XCTAssertNil(page.rows.first?.sizeDifference)
        XCTAssertEqual(report.sizes.skippedCount, 1)
        XCTAssertEqual(report.sizes.a.files + report.sizes.b.files, 0)
        XCTAssertEqual(report.sizes.difference, 0)
    }

    func testCancellationStopsReportAndIndexConstructionWithoutPublishingPartialTotals() async throws {
        let snapshot = Comparison.Snapshots(a: [key("file"): file(7)], b: [:])
        let report = try await Comparison.Report.compare(snapshot)
        let rows = try await report.page(0, filter: .all, query: "").rows
        let build = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try DirectorySizeReview(rows: rows)
        }
        let compare = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await Comparison.Report.compare(snapshot).sizes
        }
        for operation in [build, compare] {
            do {
                _ = try await operation.value
                XCTFail("A cancelled comparison must not return a size review")
            } catch is CancellationError {}
        }
        XCTAssertEqual(report.sizes.a.bytes, 7)
    }
}
