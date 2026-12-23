import Foundation
import XCTest
@testable import inchspace

nonisolated final class WindowsFilenameReviewTests: XCTestCase {
    private typealias Review = WindowsFilenameReview
    private typealias Tree = DirectoryComparison.Tree
    private let file = DirectoryComparison.Item.file(bytes: 1, seconds: 0, nanoseconds: 0)

    private func key(_ text: String) -> Data { Data(text.utf8) }

    func testForbiddenBytesAndASCIIControlsAreSeparateAndDeduplicated() {
        for byte in "<>:\"/\\|?*".utf8 {
            XCTAssertEqual(Review.analyze(Data([byte, byte])).risks, [.forbidden])
        }
        for byte in UInt8(0)...31 {
            XCTAssertEqual(Review.analyze(Data([byte, byte])).risks, [.control])
        }
        XCTAssertEqual(Review.analyze(key("\t\n:?:  . ")).risks, [.forbidden, .control, .trailing])
        for name in ["\u{7F}", "\u{85}", "#%&", "＜：？＊", "　", "a .txt", "b.\u{A0}", "a。"] {
            XCTAssertTrue(Review.analyze(key(name)).risks.isEmpty, name)
        }
    }

    func testDeviceStemsTrimOnlyASCIISpacesBeforeFirstDot() {
        let numbered = "123456789¹²³".flatMap { ["Com\($0)", "LpT\($0)"] }
        for stem in ["con", "PrN", "AUX", "NuL"] + numbered {
            for suffix in ["", ".txt", "  .any.more", "..bin"] {
                XCTAssertEqual(Review.analyze(key(stem + suffix)).risks, [.reserved], stem + suffix)
            }
            XCTAssertEqual(Review.analyze(key(stem + " . ")).risks, [.trailing, .reserved])
        }
        for safe in ["COM0", "LPT0", "COM10", "COM⁴", "COM１", "lpt¹²", ".con", " .aux", "x.con", "con-",
                     " CON", "CON\u{A0}.txt", "nul\u{3000}", "lpt⁰", "NULx"] {
            XCTAssertTrue(Review.analyze(key(safe)).risks.isEmpty, safe)
        }
        XCTAssertEqual(Review.analyze(key("CON\t.txt")).risks, [.control])
    }

    func testRisksCountEachPathOnceAndNeverPropagateToChildren() async throws {
        let tree: Tree = [key("NUL.\t? "): .directory, key("nul.\t?"): file,
                          key("NUL.\t? /child"): file, key("else/nul.\t?"): file]
        let report = try await Review.build(tree)
        XCTAssertEqual(report.total, 4)
        XCTAssertEqual(report.checkedCount, 4)
        XCTAssertEqual(report.riskCount, 3)
        XCTAssertEqual(report.groupCount, 1)
        XCTAssertEqual(report.count(.collision), 2)
        XCTAssertEqual(report.count(.trailing), 1)
        for filter in [Review.Filter.forbidden, .control, .reserved] {
            XCTAssertEqual(report.count(filter), 3)
        }
        let first = try XCTUnwrap(report.page(0).rows.first)
        XCTAssertEqual(first.risks, [.forbidden, .control, .trailing, .reserved, .collision])
        XCTAssertEqual(first.group, 1)
        XCTAssertEqual(first.groupSize, 2)
        let members = report.page(0, group: 1).rows
        XCTAssertEqual(members.map(\.id), [key("NUL.\t? "), key("nul.\t?")])
        XCTAssertEqual(members.map(\.item), [.directory, file])
        let child = try XCTUnwrap(report.page(0, filter: .all).rows.first { $0.id == key("NUL.\t? /child") })
        XCTAssertTrue(child.risks.isEmpty)
        XCTAssertNil(child.group)
        XCTAssertEqual(child.path, "NUL.\\t?\\u{20}/child")
    }

    func testOnlyOriginalSiblingsCollideAndEmptyTrimmedNamesStaySeparate() async throws {
        let tree: Tree = [key("D"): .directory, key("d. "): .directory, key("D/Only"): file, key("d. /only"): file,
                          key("D/a"): .directory, key("D/A..."): file, key("D/A. . "): file, key("d. /A"): file,
                          key(" "): file, key(" .."): .directory, key("... "): file, key("D/a\u{A0}"): file]
        let report = try await Review.build(tree)
        XCTAssertEqual(report.groupCount, 2)
        XCTAssertEqual(report.count(.collision), 5)
        XCTAssertEqual(report.count(.trailing), 6)
        XCTAssertEqual(report.riskCount, 8)
        XCTAssertEqual(report.page(0, group: 1).rows.map(\.id), [key("D"), key("d. ")])
        XCTAssertEqual(report.page(0, group: 2).rows.map(\.id), [key("D/A. . "), key("D/A..."), key("D/a")])
        XCTAssertEqual(report.page(0, filter: .collision).rows.map(\.groupSize), [2, 3, 3, 3, 2])
        for invalid in [Int.min, 0, 3, Int.max] {
            XCTAssertEqual(report.page(0, group: invalid).count, 0)
        }
    }

    func testRawOrderAcrossUnicodeNormalizationSlicedKeysAndEscapedNames() async throws {
        let names = ["é", "e\u{301}", "É", "é/X", "e\u{301}/x", "Ä", "ä", "ß", "ss", "\u{FEFF}A", "a",
                     "a\\t", "a\t", "a\u{202E}\r\n", "é/片A", "é/片a", "空 格  /\u{301}x ", "\\u{20}", " "]
        let paths = names.map { key("ignored/" + $0).dropFirst(8) }.sorted { $0.lexicographicallyPrecedes($1) }
        let tree = Tree(uniqueKeysWithValues: paths.reversed().map { ($0, file) })
        let report = try await Review.build(tree)
        let rows = report.page(0, filter: .all).rows
        XCTAssertEqual(rows.map(\.id), paths)
        XCTAssertEqual(report.groupCount, 1)
        XCTAssertEqual(report.page(0, group: 1).rows.map(\.id), [key("é/片A"), key("é/片a")])
        XCTAssertTrue(rows.allSatisfy { !$0.path.contains("\t") && !$0.path.contains("\n") && !$0.path.contains("\u{202E}") })
        XCTAssertTrue(rows.contains { $0.path == "空 格\\u{20}\\u{20}/\u{301}x\\u{20}" })
        XCTAssertTrue(rows.contains { $0.path == "a\\t" })
        XCTAssertTrue(rows.contains { $0.path == "a\\\\t" })
        XCTAssertTrue(rows.contains { $0.path == "\\\\u{20}" })
        XCTAssertTrue(rows.contains { $0.path == "\\u{20}" })
    }

    func testSkippedRowsNeverContributeRisksOrLeakUnknownReasons() async throws {
        let tree: Tree = [key("con?"): .skipped("符号链接"), key("CON? "): .skipped("private/reason\n"),
                          key("A"): .skipped("应用或文档包"), key("a"): file]
        let report = try await Review.build(tree)
        XCTAssertEqual(report.total, 4)
        XCTAssertEqual(report.checkedCount, 1)
        XCTAssertEqual(report.skippedCount, 3)
        XCTAssertEqual(report.groupCount, 0)
        XCTAssertEqual(report.riskCount, 0)
        let rows = report.page(0, filter: .skipped).rows
        XCTAssertEqual(rows.map(\.skipReason), ["应用或文档包", "其他原因", "符号链接"])
        XCTAssertTrue(rows.allSatisfy { $0.risks.isEmpty && $0.group == nil })
        XCTAssertFalse(String(reflecting: report).contains("private/reason"))
        for input in [Tree(), tree.filter { $0.value.skipped }] {
            let empty = try await Review.build(input)
            XCTAssertEqual(empty.total, input.count)
            XCTAssertEqual(empty.skippedCount, input.count)
            XCTAssertEqual(empty.checkedCount, 0)
            let page = empty.page(.max)
            XCTAssertEqual(page.count, 0)
            XCTAssertEqual(page.index, 0)
            XCTAssertEqual(page.pages, 1)
        }
    }

    func testLargeCollisionGroupCanBePagedIndependentlyInByteOrder() async throws {
        var tree: Tree = [key("A"): .directory, key("a"): file]
        for index in 0..<19_998 {
            let bytes = (0..<15).map { UInt8(index & (1 << $0) == 0 ? 0x42 : 0x62) }
            tree[Data(bytes)] = file
        }
        let report = try await Review.build(tree)
        XCTAssertEqual(report.total, 20_000)
        XCTAssertEqual(report.riskCount, 20_000)
        XCTAssertEqual(report.groupCount, 2)
        XCTAssertEqual(report.page(.min).index, 0)
        XCTAssertEqual(report.page(.max).index, 199)
        XCTAssertEqual(report.page(.min, group: 2).rows.count, 100)
        XCTAssertEqual(report.page(.max, group: 2).rows.count, 98)
        let members = (0..<200).flatMap { report.page($0, group: 2).rows }
        XCTAssertEqual(members.count, 19_998)
        XCTAssertTrue(members.allSatisfy { $0.group == 2 && $0.groupSize == 19_998 })
        XCTAssertEqual(Set(members.map(\.id)).count, members.count)
        XCTAssertTrue(zip(members, members.dropFirst()).allSatisfy { DirectoryComparison.pathPrecedes($0.id, $1.id) })
    }

    func testCancelledBuildNeverPublishesEvenAnEmptyReport() async throws {
        for tree in [Tree(), [key("NUL"): file]] {
            let task = Task {
                withUnsafeCurrentTask { $0?.cancel() }
                return try await Review.build(tree)
            }
            do {
                _ = try await task.value
                XCTFail("Cancelled work returned a report")
            } catch is CancellationError {}
        }
    }
}
