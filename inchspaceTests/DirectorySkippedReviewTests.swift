import Foundation
import XCTest
@testable import inchspace

nonisolated final class DirectorySkippedReviewTests: XCTestCase {
    private typealias Comparison = DirectoryComparison
    private typealias Review = DirectorySkippedReview
    private typealias Reason = Review.Reason

    private func key(_ path: String) -> Data { Data(path.utf8) }
    private let file = Comparison.Item.file(bytes: 10, seconds: 42, nanoseconds: 1)

    func testEachPathCountsOnceWhileDifferentReasonsCanBothMatch() async throws {
        let a: Comparison.Tree = [key("both"): .skipped("符号链接"), key("mixed"): .skipped("符号链接"),
                                  key("left"): .skipped("应用或文档包"), key("right"): file]
        let b: Comparison.Tree = [key("both"): .skipped("符号链接"), key("mixed"): .skipped("其他挂载卷"),
                                  key("right"): .skipped("特殊文件"), key("right-only"): .skipped("未下载的占位项")]
        let snapshot = Comparison.Snapshots(a: a, b: b)
        let date = Date(timeIntervalSince1970: 1)
        let report = try await Comparison.Report.compare(snapshot, date: date)
        let filtered = try await report.page(0, filter: .skipped, query: "mixed")
        XCTAssertEqual(filtered.count, 1)
        let review = report.skipped
        XCTAssertEqual(review.total, 5)
        XCTAssertEqual(review.total, report.count(.skipped))
        XCTAssertEqual(review.aOnly, 1)
        XCTAssertEqual(review.bOnly, 2)
        XCTAssertEqual(review.both, 2)
        XCTAssertEqual(review.count(.a), 3)
        XCTAssertEqual(review.count(.b), 4)
        XCTAssertEqual(review.count(.either, reason: .link), 2)
        XCTAssertEqual(review.count(.a, reason: .link), 2)
        XCTAssertEqual(review.count(.b, reason: .link), 1)
        XCTAssertEqual(review.count(.a, reason: .volume), 0)
        XCTAssertEqual(review.count(.b, reason: .volume), 1)
        XCTAssertEqual(Reason.allCases.map { review.count(.either, reason: $0) }.reduce(0, +), 6)
        XCTAssertEqual(review.page(0, scope: .b, reason: .link).rows.map(\.path), ["both"])
        XCTAssertEqual(review.page(0, scope: .either, reason: .volume).rows.map(\.path), ["mixed"])
        XCTAssertEqual(review.page(0, scope: .a, reason: .package).rows.map(\.b), [nil])
        XCTAssertEqual(review.page(0, scope: .b, reason: .special).rows.map(\.a), [file])
        XCTAssertEqual(review.id, report.skipped.id)
        let repeated = try await Comparison.Report.compare(snapshot, date: date)
        XCTAssertNotEqual(repeated.skipped.id, review.id)
    }

    func testEverySideAndReasonCombinationMatchesItsOwnColumn() async throws {
        let reasons: [Reason?] = [nil] + Reason.allCases.map { Optional($0) }
        var a: Comparison.Tree = [:], b: Comparison.Tree = [:]
        var pairs: [(path: String, a: Reason?, b: Reason?)] = []
        for (i, left) in reasons.enumerated() {
            for (j, right) in reasons.enumerated() {
                let path = "\(i)-\(j)"
                a[key(path)] = left.map { .skipped($0.rawValue) } ?? file
                b[key(path)] = right.map { .skipped($0.rawValue) } ?? .directory
                pairs.append((path, left, right))
            }
        }
        let review = try await Comparison.Report.compare(.init(a: a, b: b)).skipped
        XCTAssertEqual(review.total, pairs.count - 1)
        XCTAssertEqual(review.total, review.aOnly + review.bOnly + review.both)
        for scope in Review.Scope.allCases {
            for reason in reasons {
                let expected = pairs.filter { pair in
                    let left = pair.a != nil && (reason == nil || pair.a == reason)
                    let right = pair.b != nil && (reason == nil || pair.b == reason)
                    return (scope != .b && left) || (scope != .a && right)
                }
                let page = review.page(0, scope: scope, reason: reason)
                XCTAssertEqual(review.count(scope, reason: reason), expected.count)
                XCTAssertEqual(page.count, expected.count)
                XCTAssertEqual(page.rows.map(\.path), expected.map(\.path))
                XCTAssertEqual(page.rows.map { Review.reason($0.a) }, expected.map(\.a))
                XCTAssertEqual(page.rows.map { Review.reason($0.b) }, expected.map(\.b))
            }
        }
    }

    func testMaskedSubtreeCannotIntroduceFurtherReasonsButSiblingPathsRemain() async throws {
        let a: Comparison.Tree = [key("app"): .skipped("应用或文档包"), key("app2"): .skipped("特殊文件"),
                                  key("pkg"): .directory, key("pkg/nested"): .skipped("其他挂载卷")]
        let b: Comparison.Tree = [key("app"): .directory, key("app/data"): .directory,
                                  key("app/data/link"): .skipped("符号链接"), key("app-other"): .directory,
                                  key("app-other/link"): .skipped("符号链接"), key("pkg"): .skipped("未下载的占位项")]
        let report = try await Comparison.Report.compare(.init(a: a, b: b))
        let review = report.skipped
        XCTAssertEqual(review.total, 4)
        XCTAssertEqual(review.total, report.count(.skipped))
        XCTAssertEqual(review.count(.either, reason: .volume), 0)
        XCTAssertEqual(review.count(.b, reason: .link), 1)
        XCTAssertEqual(review.page(0, scope: .either, reason: nil).rows.map(\.path), ["app", "app-other/link", "app2", "pkg"])
        XCTAssertEqual(review.page(0, scope: .a, reason: .package).rows.map(\.b), [.directory])
        XCTAssertEqual(review.page(0, scope: .b, reason: .placeholder).rows.map(\.a), [.directory])
    }

    func testUnrecognizedReasonsNeverReachRowsOrReportAndDoNotDuplicateOther() async throws {
        let secret = "PrivateReason/fixture\n\u{202E}"
        let a: Comparison.Tree = [key("x"): .skipped(secret), key("y"): .skipped("")]
        let b: Comparison.Tree = [key("x"): .skipped("PrivateReason2"), key("y"): .skipped("符号链接" + secret)]
        XCTAssertEqual(Review.reason(.skipped(secret)), .other)
        XCTAssertNil(Review.reason(nil))
        XCTAssertNil(Review.reason(file))
        XCTAssertNil(Review.reason(.directory))
        let report = try await Comparison.Report.compare(.init(a: a, b: b))
        let review = report.skipped
        XCTAssertEqual(review.count(.either, reason: .link), 0)
        XCTAssertEqual(review.count(.either, reason: .other), 2)
        let parent = try await report.page(0, filter: .all, query: "")
        for page in [parent, review.page(0, scope: .either, reason: .other)] {
            XCTAssertEqual(page.rows.map(\.a), [.skipped("其他原因"), .skipped("其他原因")])
            XCTAssertEqual(page.rows.map(\.b), [.skipped("其他原因"), .skipped("其他原因")])
        }
        XCTAssertFalse(String(reflecting: report).contains("PrivateReason"))
    }

    func testPathIdentityOrderAndEscapingAreExactlyThoseOfTheComparison() async throws {
        let names = ["a", "A", "é", "e\u{301}", "line\n\t\r\u{202E}", "line\\n\\t\\r\\u{202E}", "文件"]
        let keys = names.map { key("drop/" + $0).dropFirst(5) }.sorted { $0.lexicographicallyPrecedes($1) }
        let a = Dictionary(uniqueKeysWithValues: keys.reversed().map { ($0, Comparison.Item.skipped("特殊文件")) })
        let report = try await Comparison.Report.compare(.init(a: a, b: [:]))
        let page = report.skipped.page(0, scope: .a, reason: .special)
        let parent = try await report.page(0, filter: .skipped, query: "")
        XCTAssertEqual(page.rows.map(\.id), keys)
        XCTAssertEqual(page.rows.map(\.id), parent.rows.map(\.id))
        XCTAssertEqual(page.rows.map(\.path), keys.map(Comparison.displayPath))
        XCTAssertTrue(page.rows.allSatisfy { !$0.path.contains("\n") && !$0.path.contains("\u{202E}") })
    }

    func testPagingIsStableAndClampsAtTheLimitsOfEachSelection() async throws {
        let paths = (0...100).map { String(format: "%03d", $0) }
        let a = Dictionary(uniqueKeysWithValues: paths.map { (key($0), Comparison.Item.skipped("符号链接")) })
        let b = Dictionary(uniqueKeysWithValues: paths.dropLast().map { (key($0), Comparison.Item.skipped("特殊文件")) })
        let review = try await Comparison.Report.compare(.init(a: a, b: b)).skipped
        let first = review.page(.min, scope: .either, reason: .link)
        let last = review.page(.max, scope: .either, reason: .link)
        XCTAssertEqual(first.count, 101)
        XCTAssertEqual(first.index, 0)
        XCTAssertEqual(first.rows.count, 100)
        XCTAssertEqual(first.pages, 2)
        XCTAssertEqual(last.index, 1)
        XCTAssertEqual(last.rows.count, 1)
        XCTAssertEqual((first.rows + last.rows).map(\.path), paths)
        let single = review.page(1, scope: .b, reason: .special)
        XCTAssertEqual(single.pages, 1)
        XCTAssertEqual(single.index, 0)
        XCTAssertEqual(single.rows.map(\.path), Array(paths.dropLast()))
        let empty = review.page(.max, scope: .b, reason: .link)
        XCTAssertEqual(empty.index, 0)
        XCTAssertEqual(empty.pages, 1)
        XCTAssertEqual(empty.count, 0)
        XCTAssertTrue(empty.rows.isEmpty)
    }

    func testEmptyComparableAndInvalidSizeRowsHaveNoSkipReason() async throws {
        let invalidSize = Comparison.Item.file(bytes: -1, seconds: 0, nanoseconds: 0)
        let trees: [Comparison.Tree] = [[:], [key("folder"): .directory, key("file"): file], [key("bad"): invalidSize]]
        for tree in trees {
            let report = try await Comparison.Report.compare(.init(a: tree, b: tree))
            XCTAssertEqual(report.sizes.skippedCount, tree[key("bad")] == nil ? 0 : 1)
            XCTAssertEqual(report.skipped.total, 0)
            XCTAssertEqual(report.skipped.total, report.count(.skipped))
            for scope in Review.Scope.allCases {
                XCTAssertEqual(report.skipped.count(scope), 0)
                XCTAssertTrue(report.skipped.page(0, scope: scope, reason: nil).rows.isEmpty)
            }
        }
    }

    func testCancellationStopsBothSnapshotComparisonAndIndexConstruction() async throws {
        let snapshot = Comparison.Snapshots(a: [key("link"): .skipped("符号链接")], b: [:])
        let report = try await Comparison.Report.compare(snapshot)
        let rows = report.skipped.page(0, scope: .either, reason: nil).rows
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await Comparison.Report.compare(snapshot).skipped
        }
        var tasks = [cancelled]
        for input in [[], rows] {
            tasks.append(Task {
                withUnsafeCurrentTask { $0?.cancel() }
                return try Review(rows: input)
            })
        }
        for task in tasks {
            do {
                _ = try await task.value
                XCTFail("Cancelled work returned a review")
            } catch is CancellationError {}
        }
        XCTAssertEqual(report.skipped.total, 1)
    }
}
