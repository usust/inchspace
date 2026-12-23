import Foundation
import XCTest
@testable import inchspace

nonisolated final class FileSyncDirectoryReviewTests: XCTestCase {
    private typealias Review = FileSyncDirectoryReview
    private typealias Group = Review.Group

    private func review(_ lines: [String]) async throws -> Review {
        let preview = try await FileSyncPreview.parse(lines.joined(separator: "\n"))
        return try await Review.build(preview)
    }

    private func paths(_ group: Group, in review: Review) throws -> [String] {
        try XCTUnwrap(review.details(0, groupID: group.id)).rows.map(\.path)
    }

    func testReviewUsesCompletePreviewAndPreservesItsOrderAndDuplicateRows() async throws {
        let preview = try await FileSyncPreview.parse("""
        INCH|>f+++++++++|20|dist/new.txt
        INCH|cd+++++++++|128|dist/
        INCH|>f.s.....|30|dist/edit.txt
        INCH|.d..t....|100|dist/subfolder/
        INCH|<f+++++++++|0|config
        *deleting dist/old.txt
        *deleting dist/old.txt
        deleting cache/old.txt
        """)
        XCTAssertEqual(preview.page(0, matching: "config", kind: .add).count, 1)
        let result = try await Review.build(preview)
        let again = try await Review.build(preview)
        XCTAssertNotEqual(result.id, again.id)
        XCTAssertEqual(result.groupCount, 3)
        XCTAssertEqual(result.changeCount, preview.count)
        let groups = result.page(0, sort: .risk).rows
        XCTAssertEqual(groups.map(\.title), ["dist/", "cache/", "根目录文件"])
        let dist = try XCTUnwrap(groups.first)
        XCTAssertEqual(dist.kind, .directory)
        XCTAssertEqual(dist.counts, [.delete: 2, .replace: 1, .add: 2, .metadata: 1])
        XCTAssertEqual(dist.count, 6)
        XCTAssertEqual(dist.knownFiles, 2)
        XCTAssertEqual(dist.knownBytes, 50)
        XCTAssertEqual(result.details(0, groupID: dist.id)?.rows.map(\.id), [5, 6, 2, 0, 1, 3])
        XCTAssertEqual(try paths(dist, in: result), ["dist/old.txt", "dist/old.txt", "dist/edit.txt", "dist/new.txt", "dist/", "dist/subfolder/"])
        for kind in FileSyncPreview.Kind.allCases {
            XCTAssertEqual(groups.reduce(0) { $0 + $1.counts[kind, default: 0] }, preview.counts[kind, default: 0])
        }
        XCTAssertEqual(groups.compactMap(\.knownBytes).reduce(0, +), preview.totalBytes)
        XCTAssertEqual(preview.changes.map(\.id), [5, 6, 7, 2, 0, 1, 4, 3])
    }

    func testRootFilesDirectoriesAndNamesThatResembleBucketLabelsStayDistinct() async throws {
        let names = ["lib", "lib/", "lib/sub/a", "./lib/child", "library/x", "./file", "根目录文件/x", "其他路径/", "/absolute"]
        let result = try await review(names.map { "*deleting " + $0 })
        let groups = result.page(0, sort: .count).rows
        XCTAssertEqual(groups.map(\.kind), [.directory, .root, .directory, .directory, .directory, .other])
        XCTAssertEqual(groups.map(\.title), ["lib/", "根目录文件", "library/", "根目录文件/", "其他路径/", "其他路径"])
        XCTAssertEqual(try paths(groups[0], in: result), ["lib/", "lib/sub/a", "./lib/child"])
        XCTAssertEqual(try paths(groups[1], in: result), ["lib", "./file"])
        XCTAssertEqual(try paths(groups[2], in: result), ["library/x"])
        XCTAssertEqual(Set(groups.map(\.id)).count, groups.count)
    }

    func testGroupingUsesUTF8BytesAndNeverDecodesEscapedSeparators() async throws {
        let names = ["abc/foo", "ABC/a", "é/x", "e\u{301}/x", "abc/\u{301}mark", "abc\\#057def/item", "abc%2Fdef/item",
                     "abc/def/item", "abc\\#057def/", "a\u{200B}bc/", "abc /x"]
        let result = try await review(names.map { "*deleting " + $0 })
        let groups = result.page(0, sort: .size).rows
        XCTAssertEqual(groups.map(\.title), ["abc/", "ABC/", "é/", "e\\u{301}/", "abc\\\\#057def/", "abc%2Fdef/",
                                             "a\\u{200B}bc/", "abc /"])
        XCTAssertEqual(try paths(groups[0], in: result), ["abc/foo", "abc/\u{301}mark", "abc/def/item"])
        XCTAssertEqual(try paths(groups[4], in: result), ["abc\\#057def/item", "abc\\#057def/"])
        XCTAssertNotEqual(groups[2].id, groups[3].id)
        XCTAssertEqual(try paths(groups[3], in: result).map { Array($0.utf8) }, [Array("e\u{301}/x".utf8)])
    }

    func testMalformedAndUnsafePathsAreCountedWithoutNormalizingOrDisplayingControlCharacters() async throws {
        let malformed = ["/", "/abs", "//x/y", ".", "..", "./", "././dir", "../dir", "foo/..", "foo/./bar", "foo/../bar",
                         "foo//bar", "foo//", "foo/a\u{0}b", "foo/\u{202E}item", "foo/\t", "foo/a\u{2028}x", "foo/\u{2066}"]
        let result = try await review(malformed.map { "*deleting " + $0 })
        XCTAssertEqual(result.groupCount, 1)
        let group = try XCTUnwrap(result.group(1))
        XCTAssertEqual(group.kind, .other)
        XCTAssertEqual(group.count, malformed.count)
        XCTAssertEqual(try paths(group, in: result), malformed)
        XCTAssertEqual(Review.display("a\u{0}\t\u{202E}\u{2066}\u{200B}b\\#012"),
                       "a\\u{0}\\u{9}\\u{202E}\\u{2066}\\u{200B}b\\\\#012")
        XCTAssertNotEqual(Review.display("\u{200B}"), Review.display(#"\u{200B}"#))
    }

    func testKnownZeroBytesPrecedeUnknownAndEqualScoresUseStableFirstOccurrence() async throws {
        let result = try await review([
            "*deleting d/z", "*deleting e/z", "*deleting f/z", "INCH|>f.s.....|1|e/b", "INCH|>f.s.....|2|g/b",
            "INCH|>f.s.....|3|g/c", "INCH|>f+++++++++|0|z/empty", "INCH|>f+++++++++|1|extra/new", "INCH|cd+++++++++|12|extra/"
        ])
        let risk = result.page(0, sort: .risk).rows
        let size = result.page(0, sort: .size).rows
        let count = result.page(0, sort: .count).rows
        XCTAssertEqual(risk.map(\.title), ["e/", "d/", "f/", "g/", "z/", "extra/"])
        XCTAssertEqual(size.map(\.title), ["g/", "e/", "extra/", "z/", "d/", "f/"])
        XCTAssertEqual(size.map(\.knownBytes), [5, 1, 1, 0, nil, nil])
        XCTAssertEqual(size.map(\.knownFiles), [2, 1, 1, 1, 0, 0])
        XCTAssertEqual(count.map(\.title), ["e/", "g/", "extra/", "d/", "f/", "z/"])
        for group in risk + size + count {
            XCTAssertEqual(result.group(group.id)?.title, group.title)
            XCTAssertEqual(result.details(0, groupID: group.id)?.count, group.count)
        }
    }

    func testExactIntegerLimitAndLongDisplayedNamesDoNotMergeGroupsOrTruncateRecords() async throws {
        let repeated = String(repeating: "一", count: 4_096)
        let result = try await review(["INCH|>f+++++++++|\(Int64.max - 1)|\(repeated)A/one",
                                       "INCH|>f+++++++++|1|\(repeated)A/two", "INCH|>f+++++++++|0|\(repeated)B/file"])
        let groups = result.page(0, sort: .size).rows
        XCTAssertEqual(groups.count, 2)
        XCTAssertEqual(groups.map(\.knownBytes), [Int64.max, 0])
        XCTAssertNotEqual(groups[0].id, groups[1].id)
        XCTAssertLessThanOrEqual(groups[0].title.utf8.count, 4_096)
        XCTAssertTrue(groups[0].title.contains("中间已截短"))
        XCTAssertTrue(groups[0].title.hasSuffix("A/"))
        XCTAssertEqual(try paths(groups[0], in: result), [repeated + "A/one", repeated + "A/two"])
        XCTAssertEqual(try paths(groups[1], in: result), [repeated + "B/file"])
    }

    func testDisplayUsesTheFullBudgetBeforeAddingATruncationMarker() {
        let endings = [("x", "x"), ("中文🔎\\\u{200B}", #"中文🔎\\\u{200B}"#)]
        for (original, escaped) in endings {
            for bytes in 4_072...4_097 {
                let prefix = String(repeating: "a", count: bytes - escaped.utf8.count)
                let displayed = Review.display(prefix + original)
                if bytes <= 4_096 {
                    XCTAssertTrue(displayed.utf8.elementsEqual((prefix + escaped).utf8), "\(bytes) escaped bytes")
                } else {
                    XCTAssertLessThanOrEqual(displayed.utf8.count, 4_096)
                    XCTAssertTrue(displayed.contains("…（中间已截短）"))
                    XCTAssertTrue(displayed.hasSuffix(escaped))
                }
            }
        }
    }

    func testBothDisplayEdgesKeepOnlyCompleteScalarsAndEscapeTokens() {
        let marker = "…（中间已截短）"
        let side = (4_096 - marker.utf8.count) / 2
        let tokens = [("中", "中"), ("🧭", "🧭"), ("\\", #"\\"#), ("\u{0}", #"\u{0}"#),
                      ("\u{202E}", #"\u{202E}"#), ("\u{E0001}", #"\u{E0001}"#)]
        for (original, escaped) in tokens {
            for available in 0...escaped.utf8.count {
                let head = String(repeating: "a", count: side - available)
                let tail = String(repeating: "b", count: side - available)
                let path = head + original + String(repeating: "中🧭", count: 100) + original + tail
                let edge = available == escaped.utf8.count ? escaped : ""
                let expected = head + edge + marker + edge + tail
                XCTAssertTrue(Review.display(path).utf8.elementsEqual(expected.utf8), "\(escaped), space \(available)")
            }
        }
    }

    func testDisplayPreservesFileNameAndOriginalPathSearchAcrossAnOmittedMiddle() async throws {
        let path = "文档/" + String(repeating: "x", count: 1_000_000) + "/needle/" +
            String(repeating: "\u{0}", count: 2_000) + "报告📄.txt"
        let displayed = Review.display(path)
        XCTAssertLessThanOrEqual(displayed.utf8.count, 4_096)
        XCTAssertTrue(displayed.hasPrefix("文档/"))
        XCTAssertTrue(displayed.hasSuffix(#"\u{0}报告📄.txt"#))
        XCTAssertFalse(displayed.contains("needle"))
        XCTAssertFalse(displayed.utf8.contains(0))
        let preview = try await FileSyncPreview.parse("*deleting " + path)
        let row = try XCTUnwrap(preview.page(0, matching: "needle", kind: .delete).rows.first)
        XCTAssertTrue(row.path.utf8.elementsEqual(path.utf8))
    }

    func testBothPageLevelsClampAndHaveExact100And101Boundaries() async throws {
        for total in [100, 101] {
            let lines = (0..<total).map { "*deleting dir-\($0)/file" } + (1..<total).map { "*deleting dir-0/file-\($0)" }
            let result = try await review(lines)
            let first = result.page(Int.min, sort: .count)
            let last = result.page(Int.max, sort: .count)
            XCTAssertEqual(first.count, total)
            XCTAssertEqual(first.index, 0)
            XCTAssertEqual(first.rows.count, 100)
            XCTAssertEqual(last.rows.count, total == 100 ? 100 : 1)
            XCTAssertEqual(last.pages, total == 100 ? 1 : 2)
            XCTAssertEqual(last.index, last.pages - 1)
            XCTAssertEqual(last.rows.last?.id, total)
            let groupID = try XCTUnwrap(first.rows.first?.id)
            let details = try XCTUnwrap(result.details(Int.min, groupID: groupID))
            let tail = try XCTUnwrap(result.details(Int.max, groupID: groupID))
            XCTAssertEqual(details.index, 0)
            XCTAssertEqual(details.rows.count, 100)
            XCTAssertEqual(details.count, total)
            XCTAssertEqual(tail.pages, last.pages)
            XCTAssertEqual(tail.index, last.index)
            XCTAssertEqual(tail.rows.count, last.rows.count)
            XCTAssertEqual(tail.rows.last?.path, "dir-0/file-\(total - 1)")
        }
    }

    func testEmptyReportAndUnknownIDsAreSafe() async throws {
        let result = try await review([])
        XCTAssertEqual(result.groupCount, 0)
        XCTAssertEqual(result.changeCount, 0)
        for sort in Review.Sort.allCases {
            let page = result.page(5, sort: sort)
            XCTAssertEqual(page.pages, 1)
            XCTAssertEqual(page.index, 0)
            XCTAssertTrue(page.rows.isEmpty)
        }
        for id in [Int.min, -1, 0, 1, Int.max] {
            XCTAssertNil(result.group(id))
            XCTAssertNil(result.details(0, groupID: id))
        }
    }

    func testCancelledBuildDoesNotPublishPartialResults() async throws {
        let preview = try await FileSyncPreview.parse("*deleting one/file")
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await Review.build(preview)
        }
        do {
            _ = try await task.value
            XCTFail("Cancelled build returned a review")
        } catch is CancellationError {}
    }
}
